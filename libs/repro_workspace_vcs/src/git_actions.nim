## Workspace VCS — git action constructors and executor (M2).
##
## This module exposes the primitive VCS operations from the
## ``Workspace-Management`` milestones as typed build actions the
## engine schedules under the new ``bakWorkspaceVcs`` kind:
##
##   - ``gitCloneAction`` — clone a remote into a target path; writes a
##     small ``clone-receipt`` file as the cacheable output.
##   - ``gitFetchAction`` — fetch from a named remote in an existing
##     working tree; writes a ``fetch-receipt`` capturing the post-fetch
##     remote-tracking HEADs.
##   - ``gitSwitchAction`` — ``git switch`` a branch in an existing
##     working tree, refusing on a dirty tree with the structured
##     reason ``"dirty"`` (the M2 contract). Writes a ``switch-receipt``.
##
## The mutating actions are cacheable. The unit of caching is the
## **receipt** (a small canonical text file) rather than the git
## working tree itself: caching the receipt lets the engine compute
## determinism without trying to content-address every loose object
## under ``.git/`` (per M2 design rule 1).
##
## The query operations (``head-sha``, ``is-clean``, ``is-published``)
## are observation-only and are surfaced as a separate proc shape that
## returns a structured ``GitQueryResult`` directly — they are NOT
## expressible as cacheable actions because their output is a property
## of the working tree at the moment of the query (per M2 design rule
## 3).
##
## Every cacheable action constructor accepts a ``GitToolIdentity`` and
## folds its ``digest`` into the action's ``weakFingerprint`` so two
## workspaces resolving to different ``git`` binaries are NOT confused
## by the action cache (per M2 design rule 2).
##
## The module installs its executor for ``bakWorkspaceVcs`` at module
## init time via ``registerWorkspaceVcsExecutor``. Tests that want to
## bind the executor to a fresh ``GitToolIdentity`` for hermetic
## fixtures can call ``installGitVcsExecutor(identity)`` explicitly.

import std/[os, osproc, sets, strtabs, strutils, tempfiles]

import repro_build_engine
import repro_core/codec
import repro_core/remedy_words
import repro_core/path_identity
# ``execCmdExCloseOnce``: ``execCmdEx`` without ``osproc.close``'s double close
# of the merged stdout/stderr descriptor. These helpers run inside the build
# engine's workspace-VCS executor, on the scheduler thread, while the engine's
# worker pool may be live; see ``repro_core/process_close``.
from repro_core/process_exec import execCmdExCloseOnce
from repro_core/paths import extendedPath
import repro_hash

import git_tool
import git_fast_forward
import clone_integrity
import vcs_argv_values
import nested_checkouts
from shared_clones import prepareSharedBare, sharedBareFetchArgs,
  sharedBareSafetyArgs, canonicalRemoteIdentity,
  checkRegisteredLeaves, messages, registerLeafWithPool,
  withCacheEntryVcsLock, withCheckoutVcsLock, isTransientGitLockContention,
  leafFetchNeedsPromisor, checkSubmoduleLeaves, defaultCacheRoot,
  LeafCheckMode

export GitToolIdentity, EGitToolUnresolved, ensureGitToolResolvable,
  resolveGitTool, digestHex, ToolProvisioningMode

const
  WorkspaceVcsKind* = "git"
    ## Stable tag stored in receipts so future M3 (hg) artifacts cannot
    ## be confused with M2 (git) artifacts at restore time.
  CloneReceiptHeader* = "reprobuild.workspace-vcs.clone-receipt.v1"
  FetchReceiptHeader* = "reprobuild.workspace-vcs.fetch-receipt.v1"
  SwitchReceiptHeader* = "reprobuild.workspace-vcs.switch-receipt.v1"
  BranchCreateReceiptHeader* =
    "reprobuild.workspace-vcs.branch-create-receipt.v1"
  MergeFfReceiptHeader* =
    "reprobuild.workspace-vcs.merge-ff-receipt.v1"
  ForceResetReceiptHeader* =
    "reprobuild.workspace-vcs.force-reset-receipt.v1"
  ForkBranchReceiptHeader* =
    "reprobuild.workspace-vcs.fork-branch-receipt.v1"
  RefreshBareReceiptHeader* =
    "reprobuild.workspace-vcs.refresh-bare-receipt.v1"
  RemoteBranchProbeReceiptHeader* =
    "reprobuild.workspace-vcs.remote-branch-probe-receipt.v1"
  ForcePushRebaseReceiptHeader* =
    "reprobuild.workspace-vcs.force-push-rebase-receipt.v1"

type
  GitVcsOp* = enum
    gvoClone
    gvoFetch
    gvoSwitch
    gvoBranchCreate
    gvoMergeFf
    gvoForceReset
    gvoForcePushRebase
    gvoForkBranch
    gvoRefreshBare
    gvoRemoteBranchProbe

  GitVcsPayload* = object
    ## Compact per-action payload encoded into ``builtinText`` so the
    ## executor can recover the operation parameters from a
    ## ``BuildAction`` alone. The encoding is a small key=value line
    ## list; we deliberately avoid JSON to keep the executor's parser
    ## tiny and side-effect free.
    op*: GitVcsOp
    remoteUrl*: string
    remoteName*: string
    branchName*: string
    revision*: string
    repoPath*: string
    receiptPath*: string
    identityDigestHex*: string
    identityVersion*: string
    binaryPath*: string
    referencePath*: string
      ## RA-5 — when non-empty (clone only), the shared bare clone to
      ## pass as ``git clone --reference``. The clone keeps
      ## ``objects/info/alternates`` pointing at the shared bare's
      ## ``objects/`` dir (we deliberately do NOT ``--dissociate``), so a
      ## later fetch transfers only objects not already in the shared
      ## pool. This is a pure acceleration field: it is intentionally
      ## EXCLUDED from the clone fingerprint so a cold-cache run (no
      ## reference) and a warm-cache run (reference present) share the
      ## same receipt and produce a byte-identical resolved tree
      ## (transparency).
    cloneFilter*: string
      ## RA-14 — partial-clone filter (``--filter=<spec>``), e.g.
      ## ``blob:none`` (blobless) or ``tree:0`` (treeless). When
      ## non-empty the clone is created as a promisor/partial clone:
      ## history is fetched but blobs (or trees) are lazily fetched on
      ## demand at checkout. The *checked-out* tree at the pinned
      ## revision is byte-identical to a full clone — only the on-disk
      ## ``.git`` object population differs — so this is an acceleration
      ## knob, EXCLUDED from the fingerprint (like ``referencePath``).
    depth*: int
      ## RA-14 — shallow-clone depth (``--depth <n>``). ``0`` means "no
      ## ``--depth``" (full history). A positive value truncates history
      ## to the last ``n`` commits of the pinned branch; a repo later
      ## promoted to develop-mode is deepened on demand (``git fetch
      ## --unshallow``). The checked-out tree at the tip is identical to
      ## a full clone, so this is also EXCLUDED from the fingerprint.
    singleBranch*: bool
      ## RA-14 — narrow fetch (``--single-branch``): clone/fetch only the
      ## pinned revision's branch's remote-tracking ref rather than every
      ## remote head (the ``repo sync -c`` equivalent). EXCLUDED from the
      ## fingerprint: the resolved tree at the pin is unchanged; only the
      ## set of remote-tracking refs differs.
    baseSha*: string
    leafScope*: seq[string]
      ## Refresh-bare only: the checkouts of the command's workspace, the
      ## leaves whose detector run follows the refresh
      ## (Shared-Clone-Pool-Integrity §4.2, "The leaves a refresh checks").
      ## Empty checks none. Encoded as one ``leaf-scope=`` line per path. NOT
      ## fingerprinted: the action is never cached, and which leaves are
      ## checked afterwards does not change what the bare holds.

  GitQueryKind* = enum
    gqkHeadSha
    gqkIsClean
    gqkIsPublished
    gqkExtendedStatus

  GitQueryAction* = object
    ## Observation-only descriptor for the read-only query operations
    ## (head-sha, is-clean, is-published). NOT a BuildAction: these
    ## queries do NOT participate in the action cache (M2 design rule
    ## 3) and call sites consume the ``GitQueryResult`` directly.
    kind*: GitQueryKind
    repoPath*: string
    remoteName*: string
    trunkBranch*: string
    queryStashes*: bool
    queryFiles*: bool
    queryAheadBehind*: bool
    queryUnmerged*: bool
    queryFileDetails*: bool
    localOnly*: bool
      ## For ``gqkIsPublished``: answer from the remote-tracking refs this
      ## checkout already has and contact NO remote. Without it the lookup
      ## falls back to ``ls-remote`` for checkouts that carry no tracking ref
      ## (a commit fetched by SHA), which makes a "cheap local" pass reach the
      ## network and report an unfetched-but-pushed HEAD as plain `published`.

  GitQueryStatus* = enum
    gqsOk
    gqsFailed

  FileStatusEntry* = object
    ## One changed path from ``git status --porcelain`` (v1). ``code`` is
    ## the raw two-column ``XY`` status (index column X, worktree column
    ## Y) — e.g. ``"M "`` (staged modification), ``" M"`` (unstaged),
    ## ``"MM"`` (both), ``"A "`` (added), ``"??"`` (untracked), ``"UU"``
    ## (conflict). ``path`` is the pathspec (for renames/copies the raw
    ## ``ORIG -> DEST`` form is preserved). This is the per-file detail
    ## behind the coarse ``modifiedCount`` / ``untrackedCount`` tallies.
    code*: string
    path*: string

  GitQueryResult* = object
    status*: GitQueryStatus
    headSha*: string
    isClean*: bool
    isPublished*: bool
    publishedScope*: string
      ## For ``gqkIsPublished`` / ``gqkExtendedStatus``: which remote the
      ## ``isPublished`` answer was actually scoped to. A remote NAME means
      ## only ``<name>/*`` tracking refs were considered; ``""`` means EVERY
      ## remote-tracking branch was accepted — which is also what a caller
      ## gets back when it named a remote this checkout does not have (see
      ## ``remoteBranchContainsHead``). Callers must word an "unpublished"
      ## diagnostic from this field rather than from the name they passed in,
      ## or the refusal describes a narrower search than the one performed.
    diagnostic*: string
    stashCount*: int
    aheadCount*: int
    behindCount*: int
    untrackedCount*: int
    modifiedCount*: int
    unmergedBranches*: seq[string]
    fileDetails*: seq[FileStatusEntry]


const PayloadVersion* = "reprobuild.workspace-vcs.payload.v1"
  ## First-line magic of a git-flavored payload encoded into
  ## ``builtinText``. The multiplexed executor (see
  ## ``executeWorkspaceVcsAction`` below) consults the first line of
  ## the encoded payload to discriminate git from hg actions: anything
  ## that starts with ``PayloadVersion`` is dispatched into the git
  ## implementations in this module, anything else is forwarded to the
  ## hg sub-executor registered by ``hg_actions``. The constant is
  ## exported (rather than module-private) only so ``hg_actions`` can
  ## use a parallel magic without colliding by accident.

proc opTag(op: GitVcsOp): string =
  case op
  of gvoClone: "clone"
  of gvoFetch: "fetch"
  of gvoSwitch: "switch"
  of gvoBranchCreate: "branch-create"
  of gvoMergeFf: "merge-ff"
  of gvoForceReset: "force-reset"
  of gvoForcePushRebase: "force-push-rebase"
  of gvoForkBranch: "fork-branch"
  of gvoRefreshBare: "refresh-bare"
  of gvoRemoteBranchProbe: "remote-branch-probe"

proc parseOpTag(tag: string): GitVcsOp =
  case tag
  of "clone": gvoClone
  of "fetch": gvoFetch
  of "switch": gvoSwitch
  of "branch-create": gvoBranchCreate
  of "merge-ff": gvoMergeFf
  of "force-reset": gvoForceReset
  of "force-push-rebase": gvoForcePushRebase
  of "fork-branch": gvoForkBranch
  of "refresh-bare": gvoRefreshBare
  of "remote-branch-probe": gvoRemoteBranchProbe
  else:
    raise newException(ValueError,
      "unknown workspace-vcs operation tag: " & tag)

proc encodePayload(payload: GitVcsPayload): string =
  ## Encode the payload as a small key=value line list. The encoder
  ## escapes ``\`` and newline so values with embedded newlines (a
  ## malformed remote URL, say) cannot inject phantom fields.
  proc esc(value: string): string =
    result = newStringOfCap(value.len)
    for ch in value:
      case ch
      of '\\': result.add("\\\\")
      of '\n': result.add("\\n")
      else: result.add(ch)

  result = PayloadVersion & "\n"
  result.add("op=" & opTag(payload.op) & "\n")
  result.add("remote-url=" & esc(payload.remoteUrl) & "\n")
  result.add("remote-name=" & esc(payload.remoteName) & "\n")
  result.add("branch=" & esc(payload.branchName) & "\n")
  result.add("revision=" & esc(payload.revision) & "\n")
  result.add("repo-path=" & esc(payload.repoPath) & "\n")
  result.add("receipt-path=" & esc(payload.receiptPath) & "\n")
  result.add("identity-digest=" & payload.identityDigestHex & "\n")
  result.add("identity-version=" & esc(payload.identityVersion) & "\n")
  result.add("binary-path=" & esc(payload.binaryPath) & "\n")
  result.add("reference-path=" & esc(payload.referencePath) & "\n")
  result.add("clone-filter=" & esc(payload.cloneFilter) & "\n")
  result.add("depth=" & $payload.depth & "\n")
  result.add("single-branch=" & (if payload.singleBranch: "1" else: "0") & "\n")
  result.add("base-sha=" & esc(payload.baseSha) & "\n")
  for leaf in payload.leafScope:
    result.add("leaf-scope=" & esc(leaf) & "\n")

proc decodePayload(text: string): GitVcsPayload =
  proc unesc(value: string): string =
    result = newStringOfCap(value.len)
    var i = 0
    while i < value.len:
      if value[i] == '\\' and i + 1 < value.len:
        case value[i + 1]
        of '\\': result.add('\\')
        of 'n': result.add('\n')
        else: result.add(value[i + 1])
        i += 2
      else:
        result.add(value[i])
        i += 1

  let lines = text.splitLines()
  if lines.len == 0 or lines[0] != PayloadVersion:
    raise newException(ValueError,
      "workspace-vcs payload missing magic header (expected " &
        PayloadVersion & ")")
  for line in lines[1 .. ^1]:
    if line.len == 0:
      continue
    let eq = line.find('=')
    if eq < 0:
      raise newException(ValueError,
        "workspace-vcs payload line missing '=': " & line)
    let key = line[0 ..< eq]
    let value = unesc(line[eq + 1 .. ^1])
    case key
    of "op": result.op = parseOpTag(value)
    of "remote-url": result.remoteUrl = value
    of "remote-name": result.remoteName = value
    of "branch": result.branchName = value
    of "revision": result.revision = value
    of "repo-path": result.repoPath = value
    of "receipt-path": result.receiptPath = value
    of "identity-digest": result.identityDigestHex = value
    of "identity-version": result.identityVersion = value
    of "binary-path": result.binaryPath = value
    of "reference-path": result.referencePath = value
    of "clone-filter": result.cloneFilter = value
    of "depth":
      # A malformed/empty depth decodes to 0 ("no --depth") rather than
      # raising: the field is a pure accelerator and a missing value must
      # never break decode of an otherwise valid payload.
      try: result.depth = parseInt(value.strip())
      except ValueError: result.depth = 0
    of "single-branch": result.singleBranch = value.strip() == "1"
    of "base-sha": result.baseSha = value
    of "leaf-scope": result.leafScope.add(value)
    else:
      # Forward-compatible: ignore unknown keys so a payload written
      # by a newer M2.x build still decodes.
      discard

proc fingerprintPayload(payload: GitVcsPayload): seq[byte] =
  ## Build the fingerprint payload that will be hashed under
  ## ``hdActionFingerprint`` to produce the action's weak fingerprint.
  ## We pack a stable magic + every fingerprint-bearing field so two
  ## clones with the same logical parameters but different temp roots
  ## still produce the same digest (the local path is intentionally
  ## omitted from the clone fingerprint — see ``actionFingerprint``).
  result = @[]
  result.writeString("reprobuild.workspace-vcs.fingerprint.v1")
  result.writeString(WorkspaceVcsKind)
  result.writeString(opTag(payload.op))
  result.writeString(payload.identityDigestHex)
  result.writeString(payload.remoteUrl)
  result.writeString(payload.remoteName)
  result.writeString(payload.branchName)
  result.writeString(payload.revision)
  # RA-5 ``referencePath`` and RA-14 ``cloneFilter`` / ``depth`` /
  # ``singleBranch`` are DELIBERATELY NOT folded in here. They are pure
  # network/disk acceleration knobs: a blobless/shallow/single-branch
  # clone and a full clone of the same (remote, revision, identity)
  # resolve to a byte-identical working tree at the pinned revision, so
  # they must share one receipt / cache entry (transparency).
  # ``repoPath`` participates in fetch/switch fingerprints (those are
  # working-tree-local operations) but NOT in clone (M2 design rule 1:
  # the clone receipt for the same (remote, revision, identity) must
  # be a cache hit across two parallel temp roots).
  case payload.op
  of gvoClone:
    discard
  of gvoFetch, gvoSwitch, gvoBranchCreate, gvoMergeFf, gvoForceReset,
      gvoForcePushRebase, gvoForkBranch, gvoRefreshBare,
      gvoRemoteBranchProbe:
    result.writeString(payload.repoPath)
    if payload.op == gvoForcePushRebase:
      result.writeString(payload.baseSha)

proc actionFingerprint*(payload: GitVcsPayload): ContentDigest =
  blake3DomainDigest(fingerprintPayload(payload), hdActionFingerprint)

proc payloadFromAction*(action: BuildAction): GitVcsPayload =
  if action.kind != bakWorkspaceVcs:
    raise newException(ValueError,
      "payloadFromAction expects a bakWorkspaceVcs action: got " &
        $action.kind)
  decodePayload(action.builtinText)

proc receiptOutputPath*(action: BuildAction): string =
  ## The receipt path is recorded both in the payload (for the
  ## executor) and as the action's declared output (for the cache).
  ## The two must match.
  if action.outputs.len != 1:
    raise newException(ValueError,
      "bakWorkspaceVcs action must declare exactly one output (the receipt): " &
        action.id)
  action.outputs[0]

proc absoluteRepoPath(payload: GitVcsPayload; cwd: string): string =
  ## Resolve the payload's ``repoPath`` against the action's cwd so a
  ## relative path is rooted in the action's working directory, not
  ## the process cwd. Matches how the engine's other built-in actions
  ## interpret relative output paths.
  if payload.repoPath.isAbsolute:
    payload.repoPath
  elif cwd.len > 0:
    cwd / payload.repoPath
  else:
    payload.repoPath

type
  Containment = enum
    ## Where a computed target sits relative to the workspace root. The
    ## outcomes are kept apart because the CALLERS answer them differently and
    ## owe different remedies — collapsing them into one boolean is how the
    ## first shape of this guard produced
    ## `target 'X' is not beneath the workspace root 'X'`: the same path
    ## twice, joined by a phrase that is true but unreadable, with no remedy.
    ## It is also how that shape refused a SIBLING, which is the develop
    ## plane's documented default placement.
    cmBeneath              ## Strictly inside. The repo's own tree.
    cmIsWorkspaceRoot      ## The target IS the workspace root itself.
    cmContainsWorkspaceRoot  ## The target is an ANCESTOR of the workspace.
    cmDisjoint             ## Outside, and not an ancestor — a sibling.
    cmUnresolvable         ## No workspace root, or a path that will not
                           ## resolve.

proc containmentInWorkspaceRoot(target, cwd, what: string):
    tuple[verdict: Containment; root, victim, fact: string] =
  ## Locate `target` relative to the workspace root (`cwd`) and state the
  ## finding as a FACT — offender named, no remedy. The remedy belongs to the
  ## caller, because "what to do instead" differs per executor and a shared
  ## one would be wrong at every site (RA-28 /
  ## Interactive-UX-And-Progress.md Principle 2 requires both halves, and a
  ## generic remedy is a missing one).
  ##
  ## One definition of the QUESTION, asked by every executor in this file that
  ## does something irreversible to the directory it computed. Two
  ## independently-written copies of "is this contained?" is how one of them
  ## ends up narrower than the other, and the narrower one is always the one
  ## in front of the destructive call.
  ##
  ## Why `.` in particular reaches here: it is how a workspace declares its
  ## ROOT repo, so `declaredCheckoutPathRejection` admits it at the schema
  ## boundary and a payload carrying `repoPath = "."` is legitimate all the
  ## way down. Nothing upstream refuses it. `absoluteRepoPath` then turns it
  ## into the workspace root, and every caller of this proc is a place where
  ## acting on that blindly would be catastrophic.
  ##
  ## W8-R1/R2 — THE QUESTION IS ASKED OF THE RESOLVED TARGET, NOT THE
  ## SPELLING. This proc used to fold both sides with
  ## `absolutePath(...).normalizedPath` and compare the results byte-wise.
  ## That is a LEXICAL rule and it was blind twice over:
  ##
  ##   * a directory junction or symlink named as an accepted sibling
  ##     (`path = "../sib"`, `sib` a junction onto the workspace) folded to
  ##     `…\parent\sib`, compared DISJOINT, and was cleared for deletion —
  ##     measured on `09324b61` as `repro develop --all --reset` reducing a
  ##     workspace to `.repro` at EXIT 0;
  ##   * the compares were byte-wise, so two spellings of one directory that
  ##     differ only in case came out unequal on a case-insensitive volume.
  ##
  ## Both are now decided by `fsContainment`, which resolves each side through
  ## the filesystem (`GetFinalPathNameByHandle` / `realpath`) and falls back
  ## to `(volume, file id)` / `(st_dev, st_ino)` identity for the two verdicts
  ## that are catastrophic to get wrong. See `repro_core/path_identity.nim`
  ## for the primitive, the per-failure-mode refusal policy, and the TOCTOU
  ## judgement.
  ##
  ## A resolution FAILURE is `cmUnresolvable`, which every caller treats as a
  ## refusal. That is the deliberate direction: a target whose location cannot
  ## be established is a target whose containment cannot be proven, and the
  ## thing on the other side of this question is an unbounded recursive
  ## delete. "Could not resolve" must never read as "resolved to somewhere
  ## harmless".
  if cwd.len == 0:
    return (cmUnresolvable, "", target,
      "there is no workspace root to locate the " & what & " target '" &
      target & "' within")
  let contained = fsContainment(target, cwd)
  let root = contained.root
  let victim = contained.target
  case contained.verdict
  of fcUnresolvable:
    return (cmUnresolvable, root, victim,
      "the " & what & " target '" & target & "' cannot be located relative " &
      "to the workspace root '" & cwd & "': " & contained.reason)
  of fcSameDirectory:
    return (cmIsWorkspaceRoot, root, victim,
      "the " & what & " target RESOLVES TO the workspace root itself (" &
      root & ")")
  of fcBeneath:
    return (cmBeneath, root, victim, "")
  of fcContainsRoot:
    return (cmContainsWorkspaceRoot, root, victim,
      "the " & what & " target '" & victim & "' CONTAINS the workspace root " &
      "'" & root & "'")
  of fcDisjoint:
    discard
  # Disjoint — a SIBLING of the workspace, and NOT an error here. This file's
  # executors serve two planes with different placement rules, and only one of
  # them forbids siblings:
  #
  #   * the MANIFEST/sync plane places every checkout beneath the workspace
  #     root, and `checkoutPathEscapeRejection` refuses `..` at the reader —
  #     so no manifest-derived payload can be disjoint in the first place, and
  #     a rule repeated here would be redundant;
  #   * the DEVELOP/lock plane's DEFAULT placement is the sibling topology one
  #     level above the workspace root (`../<name>`, CLI/develop.md §"Checkout
  #     Placement"), and `developAllTargetPath` honours a lock `path` that
  #     names one. Refusing siblings here breaks that outright: measured, a
  #     `repro develop --all` of a node locked at `path = "../sib"` failed
  #     with `force-reset-target-not-contained` and left the checkout at the
  #     branch tip.
  #
  # So the executors ask only what is catastrophic on BOTH planes — the root
  # itself and its ancestors — and the plane-specific rule is enforced where
  # the plane is known (the manifest reader, and
  # `developPlacementRejection`, which additionally bounds a develop
  # placement to the documented one-level-above scope).
  (cmDisjoint, root, victim, "")

proc checkoutLinkBase(target, cwd: string): string =
  ## The directory below which nothing on the way to the checkout at
  ## `target` may be a link, for an executor that deletes or overwrites it:
  ## the workspace root (`cwd`) for a target spelled beneath it (the manifest
  ## plane, whose paths never leave it), its parent for a sibling (the
  ## develop plane's default placement), and otherwise the target's own
  ## directory, a placement this executor cannot see (`--into`). Links in the
  ## base's own spelling, and above it, are the operator's.
  if strictlyInside(target, cwd): cwd
  elif strictlyInside(target, parentDir(cwd)): parentDir(cwd)
  else: parentDir(target)

const CheckoutThroughLinkReason* = "checkout-through-link"
  ## The `reason` of an action refused by `checkoutLinkRefusal`. Its message
  ## (`checkoutLinkRefusalMessage`) carries its own remedy.

proc checkoutLinkRefusal*(target, cwd: string; linkAtTarget = true): string =
  ## Why a command may not write to the checkout at `target`, or "" when it
  ## may. `cwd` is the workspace root.
  ##
  ## A checkout path comes from committed content: a manifest `path` beneath
  ## the workspace, a lock `path` naming a sibling. So can a link on the way
  ## to it. The repository above a checkout can commit `vendor ->
  ## ../elsewhere` above `vendor/<repo>`, or a link at the checkout path
  ## itself, and a command that follows it fast-forwards, switches, resets,
  ## cleans, rebases, branches or clones in a checkout outside the workspace,
  ## one the workspace does not own. So no directory from `checkoutLinkBase`
  ## down to the target may be a symbolic link or junction
  ## (`containedPathRejection`), and neither may the target itself unless
  ## `linkAtTarget` is false: a clone, whose cleanup removes a link there
  ## and never follows it.
  ##
  ## A target that resolves to the workspace root is exempt. It is the root
  ## repo (W8-R1's `../sib` junction onto the workspace), not a checkout
  ## outside it, and the workspace root as spelled is the operator's, link or
  ## not. The executors that could harm it bound themselves there
  ## (`executeForceReset` skips the clean).
  if cwd.len > 0 and
      containmentInWorkspaceRoot(target, cwd, "checkout").verdict ==
        cmIsWorkspaceRoot:
    return ""
  if linkAtTarget and symlinkExists(extendedPath(target)):
    return target & " is a symbolic link (or junction)"
  containedPathRejection(target, checkoutLinkBase(target, cwd), act = "")

proc checkoutLinkRefusalMessage*(doing, target, why, rerun: string): string =
  ## The refusal for `checkoutLinkRefusal`'s `why`, as RA-28 asks: the fact,
  ## then the remedy. `doing` names the refused act ("fast-forwarding"),
  ## `rerun` the command to run again once the link is gone.
  "REFUSED: not " & doing & " " & target & ": " & why & "; a checkout is " &
    "never written through a symbolic link or junction, since that writes " &
    "to a checkout outside the workspace. Nothing was changed. Remedy: " &
    "remove or replace the link yourself (it may be committed content of " &
    "the repository above it), so that the checkout path is a real " &
    "directory, then re-run " & rerun & "."

proc cloneTargetContainmentRefusal(target, cwd: string): string =
  ## Why `target` may not be cleared by a clone at all, or "": it resolves
  ## to the workspace root, an ancestor of it, or something that cannot be
  ## resolved. The text is the fact and the remedy (RA-28), shared by the
  ## cleanup below and by `executeClone`'s refusal of an occupied target, so
  ## that a declaration naming the workspace gets the declaration's remedy
  ## whichever of the two meets it first.
  let contained = containmentInWorkspaceRoot(target, cwd, "clone")
  if contained.verdict notin {cmIsWorkspaceRoot, cmContainsWorkspaceRoot,
                              cmUnresolvable}:
    return ""
  # RA-28 wants the remedy to name a FILE, not a concept. This proc is
  # handed a computed directory and a workspace root and nothing else — no
  # repo name, no fragment path — so it cannot name the one offending
  # fragment. It can name the two files a checkout path is declared in, and
  # the key in each, which is the difference between "fix the declaration"
  # and knowing where to type. Which manifest directory is live is a
  # `dirExists` question (`manifestsRoot`'s rule, not importable here
  # without a dependency edge onto the TOML reader), so it is asked.
  let manifestDir =
    if dirExists(cwd / "repos"): cwd / "repos"
    else: cwd / ".repro" / "manifests" / "repos"
  "refusing to clean up the clone: " & contained.fact &
    ", so deleting it would destroy the workspace itself. The " &
    "half-finished clone is left in place. Remedy: fix the declared " &
    "checkout path for this repo — a manifest `path` (key `repo.path` in " &
    (manifestDir / "<repo>.toml") & "; `repro workspace repos list` prints " &
    "which repo declares which path) must name a directory beneath the " &
    "workspace root, and a lock `path` (key `deps[].path` in " &
    (cwd / "repro.lock") & ", regenerated by `repro lock refresh`) may " &
    "name a sibling but never the workspace or an ancestor of it — then " &
    "re-run `repro sync`."

proc removeCloneTargetSafely(target, cwd: string): tuple[ok: bool;
    diagnostic: string; refused: bool] =
  ## Delete a clone target, but only after proving it is one.
  ##
  ## Every `removeDir` in this file computes its argument from a
  ## manifest-supplied checkout path, and the cleanup paths run on the failure
  ## branches — a half-written clone, a checkout that died mid-filter — which
  ## are exactly the branches nobody exercises by hand. A checkout path of `.`
  ## makes that argument the workspace root and a `../..` makes it a directory
  ## the workspace lives inside, so the recovery step becomes the incident.
  ##
  ## For the ESCAPING shapes (absolute, empty, and `..` in a MANIFEST) the
  ## manifest reader refuses outright and this is the belt to that pair of
  ## braces. For `.` it
  ## is not the belt, it is the buckle: `.` is how a workspace declares its
  ## ROOT repo, so `declaredCheckoutPathRejection` admits it at the schema
  ## boundary and a payload carrying `repoPath = "."` reaches this file
  ## legitimately. Nothing upstream of here refuses it, so the containment
  ## proof below is the only thing between that payload and a recursive delete
  ## of the workspace root.
  ##
  ## It costs one string compare on a path that is about to be deleted
  ## recursively, and it holds for payloads that never came from a manifest at
  ## all — a lock-derived record, a synthesized action, a future caller.
  ## Refusing to delete is always survivable here: the worst outcome is a
  ## directory left behind and a diagnostic, against an unbounded recursive
  ## delete.
  ##
  ## `refused` is true when the target was refused (it resolves to the
  ## workspace or an ancestor, or is reached through a link); `diagnostic`
  ## then carries the fact and its own remedy, which the caller passes on
  ## unchanged.
  # RA-28: the fact, then the remedy. A clone target that is the workspace
  # (or holds it) means the DECLARATION is wrong, not the disk — nothing
  # here can be repaired by retrying, so the remedy points at the
  # declaration.
  let containment = cloneTargetContainmentRefusal(target, cwd)
  if containment.len > 0:
    return (false, containment, true)
  # The delete goes through the SPELLING, and never through a link. The check
  # above is about where the target resolves: it refuses the workspace root
  # and its ancestors however they are reached (W8-R1, a `../sib` junction
  # onto the workspace). It does not make a resolved directory elsewhere
  # ours to delete. This cleanup used to `removeDir` the resolved target, so
  # a checkout path that ran through a link (a committed `vendor ->
  # ../../elsewhere` above `vendor/<repo>`, or a link at the checkout path
  # itself) emptied a directory outside the workspace whenever it held no
  # `.git`, as the other deletes steered by committed content did before
  # `removeContainedPath` (see `vcs_argv_values`).
  #
  # `removeContainedPath` asks `containedPathRejection` of the exact path it
  # deletes: no directory from the base down to the target's parent is a
  # link or junction, and the target's directory still resolves inside the
  # base (`checkoutLinkBase`). A link AT the target is unlinked, not followed
  # (on Windows a directory link or junction there is refused, since
  # `removeDir` would empty its target first), so a placement this executor
  # cannot see (`--into`) is still never deleted through a link at it.
  if not dirExists(target):
    return (true, "", false)
  try:
    removeContainedPath(target, checkoutLinkBase(target, cwd))
    (true, "", false)
  except OSError as err:
    if err.msg.startsWith("REFUSED:"):
      # RA-28: the fact (the refusal names the link), then the remedy.
      (false, err.msg & ". The half-finished clone is left in place. " &
        "Remedy: a checkout is never cleaned up through a symbolic link " &
        "or junction; remove or replace the link yourself (it may be " &
        "committed content of the repository above it), then re-run " &
        "`repro sync`.", true)
    else:
      (false, err.msg, false)

proc gitVersionStringMatches(identityVersion: string;
                             observedVersion: string): bool =
  ## Loose equality: identity carries a canonical banner like
  ## ``git version 2.46.0``. The executor probes the binary again only
  ## as a sanity check; we accept any non-empty match.
  observedVersion.len > 0 and identityVersion.len > 0 and
    observedVersion == identityVersion

proc isPinnedRefresh(payload: GitVcsPayload): bool =
  ## A refresh-bare action that carries a pinned commit: the home-profile
  ## catalog fetch (Federated-Catalog-Imports.md § Home profiles, "Fetching
  ## the pin"). ``repro ws sync`` builds its refreshes with no revision.
  payload.op == gvoRefreshBare and payload.revision.len > 0

proc gitEnvFor(payload: GitVcsPayload): StringTableRef =
  ## The environment git runs in: the ambient one without the repository-
  ## local bindings (``scrubbedGitRepositoryEnv``). The user's own git
  ## configuration, credential helpers and transport variables stay, which is
  ## how a private remote is reached. A pinned refresh additionally sets
  ## ``GIT_TERMINAL_PROMPT=0``: a ``repro home`` verb must never block on a
  ## credential prompt, and a refusal names the import instead (manager
  ## ruling gnm-mgr 2026-11-29, recorded in Federated-Catalog-Imports.md
  ## § Home profiles). ``repro ws sync``'s refreshes are left as they were.
  ##
  ## A pinned refresh also sets ``GIT_NO_LAZY_FETCH=1``. The pool is a
  ## partial clone (``prepareSharedBare`` makes ``origin`` a promisor), and a
  ## lazy fetch would answer "is the pin here?" by quietly fetching the
  ## commit alone: unreferenced, and without the blobs a filtered pool lacks.
  ## Every fetch this action makes is explicit instead. This is defence in
  ## depth: the one presence probe, ``rev-list --missing=print``
  ## (``pinPresent``), already never lazy-fetches, so no test fails when the
  ## variable is dropped (PN7 mutation M6). It guards any git read added to
  ## the pinned path later, as a ``cat-file -e`` probe here once did.
  result = scrubbedGitRepositoryEnv()
  if payload.isPinnedRefresh:
    result["GIT_TERMINAL_PROMPT"] = "0"
    result["GIT_NO_LAZY_FETCH"] = "1"

proc runGit(payload: GitVcsPayload; args: openArray[string];
            workingDir = ""): tuple[exitCode: int; output: string] =
  # git-merged-reader: clone/fetch/checkout, whose stderr IS the payload
  ## Invoke the identity-bound git binary with the requested arguments.
  ## We use ``execCmdEx`` to mirror M1's subprocess shape (no new
  ## third-party dependency, per the M2 hard constraint).
  ##
  ## ``output`` is the MERGED stream: ``execCmdEx`` implies
  ## ``poStdErrToStdOut``, so git's diagnostics are interleaved with its
  ## answer. That is what the MUTATING actions want — for ``clone`` and
  ## ``fetch`` the stderr text IS the payload (the clone classifier reads
  ## "Remote branch … not found in upstream" out of it, and the fetch
  ## receipt is content-addressed on it) — so this proc keeps that shape.
  ##
  ## NEVER PARSE ``output``. Any command whose answer is read rather than
  ## merely exit-code-tested must go through ``runGitQuery`` below, which
  ## hands back stdout alone. A benign diagnostic on stderr is otherwise
  ## indistinguishable from an answer: see the comment on ``runGitQuery``.
  var cmd = quoteShell(payload.binaryPath)
  for arg in args:
    cmd.add(" ")
    cmd.add(quoteShell(arg))
  let res = execCmdExCloseOnce(cmd, workingDir = workingDir,
    env = gitEnvFor(payload))
  (exitCode: res.exitCode, output: res.output)

proc runGitSeparated(payload: GitVcsPayload; args: openArray[string];
                     workingDir = ""; exactStdout = false):
    tuple[exitCode: int; stdoutText, stderrText: string] =
  ## Invoke git capturing stdout and stderr as SEPARATE strings, byte for
  ## byte (``exactStdout`` is therefore always satisfied).
  ##
  ## Both streams are drained CONCURRENTLY (``runSeparated``), and that is
  ## not a stylistic choice. Reading one to EOF and only then the other
  ## deadlocks the moment the unread pipe fills: measured on Windows, a child
  ## that writes 60 KiB to stderr while stdout is still open never exits and
  ## the read never returns. git's stderr is unbounded in principle (per-ref
  ## fetch lines, per-object lfs lines), so the drain has to be interleaved.
  ## A git that cannot be started is a failed run, as it is for ``runGit``.
  discard exactStdout
  try:
    let run = runSeparated(payload.binaryPath, args,
      gitEnvFor(payload), workingDir = workingDir)
    (exitCode: run.code, stdoutText: run.stdoutText,
     stderrText: run.stderrText)
  except CatchableError as err:
    (exitCode: -1, stdoutText: "",
     stderrText: "cannot run " & payload.binaryPath & ": " & err.msg)

proc runGitQuery(payload: GitVcsPayload; args: openArray[string];
                 workingDir = ""; exactStdout = false):
    tuple[exitCode: int; output: string; diagnostic: string] =
  ## Invoke git for an answer that will be PARSED.
  ##
  ## ``output`` is stdout ALONE. With the merged stream a single benign
  ## diagnostic silently corrupts every reader of it: ``warning: unable to
  ## find all commit-graph files`` — emitted by ANY command that reads a
  ## stale split commit-graph chain, a derived cache git writes itself —
  ## makes ``status --porcelain`` report a pristine tree as DIRTY, makes
  ## ``rev-parse HEAD`` yield a warning line in place of a SHA, and adds a
  ## phantom entry to ``stash list``. The pre-push gate then refuses a push
  ## naming a repo with nothing to commit.
  ##
  ## ``diagnostic`` is the merged, trimmed text — what ``runGit``'s
  ## ``output`` would have held — so a caller reporting a FAILURE still
  ## surfaces git's message, which lives on stderr.
  let res = runGitSeparated(payload, args, workingDir, exactStdout)
  (exitCode: res.exitCode, output: res.stdoutText,
   diagnostic: (res.stderrText & res.stdoutText).strip())

proc trimmed(value: string): string = value.strip()

proc resolveHeadSha(payload: GitVcsPayload; repoPath: string): tuple[ok: bool; sha: string; diagnostic: string] =
  let res = runGitQuery(payload, ["-C", repoPath, "rev-parse", "HEAD"])
  if res.exitCode != 0:
    return (ok: false, sha: "",
      diagnostic: "git rev-parse HEAD failed (" & $res.exitCode & "): " &
        res.diagnostic)
  (ok: true, sha: res.output.trimmed, diagnostic: "")

proc workingTreeIsClean(payload: GitVcsPayload; repoPath: string): tuple[ok: bool; clean: bool; diagnostic: string] =
  # ``runGitQuery``, not ``runGit``: emptiness of the PORCELAIN stream is the
  # whole answer, and the merged stream is not it. A repo carrying a stale
  # split commit-graph chain (a cache git writes and prunes itself) makes
  # every git command print ``warning: unable to find all commit-graph
  # files`` on stderr; merged into stdout that one line made a pristine tree
  # read as dirty and the pre-push gate refuse the push.
  #
  # ``--no-optional-locks``: this is an observation. A plain ``git status``
  # refreshes the index's stat data and writes the index back when it can
  # take the lock, which races a user staging in another terminal while a
  # push gate, or a certificate issuance reusing it, observes the tree.
  let res = runGitQuery(payload,
    ["--no-optional-locks", "-C", repoPath, "status", "--porcelain"])
  if res.exitCode != 0:
    return (ok: false, clean: false,
      diagnostic: "git status --porcelain failed (" & $res.exitCode & "): " &
        res.diagnostic)
  (ok: true, clean: res.output.strip.len == 0, diagnostic: "")

proc remoteTrackingRefGlob(remote: string): string =
  ## The ``--glob`` naming the remote-tracking refs a publication question is
  ## scoped to: ``refs/remotes/<remote>/*`` for one remote, and
  ## ``refs/remotes/*/*`` for every remote.
  ##
  ## Ref globs follow ``git rev-parse --glob`` (https://git-scm.com/docs/git-rev-parse#Documentation/git-rev-parse.txt---globltglob-patterngt):
  ## a ``*`` also matches ``/``, so ``refs/remotes/origin/*`` covers
  ## ``origin/users/a/b`` exactly as the ``startsWith("origin/")`` test it
  ## replaces did. The any-remote form demands a ``/`` after the remote's name
  ## for the same reason the old parser did: a bare ``refs/remotes/<name>`` is
  ## not a ``<remote>/<branch>`` tracking ref. Glob metacharacters cannot occur
  ## in a valid ref name (``git check-ref-format``), so a remote name carrying
  ## one matches nothing; escaping it keeps that true instead of letting it
  ## widen the scope.
  if remote.len == 0:
    return "refs/remotes/*/*"
  var escaped = newStringOfCap(remote.len)
  for ch in remote:
    if ch in {'*', '?', '[', '\\'}:
      escaped.add('\\')
    escaped.add(ch)
  "refs/remotes/" & escaped & "/*"

proc revisionOnRemoteTrackingRef(payload: GitVcsPayload;
                                 repoPath, revision, remote: string):
    tuple[ok: bool; contained: bool; diagnostic: string] =
  ## Is ``revision`` reachable from a remote-tracking ref of ``remote`` (every
  ## remote when ``remote`` is empty; see ``remoteTrackingRefGlob``)?
  ##
  ## Asked as ONE history walk: ``git rev-list -n1 <revision> --not
  ## --glob=<scope>`` prints ``revision`` exactly when no ref in the scope
  ## reaches it, and prints nothing when one does. That is the same predicate
  ## ``git branch -r --contains`` and ``git for-each-ref --contains`` compute,
  ## but those decide containment ONE REF AT A TIME, each a walk of its own, so
  ## their cost is the number of remote-tracking refs times the depth of the
  ## history between them and ``revision``. ``--count=1`` does not bound it:
  ## the filter still runs for every ref before the count is applied.
  ##
  ## On a llvm-project checkout (1,439 remote-tracking refs) whose pool has no
  ## commit-graph, measured with git 2.54 for a commit on no remote branch:
  ## ``branch -r --contains`` 43 s, ``for-each-ref --count=1 --contains`` 45 s,
  ## this walk 4.3 s. On a host with a colder and larger object store the
  ## per-ref form never finished inside seven minutes and took `repro health`,
  ## which asks this of every participating checkout, down with it.
  ##
  ## ``ok`` is false when git fails — an unborn HEAD, a revision that is not a
  ## commit, an unreadable ref — and the caller must not read ``contained``
  ## then: a failed probe is never evidence of publication.
  if revision.len == 0 or revision.startsWith("-"):
    # ``rev-list`` would read it as an option; no caller passes one.
    return (ok: false, contained: false,
      diagnostic: "not a revision: '" & revision & "'")
  # The revision is resolved to a commit that is PRESENT before the walk, and
  # the walk is then given ``--ignore-missing``. The two go together:
  #
  # * ``--ignore-missing`` keeps a remote-tracking ref that names a missing
  #   object (a stale ref into a shared pool that has since pruned
  #   pre-rewrite history) from failing the whole probe. ``branch -r
  #   --contains`` skipped such a ref with an error line and still answered;
  #   without the flag ``rev-list`` dies with ``bad object`` and every push
  #   from that checkout is refused.
  # * The flag also drops a missing POSITIVE revision, and ``rev-list`` then
  #   prints nothing — which reads as "contained". Verifying the revision
  #   first is what keeps that from ever becoming a false "published".
  let resolved = runGitQuery(payload, ["-C", repoPath, "rev-parse",
    "--verify", "--quiet", revision & "^{commit}"])
  let commit = resolved.output.strip()
  if resolved.exitCode != 0 or commit.len == 0:
    return (ok: false, contained: false,
      diagnostic: "'" & revision & "' does not name a commit in this " &
        "checkout (git rev-parse --verify exited " & $resolved.exitCode & ")")
  let walk = runGitQuery(payload, ["-C", repoPath, "rev-list", "-n1",
    "--ignore-missing", commit, "--not",
    "--glob=" & remoteTrackingRefGlob(remote), "--"])
  if walk.exitCode != 0:
    return (ok: false, contained: false,
      diagnostic: "git rev-list " & revision & " --not --glob=" &
        remoteTrackingRefGlob(remote) & " failed (" & $walk.exitCode & "): " &
        walk.diagnostic)
  (ok: true, contained: walk.output.strip().len == 0, diagnostic: "")

proc revisionOnRemoteTrackingRef*(identity: GitToolIdentity;
                                  repoPath, revision, remote: string):
    tuple[ok: bool; contained: bool; diagnostic: string] =
  ## ``revisionOnRemoteTrackingRef`` against the identity-bound git binary,
  ## for callers outside this module that ask the publication question of a
  ## revision other than HEAD. Every "is this on a remote-tracking branch"
  ## probe goes through here so that none of them can reintroduce the per-ref
  ## walk.
  revisionOnRemoteTrackingRef(GitVcsPayload(
    identityDigestHex: identity.digestHex(),
    identityVersion: identity.version,
    binaryPath: identity.binaryPath), repoPath, revision, remote)

proc isObjectId(text: string): bool =
  ## A full SHA-1 or SHA-256 object id in hex: the only token the remote
  ## fallback below hands to git, so nothing it passes can be read as an
  ## option or a revision expression.
  text.len in [40, 64] and text.allCharsInSet(HexDigits)

proc runGitAsked(payload: GitVcsPayload; args: openArray[string];
                 input = ""; noLazyFetch = false):
    tuple[exitCode: int; output: string; diagnostic: string] =
  ## ``runGitQuery`` for the remote publication fallback, with two
  ## additions.
  ##
  ## * ``input`` becomes git's stdin through a FILE (``gitInputFileCommand``),
  ##   never a pipe this process writes: Nim's child pipes are not
  ##   close-on-exec, so a child another thread starts could hold the write
  ##   end and git would wait for end of input forever; and a git that stops
  ##   reading early would turn the write into EPIPE and lose git's own
  ##   message. A ``cat-file --batch-check`` answers line by line, so its
  ##   output must also be drained while it reads, which a file allows.
  ## * ``noLazyFetch`` sets ``GIT_NO_LAZY_FETCH=1`` (git 2.44 and later), as
  ##   ``clone_integrity``'s presence probes do. In a partial-clone leaf a
  ##   read that names an absent tip would otherwise fetch it lazily, one
  ##   fetch per tip; the fallback fetches what it needs explicitly, at most
  ##   twice per remote.
  var env = gitEnvFor(payload)
  if noLazyFetch:
    env["GIT_NO_LAZY_FETCH"] = "1"
  var program = payload.binaryPath
  var argv = @args
  var inputPath = ""
  if input.len > 0:
    try:
      let (file, path) = createTempFile("repro-git-stdin-", ".txt")
      inputPath = path
      file.write(input)
      file.close()
      (program, argv) = gitInputFileCommand(payload.binaryPath, args,
        inputPath)
    except IOError, OSError:
      if inputPath.len > 0:
        try: removeFile(inputPath) except OSError: discard
      return (exitCode: -1, output: "",
        diagnostic: "cannot hand git its input: " & getCurrentExceptionMsg())
  defer:
    if inputPath.len > 0:
      try: removeFile(inputPath) except OSError: discard
  try:
    let run = runSeparated(program, argv, env)
    (exitCode: run.code, output: run.stdoutText,
     diagnostic: (run.stderrText & run.stdoutText).strip())
  except CatchableError as err:
    (exitCode: -1, output: "",
     diagnostic: "cannot run " & payload.binaryPath & ": " & err.msg)

proc advertisedHeads(payload: GitVcsPayload; repoPath, remote: string):
    tuple[ok: bool; tips: seq[string]; diagnostic: string] =
  ## The object ids of ``remote``'s branches, from ``ls-remote --heads``.
  ## A peeled line (``<ref>^{}``, advertised for a branch that names an
  ## annotated tag) is skipped: the branch's own line already names it, and
  ## a server that will not serve a peeled id by itself would otherwise fail
  ## the whole fetch below.
  let listed = runGitQuery(payload, ["-C", repoPath, "ls-remote", "--heads",
    "--end-of-options", remote])
  if listed.exitCode != 0:
    return (ok: false, tips: @[], diagnostic: listed.diagnostic)
  result.ok = true
  for raw in listed.output.splitLines:
    # ``<oid>\t<refname>``
    let fields = raw.split('\t')
    if fields.len < 2: continue
    let (oid, refName) = (fields[0].strip(), fields[1].strip())
    if refName.endsWith("^{}") or not isObjectId(oid): continue
    result.tips.add(oid)

proc splitPresentTips(payload: GitVcsPayload; repoPath: string;
                      tips: openArray[string]):
    tuple[ok: bool; present, absent: seq[string]; diagnostic: string] =
  ## Which of ``tips`` this checkout can judge HEAD against: one
  ## ``cat-file --batch-check`` over ``<tip>^{commit}`` lines. A tip that
  ## peels to a present commit is ``present`` (its commit id); anything else
  ## is ``absent`` (its advertised id), which a fetch may fix.
  result.ok = true
  if tips.len == 0: return
  var input = ""
  for tip in tips: input.add(tip & "^{commit}\n")
  let answered = runGitAsked(payload, ["-C", repoPath, "cat-file",
    "--batch-check=%(objectname) %(objecttype)"], input, noLazyFetch = true)
  if answered.exitCode != 0:
    return (ok: false, present: @[], absent: @[],
      diagnostic: "git cat-file --batch-check failed (" &
        $answered.exitCode & "): " & answered.diagnostic)
  let lines = answered.output.strip(leading = false).splitLines
  if lines.len != tips.len:
    return (ok: false, present: @[], absent: @[],
      diagnostic: "git cat-file --batch-check answered " & $lines.len &
        " lines for " & $tips.len & " tips")
  for i, tip in tips:
    let fields = lines[i].splitWhitespace()
    if fields.len == 2 and fields[1] == "commit" and isObjectId(fields[0]):
      result.present.add(fields[0])
    else:
      result.absent.add(tip)

# Bytes of tip ids one ``git merge-base`` command line may carry. A Windows
# command line is limited to 32,767 characters in all; a POSIX one to
# ``ARG_MAX`` (2 MiB on Linux by default) including the environment. 4,000
# SHA-1 tips are about 164 KB, so a POSIX host asks once for any reference
# tree measured so far.
const MergeBaseArgumentBudget = (when defined(windows): 24_000 else: 512_000)

proc headUnderAnyTip(payload: GitVcsPayload; repoPath, headSha: string;
                     tips: openArray[string]):
    tuple[ok: bool; contained: bool; diagnostic: string] =
  ## Is ``headSha`` an ancestor of (or equal to) one of ``tips``, all
  ## present commits? ``git merge-base <head> <tip>...`` computes the best
  ## common ancestors of HEAD and the union of the tips in ONE traversal,
  ## and that is HEAD itself exactly when some tip reaches it. Unlike a
  ## ``rev-list <head> ^<tip>...`` walk it is exact: the walk stops once
  ## only excluded commits remain for a few steps (git's commit-date slop),
  ## so commits dated earlier than HEAD between it and the containing tip
  ## make it print HEAD, which would read as "not published" for a commit
  ## that is on the remote. Exit 1 with no output means no common ancestor.
  var chunk: seq[string]
  var used = 0
  proc ask(chunk: seq[string]):
      tuple[ok: bool; contained: bool; diagnostic: string] =
    let answered = runGitAsked(payload,
      @["-C", repoPath, "merge-base", "--end-of-options", headSha] & chunk,
      noLazyFetch = true)
    if answered.exitCode notin [0, 1]:
      return (ok: false, contained: false,
        diagnostic: "git merge-base HEAD <remote branch tips> failed (" &
          $answered.exitCode & "): " & answered.diagnostic)
    (ok: true, contained: answered.output.strip() == headSha, diagnostic: "")
  for tip in tips:
    if chunk.len > 0 and used + tip.len + 1 > MergeBaseArgumentBudget:
      let r = ask(chunk)
      if not r.ok or r.contained: return r
      chunk.setLen(0)
      used = 0
    chunk.add(tip)
    used += tip.len + 1
  if chunk.len > 0:
    return ask(chunk)
  (ok: true, contained: false, diagnostic: "")

proc fetchTipsById(payload: GitVcsPayload; repoPath, remote: string;
                   ids: openArray[string]):
    tuple[exitCode: int; output: string; diagnostic: string] =
  ## Every id in ONE fetch, the ids on stdin, without touching FETCH_HEAD
  ## or any ref: only the objects are wanted.
  var input = ""
  for id in ids: input.add(id & "\n")
  runGitAsked(payload, ["-C", repoPath, "fetch", "--no-tags", "--quiet",
    "--no-write-fetch-head", "--stdin", "--end-of-options", remote], input)

proc remoteBranchContainsHead(payload: GitVcsPayload; repoPath, remote: string;
                              localOnly = false):
    tuple[ok: bool; published: bool; scopedRemote: string;
          diagnostic: string] =
  ## Is HEAD contained in a remote-tracking branch?
  ##
  ## ``remote`` scopes the answer to one remote's refs (``<remote>/…``). Pass
  ## an EMPTY string to accept ANY remote-tracking branch — the right question
  ## when the caller has no configured expectation of which remote a repo
  ## should be published to, and the one the "not on any remote-tracking
  ## branch" diagnostic has always claimed to be asking.
  ##
  ## Scoping applies only when the named remote is actually configured in the
  ## worktree. A name that is not a real remote is a caller's guess, so it
  ## degrades to the any-remote answer rather than a confident falsehood; see
  ## the comment on the lookup below.
  ##
  ## ``scopedRemote`` reports which question was ACTUALLY answered: the remote
  ## name when scoping applied, and ``""`` when the answer covers every
  ## remote-tracking branch. Callers word their diagnostic from this and not
  ## from what they asked for — a refusal that names a remote the checkout does
  ## not have sends the operator to look for a publication on a remote that
  ## cannot hold one, and hides the fact that EVERY remote was already checked.
  ##
  ## The distinction is not academic: a repo checked out by the `repo` tool
  ## names its remote after the org (``metacraft-labs``), not ``origin``. A
  ## caller that hardcoded ``origin`` against such a worktree saw every commit
  ## as unpublished, including commits sitting on the remote's own default
  ## branch, and blocked pushes on that basis.
  # A named remote that this checkout does not actually have is a GUESS, not a
  # constraint. `gitRemoteNameFor` falls back to "origin" whenever the manifest
  # entry carries no remote name, so callers routinely arrive here asking about
  # a remote that does not exist in the worktree — and in a `repo`-tool
  # workspace it never does, because the remotes are named after the org. Left
  # as-is that guess answers "unpublished" for commits sitting on the remote's
  # own default branch. Scoping is worth keeping when the caller names a remote
  # that IS configured; when it names one that is not, fall back to accepting
  # any remote-tracking branch rather than reporting a confident falsehood.
  #
  # The scope is settled BEFORE the containment walk because the walk is told
  # which refs to subtract: there is no list of containing branches to filter
  # afterwards any more (see ``revisionOnRemoteTrackingRef``).
  var anyRemote = remote.len == 0
  if not anyRemote:
    let remotes = runGitQuery(payload, ["-C", repoPath, "remote"])
    if remotes.exitCode == 0:
      var found = false
      for raw in remotes.output.splitLines:
        if raw.strip() == remote:
          found = true
          break
      if not found:
        anyRemote = true
  # What the answer below is actually scoped to. Empty means "every
  # remote-tracking branch was accepted" — either because the caller asked for
  # that, or because the name it asked for is not a remote of this checkout.
  let answeredScope = if anyRemote: "" else: remote
  let contained = revisionOnRemoteTrackingRef(payload, repoPath, "HEAD",
    answeredScope)
  if not contained.ok:
    return (ok: false, published: false, scopedRemote: remote,
      diagnostic: contained.diagnostic)
  if contained.contained:
    return (ok: true, published: true, scopedRemote: answeredScope,
      diagnostic: "")
  # A checkout materialized by fetching ONE commit by SHA (``git fetch origin
  # <sha>``) has no remote-tracking ref, so the walk above finds none even when
  # that commit is the tip of a branch on the remote. Ask the remote directly
  # (below): HEAD is published when it is a remote branch's tip or an ancestor
  # of one.
  if localOnly:
    return (ok: true, published: false, scopedRemote: answeredScope,
      diagnostic: "")
  # A commit is published when it is the tip of a remote branch OR an ancestor
  # of one. A detached sibling pinned at a commit that the remote branch has
  # since moved past (the common case for a pinned dependency) is HEAD of no
  # branch, but it is still reachable from the remote, so it is published.
  # Tips alone answer "is HEAD exactly a branch tip?", which is the wrong
  # question for a pinned commit.
  #
  # The ancestry test needs the remote tips' objects locally. The tips
  # already present are asked about first; only when none of them contains
  # HEAD are the absent ones fetched, by id (the tips this remote advertises,
  # not its whole history of refs). If the remote cannot be listed at all
  # the answer is unknown, and that is reported as a probe error, never as
  # "not published"; so is a tip that could not be fetched while no other
  # tip contains HEAD.
  #
  # Each remote is ONE ancestry question over all its tips, never one per
  # tip. ``merge-base --is-ancestor HEAD <tip>`` asked once per advertised
  # branch is the per-ref containment test again under another name: each
  # tip is a walk of its own, so the cost is the number of branches times the
  # depth of history between them and HEAD. On a reference tree advertising
  # 4,000 branches without a commit-graph, with HEAD near the root, `repro
  # health`'s second publication pass sat in that loop for tens of minutes.
  # Per remote the git calls below are a fixed number, whatever the number of
  # branches (``headUnderAnyTip`` splits a command line only past
  # ``MergeBaseArgumentBudget``): ``ls-remote``, a presence listing and one
  # ``merge-base``; then, only when absent tips remain, a fetch by id (and,
  # if the server refused it, one more listing and fetch of what it still
  # advertises), another presence listing and another ``merge-base``.
  #
  # In any-remote mode every configured remote is asked, not a remote named
  # ``origin``: a checkout made by the `repo` tool names its only remote after
  # the org, so ``ls-remote origin`` failed there and a local commit that no
  # remote holds was reported as a probe error instead of "not published".
  # The answer is an error only when no remote could be listed at all.
  var queryRemotes: seq[string] = @[]
  if answeredScope.len > 0:
    queryRemotes.add(answeredScope)
  else:
    let configured = runGitQuery(payload, ["-C", repoPath, "remote"])
    if configured.exitCode != 0:
      return (ok: false, published: false, scopedRemote: answeredScope,
        diagnostic: "cannot list the remotes of " & repoPath &
          " to check whether HEAD is published: " & configured.output.strip())
    for raw in configured.output.splitLines:
      let name = raw.strip()
      if name.len > 0:
        queryRemotes.add(name)
  # HEAD is resolved to a PRESENT commit here, not taken from an unverified
  # ``rev-parse HEAD``: an id that names nothing must fail the probe, never
  # be compared against tips.
  let head = runGitQuery(payload, ["-C", repoPath, "rev-parse", "--verify",
    "--quiet", "HEAD^{commit}"])
  let headSha = head.output.strip()
  if head.exitCode != 0 or not isObjectId(headSha):
    return (ok: false, published: false, scopedRemote: answeredScope,
      diagnostic: "HEAD does not name a commit in " & repoPath &
        " (git rev-parse --verify exited " & $head.exitCode & ")")
  var unreachable: seq[string] = @[]
  # Tips HEAD was already judged against (present when asked), whichever
  # remote advertised them: a tip two remotes advertise is asked about once.
  var judged = initHashSet[string]()
  # Tips no remote could provide so far, with the failure that left them out.
  var unfetched: seq[tuple[remote, tip, failure: string]]
  for queryRemote in queryRemotes:
    let listed = advertisedHeads(payload, repoPath, queryRemote)
    if not listed.ok:
      unreachable.add("'" & queryRemote & "': " & listed.diagnostic)
      continue
    var tips: seq[string]
    var listedHere = initHashSet[string]()
    for tip in listed.tips:
      if tip == headSha:
        return (ok: true, published: true, scopedRemote: answeredScope,
          diagnostic: "")
      if tip notin judged and not listedHere.containsOrIncl(tip):
        tips.add(tip)
    if tips.len == 0:
      continue
    # 1. The tips this checkout already has.
    let split = splitPresentTips(payload, repoPath, tips)
    if not split.ok:
      return (ok: false, published: false, scopedRemote: answeredScope,
        diagnostic: split.diagnostic)
    let first = headUnderAnyTip(payload, repoPath, headSha, split.present)
    if not first.ok or first.contained:
      return (ok: first.ok, published: first.contained,
        scopedRemote: answeredScope, diagnostic: first.diagnostic)
    let absentHere = toHashSet(split.absent)
    for tip in tips:
      if tip notin absentHere: judged.incl(tip)
    if split.absent.len == 0:
      continue
    # 2. The absent tips, fetched by id in one request. A server refuses the
    #    WHOLE request when one id is no longer a ref it has (a branch pruned
    #    or force-moved since ``ls-remote``), so a refusal is answered by
    #    listing the remote once more and fetching only the absent ids it
    #    still advertises.
    var fetchFailure = ""
    let byId = fetchTipsById(payload, repoPath, queryRemote, split.absent)
    if byId.exitCode != 0:
      let relisted = advertisedHeads(payload, repoPath, queryRemote)
      if not relisted.ok:
        fetchFailure = byId.diagnostic
      else:
        let still = toHashSet(relisted.tips)
        var retry: seq[string]
        for id in split.absent:
          if id in still: retry.add(id)
        if retry.len > 0:
          let again = fetchTipsById(payload, repoPath, queryRemote, retry)
          if again.exitCode != 0:
            fetchFailure = again.diagnostic
    let fetched = splitPresentTips(payload, repoPath, split.absent)
    if not fetched.ok:
      return (ok: false, published: false, scopedRemote: answeredScope,
        diagnostic: fetched.diagnostic)
    let second = headUnderAnyTip(payload, repoPath, headSha, fetched.present)
    if not second.ok or second.contained:
      return (ok: second.ok, published: second.contained,
        scopedRemote: answeredScope, diagnostic: second.diagnostic)
    let stillAbsent = toHashSet(fetched.absent)
    for tip in split.absent:
      if tip notin stillAbsent: judged.incl(tip)
    # A tip that could not be fetched may be the one holding HEAD. Only a
    # FAILED fetch leaves that open: after a fetch that succeeded, a tip
    # still absent is one the remote no longer has.
    if fetchFailure.len > 0:
      for tip in fetched.absent:
        unfetched.add((remote: queryRemote, tip: tip, failure: fetchFailure))
  # A tip one remote could not provide but another did was judged after all.
  var unconfirmed: seq[string]
  var countByRemote: seq[tuple[remote, failure: string; count: int]]
  for entry in unfetched:
    if entry.tip in judged: continue
    var found = false
    for item in countByRemote.mitems:
      if item.remote == entry.remote:
        inc item.count
        found = true
    if not found:
      countByRemote.add((remote: entry.remote, failure: entry.failure,
        count: 1))
  for item in countByRemote:
    unconfirmed.add("'" & item.remote & "': " & $item.count &
      " advertised branch tip(s) could not be fetched: " & item.failure)
  if unconfirmed.len > 0:
    return (ok: false, published: false, scopedRemote: answeredScope,
      diagnostic: "cannot confirm whether HEAD is published: " &
        unconfirmed.join("; "))
  if queryRemotes.len > 0 and unreachable.len == queryRemotes.len:
    return (ok: false, published: false, scopedRemote: answeredScope,
      diagnostic: "cannot reach " &
        (if queryRemotes.len == 1: "remote " else: "any remote, ") &
        unreachable.join("; ") & " to check whether HEAD is published")
  (ok: true, published: false, scopedRemote: answeredScope, diagnostic: "")

proc writeReceipt(receiptPath, content: string) =
  createDir(receiptPath.splitPath.head)
  writeFile(receiptPath, content)

proc renderCloneReceipt(payload: GitVcsPayload; headSha: string): string =
  result = CloneReceiptHeader & "\n"
  result.add("kind\t" & WorkspaceVcsKind & "\n")
  result.add("operation\tclone\n")
  result.add("remote-url\t" & payload.remoteUrl & "\n")
  result.add("revision\t" & payload.revision & "\n")
  result.add("head-sha\t" & headSha & "\n")
  result.add("git-version\t" & payload.identityVersion & "\n")
  result.add("git-identity\t" & payload.identityDigestHex & "\n")

proc renderFetchReceipt(payload: GitVcsPayload; headSha, fetchOutput: string): string =
  result = FetchReceiptHeader & "\n"
  result.add("kind\t" & WorkspaceVcsKind & "\n")
  result.add("operation\tfetch\n")
  result.add("remote-name\t" & payload.remoteName & "\n")
  result.add("repo-path\t" & payload.repoPath & "\n")
  # Only a branch-scoped fetch names its branch, so the receipt of an
  # ordinary whole-remote fetch is byte-identical to what it always was.
  if payload.branchName.len > 0:
    result.add("branch\t" & payload.branchName & "\n")
  result.add("head-sha\t" & headSha & "\n")
  result.add("git-version\t" & payload.identityVersion & "\n")
  result.add("git-identity\t" & payload.identityDigestHex & "\n")
  # ``execCmdEx`` on Windows preserves CRLF line endings from git's output.
  # Drop ``\r`` first so the resulting receipt has no embedded carriage
  # returns — otherwise the same logical fetch produces byte-different
  # receipts across Linux and Windows hosts.
  result.add("fetch-output\t" &
    fetchOutput.replace("\r", "").replace("\n", " ").strip() & "\n")

proc renderSwitchReceipt(payload: GitVcsPayload; headSha: string): string =
  result = SwitchReceiptHeader & "\n"
  result.add("kind\t" & WorkspaceVcsKind & "\n")
  result.add("operation\tswitch\n")
  result.add("branch\t" & payload.branchName & "\n")
  result.add("repo-path\t" & payload.repoPath & "\n")
  result.add("head-sha\t" & headSha & "\n")
  result.add("git-version\t" & payload.identityVersion & "\n")
  result.add("git-identity\t" & payload.identityDigestHex & "\n")

proc renderBranchCreateReceipt(payload: GitVcsPayload;
                               headSha, outcome: string): string =
  ## ``outcome`` is one of ``created`` (the action actually invoked
  ## ``git branch <name> <sha>``) or ``already-at-head`` (a pre-existing
  ## branch by that name already pointed at HEAD — idempotent re-run).
  result = BranchCreateReceiptHeader & "\n"
  result.add("kind\t" & WorkspaceVcsKind & "\n")
  result.add("operation\tbranch-create\n")
  result.add("branch\t" & payload.branchName & "\n")
  result.add("repo-path\t" & payload.repoPath & "\n")
  result.add("head-sha\t" & headSha & "\n")
  result.add("outcome\t" & outcome & "\n")
  result.add("git-version\t" & payload.identityVersion & "\n")
  result.add("git-identity\t" & payload.identityDigestHex & "\n")

proc renderForkBranchReceipt(payload: GitVcsPayload;
                             targetSha, outcome: string): string =
  ## ``outcome`` is one of ``created`` (the branch was created at the
  ## requested SHA and checked out), ``already-at-sha`` (an idempotent
  ## re-run — the branch already pointed at the SHA; the checkout is
  ## still asserted) or ``fetched-then-created`` (the SHA was absent and
  ## had to be fetched from the source checkout first).
  result = ForkBranchReceiptHeader & "\n"
  result.add("kind\t" & WorkspaceVcsKind & "\n")
  result.add("operation\tfork-branch\n")
  result.add("branch\t" & payload.branchName & "\n")
  result.add("repo-path\t" & payload.repoPath & "\n")
  result.add("source\t" & payload.remoteUrl & "\n")
  result.add("target-sha\t" & targetSha & "\n")
  result.add("outcome\t" & outcome & "\n")
  result.add("git-version\t" & payload.identityVersion & "\n")
  result.add("git-identity\t" & payload.identityDigestHex & "\n")

proc renderMergeFfReceipt(payload: GitVcsPayload; headSha: string): string =
  result = MergeFfReceiptHeader & "\n"
  result.add("kind\t" & WorkspaceVcsKind & "\n")
  result.add("operation\tmerge-ff\n")
  result.add("remote-name\t" & payload.remoteName & "\n")
  result.add("branch\t" & payload.branchName & "\n")
  result.add("repo-path\t" & payload.repoPath & "\n")
  result.add("head-sha\t" & headSha & "\n")
  result.add("git-version\t" & payload.identityVersion & "\n")
  result.add("git-identity\t" & payload.identityDigestHex & "\n")

proc renderForceResetReceipt(payload: GitVcsPayload; headSha: string): string =
  result = ForceResetReceiptHeader & "\n"
  result.add("kind\t" & WorkspaceVcsKind & "\n")
  result.add("operation\tforce-reset\n")
  result.add("revision\t" & payload.revision & "\n")
  result.add("repo-path\t" & payload.repoPath & "\n")
  result.add("head-sha\t" & headSha & "\n")
  result.add("git-version\t" & payload.identityVersion & "\n")
  result.add("git-identity\t" & payload.identityDigestHex & "\n")

proc renderForcePushRebaseReceipt(payload: GitVcsPayload;
                                  headSha, preRewriteSha,
                                  backupRef: string): string =
  result = ForcePushRebaseReceiptHeader & "\n"
  result.add("kind\t" & WorkspaceVcsKind & "\n")
  result.add("operation\tforce-push-rebase\n")
  result.add("revision\t" & payload.revision & "\n")
  result.add("base-sha\t" & payload.baseSha & "\n")
  result.add("repo-path\t" & payload.repoPath & "\n")
  # The history this action moved the branch OFF, and where it can still be
  # found. A receipt for a destructive action that records only the new state
  # documents the outcome but not the recovery.
  result.add("pre-rewrite-sha\t" & preRewriteSha & "\n")
  result.add("pre-rewrite-ref\t" & backupRef & "\n")
  result.add("head-sha\t" & headSha & "\n")
  result.add("git-version\t" & payload.identityVersion & "\n")
  result.add("git-identity\t" & payload.identityDigestHex & "\n")

proc failed(reason, diagnostic: string): ActionResult =
  ## Structured failure result: ``reason`` is the contract field the
  ## test suite asserts on (e.g. ``"dirty"`` for the M2 switch-on-dirty
  ## test). ``stderr`` carries the human-facing message.
  ActionResult(
    status: asFailed,
    exitCode: 1,
    launched: true,
    runQuotaBackend: "workspace-vcs",
    reason: reason,
    stderr: diagnostic)

proc succeeded(): ActionResult =
  ActionResult(
    status: asSucceeded,
    exitCode: 0,
    launched: true,
    runQuotaBackend: "workspace-vcs")

proc isCommitSha(revision: string): bool =
  ## Whether ``revision`` is a full 40-hex commit id rather than a branch or
  ## tag name. This matters because ``git clone --branch`` accepts ONLY a
  ## branch or tag: handed a commit id it fails with "Remote branch <sha> not
  ## found in upstream origin", so a SHA-pinned repo fragment could never be
  ## cloned at all. A pinned commit is reached by cloning, fetching that
  ## object, and checking it out — the same three steps ``executeForkBranch``
  ## already uses to land on an arbitrary revision.
  revision.len == 40 and revision.allCharsInSet(HexDigits)

proc cloneBranchRef(revision: string): string =
  ## The spelling of ``revision`` that ``git clone --branch`` accepts.
  ##
  ## ``--branch`` takes a SHORT branch or tag name and resolves it against the
  ## remote itself; handed a fully-qualified ref it reports "Remote branch
  ## refs/tags/v1 not found in upstream origin" even though the tag is right
  ## there. Manifests legitimately pin the qualified form (it is the only way
  ## to say "the TAG v1", not "whichever ref happens to be named v1"), so the
  ## qualified spelling is normalized here rather than banned in the manifest
  ## schema.
  ##
  ## Only the two ref namespaces ``--branch`` can reach are stripped. Anything
  ## else (``refs/pull/…``, a bare name, a SHA) is passed through untouched so
  ## an unsupported pin still fails loudly at git rather than being silently
  ## rewritten into a different ref.
  for prefix in ["refs/heads/", "refs/tags/"]:
    if revision.startsWith(prefix):
      return revision[prefix.len .. ^1]
  revision

const ThinBaseRemoteName = "repro-thin-base"
  ## The per-invocation promisor remote ``borrowedBaseFetchArgs`` declares.
  ## Never written to any config.

const ThinBaseMaintenanceGuard* = ["-c", "maintenance.auto=false",
                                   "-c", "gc.auto=0"]
  ## Appended to every invocation that declares ``ThinBaseRemoteName``: no
  ## automatic maintenance may run under it.
  ##
  ## Each lazy promisor fetch ends with ``git maintenance run --auto
  ## --detach`` (git 2.54.0, traced), and ``-c`` options reach every
  ## descendant through ``GIT_CONFIG_PARAMETERS`` -- the detached maintenance
  ## included. Its ``repack`` / ``commit-graph write`` can read objects the leaf
  ## only borrows and lazy-fetch them through ``repro-thin-base``; each of
  ## those fetches starts another detached maintenance. On m3 (2026-11-15)
  ## that loop reached 1,292 git processes (~250 thin-base fetches, ~275
  ## maintenance runs, ~247 commit-graph writes) and consumed space at
  ## 1.3-2.8 GB/min. With the guard in ``GIT_CONFIG_PARAMETERS`` no
  ## descendant starts maintenance: ``gc.autoDetach=false`` alone only stops
  ## it from detaching.

proc borrowedBaseFetchArgs(payload: GitVcsPayload; target,
                           remoteName: string): seq[string] =
  ## Git global options (they go BEFORE ``fetch``) that a fetch into
  ## ``target`` from ``remoteName`` needs so it can resolve a thin pack
  ## (Shared-Clone-Pool-Integrity §3.7).
  ##
  ## When ``target`` borrows from a partial-clone pool through its alternates
  ## (directly, or through an alternate's own alternates: git follows them)
  ## and has no promisor remote of its own, the server may delta a new object
  ## against a blob of a commit ``target`` "has" through the alternate but
  ## the pool only promised; ``index-pack`` then dies with "unresolved deltas
  ## left after unpacking" (see ``shared_clones.leafFetchNeedsPromisor``).
  ## Declaring, for this one invocation, a promisor remote with the URL of the
  ## remote being fetched lets ``index-pack`` fetch that base lazily from it.
  ##
  ## It is a SEPARATE remote (``ThinBaseRemoteName``), not
  ## ``remote.<remoteName>.promisor=true``. Measured with git 2.54.0: marking
  ## the fetched remote itself a promisor makes the lazy fetch's child
  ## ``git fetch --filter=blob:none`` register that filter
  ## (``partial_clone_register``) and write
  ## ``remote.<remoteName>.partialclonefilter=blob:none`` into the leaf's
  ## config, after which every fetch carrying the promisor flag would be a
  ## blob-less one. The separate remote's ``partialclonefilter`` is given
  ## here so that registration finds a filter already set and writes nothing;
  ## and since ``remoteName`` stays a non-promisor remote, the main fetch is
  ## an ordinary unfiltered one.
  ##
  ## Per invocation, so no config is written: the persistent mechanism stays
  ## the §3.4 refetch chain (Shared-Clone-Pool-Integrity), and a leaf that
  ## carries it never takes this path. Nothing of a foreign pool's config is
  ## trusted either: the lazy fetch goes to the URL already being fetched,
  ## not to whatever repository the pool names.
  if not leafFetchNeedsPromisor(payload.binaryPath, target):
    return @[]
  let url = runGitQuery(payload, ["-C", target, "remote", "get-url",
    remoteName])
  if url.exitCode != 0 or url.output.strip().len == 0:
    # Not a configured remote: nothing to name. The fetch runs as before
    # and reports its own error if it hits the thin-pack case.
    return @[]
  let prefix = "remote." & ThinBaseRemoteName & "."
  @["-c", prefix & "url=" & url.output.strip(),
    "-c", prefix & "promisor=true",
    "-c", prefix & "partialclonefilter=blob:none"] & @ThinBaseMaintenanceGuard


proc cloneStagingPath*(target: string): string =
  ## The staging directory a clone of `target` is made in: a sibling of the
  ## target, named after it, so that two clones never share one and the name
  ## alone marks it as that clone's (CLI/sync.md § "Automatic cloning of
  ## missing repositories", "The clone executor deletes only what it
  ## created").
  let (head, tail) = target.splitPath
  head / ("." & tail & ".repro-clone-staging")

proc isEmptyRealDir(path: string): bool =
  ## A real directory (not a link to one) with no entries at all.
  if symlinkExists(path) or not dirExists(path):
    return false
  for _ in walkDir(path, checkDir = false):
    return false
  true

proc executeClone(payload: GitVcsPayload; cwd, receiptPath: string): ActionResult =
  ## Clone `remoteUrl` to the checkout path. CLI/sync.md § "Automatic cloning
  ## of missing repositories": the clone is made in a staging directory of
  ## its own (`cloneStagingPath`) and renamed onto the target once it is
  ## complete, so the only thing this executor ever deletes is that staging
  ## directory, or the target it itself put in place. The target is never
  ## deleted: an empty directory there is used, a checkout there is refused
  ## (`clone-target-exists`), and anything else is refused
  ## (`clone-target-occupied`).
  ##
  ## That used to be a "half-clone recovery": any directory with no `.git` at
  ## the target was taken for an interrupted clone and deleted. Absence of
  ## `.git` does not show that a clone made the directory. A fragment newly
  ## declared at `tools/`, where somebody keeps unversioned scripts, lost them
  ## to an ordinary sync; a fragment at `app/` lost the checkout nested at
  ## `app/tools/` with all its work (CLI/workspace.md § "`repro workspace
  ## disable`", "A deleted tree never takes a nested checkout with it").
  let target = absoluteRepoPath(payload, cwd)
  let parent = target.splitPath.head
  if parent.len > 0:
    createDir(parent)
  let staging = cloneStagingPath(target)
  if dirExists(target) or fileExists(target) or symlinkExists(target):
    if dirExists(target) and hasGitEntry(target):
      # A pre-existing *git* tree is a hard error: clone must be the act
      # of creating the working tree. The CLI-level "init-or-resync"
      # flow uses fetch/merge/force-reset, not clone, on an existing tree.
      # A ``.git`` FILE counts: a linked worktree or an absorbed submodule
      # is a checkout (CLI/sync.md § "Automatic cloning of missing
      # repositories").
      return failed("clone-target-exists",
        "clone target already exists: " & target)
    # A target that resolves to the workspace or an ancestor of it means the
    # DECLARATION is wrong, and that refusal carries the declaration's
    # remedy, so it is answered before the generic one below.
    let containment = cloneTargetContainmentRefusal(target, cwd)
    if containment.len > 0:
      return failed("clone-cleanup-refused",
        "refusing to clone into " & target & ": " & containment)
    if not isEmptyRealDir(target):
      return failed("clone-target-occupied",
        "REFUSED: not cloning into " & target & ": it is occupied by " &
        (if symlinkExists(target): "a symbolic link (or junction)"
         elif dirExists(target): "a directory that is not a git checkout"
         else: "a file") &
        ", which a clone did not create and will not delete. Nothing was " &
        "changed. Remedy: move it aside (or into the new checkout once it " &
        "exists), then re-run `repro sync`.")
  # An interrupted clone leaves its staging directory behind, and only that:
  # it is this clone's by name, so it is deleted before cloning again.
  if dirExists(staging) or fileExists(staging) or symlinkExists(staging):
    let cleaned = removeCloneTargetSafely(staging, cwd)
    if not cleaned.ok and cleaned.refused:
      # Not a failure to reach the remote: the diagnostic carries its own
      # remedy, and the reason says so, so that a caller does not add the
      # generic one for an unreadable remote.
      return failed("clone-cleanup-refused",
        "refusing to clone into " & target & ": " & cleaned.diagnostic)
    if not cleaned.ok:
      return failed("clone-partial-cleanup-failed",
        "could not remove the staging directory of an interrupted clone " &
          staging & ": " & cleaned.diagnostic)
  # Whether the target now holds the clone this executor renamed there. Only
  # then may a failure below delete the target: before it, the target is
  # whatever was there (nothing, or an empty directory) and is left alone.
  var placed = false
  proc discardOwnClone() =
    discard removeCloneTargetSafely(staging, cwd)
    if placed:
      discard removeCloneTargetSafely(target, cwd)
      placed = false
  proc placeClone(): string =
    ## Rename the completed staging clone onto the target. "" on success,
    ## otherwise why not; the staging clone is then discarded.
    if dirExists(target) or fileExists(target) or symlinkExists(target):
      # The empty directory accepted above. Asked again: something may have
      # been put there while the clone ran, and that is not ours to delete.
      if not isEmptyRealDir(target):
        discardOwnClone()
        return "REFUSED: not cloning into " & target & ": it became " &
          "occupied while the clone ran, and a clone does not delete what it " &
          "did not create. Nothing there was changed. Remedy: move it " &
          "aside, then re-run `repro sync`."
      try:
        removeDir(target)
      except OSError as err:
        discardOwnClone()
        return "could not replace the empty directory " & target & ": " &
          err.msg
    try:
      moveDir(staging, target)
    except OSError as err:
      discardOwnClone()
      return "could not move the completed clone from " & staging & " to " &
        target & ": " & err.msg
    placed = true
    ""
  # RA-14 acceleration flags. These are network/disk knobs that do NOT
  # change the working tree at the pinned revision (see
  # ``fingerprintPayload``): ``--single-branch`` narrows the fetched
  # remote heads, ``--filter`` makes a partial (promisor) clone, and
  # ``--depth`` truncates history. They are appended to BOTH the
  # accelerated and the fallback plain-clone command lines.
  let pinnedCommit = isCommitSha(payload.revision)
  proc accelFlags(): seq[string] =
    result = @[]
    if payload.singleBranch:
      result.add("--single-branch")
    if payload.cloneFilter.len > 0:
      result.add("--filter=" & payload.cloneFilter)
    # ``--depth`` is dropped for a commit-id pin. The other accelerators only
    # narrow what is downloaded and the pinned commit is fetched explicitly
    # below, but a depth-truncated history cannot be guaranteed to contain an
    # arbitrary commit, and deepening it afterwards would download more than
    # the unshallowed clone would have.
    if payload.depth > 0 and not pinnedCommit:
      result.add("--depth")
      result.add($payload.depth)

  # The url and the revision are a lock's or a manifest's, which a commit can
  # carry. ``executeWorkspaceVcsAction`` refuses one that begins with `-`; the
  # argv also ends its options before the url (git >= 2.24), so `--branch`
  # is placed before that marker, and never clones over `ext::`.
  proc cloneTail(args: var seq[string]) =
    if payload.revision.len > 0 and not pinnedCommit:
      args.add("--branch")
      args.add(cloneBranchRef(payload.revision))
    args.add("--end-of-options")
    args.add(payload.remoteUrl)
    args.add(staging)
  # A local source may itself borrow objects. Disable Git's local copying
  # shortcut so only the explicitly selected reference can become an alternate.
  var args = @GitNoExtTransport & @["clone", "--no-local"]
  # RA-5: accelerate via the shared bare clone. ``--reference <bare>``
  # leaves ``objects/info/alternates`` pointing at the shared pool (no
  # ``--dissociate``), so the clone reads objects already present in the
  # cache instead of re-downloading them. This is transparent: the
  # resolved tree at the pinned revision is byte-identical to a plain
  # clone. If the reference path turns out to be unusable, retry once as
  # a plain clone so the accelerator never breaks the clone itself.
  let useReference = payload.referencePath.len > 0 and
    (dirExists(payload.referencePath / "objects") or
     dirExists(payload.referencePath / ".git"))
  if useReference:
    args.add("--reference")
    args.add(payload.referencePath)
    # Check out only after the §3.4 chain is installed (below). A partial
    # (``blob:none``) pool names commits whose blobs it only promises, and
    # upstream withholds what the pool names; the clone's own checkout would
    # then read blobs that nothing can fetch, because the new clone has no
    # promisor remote yet.
    args.add("--no-checkout")
  for f in accelFlags():
    args.add(f)
  cloneTail(args)
  var cloneRes = runGit(payload, args)
  if cloneRes.exitCode == 0:
    let placement = placeClone()
    if placement.len > 0:
      return failed("clone-target-occupied", placement)
  # Whether the clone that landed borrows from the shared bare (the fallback
  # below does not).
  var borrowsFromPool = useReference and cloneRes.exitCode == 0
  # What the operator must be told when the clone did not end up borrowing
  # from the pool it was given: it works, but a second copy of the objects is
  # on disk and the pool does not know it.
  var notice = ""
  proc cloneWithoutReference(): tuple[exitCode: int; output: string] =
    # Best-effort fallback: drop the reference and clone standalone so a
    # broken/locked shared bare never breaks init. The RA-14 accelerators
    # are kept — they are independent of the shared bare.
    discardOwnClone()
    var plain = @GitNoExtTransport & @["clone", "--no-local"]
    for f in accelFlags():
      plain.add(f)
    cloneTail(plain)
    borrowsFromPool = false
    var cloned = runGit(payload, plain)
    if cloned.exitCode == 0:
      let placement = placeClone()
      if placement.len > 0:
        cloned = (exitCode: 1, output: placement)
    cloned
  if cloneRes.exitCode != 0 and useReference:
    notice = "git clone --reference " & payload.referencePath & " failed (" &
      $cloneRes.exitCode & "), so " & target & " was cloned without " &
      "borrowing from that pool: " & cloneRes.output.trimmed
    cloneRes = cloneWithoutReference()
  if borrowsFromPool and cloneRes.exitCode == 0:
    # Shared-Clone-Pool-Integrity §3.2/§3.4/§3.5: a checkout that borrows
    # from the pool is registered with it (so a gc there keeps what this
    # checkout names) and gets the refetch chain and ``fetch.hideRefs``. A
    # borrower the pool cannot know about is one its gc can break, so if
    # registration fails the clone stops borrowing instead: it copies the
    # objects it uses into its own store and drops the alternates entry.
    let registered = registerLeafWithPool(payload.binaryPath, target,
      payload.referencePath)
    if registered.len > 0 and not registered.startsWith("could not write"):
      # The copy is a repack, so a stale multi-pack-index is rewritten first,
      # and the repack does not run when it cannot be (a stale index is
      # rewritten, never trusted). The checkout then keeps borrowing, and
      # the reset below decides whether it can.
      let staleIndex = refuseOnStaleMultiPackIndex(payload.binaryPath,
        target / ".git")
      let copied =
        if staleIndex.len > 0: (exitCode: 1, output: staleIndex)
        else: runGit(payload, ["-C", target, "repack", "-a", "-d", "-q"])
      if staleIndex.len > 0:
        notice = target & " could not copy the objects it uses: " &
          staleIndex
      if copied.exitCode == 0:
        try: removeFile(target / ".git" / "objects" / "info" / "alternates")
        except OSError: discard
        borrowsFromPool = false
        notice = target & " does not borrow from " & payload.referencePath &
          ": it could not be registered with that pool (" & registered &
          "), so the clone copied the objects it uses."
    # The clone was made with ``--no-checkout``; populate the working tree now
    # that missing blobs can be fetched through the chain. A checkout that
    # still fails means the leaf borrows with no way to resolve what the pool
    # only promises (registration failed and the objects could not be copied),
    # so clone again without the reference rather than fail the repo.
    #
    # An empty upstream leaves HEAD unborn: there is nothing to check out, and
    # a failing ``reset`` there is not a reason to give up the borrow.
    let headBorn = runGit(payload,
      ["-C", target, "rev-parse", "--verify", "-q", "HEAD"]).exitCode == 0
    var populated = (exitCode: 0, output: "")
    if headBorn:
      populated = runGit(payload,
        ["-C", target, "reset", "--hard", "-q", "HEAD"])
    if populated.exitCode != 0:
      notice = "the checkout of " & target & " borrowing from " &
        payload.referencePath & " failed (" & $populated.exitCode & ": " &
        populated.output.trimmed & "), so it was cloned without borrowing " &
        "from that pool."
      cloneRes = cloneWithoutReference()
  if cloneRes.exitCode != 0:
    # A clone can fail in two shapes, and only one of them leaves nothing
    # behind. "Could not read from remote" fails before anything is created;
    # "Clone succeeded, but checkout failed" leaves a populated ``.git`` with a
    # half-written working tree. The second shape must not be left on disk: the
    # next sync classifies any directory with a ``.git`` as an existing
    # checkout and takes the UPDATE path, so the clone is never retried and the
    # repo stays half-checked-out indefinitely — the same trap the pinned-commit
    # branch below already guards against, reached by a different route.
    discardOwnClone()
    # git-lfs is the common cause of a checkout-stage failure, and its own
    # error names a filter rather than the repo, so the raw output reads as a
    # reprobuild bug. Say what actually happened and what can be done about it.
    let cloneOut = cloneRes.output.trimmed  # git-merged-text: the clone classifier reads git's stderr
    # Git reports an absent requested branch only as free-form process output.
    # Preserve it as a STRUCTURED action reason so higher-level commands can
    # distinguish a bad manifest declaration from authentication, network, or
    # repository-URL failures and offer the right remedy.
    if not pinnedCommit and cloneOut.contains("Remote branch ") and
        cloneOut.contains("not found in upstream"):
      return failed("clone-branch-missing",
        "remote " & payload.remoteUrl & " does not advertise requested " &
          "checkout branch '" & cloneBranchRef(payload.revision) & "': " &
          cloneOut)
    if cloneOut.contains("smudge filter lfs failed") or
        cloneOut.contains("Object does not exist on the server"):
      return failed("clone-lfs-objects-missing",
        "git clone of " & payload.remoteUrl & " checked out its tree but " &
        "git-lfs could not fetch the LFS content it points at (the server " &
        "answered 404 for at least one object), so the checkout was " &
        "discarded rather than left half-written.\n" &
        "  This is missing data on the LFS remote, not a bad revision — no " &
        "revision of this repo can be checked out until it is restored.\n" &
        "  To proceed WITHOUT the LFS content (pointer files in place of the " &
        "real ones), clone it once by hand with the smudge filter disabled:\n" &
        "    git -c filter.lfs.smudge= -c filter.lfs.process= clone " &
        payload.remoteUrl & " " & target & "\n" &
        "  git output: " & cloneOut)
    return failed("clone-failed",
      "git clone exited " & $cloneRes.exitCode & ": " & cloneOut)
  if pinnedCommit:
    # The clone landed on the remote's default branch; move to the pinned
    # commit. Fetch it explicitly first — it need not be a branch tip, and
    # with ``--single-branch`` or a partial clone it may not be present.
    #
    # If we cannot land on the pin, the checkout is REMOVED rather than left
    # behind. A tree that exists but sits on the default branch is worse than
    # no tree at all: the next sync classifies it as an existing checkout and
    # takes the update path, so it never retries the clone and the repo stays
    # silently at the wrong revision forever.
    proc discardPartial() =
      discardOwnClone()
    let wanted = payload.revision
    let present = runGit(payload,
      ["-C", target, "cat-file", "-e", wanted & "^{commit}"])
    if present.exitCode != 0:
      # The clone may still borrow from the pool without the §3.4 chain:
      # registration above can fail to write the leaf's config, or the
      # dissociating repack can fail, and both leave the alternates entry in
      # place. A pinned commit newer than the pool is then the thin-pack case
      # ``borrowedBaseFetchArgs`` describes.
      let fetched = runGit(payload,
        borrowedBaseFetchArgs(payload, target, "origin") &
          @["-C", target, "fetch", "--no-tags", "origin", wanted])
      if fetched.exitCode != 0:
        discardPartial()
        return failed("clone-revision-fetch-failed",
          "could not fetch pinned revision " & wanted & " from " &
            payload.remoteUrl & " (" & $fetched.exitCode & "): " &
            fetched.output.trimmed)
      let recheck = runGit(payload,
        ["-C", target, "cat-file", "-e", wanted & "^{commit}"])
      if recheck.exitCode != 0:
        discardPartial()
        return failed("clone-revision-missing",
          "pinned revision " & wanted & " is still absent after fetching " &
            "from " & payload.remoteUrl)
    let co = runGit(payload, ["-C", target, "checkout", "--detach", wanted])
    if co.exitCode != 0:
      discardPartial()
      return failed("clone-revision-checkout-failed",
        "git checkout --detach " & wanted & " exited " & $co.exitCode &
          ": " & co.output.trimmed)
  let headRes = resolveHeadSha(payload, target)
  if not headRes.ok:
    return failed("clone-head-probe-failed", headRes.diagnostic)
  let receipt = renderCloneReceipt(payload, headRes.sha)
  writeReceipt(receiptPath, receipt)
  if notice.len > 0:
    # A success that did not do what was asked of it says so on the row the
    # operator reads: the leaf works but shares nothing with the pool.
    var partial = succeeded()
    partial.reason = "clone-reference-not-borrowed"
    partial.stderr = notice
    return partial
  succeeded()

proc branchFetchRefspec*(remoteName, branchName: string): string =
  ## The refspec that refreshes ``refs/remotes/<remoteName>/<branchName>``
  ## from the remote's ``refs/heads/<branchName>`` and nothing else.
  "+refs/heads/" & branchName & ":refs/remotes/" & remoteName & "/" &
    branchName

proc remoteLacksBranch(payload: GitVcsPayload;
                       target, remoteName, branchName: string): bool =
  ## Whether ``remoteName`` answered and has no ``refs/heads/<branchName>``.
  ## False when it has the branch AND when the probe itself failed (exit 128:
  ## unreachable, unknown remote), so a caller never reads a network failure
  ## as an absent branch.
  let probe = runGit(payload, ["-C", target, "ls-remote", "--exit-code",
    "--heads", "--end-of-options", remoteName, "refs/heads/" & branchName])
  probe.exitCode == 2

proc executeFetch(payload: GitVcsPayload; cwd, receiptPath: string): ActionResult =
  let target = absoluteRepoPath(payload, cwd)
  if not hasGitEntry(target):
    return failed("fetch-target-missing",
      "fetch target is not a git working tree: " & target)
  # A checkout that borrows from a partial-clone pool -- a foreign one, or an
  # owned one the detector has not configured yet -- needs a promisor remote
  # to resolve a thin pack. ``borrowedBaseFetchArgs`` declares one for this
  # invocation only (Shared-Clone-Pool-Integrity §3.7).
  var fetchArgs = borrowedBaseFetchArgs(payload, target, payload.remoteName) &
    @["-C", target, "fetch"]
  # RA-14 — carry the partial-clone filter and shallow depth onto the
  # fetch so a develop-mode "deepen on demand" (``--depth``/``--unshallow``)
  # or a widening of the promisor filter is expressible as the same
  # action. These never change the resolved tree, only how much is
  # downloaded.
  if payload.cloneFilter.len > 0:
    fetchArgs.add("--filter=" & payload.cloneFilter)
  if payload.depth > 0:
    fetchArgs.add("--depth")
    fetchArgs.add($payload.depth)
  # The remote name is a manifest's: ``payloadArgvRefusal`` refused one that
  # begins with `-`, and it is passed after `--end-of-options` regardless.
  fetchArgs.add("--end-of-options")
  fetchArgs.add(payload.remoteName)
  # A branch-scoped fetch names the branch it refreshes as an explicit
  # refspec. Without one, ``git fetch <remote>`` fetches whatever the
  # checkout's ``remote.<remote>.fetch`` configuration says, and a narrow
  # (``clone --single-branch``) refspec naming a branch the remote has since
  # renamed or deleted fails the whole fetch with "couldn't find remote ref",
  # even though the branch the caller asked for is there. The explicit refspec
  # makes the result independent of that configuration and of the current
  # branch's upstream. Leading ``+``: a remote-tracking ref follows the remote
  # even across a force-push, as the default refspec does
  # (https://git-scm.com/docs/git-fetch#_configured_remote_tracking_branches).
  let branchScoped = payload.branchName.len > 0
  if branchScoped:
    fetchArgs.add(branchFetchRefspec(payload.remoteName, payload.branchName))
  withCheckoutVcsLock(target,
      (block: return failed("fetch-lock-failed", "could not lock checkout: " & target))):
    var res: tuple[exitCode: int; output: string]
    const MaxFetchLockRetries = 5
    for attempt in 0 .. MaxFetchLockRetries:
      res = runGit(payload, fetchArgs)
      if res.exitCode == 0 or attempt == MaxFetchLockRetries or
          not isTransientGitLockContention(res.output):
        break
      sleep(25 * (attempt + 1))
    if res.exitCode != 0:
      # An explicit refspec whose source the remote does not have is a fetch
      # error in git, but for a branch-scoped fetch it is an answer, not a
      # failure: the branch is absent, and the caller decides what an absent
      # branch means from the remote-tracking ref it reads next (a declared
      # role refuses as ``no_role_ref`` / ``mainline_unresolved``,
      # Workspace-Branch-Roles.md §2.2). ``ls-remote --exit-code`` tells the
      # two apart without parsing git's message: it exits 2 exactly when the
      # remote answered and no ref matched
      # (https://git-scm.com/docs/git-ls-remote#Documentation/git-ls-remote.txt---exit-code),
      # so an unreachable remote still fails the fetch below.
      if not branchScoped or not remoteLacksBranch(payload, target,
          payload.remoteName, payload.branchName):
        return failed("fetch-failed",
          "git fetch exited " & $res.exitCode & ": " & res.output.trimmed)
      # The remote has no such branch, so a remote-tracking ref left by an
      # earlier fetch names a branch that no longer exists. Remove it, as
      # ``git fetch --prune`` would: otherwise the caller reads that stale
      # tip and reconciles with, switches to or cuts from a deleted branch
      # instead of refusing it (Workspace-Branch-Roles.md §2.2).
      let staleRef = "refs/remotes/" & payload.remoteName & "/" &
        payload.branchName
      let stale = runGit(payload, ["-C", target, "update-ref", "-d", staleRef])
      if stale.exitCode != 0:
        return failed("fetch-prune-failed",
          "git update-ref -d " & staleRef & " exited " & $stale.exitCode &
          ": " & stale.output.trimmed)
    let headRes = resolveHeadSha(payload, target)
    if not headRes.ok:
      return failed("fetch-head-probe-failed", headRes.diagnostic)
    let receipt = renderFetchReceipt(payload, headRes.sha, res.output)  # git-merged-text: the receipt is content-addressed on fetch's report
    writeReceipt(receiptPath, receipt)
    return succeeded()

proc resolveBranchSha(payload: GitVcsPayload; repoPath, branchName: string):
    tuple[exists: bool; sha: string; diagnostic: string] =
  ## Return whether ``branchName`` already exists locally and, if so,
  ## the SHA its tip points at. ``git rev-parse --verify`` returns
  ## a non-zero exit code when the ref does not exist — we treat that
  ## as the canonical "branch does not exist" signal rather than
  ## scraping the error text.
  let res = runGitQuery(payload,
    ["-C", repoPath, "rev-parse", "--verify", "--quiet",
     "refs/heads/" & branchName])
  if res.exitCode == 0:
    let sha = res.output.trimmed
    if sha.len == 0:
      return (exists: false, sha: "",
        diagnostic: "git rev-parse --verify returned empty stdout for refs/heads/" &
          branchName)
    return (exists: true, sha: sha, diagnostic: "")
  # ``--quiet`` plus a missing ref → exit 1 and SAYS NOTHING on either
  # stream. Any other non-zero exit indicates a genuine probe failure, and
  # what it says it says on STDERR - so this discriminator has to test the
  # merged text, not stdout, or every real failure would be silently
  # reclassified as "branch does not exist".
  if res.diagnostic.len == 0:
    return (exists: false, sha: "", diagnostic: "")
  (exists: false, sha: "",
    diagnostic: "git rev-parse --verify failed (" & $res.exitCode & "): " &
      res.diagnostic)

proc executeSwitch(payload: GitVcsPayload; cwd, receiptPath: string): ActionResult =
  let target = absoluteRepoPath(payload, cwd)
  if not hasGitEntry(target):
    return failed("switch-target-missing",
      "switch target is not a git working tree: " & target)
  # Refuse on a dirty tree BEFORE invoking git switch — the contract
  # field is ``reason = "dirty"``, not a string match on git's output
  # (M2 design rule 4).
  let cleanRes = workingTreeIsClean(payload, target)
  if not cleanRes.ok:
    return failed("switch-status-probe-failed", cleanRes.diagnostic)
  if not cleanRes.clean:
    return failed("dirty",
      "git switch refused: working tree is dirty at " & target)
  # A switch that names ``remoteName`` creates a missing local branch from
  # ``refs/remotes/<remoteName>/<branch>`` explicitly and records its
  # upstream itself. A bare ``git switch <branch>`` would guess that remote
  # branch instead, and git's guess goes through the remote's CONFIGURED
  # fetch refspecs: in a ``clone --single-branch`` checkout they map no
  # other branch, so the guess fails with "invalid reference" although the
  # remote-tracking ref the preceding fetch wrote is right there
  # (https://git-scm.com/docs/git-switch#Documentation/git-switch.txt---guess).
  let local = resolveBranchSha(payload, target, payload.branchName)
  if local.diagnostic.len > 0:
    return failed("switch-probe-failed", local.diagnostic)
  if payload.remoteName.len > 0 and not local.exists:
    let remoteRef = "refs/remotes/" & payload.remoteName & "/" &
      payload.branchName
    let create = runGit(payload, ["-C", target, "switch", "--no-track",
      "-c", payload.branchName, remoteRef])
    if create.exitCode != 0:
      return failed("switch-failed",
        "git switch -c " & payload.branchName & " " & remoteRef &
        " exited " & $create.exitCode & ": " & create.output.trimmed)
    # The upstream ``git switch --track`` would have written, written
    # directly: ``--track`` validates the start point against the same
    # configured refspecs (https://git-scm.com/docs/git-config#Documentation/git-config.txt-branchltnamegtremote).
    for (key, value) in [("remote", payload.remoteName),
                         ("merge", "refs/heads/" & payload.branchName)]:
      let cfg = runGit(payload, ["-C", target, "config",
        "branch." & payload.branchName & "." & key, value])
      if cfg.exitCode != 0:
        return failed("switch-track-failed",
          "git config branch." & payload.branchName & "." & key &
          " exited " & $cfg.exitCode & ": " & cfg.output.trimmed)
  else:
    let res = runGit(payload, ["-C", target, "switch", payload.branchName])
    if res.exitCode != 0:
      return failed("switch-failed",
        "git switch exited " & $res.exitCode & ": " & res.output.trimmed)
  let headRes = resolveHeadSha(payload, target)
  if not headRes.ok:
    return failed("switch-head-probe-failed", headRes.diagnostic)
  let receipt = renderSwitchReceipt(payload, headRes.sha)
  writeReceipt(receiptPath, receipt)
  succeeded()

proc executeBranchCreate(payload: GitVcsPayload;
                         cwd, receiptPath: string): ActionResult =
  ## Create a local branch pointing at the current HEAD without
  ## switching to it. The action is idempotent: a pre-existing branch
  ## by the same name pointing at HEAD short-circuits to
  ## ``outcome = already-at-head``. A pre-existing branch pointing
  ## elsewhere is a collision and fails with ``reason = "branch-collision"``
  ## so the M14 planner can refuse the workspace-wide create
  ## atomically.
  let target = absoluteRepoPath(payload, cwd)
  if not hasGitEntry(target):
    return failed("branch-create-target-missing",
      "branch-create target is not a git working tree: " & target)
  let headRes = resolveHeadSha(payload, target)
  if not headRes.ok:
    return failed("branch-create-head-probe-failed", headRes.diagnostic)
  let existing = resolveBranchSha(payload, target, payload.branchName)
  if existing.diagnostic.len > 0:
    return failed("branch-create-probe-failed", existing.diagnostic)
  var outcome = "created"
  if existing.exists:
    if existing.sha == headRes.sha:
      # Idempotent: branch already exists at HEAD. Record the receipt
      # and succeed without re-invoking ``git branch``.
      outcome = "already-at-head"
    else:
      return failed("branch-collision",
        "branch '" & payload.branchName & "' already exists at " &
          existing.sha & " (≠ HEAD " & headRes.sha & ") in " & target)
  else:
    let res = runGit(payload,
      ["-C", target, "branch", payload.branchName, headRes.sha])
    if res.exitCode != 0:
      return failed("branch-create-failed",
        "git branch exited " & $res.exitCode & ": " & res.output.trimmed)
  let receipt = renderBranchCreateReceipt(payload, headRes.sha, outcome)
  writeReceipt(receiptPath, receipt)
  succeeded()

proc executeForkBranch(payload: GitVcsPayload;
                       cwd, receiptPath: string): ActionResult =
  ## M27 — create ``branchName`` at an EXPLICIT ``revision`` (the source
  ## workspace's committed HEAD) and check it out, fetching that object
  ## from the source checkout (``remoteUrl``, a local path) when the
  ## freshly cloned repo does not carry it yet.
  ##
  ## This is the fork counterpart to ``gvoBranchCreate``: that one always
  ## branches from the target repo's OWN HEAD and never switches, which
  ## cannot express "branch at the SHA another checkout is sitting on" —
  ## including a commit that exists only locally and was never pushed.
  ##
  ## Idempotent, so a partially completed fork is finished by re-running
  ## the identical action: a branch already at the requested SHA is
  ## accepted and only the checkout is asserted. A branch of the same name
  ## at a DIFFERENT SHA is a collision and fails loudly rather than
  ## silently moving the operator's ref.
  let target = absoluteRepoPath(payload, cwd)
  if not hasGitEntry(target):
    return failed("fork-branch-target-missing",
      "fork-branch target is not a git working tree: " & target)
  let wanted = payload.revision.strip()
  if wanted.len == 0:
    return failed("fork-branch-no-revision",
      "fork-branch requires the source revision to branch at")

  # Ensure the object is present. A fresh clone of the shared remote has
  # every PUBLISHED commit, so this only fires for local-only work.
  var outcome = "created"
  let present = runGit(payload,
    ["-C", target, "cat-file", "-e", wanted & "^{commit}"])
  if present.exitCode != 0:
    if payload.remoteUrl.len == 0:
      return failed("fork-branch-source-missing",
        "commit " & wanted & " is absent from " & target &
          " and no source checkout was supplied to fetch it from")
    # After `--end-of-options`, and never over `ext::`: neither value is
    # read as an option, whatever a caller handed in.
    let fetched = runGit(payload, @GitNoExtTransport &
      @["-C", target, "fetch", "--no-tags", "--end-of-options",
        payload.remoteUrl, wanted])
    if fetched.exitCode != 0:
      return failed("fork-branch-fetch-failed",
        "could not fetch " & wanted & " from " & payload.remoteUrl &
          " (" & $fetched.exitCode & "): " & fetched.output.trimmed)
    let recheck = runGit(payload,
      ["-C", target, "cat-file", "-e", wanted & "^{commit}"])
    if recheck.exitCode != 0:
      return failed("fork-branch-fetch-incomplete",
        "commit " & wanted & " still absent after fetching from " &
          payload.remoteUrl)
    outcome = "fetched-then-created"

  let existing = resolveBranchSha(payload, target, payload.branchName)
  if existing.diagnostic.len > 0:
    return failed("fork-branch-probe-failed", existing.diagnostic)
  if existing.exists:
    if existing.sha != wanted:
      return failed("branch-collision",
        "branch '" & payload.branchName & "' already exists at " &
          existing.sha & " (≠ requested " & wanted & ") in " & target)
    outcome = "already-at-sha"
    # Idempotent re-run: the branch is right, but HEAD may not be on it
    # yet (a run interrupted between create and checkout). Assert it.
    let current = runGitQuery(payload,
      ["-C", target, "symbolic-ref", "--short", "-q", "HEAD"])
    if current.exitCode != 0 or current.output.trimmed != payload.branchName:
      let sw = runGit(payload, ["-C", target, "checkout", payload.branchName])
      if sw.exitCode != 0:
        return failed("fork-branch-checkout-failed",
          "git checkout " & payload.branchName & " exited " & $sw.exitCode &
            ": " & sw.output.trimmed)
  else:
    let created = runGit(payload,
      ["-C", target, "checkout", "-b", payload.branchName, wanted])
    if created.exitCode != 0:
      return failed("fork-branch-create-failed",
        "git checkout -b " & payload.branchName & " " & wanted & " exited " &
          $created.exitCode & ": " & created.output.trimmed)

  writeReceipt(receiptPath, renderForkBranchReceipt(payload, wanted, outcome))
  succeeded()

const CatalogPinRefPrefix* = "refs/reprobuild/catalog-pins/"
  ## Where a pinned refresh keeps a commit it had to fetch by id. A commit no
  ## branch of the remote advertises would otherwise be referenced by nothing
  ## in the pool (only ``FETCH_HEAD``), and a later manual ``git gc`` would
  ## prune it. ``repro ws sync``'s ``fetch --all --prune`` prunes only under
  ## its own refspec, so the ref survives it.

proc pinPresent(payload: GitVcsPayload; bare: string): bool =
  ## Whether the shared bare holds the pinned commit AND every object of its
  ## tree, answered from the local store alone (lazy fetch is off, see
  ## ``gitEnvFor``), so an offline host with the pin present is served
  ## without the network. The tree matters, not only the commit: in a
  ## filtered (``blob:none``) pool a refresh brings commits and trees and no
  ## blobs, and discovery, which never fetches, reads the artifact blobs.
  ## ``--missing=print`` lists each absent object as ``?<oid>``, the commit
  ## included; ``--no-walk`` keeps it to this one commit, not its history.
  let res = runGitQuery(payload, ["--git-dir=" & bare, "rev-list",
    "--objects", "--no-walk", "--missing=print", payload.revision])
  if res.exitCode != 0:
    return false
  for line in res.output.splitLines():
    if line.startsWith("?"):
      return false
  true

proc pinOriginDefect(payload: GitVcsPayload; bare: string): string =
  ## Why an EXISTING shared bare must not be fetched into for this pin, or
  ## "". It must say it is a clone of the import's remote: exactly one
  ## ``remote.origin.url``, with the remote's canonical identity
  ## (Federated-Catalog-Imports.md § Where the objects come from). Discovery
  ## repeats the full check, URL shape and ``insteadOf`` included, before it
  ## reads anything; this one only keeps the fetch out of a clone of another
  ## repository, which it would otherwise fill with that repository's objects.
  ##
  ## It deliberately does not check the ``insteadOf``-applied URL
  ## (``remote get-url``). That URL is what the fetch uses, and the fetch is
  ## specified to honour the user's git configuration (manager ruling 2), so
  ## a transport rewrite there is the user's choice; discovery refuses a
  ## rewritten origin on its own read, before and after this action.
  let res = runGitQuery(payload, ["--git-dir=" & bare, "config", "--get-all",
    "remote.origin.url"])
  var urls: seq[string] = @[]
  for line in res.output.splitLines():
    if line.strip().len > 0:
      urls.add(line.strip())
  if urls.len != 1:
    return "the shared clone at " & bare & " names " & $urls.len &
      " remote.origin.url values, not exactly one"
  if canonicalRemoteIdentity(urls[0]) !=
      canonicalRemoteIdentity(payload.remoteUrl):
    return "the shared clone at " & bare & " is a clone of " & urls[0] &
      ", not of " & payload.remoteUrl & "; it is not fetched into"
  ""

proc fetchPinById(payload: GitVcsPayload; bare: string):
    tuple[exitCode: int; output: string] =
  # git-merged-reader: a fetch, whose stderr is the diagnostic; the caller only quotes it in a refusal
  ## Fetch the pinned commit by id from ``origin`` into
  ## ``CatalogPinRefPrefix & <commit>``, never shallow, and complete. Run only
  ## when the refresh left the pin incomplete: no advertised branch reaches
  ## the commit, or the pool's filter left its blobs behind.
  ##
  ## ``--no-filter`` overrides the pool's ``partialclonefilter``.
  ## ``--refetch`` is needed as well: a pool that has the commit without its
  ## blobs tells the remote it "has" that commit, and the remote then sends
  ## nothing, so a plain unfiltered fetch repairs nothing (measured with git
  ## 2.54). ``--refetch`` ignores what the pool claims to have and receives
  ## everything reachable from the pin, which is the full history and never
  ## a shallow one. https://git-scm.com/docs/git-fetch#Documentation/git-fetch.txt---refetch
  var args = sharedBareSafetyArgs()
  args.add(["-C", bare, "fetch", "--refetch", "--no-filter", "--no-tags",
    "--quiet", "origin",
    "+" & payload.revision & ":" & CatalogPinRefPrefix & payload.revision])
  runGit(payload, args)

proc executeRefreshBare(payload: GitVcsPayload;
                        cwd, receiptPath: string): ActionResult {.gcsafe.} =
  ## RA-27 — clone-if-missing / fetch-if-present the RA-5 shared bare for
  ## ``remoteUrl`` at ``repoPath``. Scheduling this as an engine action (rather
  ## than the serial in-line loop it replaces) is safe because each unique URL
  ## maps to its OWN bare directory: the race the serial loop guarded against is
  ## per-bare, and distinct bares share no state. The caller deduplicates by
  ## URL, so two actions in the same graph never target the same directory;
  ## ``withCacheEntryVcsLock`` additionally serializes concurrent processes.
  ##
  ## Both arms go through ``shared_clones.prepareSharedBare`` -- the same
  ## preparation ``refreshSharedBare`` does. This action used to fetch with
  ## neither: no fetch refspec (so the "refresh" advanced no refs) and no
  ## borrower-safety config (so the fetch's automatic maintenance could
  ## expire objects that checkouts in other workspaces still borrow, and
  ## rewrite the commit-graph layers they chain onto). One preparation proc
  ## for every refresh path is what keeps the two from drifting apart again.
  ##
  ## With a pinned ``revision`` (``isPinnedRefresh``, the home-profile catalog
  ## fetch), the same refresh is bracketed by the pin: an existing bare is
  ## checked to be a clone of ``remoteUrl`` first and is never fetched into
  ## otherwise; a bare that already holds the commit is left alone with no
  ## network use (outcome ``present``); after the refresh, a commit still
  ## missing is fetched by id (``fetchPinById``), and one the remote does not
  ## serve fails the action. Federated-Catalog-Imports.md § Home profiles,
  ## "Fetching the pin"; Edge-Derived-Identities.md § 6.1.
  let bare = payload.repoPath
  let pinned = payload.isPinnedRefresh
  if pinned and not isCommitSha(payload.revision):
    return failed("refresh-bare-bad-pin", "the pinned revision " &
      payload.revision.escape() & " is not a full 40-hex commit id")
  var outcome = "fetched"
  var checkLeaves = false
  withCacheEntryVcsLock(bare,
      (block: return failed("refresh-bare-lock-failed", "could not lock shared bare: " & bare))):
    let existed = dirExists(bare / "objects") or dirExists(bare / ".git")
    if pinned and not existed and dirExists(bare):
      # Something that is not a clone sits at the clone's path. The clone arm
      # below removes the directory after a failed clone, which is right for
      # a half-made clone of its own and wrong for whatever this is: refuse
      # and leave it alone.
      return failed("refresh-bare-not-a-clone", "the path " & bare &
        " exists and is not a git repository; it is left alone. Move it " &
        "aside and re-run")
    if pinned and existed:
      let defect = pinOriginDefect(payload, bare)
      if defect.len > 0:
        return failed("refresh-bare-foreign-origin", defect)
    if pinned and existed and pinPresent(payload, bare):
      outcome = "present"
    elif existed:
      let prepared = prepareSharedBare(payload.binaryPath, bare)
      if prepared.len > 0:
        return failed("refresh-bare-prepare-failed", prepared)
      var res: tuple[exitCode: int; output: string]
      const MaxRefreshLockRetries = 5
      for attempt in 0 .. MaxRefreshLockRetries:
        res = runGit(payload, sharedBareFetchArgs(bare))
        if res.exitCode == 0 or attempt == MaxRefreshLockRetries or
            not isTransientGitLockContention(res.output):
          break
        sleep(25 * (attempt + 1))
      if res.exitCode != 0:
        return failed("refresh-bare-fetch-failed",
          "git fetch in shared bare failed (" & $res.exitCode & "): " &
            res.output.trimmed)
      checkLeaves = true
    else:
      let parent = bare.splitPath.head
      if parent.len > 0:
        try: createDir(parent)
        except OSError as e:
          return failed("refresh-bare-parent-failed",
            "could not create cache parent " & parent & ": " & e.msg)
      # The url is a manifest's or an import's: after `--end-of-options`
      # and never over `ext::` (``payloadArgvRefusal`` refused an option).
      let res = runGit(payload, @GitNoExtTransport &
        @["clone", "--bare", "--no-local", "--quiet", "--end-of-options",
          payload.remoteUrl, bare])
      if res.exitCode != 0:
        if dirExists(bare / "objects") or dirExists(bare / ".git"):
          let prepared = prepareSharedBare(payload.binaryPath, bare)
          if prepared.len > 0:
            return failed("refresh-bare-prepare-failed", prepared)
          var fetched: tuple[exitCode: int; output: string]
          const MaxRefreshLockRetries = 5
          for attempt in 0 .. MaxRefreshLockRetries:
            fetched = runGit(payload, sharedBareFetchArgs(bare))
            if fetched.exitCode == 0 or attempt == MaxRefreshLockRetries or
                not isTransientGitLockContention(fetched.output):
              break
            sleep(25 * (attempt + 1))
          if fetched.exitCode != 0:
            return failed("refresh-bare-fetch-failed",
              "git fetch in shared bare failed (" & $fetched.exitCode & "): " &
                fetched.output.trimmed)
          checkLeaves = true
        else:
          # Leave no half-populated bare behind so the next attempt re-clones.
          if dirExists(bare):
            try: removeDir(bare)
            except OSError: discard
          return failed("refresh-bare-clone-failed",
            "git clone --bare into shared cache failed (" & $res.exitCode & "): " &
              res.output.trimmed)
      else:
        let prepared = prepareSharedBare(payload.binaryPath, bare)
        if prepared.len > 0:
          return failed("refresh-bare-prepare-failed",
            "cloned the shared bare but " & prepared)
        outcome = "cloned"
    if pinned and outcome != "present" and not pinPresent(payload, bare):
      let byId = fetchPinById(payload, bare)
      if byId.exitCode == 0 and pinPresent(payload, bare):
        outcome &= "+pin-by-id"
      else:
        return failed("refresh-bare-commit-unserved",
          "the remote " & payload.remoteUrl & " did not serve commit " &
            payload.revision & " with its complete tree (a full refresh, " &
            "then an unfiltered fetch of that commit by id" &
            (if byId.exitCode != 0: ", which failed (" & $byId.exitCode &
               "): " & byId.output.trimmed
             else: ", which succeeded without bringing it") & ")")
  # Shared-Clone-Pool-Integrity §4.2: a refresh is what strands a rewritten
  # upstream's old commits, so the leaves of the payload's scope (the
  # caller's workspace) registered with this pool are checked right after it
  # (outside the bare lock so lock ordering remains strictly checkout ->
  # pool), and no leaf of another workspace is. The fetches that depend on
  # this action therefore run in leaves that have already been repaired. The
  # messages travel on stdout; ``repro sync`` prints them.
  var leafMessages: seq[string]
  if checkLeaves:
    leafMessages = messages(checkRegisteredLeaves(payload.binaryPath, bare,
      payload.leafScope))
  var receipt = RefreshBareReceiptHeader & "\n"
  receipt.add("kind\t" & WorkspaceVcsKind & "\n")
  receipt.add("operation\trefresh-bare\n")
  receipt.add("remote-url\t" & payload.remoteUrl & "\n")
  receipt.add("bare-path\t" & bare & "\n")
  if pinned:
    receipt.add("pinned-revision\t" & payload.revision & "\n")
  receipt.add("outcome\t" & outcome & "\n")
  receipt.add("git-version\t" & payload.identityVersion & "\n")
  writeReceipt(receiptPath, receipt)
  result = succeeded()
  if leafMessages.len > 0:
    result.stdout = leafMessages.join("\n") & "\n"

proc executeRemoteBranchProbe(payload: GitVcsPayload;
                              cwd, receiptPath: string): ActionResult =
  ## Read-only remote branch advertisement used by workspace-branch preflight.
  ## It is still represented as a non-cacheable VCS action so many independent
  ## network probes can share the bounded ``vcs/fetch`` pool. The disposable
  ## receipt gives the build engine its ordinary one-output contract; callers
  ## place it outside the source workspace and remove it after the probe pass.
  let branch = payload.branchName.strip()
  if branch.len == 0:
    return failed("remote-branch-probe-no-branch",
      "remote branch probe requires a branch name")
  var args: seq[string]
  var source: string
  if payload.repoPath.len > 0:
    source = absoluteRepoPath(payload, cwd)
    if not hasGitEntry(source):
      return failed("remote-branch-probe-source-missing",
        "remote branch probe source is not a git working tree: " & source)
    let remote =
      if payload.remoteName.len > 0: payload.remoteName
      else: "origin"
    args = @["-C", source, "ls-remote", "--heads", "--end-of-options", remote,
      branch]
  elif payload.remoteUrl.len > 0:
    source = payload.remoteUrl
    args = @GitNoExtTransport &
      @["ls-remote", "--heads", "--", payload.remoteUrl, branch]
  else:
    return failed("remote-branch-probe-no-source",
      "remote branch probe requires a checkout or remote URL")
  # ``runGitQuery``: ``advertised`` is "stdout was non-empty", and it is
  # written into a CACHEABLE receipt. A warning on stderr would record an
  # absent branch as advertised.
  let probe = runGitQuery(payload, args)
  if probe.exitCode != 0:
    return failed("remote-branch-probe-failed",
      "git ls-remote --heads failed for '" & source & "' (" &
        $probe.exitCode & "): " & probe.diagnostic)
  let advertised = probe.output.strip().len > 0
  var receipt = RemoteBranchProbeReceiptHeader & "\n"
  receipt.add("kind\t" & WorkspaceVcsKind & "\n")
  receipt.add("operation\tremote-branch-probe\n")
  receipt.add("source\t" & source & "\n")
  receipt.add("branch\t" & branch & "\n")
  receipt.add("advertised\t" & (if advertised: "true" else: "false") & "\n")
  writeReceipt(receiptPath, receipt)
  var answer = succeeded()
  answer.reason =
    if advertised: "remote-branch-present"
    else: "remote-branch-absent"
  answer.stderr = probe.output.trimmed
  answer

proc executeMergeFf(payload: GitVcsPayload;
                    cwd, receiptPath: string): ActionResult =
  ## RA-5c — fast-forward the working tree onto its tracked remote
  ## branch as an engine action (the checkout phase's counterpart to the
  ## network ``fetch``). The planner has already established that HEAD is
  ## an ancestor of ``<remote>/<branch>`` (so the merge is a strict
  ## fast-forward) and that the working tree is clean. ``merge --ff-only``
  ## is the safe primitive: it refuses (non-zero exit) rather than
  ## creating a merge commit if the relationship is not a pure
  ## fast-forward, so a planner/observer race degrades to a reported
  ## failure rather than a destructive merge. The remote-tracking ref is
  ## assumed current because the action depends on its sibling ``fetch``.
  let target = absoluteRepoPath(payload, cwd)
  if not hasGitEntry(target):
    return failed("merge-ff-target-missing",
      "merge-ff target is not a git working tree: " & target)
  let cleanRes = workingTreeIsClean(payload, target)
  if not cleanRes.ok:
    return failed("merge-ff-status-probe-failed", cleanRes.diagnostic)
  if not cleanRes.clean:
    # Defensive: the planner only emits a fast-forward for a clean tree,
    # but never merge into a dirty tree even if we are asked to.
    return failed("dirty",
      "git merge --ff-only refused: working tree is dirty at " & target)
  let ref0 = "refs/remotes/" & payload.remoteName & "/" & payload.branchName
  let res = atomicFastForward(target, ref0,
    proc(args: seq[string]; query: bool): FastForwardGitResult {.gcsafe.} =
      if query:
        let answer = runGitQuery(payload, args, exactStdout = true)
        (answer.exitCode, answer.output, answer.diagnostic)
      else:
        let answer = runGit(payload, args)
        (answer.exitCode, answer.output, answer.output))  # git-merged-text: a mutation; atomicFastForward parses only query answers
  if not res.ok:
    return failed((if res.refused: "merge-ff-refused" else: "merge-ff-failed"),
      res.diagnostic)
  # After the fast-forward the superproject's submodule gitlinks may point at
  # new commits. Bring already-checked-out submodules in line so the
  # superproject does not end up dirty with a stale ``M <submodule>`` gitlink
  # (which would, e.g., block ``repro branch``). Only touches submodules that
  # are already initialized (no ``--init``), so it never materializes a checkout
  # the operator did not ask for; a no-op when there are no submodules. Best
  # effort — a submodule-update failure must NOT fail the fast-forward itself
  # (the superproject IS fast-forwarded), mirroring how ``git pull`` treats
  # submodule recursion.
  #
  # A submodule that borrows from a partial shared pool, directly or through
  # a leaf of it, reads the new commit's trees through its alternates but can
  # fetch a blob the pool only promises only through a promisor remote of its
  # own. Without one git's checkout leaves those files out of the work tree
  # (Shared-Clone-Pool-Integrity §3.4, "Submodules"), so each populated
  # submodule gets the refetch chain first. Only pools under the host's
  # shared-clone cache are configured, as the detector only ever writes into
  # pools reprobuild owns; the cache root is resolved from this checkout's
  # path, as ``defaultCacheRoot`` resolves it for the workspace (the
  # payload does not carry it). Report mode: nothing in the work tree is
  # written here; restoring files an earlier checkout left out is the
  # detector's repair (sync, ``repro health --fix``).
  if fileExists(target / ".gitmodules"):
    # ``defaultCacheRoot`` reads the process environment through a closure,
    # which the effect system cannot prove GC-safe; it touches no GC'd global.
    var cacheRoot = ""
    {.cast(gcsafe).}:
      cacheRoot = defaultCacheRoot(target)
    discard checkSubmoduleLeaves(payload.binaryPath, target, lcmReport,
      cacheRoot)
    discard runGit(payload,
      ["-C", target, "submodule", "update", "--recursive"])
  let headRes = resolveHeadSha(payload, target)
  if not headRes.ok:
    return failed("merge-ff-head-probe-failed", headRes.diagnostic)
  let receipt = renderMergeFfReceipt(payload, headRes.sha)
  writeReceipt(receiptPath, receipt)
  succeeded()

proc executeForceReset(payload: GitVcsPayload;
                       cwd, receiptPath: string): ActionResult =
  ## RA-16 ``--force-sync`` — OVERWRITE a divergent / dirty / locally
  ## mangled checkout so it matches the manifest-locked revision exactly.
  ## This is the explicit-opt-in destructive arm the normal sync planner
  ## never reaches: a normal sync report-only-SKIPS a divergent or dirty
  ## tree; only the force path resets it.
  ##
  ## The reset is deliberately thorough so the tree ends byte-identical to
  ## a fresh checkout at the locked SHA: ``git reset --hard <revision>``
  ## moves HEAD and the index, and ``git clean -ffdx`` removes any
  ## untracked / ignored leftovers (a half-applied merge, stray build
  ## output, a manually-dropped file). ``revision`` is the concrete locked
  ## SHA (or a ref) the caller resolved; it must already be present in the
  ## object store (the fetch phase / shared bare guarantees this for a
  ## divergent tree, since the locked commit is reachable).
  let target = absoluteRepoPath(payload, cwd)
  # `git clean -ffdx` is a recursive delete, and it is bounded by the repo's
  # tree — which is only a bound at all while that tree is the repo's OWN.
  # Given `repoPath = "."` the line above computes the WORKSPACE ROOT, and
  # then `clean -ffdx` removes every untracked and ignored entry under it:
  # `projects/`, `repos/`, `.repro/`, and — because a sibling checkout is
  # just an untracked directory from the root repo's point of view — EVERY
  # OTHER REPO'S WORKING TREE IN THE WORKSPACE. Measured, not argued: a
  # `repro sync --force-sync --force` against a workspace whose root repo is
  # declared at `.` deleted the workspace's manifests and a second repo's
  # entire checkout.
  #
  # `.` reaches here legitimately — it is how a workspace declares its root
  # repo, and `declaredCheckoutPathRejection` admits it at the schema
  # boundary on purpose — so the verdict below is the only thing in the way,
  # exactly as it is for `removeCloneTargetSafely` two hundred lines up.
  #
  # WHAT TO DO ABOUT IT IS NOT "REFUSE". The two halves of a force-reset are
  # not equally dangerous, and only one of them is out of bounds:
  #
  #   * `git reset --hard <sha>` is bounded by git's TRACKED set. On the
  #     workspace root that is the root repo's own files and nothing else —
  #     a sibling checkout, `.repro/` and the manifests are untracked from
  #     the root repo's point of view, so the reset cannot reach them. This
  #     half is exactly as safe on the root repo as on any other.
  #   * `git clean -ffdx` is bounded by the DIRECTORY, which on the root repo
  #     is the whole workspace. This half, and only this half, is the hazard.
  #
  # So the root repo gets the reset and not the clean, and the run says so.
  # An `-e <pattern>` exclusion list was considered and rejected: the sync
  # planner holds the declared checkout paths of the project being synced,
  # NOT of every project in the workspace, so an exclusion list built from it
  # would still delete a currently-disabled project's checkouts — a guard
  # that exists and does not hold, which is the failure mode this whole
  # change is about. Skipping the clean has no such edge: it deletes nothing.
  #
  # A target that CONTAINS the workspace root is different in kind and is
  # refused: unlike the root case there is no half of the operation that is in
  # bounds, since `reset --hard` would be reverting a repo the workspace lives
  # inside. A merely DISJOINT target — a sibling — is NOT refused: it is the
  # develop plane's documented default placement (see
  # `containmentInWorkspaceRoot`), and refusing it broke `repro develop --all`
  # for every node locked at `path = "../name"`.
  #
  # W8-R1: this is the SECOND of the two sites in this file that ask the
  # shared question, and it now gets the same RESOLVED answer as the first —
  # a `../sib` that is a junction onto the workspace comes back
  # `cmIsWorkspaceRoot` rather than `cmDisjoint`, so the `clean -ffdx` that
  # would have taken the whole workspace is skipped and the row says so.
  let contained = containmentInWorkspaceRoot(target, cwd, "force-reset")
  if contained.verdict in {cmContainsWorkspaceRoot, cmUnresolvable}:
    return failed("force-reset-target-not-contained",
      "refusing to force-reset: " & contained.fact &
      ", and `git reset --hard` + `git clean -ffdx` there would overwrite " &
      "and delete the workspace from the outside. Nothing was changed. " &
      "Remedy: fix the declared checkout path for this repo — it may name a " &
      "directory beneath the workspace root or a sibling of it, never an " &
      "ancestor — then re-run `repro sync --force-sync`.")
  let targetIsWorkspaceRoot = contained.verdict == cmIsWorkspaceRoot
  # The verdict above is about where the target RESOLVES. A target that is a
  # link, or is reached through one, was refused before this executor ran
  # (`checkoutLinkRefusal`, asked by `executeWorkspaceVcsAction`): through a
  # committed `vendor -> ../elsewhere`, `reset --hard` and `clean -ffdx`
  # overwrote and deleted a checkout outside the workspace, untracked files
  # included.
  if not hasGitEntry(target):
    return failed("force-reset-target-missing",
      "force-reset target is not a git working tree: " & target)
  if payload.revision.len == 0:
    return failed("force-reset-no-revision",
      "force-reset requires a target revision to reset onto")
  let resetRes = runGit(payload,
    ["-C", target, "reset", "--hard", payload.revision])
  if resetRes.exitCode != 0:
    return failed("force-reset-failed",
      "git reset --hard " & payload.revision & " exited " &
        $resetRes.exitCode & ": " & resetRes.output.trimmed)
  # Remove untracked and ignored leftovers so the overwrite is complete —
  # unless the "repo's tree" is the whole workspace, in which case those
  # leftovers are the other repos. See the reasoning above the containment
  # verdict.
  var notice = ""
  if targetIsWorkspaceRoot:
    notice = "force-reset of the workspace root repo reset its TRACKED " &
      "files to " & payload.revision & " but did NOT run `git clean -ffdx`: " &
      "the target is the workspace root (" & contained.root & "), where " &
      "every sibling checkout, `.repro/` and the workspace manifests are " &
      "untracked, and the clean would have deleted all of them. Untracked " &
      "and ignored files were left in place. Remedy: list what the clean " &
      "would have taken with `git -C " & remedyPathWord(contained.root) &
      " clean -ndx` and remove only what you mean to."
  else:
    # A checkout nested inside this tree (repo B at `app/tools/` under repo A
    # at `app/`, which ignores `tools/`) is an untracked directory to A's
    # `git clean`, and the doubled `-f` is what lets git remove a nested
    # repository: B's uncommitted files and unpushed commits would go with
    # it. Each nested checkout is excluded by an anchored `-e` pattern, which
    # `-x` still honours (https://git-scm.com/docs/git-clean#Documentation/git-clean.txt--x),
    # so the clean never reaches it (CLI/sync.md, `--force-sync`;
    # CLI/workspace.md § "`repro workspace disable`", "A deleted tree never
    # takes a nested checkout with it"). The list is read from the disk,
    # not from the manifests, for the reason the rejected exclusion list
    # above was rejected: the planner does not know every checkout that
    # nests here.
    let nested = nestedCheckoutsWithin(payload.binaryPath, target)
    var cleanArgs = @["-C", target, "clean", "-ffdx"]
    for rel in nested:
      cleanArgs.add("-e")
      cleanArgs.add(gitCleanExcludePattern(rel))
    if nested.len > 0:
      notice = "force-reset of " & target & " kept " & $nested.len &
        " checkout(s) nested inside it, which `git clean -ffdx` would " &
        "have deleted: " & nested.join(", ") & ". They were not reset."
    let cleanRes = runGit(payload, cleanArgs)
    if cleanRes.exitCode != 0:
      return failed("force-reset-clean-failed",
        "git clean -ffdx exited " & $cleanRes.exitCode & ": " &
          cleanRes.output.trimmed)
  let headRes = resolveHeadSha(payload, target)
  if not headRes.ok:
    return failed("force-reset-head-probe-failed", headRes.diagnostic)
  let receipt = renderForceResetReceipt(payload, headRes.sha)
  writeReceipt(receiptPath, receipt)
  if notice.len > 0:
    # A SUCCESS that did less than the verb's name promises has to say so on
    # the row the operator reads, not only in a log. `reason` marks the row as
    # carrying a notice; `stderr` is the human-facing text, the same pairing
    # `failed` uses.
    var partial = succeeded()
    partial.reason =
      if targetIsWorkspaceRoot: "force-reset-workspace-root-clean-skipped"
      else: "force-reset-nested-checkouts-kept"
    partial.stderr = notice
    return partial
  succeeded()

proc executeForcePushRebase(payload: GitVcsPayload;
                            cwd, receiptPath: string): ActionResult =
  ## Replay the commits the operator still OWNS on top of the new remote
  ## tip: the ones whose change is not already present upstream.
  let target = absoluteRepoPath(payload, cwd)
  if not hasGitEntry(target):
    return failed("force-push-rebase-target-missing",
      "force-push-rebase target is not a git working tree: " & target)

  let cleanRes = workingTreeIsClean(payload, target)
  if not cleanRes.ok:
    return failed("force-push-rebase-status-probe-failed", cleanRes.diagnostic)
  if not cleanRes.clean:
    return failed("dirty",
      "git force-push-rebase refused: working tree is dirty at " & target)

  let rName = if payload.remoteName.len > 0: payload.remoteName else: "origin"
  let remoteRef = "refs/remotes/" & rName & "/" & payload.branchName

  # 1. Select WHICH commits to replay, comparing against the new upstream by
  #    PATCH ID rather than by SHA.
  #
  #    This used to be ``git log --reverse <baseSha>..HEAD`` — every commit in
  #    the range, replayed unconditionally. After a real rewrite that set is
  #    both wrong and doomed. A rewrite reshapes history (filter-repo, squash,
  #    re-root) and RE-LANDS most of the local work upstream under new SHAs, so
  #    the range is dominated by commits whose change is ALREADY on the new
  #    tip. ``git cherry-pick`` of such a commit produces an empty commit and
  #    exits non-zero ("The previous cherry-pick is now empty"), which the loop
  #    below turns into an abort — so the recovery died on its FIRST commit and
  #    never reached the work the operator actually still owns. Measured on the
  #    workspace this was diagnosed in: ``codetracer-cairo-recorder`` was 210
  #    commits "ahead" of its rewritten remote and exactly 3 of them were
  #    patch-id-unique.
  #
  #    ``git cherry <upstream> <head> [<limit>]`` answers precisely that
  #    question, and is the same patch-id equivalence ``git rebase`` applies
  #    natively when it drops commits that already landed. ``+`` marks a commit
  #    with no equivalent upstream (replay it); ``-`` marks one that is already
  #    there (skip it). Output is oldest-first, which is the order a replay
  #    needs. Merges are excluded by ``git cherry`` itself — a merge cannot be
  #    cherry-picked without ``-m`` anyway, so the old range only ever carried
  #    them as a guaranteed failure.
  #
  #    ``baseSha`` is now an OPTIONAL limit rather than a precondition. It
  #    narrows the walk when a superseded base was recorded; without one the
  #    comparison runs over the whole of HEAD, which is the only thing that can
  #    be asked of a checkout whose history is disjoint from its remote — there
  #    is no shared base to name. Patch-id equivalence, not the range bound, is
  #    what keeps the replay set correct.
  var cherryArgs = @["-C", target, "cherry", remoteRef, "HEAD"]
  if payload.baseSha.len > 0:
    cherryArgs.add(payload.baseSha)
  # ``runGitQuery``, not ``runGit``: this output is PARSED line by line below,
  # and ``runGit`` hands back stdout and stderr MERGED. One benign diagnostic
  # on stderr — `warning: unable to rmdir`, a detached-HEAD advice — would be
  # read here as a `+ <sha>` line and replayed as a commit. Any git invocation
  # whose result is parsed rather than shown belongs on the split-stream API.
  let listRes = runGitQuery(payload, cherryArgs)
  if listRes.exitCode != 0:
    return failed("force-push-rebase-log-failed",
      "git cherry " & remoteRef & " HEAD" &
        (if payload.baseSha.len > 0: " " & payload.baseSha else: "") &
        " failed to select the commits to replay: " & listRes.diagnostic)

  var commitsToCherryPick: seq[string]
  var alreadyUpstream = 0
  for rawLine in listRes.output.strip().splitLines():
    let line = rawLine.strip()
    if line.len < 2: continue
    if line[0] == '-':
      inc alreadyUpstream
      continue
    if line[0] != '+': continue
    let sha = line[1 .. ^1].strip()
    if sha.len > 0:
      commitsToCherryPick.add(sha)

  # 2. Record the pre-rewrite tip under a REF before moving the branch.
  #
  #    Step 3 below is a ``git reset --hard``, after which the history this
  #    checkout was on is reachable from nothing but the reflog — and a
  #    reflog entry is a 90-day expiry candidate, not a record. On the
  #    workspace this was diagnosed in, twelve branches were moved onto a
  #    rewritten remote and every superseded tip was left in exactly that
  #    state. Nothing was lost only because the rewrite happened to be
  #    patch-equivalent; the tool could not know that, and for an operator
  #    with genuine local commits the difference between "recoverable" and
  #    "gone" is this ref.
  #
  #    The name embeds the superseded SHA, so a second run cannot clobber the
  #    first run's backup, and re-running after a successful rebase is a
  #    no-op rather than a fresh "backup" of the already-rewritten state.
  #    ``refs/repro/...`` is outside ``refs/heads`` and ``refs/remotes``, so
  #    it is invisible to branch listing, to ``git cherry``, and to the
  #    planner's own ``HEAD --not --remotes`` probe: it keeps the objects
  #    alive without changing any classification.
  let preRewriteHead = resolveHeadSha(payload, target)
  if not preRewriteHead.ok:
    return failed("force-push-rebase-head-probe-failed",
      "refusing to rewrite '" & target & "': could not resolve the " &
      "pre-rewrite HEAD to back it up (" & preRewriteHead.diagnostic & ")")
  # ``branchName`` is non-empty by construction (the planner only schedules
  # this for a branch that HAS a remote counterpart), but an empty component
  # would make ``git update-ref`` reject the name and turn a missing input
  # into an unexplained refusal — so name the detached case explicitly.
  let backupSeg = if payload.branchName.len > 0: payload.branchName
                  else: "detached"
  let backupRef = "refs/repro/pre-rewrite/" & backupSeg & "/" &
    preRewriteHead.sha
  let backupRes = runGit(payload,
    ["-C", target, "update-ref", backupRef, preRewriteHead.sha])
  if backupRes.exitCode != 0:
    # Refuse rather than proceed. The backup is the only thing that makes
    # this action recoverable, so an unrecoverable rewrite is not a
    # degraded success — it is the thing we declined to do.
    return failed("force-push-rebase-backup-failed",
      "refusing to rewrite '" & target & "': could not record the " &
      "pre-rewrite tip " & preRewriteHead.sha & " at " & backupRef & " (" &
      backupRes.output.trimmed & ")")

  # 3. Reset the branch to the remote tracking tip
  let resetRes = runGit(payload,
    ["-C", target, "reset", "--hard", remoteRef])
  if resetRes.exitCode != 0:
    return failed("force-push-rebase-reset-failed",
      "git reset --hard " & remoteRef & " failed: " & resetRes.output.trimmed)

  # 4. Cherry-pick each of the still-unique local commits, oldest first.
  for rawCommit in commitsToCherryPick:
    let commit = rawCommit.strip()
    if commit.len == 0: continue
    let cpRes = runGit(payload, ["-C", target, "cherry-pick", commit])
    if cpRes.exitCode != 0:
      discard runGit(payload, ["-C", target, "cherry-pick", "--abort"])
      # PUT THE CHECKOUT BACK. The reset in step 3 already happened, so
      # without this the branch is left sitting on the remote tip with the
      # operator's commits dropped — a FAILED action that nonetheless
      # performed the destructive half and threw away the work it was
      # invoked to preserve. A conflicting replay is a judgment call only a
      # human can make, and they can only make it on the history they had.
      let restoreRes = runGit(payload,
        ["-C", target, "reset", "--hard", preRewriteHead.sha])
      let restoreNote =
        if restoreRes.exitCode == 0:
          "; the checkout was restored to its pre-rewrite tip " &
            preRewriteHead.sha & " and is UNCHANGED"
        else:
          "; the checkout could NOT be restored automatically (" &
            restoreRes.output.trimmed & ") — recover it with `git -C " &
            remedyPathWord(target) & " reset --hard " &
            quoteShellPosix(backupRef) & "`"
      return failed("cherry-pick-failed",
        "git cherry-pick " & commit & " failed: " & cpRes.output.trimmed &
          " (replaying " & $commitsToCherryPick.len &
          " commit(s) whose change is not yet on " & remoteRef & "; " &
          $alreadyUpstream & " already-landed commit(s) were skipped)" &
          restoreNote)

  let headRes = resolveHeadSha(payload, target)
  if not headRes.ok:
    return failed("force-push-rebase-head-probe-failed", headRes.diagnostic)
  let receipt = renderForcePushRebaseReceipt(payload, headRes.sha,
    preRewriteHead.sha, backupRef)
  writeReceipt(receiptPath, receipt)
  # A SUCCESS that moved the branch onto a different history says so on the
  # row the operator reads, and names the ref that makes it reversible —
  # the same `reason`/`stderr` pairing `executeForceReset` uses for its
  # partial overwrite.
  var done = succeeded()
  done.reason = "force-push-rebase-rewrote-branch"
  done.stderr = "rewrote '" & payload.repoPath & "' onto " & remoteRef &
    ", replaying " & $commitsToCherryPick.len & " local commit(s) (" &
    $alreadyUpstream & " already upstream); the pre-rewrite tip " &
    preRewriteHead.sha & " is kept at " & backupRef &
    " (recover with `git -C " & remedyPathWord(payload.repoPath) &
    " reset --hard " & quoteShellPosix(backupRef) & "`)"
  done

type
  WorkspaceVcsSubExecutor* = proc(action: BuildAction): ActionResult {.gcsafe.}
    ## Callback shape used by sibling VCS backends (currently
    ## ``hg_actions``) to plug a per-VCS executor into the single
    ## ``bakWorkspaceVcs`` dispatcher this module owns.
    ##
    ## The dispatcher peeks at the first line of ``action.builtinText``;
    ## if it matches ``PayloadVersion`` the action runs through git's
    ## ``executeClone`` / ``executeFetch`` / ``executeSwitch`` arms, and
    ## otherwise it is forwarded to whichever sub-executor was
    ## registered for that magic. The engine sees exactly one
    ## ``WorkspaceVcsExecutor`` (the multiplexer below), so the M2
    ## engine seam survives unchanged into M3.

# Process-global (NOT {.threadvar.}). The sub-executor is registered once
# at module-init time on the main thread by ``hg_actions`` and read from
# whichever build-engine worker thread happens to dispatch a hg-flavored
# ``bakWorkspaceVcs`` action. A threadvar would leave every worker thread
# with the default (nil) and silently fail every hg action with
# "no registered VCS sub-executor". The single-writer / many-reader access
# pattern is sound without explicit synchronisation: ``installGitVcsExecutor``
# only runs at module init, before the engine has spawned any workers,
# so the publication is naturally ordered with respect to every later
# read inside ``executeWorkspaceVcsAction``.
var hgSubExecutor: WorkspaceVcsSubExecutor
var hgSubMagic: string

proc registerHgSubExecutor*(magic: string; executor: WorkspaceVcsSubExecutor) =
  ## Install a sub-executor for hg actions. ``magic`` is the first line
  ## the dispatcher will match against (parallel to git's
  ## ``PayloadVersion``). Called by ``hg_actions`` at module-init time;
  ## tests can re-install after ``clearWorkspaceVcsExecutor`` /
  ## ``clearHgSubExecutor``.
  hgSubMagic = magic
  hgSubExecutor = executor

proc clearHgSubExecutor*() =
  hgSubMagic = ""
  hgSubExecutor = nil

proc currentHgSubExecutor(): tuple[executor: WorkspaceVcsSubExecutor;
                                   magic: string] {.gcsafe.} =
  ## Single-point gcsafe read of the module-global sub-executor. The
  ## ``cast(gcsafe)`` is sound because writes only happen at module-init
  ## time on the main thread (see the comment by the var declarations);
  ## the build engine's worker threads only ever read.
  {.cast(gcsafe).}:
    result = (executor: hgSubExecutor, magic: hgSubMagic)

proc payloadMagicLine(text: string): string =
  ## Cheap discriminator: return the first non-empty line of the
  ## encoded payload. We deliberately avoid running the full
  ## ``decodePayload`` parser here — git's parser raises on any line
  ## that is not in the git schema, which would mask a perfectly valid
  ## hg payload as a "decode error".
  let nl = text.find('\n')
  if nl < 0: text else: text[0 ..< nl]

proc payloadArgvRefusal(payload: GitVcsPayload): string =
  ## Why ``payload`` carries a value git would read as an option, or "".
  ##
  ## Every field below reaches git argv in some arm, and every one of them can
  ## come from committed content: `repro develop --all` clones a `repro.lock`
  ## url at its revision, `repro ws sync` / `ws pull` / `workspace init` clone
  ## and fetch the manifests' urls, remotes and branches. A url that begins
  ## with `-` is an option to `git clone` (`--upload-pack=<cmd>` runs a
  ## command once a second positional is present), and a revision, branch or
  ## remote name that does is one to `fetch`, `switch`, `checkout`, `reset`
  ## and `ls-remote`. None of them has a valid value that begins with `-`, so
  ## such a payload is refused before any git runs, whichever caller built it.
  for (field, value) in [("url", payload.remoteUrl),
                         ("remote name", payload.remoteName),
                         ("branch", payload.branchName),
                         ("revision", payload.revision),
                         ("base revision", payload.baseSha)]:
    if gitOptionShaped(value):
      return "REFUSED: the " & field & " " & argvValueShown(value) &
        " begins with '-', so git would read it as an option rather than " &
        "as a " & field & "; it comes from a lock or a workspace manifest, " &
        "which a commit can carry. Correct the lock or manifest that " &
        "records it (or revert the commit that introduced it); nothing was " &
        "run"
  ""

proc executeWorkspaceVcsAction(action: BuildAction): ActionResult {.gcsafe.} =
  ## Single dispatcher that the engine sees as the registered
  ## ``WorkspaceVcsExecutor``. The dispatcher reads the magic at the
  ## head of the payload and routes to git's own per-op arms or to the
  ## hg sub-executor registered via ``registerHgSubExecutor``. M2's
  ## engine seam is unchanged; the multiplexing happens here, inside
  ## the VCS library, where both VCSes are visible.
  let magic = payloadMagicLine(action.builtinText)
  if magic != PayloadVersion:
    let sub = currentHgSubExecutor()
    if sub.executor.isNil or magic != sub.magic:
      return failed("payload-decode-failed",
        "bakWorkspaceVcs payload magic " & magic &
          " is not handled by any registered VCS sub-executor" &
          " (expected " & PayloadVersion &
          (if sub.magic.len > 0: " or " & sub.magic else: "") & ")")
    var subResult = sub.executor(action)
    subResult.id = action.id
    return subResult
  var payload: GitVcsPayload
  try:
    payload = payloadFromAction(action)
  except CatchableError as err:
    return failed("payload-decode-failed", err.msg)
  if action.outputs.len != 1:
    return failed("missing-receipt-output",
      "bakWorkspaceVcs action must declare exactly one output (the receipt)")
  let receiptRel = action.outputs[0]
  let receiptPath =
    if receiptRel.isAbsolute or action.cwd.len == 0: receiptRel
    else: action.cwd / receiptRel
  let unsafe = payloadArgvRefusal(payload)
  if unsafe.len > 0:
    result = failed("argv-value-refused", unsafe)
    result.id = action.id
    return
  # NEVER THROUGH A LINK (`checkoutLinkRefusal`), asked once, here, for every
  # op that writes to the checkout at the payload's path, so that no executor
  # can be added without it. A plain `repro sync` fast-forwarded, and
  # `--force-sync` reset and cleaned, a checkout outside the workspace through
  # a committed `vendor -> ../elsewhere`. A clone does not refuse a link AT
  # its target, which its cleanup removes rather than follows; it refuses one
  # on the way, through which it would create the checkout outside.
  #
  # Not asked of a fetch: it writes objects and remote-tracking refs into the
  # repository's git directory and never touches its work tree, index,
  # branches or untracked files, so nothing in that checkout can be lost, and
  # the update that would follow it is refused here. A refused fetch would
  # also read as an unreachable remote (`fetch_failed`), whose remedy is the
  # wrong one. A bare-cache refresh and a remote probe write to no checkout.
  let writes: tuple[doing, rerun: string; linkAtTarget: bool] =
    case payload.op
    of gvoClone: ("cloning into", "the command", false)
    of gvoSwitch: ("switching the branch of", "the command", true)
    of gvoBranchCreate: ("creating a branch in", "the command", true)
    of gvoMergeFf: ("fast-forwarding", "the command", true)
    of gvoForceReset:
      ("force-resetting", "`repro sync --force-sync`", true)
    of gvoForcePushRebase: ("rebasing", "the command", true)
    of gvoForkBranch: ("checking out a branch in", "the command", true)
    of gvoFetch, gvoRefreshBare, gvoRemoteBranchProbe: ("", "", false)
  if writes.doing.len > 0:
    let target = absoluteRepoPath(payload, action.cwd)
    let why = checkoutLinkRefusal(target, action.cwd, writes.linkAtTarget)
    if why.len > 0:
      result = failed(CheckoutThroughLinkReason, checkoutLinkRefusalMessage(
        writes.doing, target, why, writes.rerun))
      result.id = action.id
      return
  case payload.op
  of gvoClone: result = executeClone(payload, action.cwd, receiptPath)
  of gvoFetch: result = executeFetch(payload, action.cwd, receiptPath)
  of gvoSwitch: result = executeSwitch(payload, action.cwd, receiptPath)
  of gvoBranchCreate:
    result = executeBranchCreate(payload, action.cwd, receiptPath)
  of gvoMergeFf:
    result = executeMergeFf(payload, action.cwd, receiptPath)
  of gvoForceReset:
    result = executeForceReset(payload, action.cwd, receiptPath)
  of gvoForcePushRebase:
    result = executeForcePushRebase(payload, action.cwd, receiptPath)
  of gvoForkBranch:
    result = executeForkBranch(payload, action.cwd, receiptPath)
  of gvoRefreshBare:
    result = executeRefreshBare(payload, action.cwd, receiptPath)
  of gvoRemoteBranchProbe:
    result = executeRemoteBranchProbe(payload, action.cwd, receiptPath)
  result.id = action.id
  # ``executeBuiltinAction`` wraps the returned ``ActionResult`` and
  # re-sets ``dependencyPolicyKind`` from the action's declared
  # dependency policy, so we deliberately leave that field at its
  # default zero value here.

proc installGitVcsExecutor*() =
  ## Explicit entry point so tests that need a fresh executor binding
  ## can re-install it (e.g. after ``clearWorkspaceVcsExecutor``).
  registerWorkspaceVcsExecutor(executeWorkspaceVcsAction)

# Install the executor at module init time so any caller that simply
# imports ``git_actions`` and constructs an action via the helpers
# below gets a working dispatch automatically.
installGitVcsExecutor()

proc buildPayload(identity: GitToolIdentity; op: GitVcsOp;
                  remoteUrl, remoteName, branchName, revision,
                  repoPath, receiptPath: string;
                  referencePath = "";
                  cloneFilter = ""; depth = 0; singleBranch = false;
                  baseSha = ""): GitVcsPayload =
  GitVcsPayload(
    op: op,
    remoteUrl: remoteUrl,
    remoteName: remoteName,
    branchName: branchName,
    revision: revision,
    repoPath: repoPath,
    receiptPath: receiptPath,
    identityDigestHex: identity.digestHex(),
    identityVersion: identity.version,
    binaryPath: identity.binaryPath,
    referencePath: referencePath,
    cloneFilter: cloneFilter,
    depth: depth,
    singleBranch: singleBranch,
    baseSha: baseSha)

proc gitCloneAction*(id: string; identity: GitToolIdentity;
                     remoteUrl, repoPath, receiptPath: string;
                     revision = ""; cwd = ""; deps: openArray[string] = [];
                     cacheable = false; referencePath = "";
                     cloneFilter = ""; depth = 0;
                     singleBranch = false): BuildAction =
  ## Construct a clone action. The receipt path is the action's declared
  ## output. ``revision``, when non-empty, is passed as ``--branch`` to
  ## ``git clone``.
  ##
  ## ``cacheable`` defaults to ``false`` (like ``gitSwitchAction``): the
  ## clone's EFFECT is the working tree at ``repoPath``, which is not a
  ## declared output and which the action cache does not hold. A cache hit
  ## restores only the receipt, so a clone served from the cache after the
  ## checkout was deleted would report success while no checkout exists,
  ## and a re-run of a workspace verb would not recreate the deleted
  ## checkout. Every caller schedules a clone only for a checkout that is
  ## missing, so caching never saves real work: a completed repo is skipped
  ## before any action is built. ``cacheable = true`` remains available for
  ## a caller that only needs the receipt.
  ##
  ## The action fingerprint folds the ``GitToolIdentity.digest`` so
  ## two workspaces resolving to different git binaries cannot share
  ## a cache entry (per M2 design rule 2).
  ##
  ## RA-5 — ``referencePath``, when set, names the shared bare clone to
  ## pass as ``git clone --reference`` so the clone reads objects from
  ## the shared pool instead of re-downloading them. It is deliberately
  ## OMITTED from the fingerprint (see ``fingerprintPayload``) so a
  ## cold-cache clone and a warm-cache clone share the same receipt and
  ## produce a byte-identical resolved tree (transparency).
  ##
  ## RA-14 — ``cloneFilter`` (``--filter=blob:none``/``tree:0``),
  ## ``depth`` (``--depth``), and ``singleBranch`` (``--single-branch``)
  ## are the network-economy accelerators. Like ``referencePath`` they
  ## are OMITTED from the fingerprint so a partial/shallow/narrow clone
  ## and a full clone of the same pin share one receipt and resolve to a
  ## byte-identical working tree.
  let payload = buildPayload(identity, gvoClone, remoteUrl, "", "",
    revision, repoPath, receiptPath, referencePath = referencePath,
    cloneFilter = cloneFilter, depth = depth, singleBranch = singleBranch)
  result = builtinAction(bakWorkspaceVcs, id, cwd = cwd,
    deps = deps, outputs = @[receiptPath], cacheable = cacheable,
    weakFingerprint = actionFingerprint(payload),
    # Named-Lock-Files §7.2. A workspace VCS operation materialises a
    # CHECKOUT, and `Workspace-Manifests.md` §"Mode-agnostic" is explicit
    # that develop-vs-store-installed "is never recorded in the lock" — so
    # no solved package instance governs this edge. See
    # `lockIdentityOutsideSolvedGraph`.
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    text = encodePayload(payload))

proc gitFetchAction*(id: string; identity: GitToolIdentity;
                     remoteName, repoPath, receiptPath: string;
                     cwd = ""; deps: openArray[string] = [];
                     cacheable = true;
                     cloneFilter = ""; depth = 0;
                     branchName = ""): BuildAction =
  ## Construct a cacheable fetch action. The fingerprint includes the
  ## ``repoPath`` because a fetch is a working-tree-local operation:
  ## two workspaces with the same remote name but different working
  ## trees must NOT share a cache entry.
  ##
  ## ``branchName``, when set, scopes the fetch to that one branch: it fetches
  ## ``+refs/heads/<branchName>:refs/remotes/<remoteName>/<branchName>``
  ## explicitly instead of the checkout's configured refspecs, and a remote
  ## that has no such branch is not a failure (the remote-tracking ref is
  ## simply not refreshed). A caller that refreshes one known branch -- a
  ## branch role's, or a switch target's -- passes it, so a narrow or stale
  ## ``remote.<name>.fetch`` in the checkout cannot fail the refresh
  ## (CLI/branch.md §"Fetching"). It is part of the fingerprint: a
  ## branch-scoped fetch and a whole-remote fetch refresh different refs.
  ##
  ## RA-14 — ``cloneFilter``/``depth`` carry the partial/shallow knobs
  ## onto the fetch (``--filter``/``--depth``) for develop-mode
  ## deepen-on-demand. They are excluded from the fingerprint (they do
  ## not change the resolved tree).
  let payload = buildPayload(identity, gvoFetch, "", remoteName, branchName,
    "", repoPath, receiptPath, cloneFilter = cloneFilter, depth = depth)
  result = builtinAction(bakWorkspaceVcs, id, cwd = cwd,
    deps = deps, outputs = @[receiptPath], cacheable = cacheable,
    weakFingerprint = actionFingerprint(payload),
    # Named-Lock-Files §7.2. A workspace VCS operation materialises a
    # CHECKOUT, and `Workspace-Manifests.md` §"Mode-agnostic" is explicit
    # that develop-vs-store-installed "is never recorded in the lock" — so
    # no solved package instance governs this edge. See
    # `lockIdentityOutsideSolvedGraph`.
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    text = encodePayload(payload))

proc gitSwitchAction*(id: string; identity: GitToolIdentity;
                      branchName, repoPath, receiptPath: string;
                      cwd = ""; deps: openArray[string] = [];
                      cacheable = false;
                      trackRemote = ""): BuildAction =
  ## Construct a switch action. The executor refuses on a dirty working
  ## tree and surfaces ``reason = "dirty"`` via the ``ActionResult`` (per
  ## M2 design rule 4).
  ##
  ## ``cacheable`` defaults to ``false`` (like ``gitMergeFfAction`` and
  ## ``gitForceResetAction``): ``git switch`` mutates a working tree whose
  ## precondition — the LIVE current HEAD — is observed at run time, not a
  ## deterministic function of the declared inputs (branch + repo). Caching
  ## its receipt is unsound: once a switch to branch ``B`` succeeded, a
  ## later switch to ``B`` from a DIFFERENT branch would be served as a
  ## cache hit and skip the actual ``git switch``, so ``repro switch``
  ## would report ``switched`` while HEAD never moved. ``git switch`` is
  ## idempotent (already-on-branch is a safe no-op), so always executing is
  ## both correct and cheap.
  ##
  ## ``trackRemote``, when set, is the remote whose
  ## ``refs/remotes/<trackRemote>/<branchName>`` a MISSING local branch is
  ## created from, with that remote's branch recorded as its upstream. It is
  ## explicit, so it does not depend on the checkout's configured fetch
  ## refspecs the way ``git switch``'s own remote-branch guess does.
  let payload = buildPayload(identity, gvoSwitch, "", trackRemote, branchName,
    "", repoPath, receiptPath)
  result = builtinAction(bakWorkspaceVcs, id, cwd = cwd,
    deps = deps, outputs = @[receiptPath], cacheable = cacheable,
    weakFingerprint = actionFingerprint(payload),
    # Named-Lock-Files §7.2. A workspace VCS operation materialises a
    # CHECKOUT, and `Workspace-Manifests.md` §"Mode-agnostic" is explicit
    # that develop-vs-store-installed "is never recorded in the lock" — so
    # no solved package instance governs this edge. See
    # `lockIdentityOutsideSolvedGraph`.
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    text = encodePayload(payload))

proc gitBranchCreate*(id: string; identity: GitToolIdentity;
                     branchName, repoPath, receiptPath: string;
                     cwd = ""; deps: openArray[string] = [];
                     cacheable = true): BuildAction =
  ## Construct a cacheable branch-create action used by M14
  ## (``repro branch <name>``). The executor invokes
  ## ``git branch <name> <HEAD-sha>`` in the named working tree —
  ## the branch is created from the current HEAD and the working tree
  ## is NOT switched to it (M15 ``repro switch`` is the switching
  ## form). Idempotent: a pre-existing branch by the same name at
  ## the same HEAD short-circuits to ``outcome = already-at-head``
  ## in the receipt; a branch by that name at a different SHA fails
  ## with ``reason = "branch-collision"``.
  let payload = buildPayload(identity, gvoBranchCreate, "", "", branchName,
    "", repoPath, receiptPath)
  result = builtinAction(bakWorkspaceVcs, id, cwd = cwd,
    deps = deps, outputs = @[receiptPath], cacheable = cacheable,
    weakFingerprint = actionFingerprint(payload),
    # Named-Lock-Files §7.2. A workspace VCS operation materialises a
    # CHECKOUT, and `Workspace-Manifests.md` §"Mode-agnostic" is explicit
    # that develop-vs-store-installed "is never recorded in the lock" — so
    # no solved package instance governs this edge. See
    # `lockIdentityOutsideSolvedGraph`.
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    text = encodePayload(payload))

proc gitForkBranchAction*(id: string; identity: GitToolIdentity;
                          branchName, sourceRepoPath, targetSha,
                          repoPath, receiptPath: string;
                          cwd = ""; deps: openArray[string] = [];
                          cacheable = false): BuildAction =
  ## Construct the M27 fork-branch action used by
  ## ``repro branch <name> <path>``: create ``branchName`` at
  ## ``targetSha`` (the source workspace's committed HEAD for this repo)
  ## and check it out, fetching the commit from ``sourceRepoPath`` when
  ## the freshly cloned repo does not already carry it.
  ##
  ## ``cacheable`` defaults to ``false`` for the same reason as
  ## ``gitSwitchAction``: the action mutates a working tree whose
  ## precondition is the LIVE state of the target checkout, not a
  ## deterministic function of the declared inputs. The executor is
  ## idempotent, so always executing is both correct and cheap.
  let payload = buildPayload(identity, gvoForkBranch, sourceRepoPath, "",
    branchName, targetSha, repoPath, receiptPath)
  result = builtinAction(bakWorkspaceVcs, id, cwd = cwd,
    deps = deps, outputs = @[receiptPath], cacheable = cacheable,
    weakFingerprint = actionFingerprint(payload),
    # Named-Lock-Files §7.2. A workspace VCS operation materialises a
    # CHECKOUT, and `Workspace-Manifests.md` §"Mode-agnostic" is explicit
    # that develop-vs-store-installed "is never recorded in the lock" — so
    # no solved package instance governs this edge. See
    # `lockIdentityOutsideSolvedGraph`.
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    text = encodePayload(payload))

proc gitRefreshBareAction*(id: string; identity: GitToolIdentity;
                           remoteUrl, barePath, receiptPath: string;
                           cwd = ""; deps: openArray[string] = [];
                           cacheable = false;
                           pinnedRevision = "";
                           leafScope: openArray[string] = []): BuildAction =
  ## RA-27 — engine action for the RA-5 shared-bare warm-up, so the per-URL
  ## network work runs on the ``vcs/fetch`` pool instead of a serial loop.
  ## ``cacheable = false``: the bare's freshness is live remote state, not a
  ## function of the declared inputs.
  ##
  ## ``pinnedRevision`` (a full commit id) makes it the home-profile catalog
  ## fetch: the action succeeds only with that commit in the bare (see
  ## ``executeRefreshBare``). It is part of the payload, so it is fingerprinted.
  ##
  ## ``leafScope`` names the checkouts whose detector runs after the refresh
  ## (``GitVcsPayload.leafScope``); the default checks none.
  var payload = buildPayload(identity, gvoRefreshBare, remoteUrl, "", "",
    pinnedRevision, barePath, receiptPath)
  payload.leafScope = @leafScope
  result = builtinAction(bakWorkspaceVcs, id, cwd = cwd,
    deps = deps, outputs = @[receiptPath], cacheable = cacheable,
    weakFingerprint = actionFingerprint(payload),
    # Named-Lock-Files §7.2. A workspace VCS operation materialises a
    # CHECKOUT, and `Workspace-Manifests.md` §"Mode-agnostic" is explicit
    # that develop-vs-store-installed "is never recorded in the lock" — so
    # no solved package instance governs this edge. See
    # `lockIdentityOutsideSolvedGraph`.
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    text = encodePayload(payload))

proc gitRemoteBranchProbeAction*(id: string; identity: GitToolIdentity;
                                 branchName, receiptPath: string;
                                 remoteUrl = ""; remoteName = "";
                                 repoPath = ""; cwd = "";
                                 deps: openArray[string] = []): BuildAction =
  ## Construct a non-cacheable remote branch-advertisement probe. With
  ## ``repoPath`` it asks that checkout's configured ``remoteName``; otherwise
  ## it asks ``remoteUrl`` directly. The latter is the missing-source-checkout
  ## path: no Git command is incorrectly rooted in a directory that is absent.
  let payload = buildPayload(identity, gvoRemoteBranchProbe, remoteUrl,
    remoteName, branchName, "", repoPath, receiptPath)
  result = builtinAction(bakWorkspaceVcs, id, cwd = cwd,
    deps = deps, outputs = @[receiptPath], cacheable = false,
    weakFingerprint = actionFingerprint(payload),
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    text = encodePayload(payload))

proc gitMergeFfAction*(id: string; identity: GitToolIdentity;
                      remoteName, branchName, repoPath, receiptPath: string;
                      cwd = ""; deps: openArray[string] = [];
                      cacheable = false): BuildAction =
  ## RA-5c — construct a fast-forward merge action used in the sync/pull
  ## checkout phase. The executor runs ``git merge --ff-only
  ## refs/remotes/<remoteName>/<branchName>`` in the named working tree;
  ## it refuses on a dirty tree or a non-fast-forward relationship. This
  ## replaces the synchronous ``gitRunPlain(["merge", "--ff-only", ...])``
  ## the old serial sync path issued outside the engine: the merge is now
  ## an engine action that can depend on its sibling ``fetch``.
  ##
  ## ``cacheable`` defaults to ``false``: a fast-forward is a mutation of
  ## a working tree whose precondition (HEAD ↔ remote-tip relationship)
  ## is observed live, not a deterministic function of declared inputs,
  ## so caching its receipt would be unsound (mirrors why the query
  ## operations are not cacheable).
  let payload = buildPayload(identity, gvoMergeFf, "", remoteName,
    branchName, "", repoPath, receiptPath)
  result = builtinAction(bakWorkspaceVcs, id, cwd = cwd,
    deps = deps, outputs = @[receiptPath], cacheable = cacheable,
    weakFingerprint = actionFingerprint(payload),
    # Named-Lock-Files §7.2. A workspace VCS operation materialises a
    # CHECKOUT, and `Workspace-Manifests.md` §"Mode-agnostic" is explicit
    # that develop-vs-store-installed "is never recorded in the lock" — so
    # no solved package instance governs this edge. See
    # `lockIdentityOutsideSolvedGraph`.
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    text = encodePayload(payload))

proc gitForceResetAction*(id: string; identity: GitToolIdentity;
                      revision, repoPath, receiptPath: string;
                      cwd = ""; deps: openArray[string] = [];
                      cacheable = false): BuildAction =
  ## RA-16 ``--force-sync`` — construct the destructive overwrite action
  ## the force path schedules for a divergent / dirty checkout. The
  ## executor runs ``git reset --hard <revision>`` + ``git clean -ffdx``
  ## in the named working tree so it ends byte-identical to a fresh
  ## checkout at the locked SHA.
  ##
  ## ``cacheable`` defaults to ``false``: like ``merge-ff``, the action
  ## mutates a working tree whose precondition (the divergence) is
  ## observed live, not a deterministic function of declared inputs, so
  ## caching its receipt would be unsound.
  let payload = buildPayload(identity, gvoForceReset, "", "",
    "", revision, repoPath, receiptPath)
  result = builtinAction(bakWorkspaceVcs, id, cwd = cwd,
    deps = deps, outputs = @[receiptPath], cacheable = cacheable,
    weakFingerprint = actionFingerprint(payload),
    # Named-Lock-Files §7.2. A workspace VCS operation materialises a
    # CHECKOUT, and `Workspace-Manifests.md` §"Mode-agnostic" is explicit
    # that develop-vs-store-installed "is never recorded in the lock" — so
    # no solved package instance governs this edge. See
    # `lockIdentityOutsideSolvedGraph`.
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    text = encodePayload(payload))

proc gitForcePushRebaseAction*(id: string; identity: GitToolIdentity;
                              branchName, baseSha, repoPath, receiptPath: string;
                              remoteName: string = "origin";
                              cwd = ""; deps: openArray[string] = [];
                              cacheable = false): BuildAction =
  ## Construct a force-push rebase action. The executor runs
  ## executeForcePushRebase, which resets the branch to the remote branch tip
  ## and cherry-picks the locally authored commits since `baseSha`.
  let payload = buildPayload(identity, gvoForcePushRebase, "", remoteName,
    branchName, "", repoPath, receiptPath, baseSha = baseSha)
  result = builtinAction(bakWorkspaceVcs, id, cwd = cwd,
    deps = deps, outputs = @[receiptPath], cacheable = cacheable,
    weakFingerprint = actionFingerprint(payload),
    # Named-Lock-Files §7.2. A workspace VCS operation materialises a
    # CHECKOUT, and `Workspace-Manifests.md` §"Mode-agnostic" is explicit
    # that develop-vs-store-installed "is never recorded in the lock" — so
    # no solved package instance governs this edge. See
    # `lockIdentityOutsideSolvedGraph`.
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    text = encodePayload(payload))

# ---- Query operations (observation-only, per M2 design rule 3) ----

proc headShaQuery*(repoPath: string): GitQueryAction =
  GitQueryAction(kind: gqkHeadSha, repoPath: repoPath)

proc isCleanQuery*(repoPath: string): GitQueryAction =
  GitQueryAction(kind: gqkIsClean, repoPath: repoPath)

proc isPublishedQuery*(repoPath, remoteName: string;
                       localOnly = false): GitQueryAction =
  GitQueryAction(kind: gqkIsPublished, repoPath: repoPath,
    remoteName: remoteName, localOnly: localOnly)

proc extendedStatusQuery*(repoPath, trunkBranch: string;
                          queryStashes, queryFiles, queryAheadBehind,
                          queryUnmerged: bool;
                          queryFileDetails = false;
                          remoteName = "origin"): GitQueryAction =
  GitQueryAction(kind: gqkExtendedStatus, repoPath: repoPath,
    remoteName: remoteName, trunkBranch: trunkBranch,
    queryStashes: queryStashes, queryFiles: queryFiles,
    queryAheadBehind: queryAheadBehind, queryUnmerged: queryUnmerged,
    queryFileDetails: queryFileDetails)

proc queryGitState*(query: GitQueryAction;
                    identity: GitToolIdentity): GitQueryResult =
  ## Execute a read-only VCS query against the identity-bound git
  ## binary. The result is the structured artifact the caller folds
  ## into evidence; it is NOT routed through ``runBuild`` because the
  ## result is a property of the working tree at the moment of
  ## observation, not a deterministic function of declared inputs.
  let payload = GitVcsPayload(
    identityDigestHex: identity.digestHex(),
    identityVersion: identity.version,
    binaryPath: identity.binaryPath)
  case query.kind
  of gqkHeadSha:
    let res = resolveHeadSha(payload, query.repoPath)
    if res.ok:
      result = GitQueryResult(status: gqsOk, headSha: res.sha)
    else:
      result = GitQueryResult(status: gqsFailed,
        diagnostic: res.diagnostic)
  of gqkIsClean:
    let res = workingTreeIsClean(payload, query.repoPath)
    if res.ok:
      result = GitQueryResult(status: gqsOk, isClean: res.clean)
    else:
      result = GitQueryResult(status: gqsFailed,
        diagnostic: res.diagnostic)
  of gqkIsPublished:
    let res = remoteBranchContainsHead(payload, query.repoPath,
      query.remoteName, query.localOnly)
    if res.ok:
      result = GitQueryResult(status: gqsOk, isPublished: res.published,
        publishedScope: res.scopedRemote)
    else:
      result = GitQueryResult(status: gqsFailed,
        publishedScope: res.scopedRemote, diagnostic: res.diagnostic)
  of gqkExtendedStatus:
    var headSha = ""
    var isClean = true
    var isPublished = true
    var stashCount = 0
    var aheadCount = 0
    var behindCount = 0
    var untrackedCount = 0
    var modifiedCount = 0
    var unmergedBranches: seq[string] = @[]
    var fileDetails: seq[FileStatusEntry] = @[]
    var diagnostic = ""

    # 1. HEAD SHA
    let headRes = resolveHeadSha(payload, query.repoPath)
    if headRes.ok:
      headSha = headRes.sha
    else:
      diagnostic.add("failed to resolve HEAD SHA: " & headRes.diagnostic)

    # 2. File Status
    if query.queryFiles:
      let statusRes = runGitQuery(payload,
        ["--no-optional-locks", "-C", query.repoPath, "status",
         "--porcelain"])
      if statusRes.exitCode == 0:
        isClean = true
        for rawLine in statusRes.output.splitLines():
          if rawLine.strip().len == 0: continue
          isClean = false
          # Porcelain v1: the two status columns (index X, worktree Y) are at
          # positions 0-1; the path follows at position 3. The leading columns
          # are SIGNIFICANT (a leading space means "unstaged"), so read them from
          # the RAW line — never `strip()` — to preserve staged/unstaged.
          let xy = if rawLine.len >= 2: rawLine[0 ..< 2] else: rawLine
          let path = if rawLine.len >= 3: rawLine[3 .. ^1] else: ""
          if xy == "??":
            inc untrackedCount
          else:
            inc modifiedCount
          if query.queryFileDetails:
            fileDetails.add(FileStatusEntry(code: xy, path: path))
      else:
        diagnostic.add("; git status failed: " & statusRes.diagnostic)
    else:
      # If files aren't queried, fall back to simple clean check
      let cleanRes = workingTreeIsClean(payload, query.repoPath)
      if cleanRes.ok:
        isClean = cleanRes.clean
      else:
        diagnostic.add("; clean check failed: " & cleanRes.diagnostic)

    # 3. Published Check
    let pubRes = remoteBranchContainsHead(payload, query.repoPath, query.remoteName)
    var publishedScope = pubRes.scopedRemote
    if pubRes.ok:
      isPublished = pubRes.published
    else:
      diagnostic.add("; published check failed: " & pubRes.diagnostic)

    # 4. Stashes
    if query.queryStashes:
      let stashRes = runGitQuery(payload,
        ["-C", query.repoPath, "stash", "list"])
      if stashRes.exitCode == 0:
        for line in stashRes.output.splitLines():
          if line.strip().len > 0:
            inc stashCount

    # 5. Ahead / Behind
    if query.queryAheadBehind:
      let upstreamRes = runGitQuery(payload,
        ["-C", query.repoPath, "rev-parse", "--abbrev-ref", "@{u}"])
      if upstreamRes.exitCode == 0:
        let upstream = upstreamRes.output.strip()
        let revListRes = runGitQuery(payload,
          ["-C", query.repoPath, "rev-list", "--count", "--left-right",
           upstream & "...HEAD"])
        if revListRes.exitCode == 0:
          try:
            let parts = revListRes.output.strip().splitWhitespace()
            if parts.len >= 2:
              behindCount = parseInt(parts[0])
              aheadCount = parseInt(parts[1])
          except CatchableError:
            discard

    # 6. Unmerged Branches. A legacy pin-only manifest can declare no
    # comparison branch at all. Do not turn that absence into an inferred
    # `main`: it may exist while being unrelated to the intended mainline.
    if query.queryUnmerged and query.trunkBranch.len > 0:
      let trunkBranch = query.trunkBranch
      let remoteName = if query.remoteName.len > 0: query.remoteName else: "origin"
      let remoteRef = remoteName & "/" & trunkBranch
      var targetRef = trunkBranch
      let checkRemote = runGitQuery(payload,
        ["-C", query.repoPath, "rev-parse", "--verify", "--quiet", "refs/remotes/" & remoteRef])
      if checkRemote.exitCode == 0:
        targetRef = remoteRef

      let unmergedRes = runGitQuery(payload,
        ["-C", query.repoPath, "branch", "--no-merged", targetRef])
      if unmergedRes.exitCode == 0:
        for rawLine in unmergedRes.output.splitLines():
          var line = rawLine.strip()
          # Strip git's current-branch ("* ") / worktree ("+ ") markers.
          if line.startsWith("* ") or line.startsWith("+ "):
            line = line[2 .. ^1].strip()
          # `git branch --no-merged` prints one branch name per line.
          # ``runGitQuery`` keeps stderr out of this stream now, but the shape
          # filter stays as defence in depth — e.g. "warning: refname
          # '<trunk>' is ambiguous." emitted when
          # the trunk name resolves ambiguously (a repo whose branch is literally
          # named `heads/main` makes bare `main` ambiguous). A real branch name
          # contains no whitespace or ':' and never starts with '(' (the
          # detached-HEAD note), so reject anything else as non-branch noise.
          if line.len == 0 or line == trunkBranch or line == targetRef: continue
          if line.startsWith("(") or line.contains(' ') or
             line.contains('\t') or line.contains(':'):
            continue
          unmergedBranches.add(line)

    result = GitQueryResult(
      status: if diagnostic.len == 0: gqsOk else: gqsFailed,
      headSha: headSha,
      isClean: isClean,
      isPublished: isPublished,
      publishedScope: publishedScope,
      diagnostic: if diagnostic.startsWith("; "): diagnostic[2..^1] else: diagnostic,
      stashCount: stashCount,
      aheadCount: aheadCount,
      behindCount: behindCount,
      untrackedCount: untrackedCount,
      modifiedCount: modifiedCount,
      unmergedBranches: unmergedBranches,
      fileDetails: fileDetails
    )
