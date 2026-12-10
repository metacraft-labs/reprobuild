## Two-phase peer-cache publish and lookup — Distributed-Execution M0.
##
## This is the step-by-step BuildXL two-phase cache lookup
## (`references/buildxl/Documentation/Wiki/Advanced-Features/
## Two-Phase-Cache-Lookup.md`) over the peer-cache wire:
##
##   Step 1  WeakFingerprint -> selectors {PathSet digest, StrongFingerprint}
##           (`mkGetSelectorsRequest`, memoization plane).
##   Step 2  For each distinct PathSet: fetch the PathSet blob by content
##           digest (`mkFetchRequest`, content plane, BLAKE3-verified),
##           rebase its entries onto THIS workspace and, when every one of
##           them lies inside the action's input roots, observe each path's
##           current identity on THIS filesystem. A PathSet naming anything
##           outside them is a miss, and nothing outside them is looked at
##           for it (`placeEntry`).
##   Step 3  StrongFingerprint' = H(Weak || PathSetDigest || identities).
##           A selector whose strong fingerprint equals it describes an
##           execution whose every observed input has the same content here.
##           No match is a strong-fingerprint miss: the action rebuilds.
##   Step 4  Fetch the memo entry for the matching selector
##           (`mkGetActionRecordRequest`), check it describes that selector,
##           and fetch every output blob it references by content digest.
##
## The serving peers choose the selectors, so the work a lookup does for
## them is bounded (`TwoPhaseLookupLimits`): how many selectors and
## PathSets it considers, how many entries it looks at and bytes it hashes,
## and how long it takes.
##
## Campaign M17 (Edge-Derived-Identities.md §3.3a, §3.4 item 1, §3.6) applies
## one publication rule at both ends (`publicationRefusalOf`): only a record
## made under `ffpChecksum` or `ffpHybrid`, graded Level 0 by the producer's
## engine, and naming at least one observed input crosses hosts. The producer
## refuses anything else before computing an identity; the consumer refuses
## it in Step 4 as a miss, judging the record's own policy and the evidence
## level its issuer signed into the memo entry (`memo_store.nim`, entry v3).
##
## Campaign M17 chunk 2: the memo entry carries the published-trace record of
## Edge-Derived-Identities.md §3.1 with the SAME semantics as the portable
## memo's `rbpm-v2` (`repro_local_store/portable_memo.nim`):
##   * the PathSet (v2) tags each entry DECLARED or OBSERVED;
##   * every identity comes from the portable memo's identity functions
##     (`observedIdentity` -> `readIdentity`), so it carries the input's entry
##     kind and executable bit, and its content digest is BLAKE3-256 under
##     the one published-digest domain (`PublishedDigestDomain`);
##   * the entry (v4) states the evidence SOURCE as well as the level, both
##     signed; the record states the input-check policy and the outputs;
##   * the publication rule is the one rule (`publication_rule.nim`).
## The two stay two encodings because they carry different payloads to
## different consumers: a memo entry carries the producer's LOCAL
## `ActionResultRecord`, which the consumer re-keys and installs into its own
## action cache (`installTwoPhaseBundle`), with `$WORKSPACE` naming; the
## portable record names logical roots and is verified without installing a
## local record. Folding them into one format needs the logical-root naming of
## M17 chunk 3 and the shared verifier walk of chunk 4. Entries of versions
## 1-3 and v1 PathSets are refused across hosts as a miss naming the format.
##
## The producer side (`publishTwoPhase`) writes exactly what those steps
## read: the PathSet blob and the output blobs into the local CAS (the
## content plane serves them), and a memo entry under its own
## `(weak, strong)` file (the memoization plane serves it).
##
## Under `REPRO_PORTABLE_CACHE=1` (`TwoPhaseContext.portable`), every path in
## the published record and PathSet that lies inside the workspace is written
## as `$WORKSPACE/<rel>` and rebased onto the consumer's workspace root on
## lookup and install (`workspace_paths.nim`).

import std/[asyncdispatch, monotimes, options, os, strutils, tables]
from std/times import inMilliseconds
when not defined(windows):
  from std/posix import Stat, lstat, S_ISDIR, S_ISLNK, S_ISREG

from repro_core/codec import elementCountFits
import repro_cas_store
import repro_local_store

import ./client
import ./evidence_record
import ./identity
import ./memo_attestation
import ./memo_store
import ./types
import ./workspace_paths

export workspace_paths

type
  TwoPhaseContext* = object
    ## Everything the two-phase logic needs to know about the action and the
    ## workspace it runs in.
    peerKey*: BlobDigest
      ## The WeakFingerprint peers agree on. Under portable caching this is
      ## the action's portable weak fingerprint (logical paths, so the same
      ## on every checkout); otherwise the engine's local weak fingerprint.
    cwd*: string
      ## The action's working directory: relative record names (relocatable
      ## actions) resolve against it.
    workspaceRoot*: string
      ## The workspace checkout root `$WORKSPACE` stands for.
    portable*: bool
      ## Normalize on publish and rebase on lookup/install.
    declaredInputs*: seq[string]
      ## The action's DECLARED inputs, as physical paths on this host
      ## (`materialPath(cwd, input)`). Campaign M17 chunk 2: the PathSet tags
      ## each entry with its role, so a published record keeps declared
      ## inputs apart from observed ones (Edge-Derived-Identities.md §3.1),
      ## exactly as the portable memo's `rbpm-v2` does.
    unboundNixStoreRoot*: string
      ## A `/nix/store` root the action's key binds by its path alone, with
      ## no NAR hash, or "" (the engine's `unboundNixStoreRoots`). Such a
      ## key can match a record made with other bytes under that path on
      ## another host, so `publishTwoPhase` does not publish for it and
      ## `installTwoPhaseBundle` installs nothing for it
      ## (`unboundNixStoreRootRefusal`).
    inputRoots*: seq[string]
      ## The directories besides `workspaceRoot` that the invocation
      ## declares inputs under, as absolute physical paths on this host
      ## (the engine's `PeerCacheActionQuery.inputRoots`: its tracked
      ## filesystem roots, the roots its portable records name inputs by,
      ## its configuration roots, the source trees it reads and the Nix
      ## store directory it binds by NAR hash). With `workspaceRoot`,
      ## `declaredInputs` and the host's read-only software directories
      ## (`systemInputRoots`) they are the action's INPUT ROOTS: a lookup
      ## looks at nothing outside them on behalf of a PathSet
      ## (`placeEntry`).
    credentialFiles*: seq[string]
      ## Credential files declared beneath those roots, as absolute physical
      ## paths. A lookup never looks at one: a record that read a declared
      ## credential is never published, and a credential is bound by
      ## presence only, never by its bytes.

  ObservationProbe* = proc (location: string) {.gcsafe, closure.}
    ## Test seam of `fetchTwoPhase`: called with every location on this host
    ## the lookup is about to look at on behalf of a PathSet entry, before
    ## it is looked at. Nil in production.

  TwoPhaseLookupLimits* = object
    ## Bounds on ONE lookup (`fetchTwoPhase`). The serving peer chooses how
    ## many selectors it offers and what their PathSets name, so every kind
    ## of work a lookup does on its behalf is bounded here. What lies past a
    ## bound is not considered, and a lookup that finds no hit within them
    ## is a miss: the action runs. A bound left at zero is its default.
    maxSelectors*: int
      ## Offered selectors one lookup considers, taken round-robin across
      ## the peers that offered them, so one peer's list cannot crowd out
      ## another's.
    maxPathSets*: int
      ## Distinct PathSets one lookup evaluates.
    maxPathSetEntries*: int
      ## Entries a PathSet may name and still be evaluated at all.
    maxObservedEntries*: int
      ## Entries one lookup looks at (places, then observes when they lie
      ## inside the input roots), every PathSet together; an entry several
      ## PathSets name counts once.
    maxHashedBytes*: int64
      ## Bytes of regular-file content one lookup hashes, every PathSet
      ## together (a file several PathSets name is hashed once), by the
      ## size each file has when it is placed.
    budgetMs*: int
      ## Wall-clock budget of one lookup, in milliseconds. A lookup that
      ## runs out of it stops, and every peer that did not answer a request
      ## for something it offered in that lookup within the client's request
      ## timeout (`PeerCacheClient.fetchTimeoutMs`) is marked suspect.

  TwoPhasePublishOutcome* = object
    published*: bool
      ## A memo entry for this selector exists after the call (newly written
      ## or already present).
    newlyWritten*: bool
    reason*: string
      ## Why nothing was published; empty on success.
    entry*: MemoEntry
    advertKeys*: seq[BlobDigest]
      ## Keys the caller should add to its advertisement set.

  TwoPhaseBundle* = object
    ## What a successful lookup hands the installer: the memo entry exactly
    ## as the peer served it (normalized), the identities the consumer
    ## observed for its PathSet (so the installer can refuse an input that
    ## changed between lookup and install), and the output payloads.
    entryBytes*: seq[byte]
    pathSetBytes*: seq[byte]
      ## The PathSet blob itself, so the installer can keep it in the local
      ## CAS and this node can serve the selector onward.
    identities*: seq[string]
    blobs*: seq[seq[byte]]

  TwoPhaseFetchOutcome* = object
    hit*: bool
    reason*: string
    peerId*: PeerId
    bundle*: TwoPhaseBundle
    selectorsOffered*: int
    pathSetsEvaluated*: int
    strongMisses*: int
      ## PathSets whose recomputed strong fingerprint matched no offered
      ## selector — the "dynamic input changed" case.
    newerFormatMisses*: int
      ## Entries skipped because a newer node wrote them in a format this
      ## build does not read (a miss, never a rejection).
    publicationRuleMisses*: int
      ## Entries skipped because the record may not cross hosts at all
      ## (`memoEntryRefusal`): a timestamp-policy, non-Level-0, unstated-
      ## level, unstated-source or zero-evidence record, or an entry from
      ## before the published-trace record (memo entry v1-v3). What an older
      ## or non-conforming producer publishes; a miss, never a rejection,
      ## and no suspicion.
    legacyFormatMisses*: int
      ## PathSets skipped because they are in the pre-rbpm-v2 format (RPPS
      ## v1, campaign M17 chunk 2): a miss, with the format named.
    declaredSetMisses*: int
      ## Entries skipped because the producer declared other inputs than
      ## this action does (the PathSet's role tags disagree with this
      ## action's declared inputs): a miss, not a forgery.
    confinementMisses*: int
      ## PathSets not evaluated because a name in them lies outside this
      ## action's input roots: nothing outside them was looked at and no
      ## identity was taken. A miss, not a suspicion (an honest producer
      ## may have read elsewhere).
    limitReached*: string
      ## The `TwoPhaseLookupLimits` bounds this lookup reached, in the order
      ## it reached them and comma-separated (`selectors`, `path sets`,
      ## `path set entries`, `observed entries`, `hashed bytes`,
      ## `time budget`), or "".
    entriesObserved*: int
      ## PathSet entries whose identity this lookup took on this host.
    bytesHashed*: int64
      ## Regular-file bytes this lookup hashed to take those identities.
    withholdingPeers*: seq[PeerId]
      ## Peers this lookup marked suspect because it ran out of its budget
      ## while they had not served something they offered in it.

const
  DefaultTwoPhaseLookupLimits* = TwoPhaseLookupLimits(
    maxSelectors: 256, maxPathSets: 32, maxPathSetEntries: 100_000,
    maxObservedEntries: 250_000, maxHashedBytes: 4'i64 shl 30,
    budgetMs: 30_000)
    ## A lookup's bounds unless the caller passes others. Far above what an
    ## honest selector list asks for: a weak fingerprint with hundreds of
    ## recorded executions, a PathSet of tens of thousands of inputs.

const
  TwoPhaseBundleMagic = "RPTB"
  TwoPhaseBundleVersion = 1'u16
  AbsentIdentity* = "absent"
  DirectoryIdentityPrefix* = "dir:"

# ---------------------------------------------------------------------------
# Path handling.
# ---------------------------------------------------------------------------

proc normalizeName*(name: string; ctx: TwoPhaseContext): string =
  if ctx.portable: normalizeWorkspacePath(name, ctx.workspaceRoot)
  else: name

proc rebaseName*(name: string; ctx: TwoPhaseContext): string =
  if ctx.portable: rebaseWorkspacePath(name, ctx.workspaceRoot)
  else: name

proc physicalLocation*(name: string; ctx: TwoPhaseContext): string =
  ## Where a (normalized) record name lives for THIS action: rebased onto
  ## the workspace, then resolved against the action's cwd if relative.
  recordedInputLocation(ctx.cwd, rebaseName(name, ctx))

proc isAncestorExistenceProbe*(input: FileFingerprint;
                                ctx: TwoPhaseContext): bool =
  ## An input that says only "this proper ancestor of the workspace root is
  ## a directory": the walk up the parent chain a shell's `getcwd`, a
  ## compiler's config search or `realpath` performs. It is implied by the
  ## workspace existing at all — every ancestor of an existing directory is
  ## an existing directory — so it carries no information a consumer could
  ## disagree on, yet naming it by absolute path makes two checkouts under
  ## different parents (the cross-host case) produce different PathSets that
  ## can never match. Under portable caching such entries are left out of
  ## the published record and its PathSet.
  ##
  ## Deliberately narrow, so dropping it can never hide a real input:
  ##   * only existence-only DIRECTORY observations — an enumerated ancestor
  ##     (membership-tracked) depends on the ancestor's other entries and is
  ##     kept; so is an ancestor recorded missing or as anything else;
  ##   * only PROPER ancestors of the workspace root — any path inside the
  ##     workspace, or beside it (a sibling, a file under an ancestor), is
  ##     kept and keyed by content as before.
  if not ctx.portable or ctx.workspaceRoot.len == 0:
    return false
  if input.metadata.kind != ffkDirectory or
      membershipTrackedDirectory(input.metadata):
    return false
  let physical =
    if input.path.isAbsolute: input.path
    elif ctx.cwd.len > 0: normalizedPath(ctx.cwd / input.path)
    else: return false
  isWorkspaceAncestor(physical, ctx.workspaceRoot)

proc normalizeRecord*(record: ActionResultRecord;
                      ctx: TwoPhaseContext): ActionResultRecord =
  ## The record as published: input and output paths workspace-normalized,
  ## and (portable caching) the workspace's ancestor existence probes left
  ## out — see `isAncestorExistenceProbe`.
  result = record
  result.inputs = @[]
  for input in record.inputs:
    if isAncestorExistenceProbe(input, ctx):
      continue
    var kept = input
    kept.path = normalizeName(input.path, ctx)
    result.inputs.add(kept)
  for output in result.outputs.mitems:
    output.path = normalizeName(output.path, ctx)

proc rebaseRecord*(record: ActionResultRecord;
                   ctx: TwoPhaseContext): ActionResultRecord =
  ## The record as the consumer sees it: markers replaced by its own root.
  result = record
  for input in result.inputs.mitems:
    input.path = rebaseName(input.path, ctx)
  for output in result.outputs.mitems:
    output.path = rebaseName(output.path, ctx)

const
  ReadEntryTag* = "r:"
    ## PathSet entry for an OBSERVED input read or probed: its identity is
    ## the file's kind, executable bit and content, or what stands there
    ## instead (a directory, a special file, nothing).
  EnumerationEntryTag* = "e:"
    ## PathSet entry for a directory the execution ENUMERATED (the record
    ## tracks its membership): its identity is which names it contains.
  DeclaredReadEntryTag* = "dr:"
    ## As `ReadEntryTag`, for an input the action DECLARED (campaign M17
    ## chunk 2, PathSet v2): a published record keeps declared inputs apart
    ## from observed ones (Edge-Derived-Identities.md §3.1).
  DeclaredEnumerationEntryTag* = "de:"
    ## As `EnumerationEntryTag`, for a declared input.

proc isDeclaredInput*(name: string; ctx: TwoPhaseContext): bool =
  ## Whether the (normalized) record name `name` is one of the action's
  ## declared inputs on THIS host: compared as physical locations,
  ## separator-normalized and, on Windows, case-insensitively.
  if ctx.declaredInputs.len == 0:
    return false
  proc key(path: string): string =
    result = normalizedPath(path).replace('\\', '/')
    when defined(windows):
      result = result.toLowerAscii()
  let here = key(physicalLocation(name, ctx))
  for declared in ctx.declaredInputs:
    if key(declared) == here:
      return true
  false

proc pathSetEntryOf*(input: FileFingerprint; declared = false): string =
  ## The PathSet entry of one recorded input: a role-and-observation-kind tag
  ## and the (normalized) name. The access tag matters because the same
  ## directory can be an existence probe in one record — a shell's walk up
  ## its ancestors, where only "it is a directory" was observed — and an
  ## enumeration in another. Keying the probe on membership would make every
  ## unrelated sibling of every ancestor an input and two checkouts could
  ## never match; keying the enumeration on existence would miss a file
  ## appearing in it. The role says whether the action declared the input.
  let enumerated = membershipTrackedDirectory(input.metadata)
  (if declared:
     (if enumerated: DeclaredEnumerationEntryTag else: DeclaredReadEntryTag)
   else:
     (if enumerated: EnumerationEntryTag else: ReadEntryTag)) & input.path

proc pathSetEntryOf*(input: FileFingerprint; ctx: TwoPhaseContext): string =
  pathSetEntryOf(input, isDeclaredInput(input.path, ctx))

proc splitPathSetEntry*(entry: string):
    tuple[enumerated: bool; name: string; declared: bool] =
  if entry.startsWith(DeclaredEnumerationEntryTag):
    (true, entry[DeclaredEnumerationEntryTag.len .. ^1], true)
  elif entry.startsWith(DeclaredReadEntryTag):
    (false, entry[DeclaredReadEntryTag.len .. ^1], true)
  elif entry.startsWith(EnumerationEntryTag):
    (true, entry[EnumerationEntryTag.len .. ^1], false)
  elif entry.startsWith(ReadEntryTag):
    (false, entry[ReadEntryTag.len .. ^1], false)
  else:
    raise newException(ValueError, "untagged path set entry: " & entry)

proc pathSetOf*(normalized: ActionResultRecord;
                ctx: TwoPhaseContext): PeerPathSet =
  ## The PathSet of a (normalized) record: its tagged input entries, each
  ## with its role under `ctx`'s declared inputs, canonical (sorted,
  ## de-duplicated).
  var entries: seq[string] = @[]
  for input in normalized.inputs:
    entries.add(pathSetEntryOf(input, ctx))
  canonicalPathSet(entries)

proc withoutRoles*(pathSet: PeerPathSet): PeerPathSet =
  ## The PathSet with every entry tagged observed: what two PathSets that
  ## differ only in which inputs are declared have in common.
  var entries: seq[string] = @[]
  for entry in pathSet:
    let (enumerated, name, _) = splitPathSetEntry(entry)
    entries.add((if enumerated: EnumerationEntryTag else: ReadEntryTag) & name)
  canonicalPathSet(entries)

# ---------------------------------------------------------------------------
# Observed identities.
# ---------------------------------------------------------------------------

proc peerTargetRender*(ctx: TwoPhaseContext): TargetRenderFn =
  ## How this action's peer identities write a symbolic link's target text
  ## (the shared identity function binds a link as such, by its target):
  ## a relative target verbatim (`rel:<text>`), an absolute one normalized
  ## as every record name is (`abs:<name>`, `$WORKSPACE`-relative under
  ## portable caching), so a link into the workspace reads the same on every
  ## checkout. Tagged so a relative target cannot spell a normalized one.
  let owned = ctx
  result = proc (target: string): string {.closure, gcsafe.} =
    if not isAbsolute(target):
      return "rel:" & target
    {.cast(gcsafe).}:
      "abs:" & normalizeName(target.replace('\\', '/'), owned)

proc observedIdentity*(path: string; enumerated = false;
                       render: TargetRenderFn = nil): string =
  ## The identity of one observed input on this filesystem, from the SAME
  ## identity functions the portable memo uses (`portable_fingerprint`;
  ## campaign M17 chunk 2: both published records carry one semantics):
  ##   * a regular file: its executable bit and its BLAKE3-256 content digest
  ##     under the published-digest domain (`file:<hex>` / `exec:<hex>`,
  ##     `readIdentity`), so a changed executable bit misses like changed
  ##     content does;
  ##   * a directory: its membership digest when the execution ENUMERATED
  ##     it, else just `directory` (a probe observed existence and kind);
  ##   * a device/FIFO/socket: `special` (never read);
  ##   * nothing there: `absent`.
  ## A regular file that cannot be read is `unreadable` (`ReadOfUnreadable`):
  ## the producer refuses to publish such an observation, so it never
  ## matches.
  ##   * a symbolic link: as a link, by its target text (written by
  ##     `render`, `peerTargetRender`), plus what it resolves to; the shared
  ##     identity function's rule (`input_identity`, EDI §3.5 decision 12).
  if enumerated and dirExists(path):
    DirectoryIdentityPrefix & membershipHex(path)
  else:
    readIdentity(path, render)

proc entryIdentity*(entry: string; ctx: TwoPhaseContext): string =
  ## The identity of one tagged PathSet entry, observed through `ctx`.
  let (enumerated, name, _) = splitPathSetEntry(entry)
  observedIdentity(physicalLocation(name, ctx), enumerated,
    peerTargetRender(ctx))

proc identitiesFor*(pathSet: PeerPathSet; ctx: TwoPhaseContext): seq[string] =
  for entry in pathSet:
    result.add(entryIdentity(entry, ctx))

# ---------------------------------------------------------------------------
# Input roots: where a lookup may look on behalf of a PathSet a peer serves.
# ---------------------------------------------------------------------------

const
  MaxLinksPerName = 40
    ## Symbolic links one PathSet name may pass through before it is
    ## refused: the kernel's own bound on one path lookup.

proc systemInputRoots*(): seq[string] =
  ## The host's read-only software directories, which hold the shells,
  ## loader libraries, compilers and headers a process action reads. A
  ## monitored record names them by absolute path (`/bin/sh`,
  ## `/usr/include/...`), so a consumer has to be able to look at them for
  ## an honest PathSet to match. Host configuration and user data (`/etc`,
  ## `/var`, `/tmp`, home directories) are not among them, except what every
  ## dynamically linked tool resolves through: the loader's cache and
  ## configuration and the alternatives links behind `/usr/bin/cc`.
  when defined(windows):
    for name in ["SystemRoot", "ProgramFiles", "ProgramFiles(x86)"]:
      let dir = getEnv(name)
      if dir.len > 0:
        result.add(dir)
  else:
    result = @["/usr", "/bin", "/sbin", "/lib", "/lib32", "/lib64",
               "/libx32", "/opt", "/nix/store"]
    when defined(macosx):
      result.add(["/System", "/Library/Developer", "/Applications/Xcode.app"])
    else:
      result.add(["/etc/alternatives", "/etc/ld.so.cache", "/etc/ld.so.conf",
                  "/etc/ld.so.conf.d", "/run/current-system"])

proc pathParts(path: string): seq[string] =
  ## `path`'s components, `/`- or `\`-separated, without empty and `.`
  ## components. `..` is kept: the kernel resolves it after any link
  ## before it, and so does `placeEntry`. A Windows network path keeps a
  ## leading `//` component, so it never reads as a path on a drive.
  let slashed = path.replace('\\', '/')
  when defined(windows):
    if slashed.startsWith("//"):
      result.add("//")
  for part in slashed.split('/'):
    if part.len > 0 and part != ".":
      result.add(part)

proc samePart(a, b: string): bool =
  when defined(windows): cmpIgnoreCase(a, b) == 0
  else: a == b

proc startsWithParts(parts, prefix: seq[string]): bool =
  if prefix.len > parts.len:
    return false
  for i in 0 ..< prefix.len:
    if not samePart(parts[i], prefix[i]):
      return false
  true

proc joinParts(parts: seq[string]): string =
  when defined(windows):
    if parts.len > 0 and parts[0] == "//": "//" & parts[1 .. ^1].join("/")
    else: parts.join("/")
  else: "/" & parts.join("/")

type
  NodeKind = enum
    nkMissing, nkFile, nkDirectory, nkLink, nkOther

  InputRoots = object
    ## The action's input roots, each in every spelling it is known by (as
    ## configured and with links resolved), as path components.
    roots: seq[seq[string]]
    credentials: seq[seq[string]]

  Placement = object
    ## Where one PathSet name lies for this action.
    location: string
      ## What its identity is read from (`physicalLocation`).
    refusal: string
      ## Non-empty: the name lies outside the input roots, and why.
    bytes: int64
      ## What a regular file there holds (0 for anything else): what
      ## taking its identity hashes.

proc nodeAt(path: string): tuple[kind: NodeKind; size: int64] =
  ## What `path` itself is, never following a link at its end. Not
  ## `getFileInfo`: on POSIX it `stat`s a link's target to tell a link to a
  ## directory from a link to a file, and the target may lie anywhere.
  when defined(windows):
    try:
      let info = getFileInfo(path, followSymlink = false)
      case info.kind
      of pcLinkToFile, pcLinkToDir: (nkLink, 0'i64)
      of pcDir: (nkDirectory, 0'i64)
      of pcFile: (nkFile, int64(info.size))
    except OSError:
      (nkMissing, 0'i64)
  else:
    var st: Stat
    if lstat(path.cstring, st) != 0'i32:
      (nkMissing, 0'i64)
    elif S_ISLNK(st.st_mode): (nkLink, 0'i64)
    elif S_ISDIR(st.st_mode): (nkDirectory, 0'i64)
    elif S_ISREG(st.st_mode): (nkFile, int64(st.st_size))
    else: (nkOther, 0'i64)

proc rootOf(roots: InputRoots; parts: seq[string]): int =
  ## How many leading components of `parts` are the longest input root
  ## over it, or -1 when none is. A root's own components hold no `..`, so
  ## a prefix that matches one names that directory, whatever follows.
  result = -1
  for root in roots.roots:
    if root.len > result and parts.startsWithParts(root):
      result = root.len

proc isAboveARoot(roots: InputRoots; parts: seq[string]): bool =
  ## Whether `parts` names a proper ancestor of an input root.
  for root in roots.roots:
    if parts.len < root.len and root.startsWithParts(parts):
      return true
  false

proc isCredential(roots: InputRoots; parts: seq[string]): bool =
  for credential in roots.credentials:
    if parts.startsWithParts(credential):
      return true
  false

proc inputRootsOf(ctx: TwoPhaseContext): InputRoots =
  ## The input roots of `ctx` in all their spellings: the workspace, the
  ## declared input roots and the host's system directories, as written
  ## and with links resolved, then each declared input not beneath one of
  ## them. The filesystem root is never an input root: it would admit
  ## every name.
  proc spellings(path: string; resolve: bool): seq[seq[string]] =
    if path.len == 0 or not path.isAbsolute:
      return
    var spelled = @[normalizedPath(path)]
    if resolve:
      try:
        spelled.add(expandFilename(path))
      except OSError:
        discard
    for one in spelled:
      let parts = pathParts(one)
      if parts.len > 0 and parts notin result:
        result.add(parts)
  for root in @[ctx.workspaceRoot] & ctx.inputRoots & systemInputRoots():
    for parts in spellings(root, resolve = true):
      if parts notin result.roots:
        result.roots.add(parts)
  var beside: seq[seq[string]] = @[]
  for input in ctx.declaredInputs:
    for parts in spellings(input, resolve = false):
      if result.rootOf(parts) < 0 and parts notin beside:
        beside.add(parts)
  result.roots.add(beside)
  for credential in ctx.credentialFiles:
    for parts in spellings(credential, resolve = true):
      result.credentials.add(parts)

proc walkInsideRoots(joined: string; enumerated: bool; roots: InputRoots;
                     probe: ObservationProbe): tuple[refusal: string;
                                                     bytes: int64] =
  ## The walk of `placeEntry` over `joined`, an absolute name spelled as
  ## the kernel resolves it: why it leaves the input roots ("" when it does
  ## not), and what a regular file where it ends holds.
  let nul = joined.find(PatternScopeSeparator)
  var pending = pathParts(if nul < 0: joined else: joined[0 ..< nul])
  if roots.isCredential(pending):
    result.refusal = "a declared credential file"
    return
  var rootLen = roots.rootOf(pending)
  if rootLen < 0:
    if not enumerated and ".." notin pending and roots.isAboveARoot(pending):
      let path = joinParts(pending)
      if not probe.isNil:
        probe(path)
      if nodeAt(path).kind == nkDirectory:
        return
    result.refusal = "outside the action's input roots"
    return
  var resolved = pending[0 ..< rootLen]
  pending = pending[rootLen .. ^1]
  var links = 0
  var examined = false
    # Whether the walk looked at what it ended on.
  while pending.len > 0:
    let part = pending[0]
    pending.delete(0)
    if part == "..":
      if resolved.len == 0 or
          roots.rootOf(resolved[0 ..< resolved.len - 1]) < 0:
        result.refusal = "a `..` that leaves the action's input roots"
        return
      resolved.setLen(resolved.len - 1)
      examined = false
      continue
    let next = resolved & part
    if roots.isCredential(next):
      result.refusal = "a declared credential file"
      return
    let path = joinParts(next)
    if not probe.isNil:
      probe(path)
    let node = nodeAt(path)
    examined = true
    case node.kind
    of nkMissing:
      # The kernel stops here: the name observes as absent.
      return
    of nkLink:
      inc links
      if links > MaxLinksPerName:
        result.refusal = "more than " & $MaxLinksPerName & " symbolic links"
        return
      let target =
        try: expandSymlink(path)
        except OSError: ""
      if target.len == 0 or target == path:
        # Where the platform does not read link targets (Windows), a link
        # cannot be followed here, so it cannot be shown to stay inside.
        result.refusal = "a symbolic link whose target cannot be read"
        return
      let through =
        if target.isAbsolute: pathParts(target) & pending
        else: resolved & pathParts(target) & pending
      if roots.isCredential(through):
        result.refusal = "a declared credential file"
        return
      rootLen = roots.rootOf(through)
      if rootLen < 0:
        result.refusal = "a symbolic link to outside the action's input roots"
        return
      resolved = through[0 ..< rootLen]
      pending = through[rootLen .. ^1]
      examined = false
    of nkFile, nkOther:
      resolved = next
      if pending.len > 0:
        # Not a directory where one is needed: the kernel stops here.
        return
      if node.kind == nkFile:
        result.bytes = node.size
    of nkDirectory:
      resolved = next
  if not examined and not enumerated:
    # The walk ended on an input root as written, which it took as it is:
    # what a regular file there holds still counts.
    let path = joinParts(resolved)
    if not probe.isNil:
      probe(path)
    try:
      let info = getFileInfo(path)
      if info.kind in {pcFile, pcLinkToFile}:
        result.bytes = int64(info.size)
    except OSError:
      discard

proc placeEntry(name: string; enumerated: bool; ctx: TwoPhaseContext;
                roots: InputRoots; probe: ObservationProbe = nil): Placement =
  ## Where the PathSet name `name` lies for this action, decided WITHOUT
  ## looking at anything outside its input roots.
  ##
  ## The name is rebased (`$WORKSPACE`) and joined to the action's working
  ## directory as spelled, `..` and all, and must start inside an input
  ## root. From there each component is looked at the way the kernel
  ## resolves it: a `..` steps back from what the walk has resolved so far
  ## and must stay inside the roots; a symbolic link is read and its target
  ## walked the same way from a root it must start in. So a name that
  ## leaves the roots, lexically or through a link inside them, is refused
  ## before anything outside them is looked at. A missing component ends the
  ## walk: the kernel stops there too, and the name observes as absent. A
  ## declared credential file is refused wherever it lies. A pattern-scoped
  ## enumeration is walked to its directory, the part before its NUL, which
  ## is all the kernel and the listing look up.
  ##
  ## Only a name the walk keeps inside the roots is then spelled as
  ## observation reads it (`physicalLocation`), because that spelling folds
  ## a `..` after a real directory by looking at the directory, wherever it
  ## is; for such a name it looks only at what the walk already did.
  ##
  ## One exception keeps honest PathSets that name the directories above
  ## the workspace (a shell's or a compiler's walk up its parents, which
  ## non-portable records keep): an existence probe of a PROPER ANCESTOR of
  ## an input root, without `..`, that is a directory. That a root exists
  ## already says so.
  let rebased =
    try: rebaseName(name, ctx)
    except WorkspacePathError as err:
      result.refusal = err.msg
      return
  let joined =
    if rebased.isAbsolute or ctx.cwd.len == 0: rebased
    else: ctx.cwd & "/" & rebased
  if not joined.isAbsolute:
    result.refusal = "a relative name and no working directory"
    return
  let walked = walkInsideRoots(joined, enumerated, roots, probe)
  result.refusal = walked.refusal
  result.bytes = walked.bytes
  if result.refusal.len == 0:
    result.location = physicalLocation(name, ctx)

proc publicationRefusalOf*(record: ActionResultRecord;
                           level: EvidenceLevel;
                           source: EvidenceSource): string =
  ## Why `record` may not cross hosts through the peer cache, or "" when it
  ## may: `repro_local_store.publicationRefusal`, the one rule every
  ## publisher and consumer applies (Edge-Derived-Identities.md §3.3a, §3.4
  ## item 1, §3.1, §3.6) -- the same rule the portable memo applies to its
  ## `rbpm-v2` records (`publication_rule.nim`). The producer asks it of the
  ## record it is about to publish, before computing a single identity; the
  ## consumer asks it of the record a peer served, with the level and source
  ## the issuer signed, whatever that producer's version or conformance.
  ##
  ## A record that read a DECLARED CREDENTIAL (`ffkCredential`) is refused:
  ## this cache identifies every input by its content (`observedIdentity`),
  ## and a credential is bound by its presence alone, its content never
  ## leaving the host (Edge-Derived-Identities.md §3.2, the amendment
  ## "configuration roots", item 11). Such a record crosses hosts through
  ## the portable memo, which identifies the credential by presence.
  for input in record.inputs:
    if input.metadata.kind == ffkCredential:
      return "the record reads " & input.path & ", a declared credential, " &
        "which is bound by its presence alone; the peer cache identifies " &
        "inputs by content, so the record is not published through it"
  publicationRefusal(record, level, source)

proc memoEntryRefusal*(entry: MemoEntry; record: ActionResultRecord): string =
  ## Why a memo entry another host published (or this node holds) may not
  ## be used across hosts, or "" when it may: an entry from before the
  ## published-trace record (versions 1-3: no evidence source, a PathSet
  ## without roles, identities without entry kind or executable bit), else
  ## the publication rule over its record with the level and source its
  ## issuer signed. Campaign M17 chunk 2: "readers refuse v1 for publication
  ## and consumption across hosts, as a miss with a diagnostic".
  if entry.formatVersion != 0 and
      entry.formatVersion < FirstPublishedTraceEntryVersion:
    return "the memo entry is version " & $entry.formatVersion & ", from " &
      "before the published-trace record (version " &
      $FirstPublishedTraceEntryVersion & "): it states no evidence source " &
      "and its path set does not keep declared inputs apart from observed " &
      "ones, so it is not used across hosts (Edge-Derived-Identities.md " &
      "§3.1, §3.3)"
  publicationRefusalOf(record, entry.evidenceLevel, entry.evidenceSource)

proc inputsStillMatch*(record: ActionResultRecord;
                       cwd: string): tuple[ok: bool; changed: string] =
  ## Whether every input the record names still observes as recorded, under
  ## the record's own policy. The publisher checks this before it computes
  ## identities: an input edited between execution and publish would
  ## otherwise pair the OLD outputs with the NEW content — a false hit
  ## waiting for the next consumer.
  for input in record.inputs:
    let location = recordedInputLocation(cwd, input.path)
    let current =
      if membershipTrackedDirectory(input.metadata):
        observeEnumeratedDirectory(location, record.policy)
      else:
        observeFile(location, record.policy)
    if current.metadata != input.metadata:
      return (false, input.path)
    if input.hasLocalHash and
        (not current.hasLocalHash or current.localHash != input.localHash):
      return (false, input.path)
  (true, "")

# ---------------------------------------------------------------------------
# Bundle codec (lookup -> installer hand-off).
# ---------------------------------------------------------------------------

proc putU32(dst: var seq[byte]; v: uint32) =
  for shift in countup(0, 24, 8):
    dst.add(byte((v shr uint32(shift)) and 0xff'u32))

proc getU32(data: openArray[byte]; pos: var int): uint32 =
  if pos + 4 > data.len:
    raise newException(ValueError, "truncated two-phase bundle")
  for i in 0 ..< 4:
    result = result or (uint32(data[pos + i]) shl uint32(i * 8))
  pos += 4

proc getBytes(data: openArray[byte]; pos: var int; n: int): seq[byte] =
  if n < 0 or pos + n > data.len:
    raise newException(ValueError, "truncated two-phase bundle")
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = data[pos + i]
  pos += n

proc encodeTwoPhaseBundle*(bundle: TwoPhaseBundle): seq[byte] =
  ## "RPTB" u16 version u32 entryLen entry u32 pathSetLen pathSet
  ## u32 idCount {u32 len bytes}* u32 blobCount {u32 len bytes}*
  for ch in TwoPhaseBundleMagic:
    result.add(byte(ord(ch)))
  result.add(byte(TwoPhaseBundleVersion and 0xff))
  result.add(byte(TwoPhaseBundleVersion shr 8))
  result.putU32(uint32(bundle.entryBytes.len))
  result.add(bundle.entryBytes)
  result.putU32(uint32(bundle.pathSetBytes.len))
  result.add(bundle.pathSetBytes)
  result.putU32(uint32(bundle.identities.len))
  for id in bundle.identities:
    result.putU32(uint32(id.len))
    for ch in id:
      result.add(byte(ord(ch)))
  result.putU32(uint32(bundle.blobs.len))
  for blob in bundle.blobs:
    result.putU32(uint32(blob.len))
    result.add(blob)

proc decodeTwoPhaseBundle*(data: openArray[byte]): TwoPhaseBundle =
  if data.len < 6:
    raise newException(ValueError, "truncated two-phase bundle")
  for i, ch in TwoPhaseBundleMagic:
    if data[i] != byte(ord(ch)):
      raise newException(ValueError, "not a two-phase bundle")
  let version = uint16(data[4]) or (uint16(data[5]) shl 8)
  if version != TwoPhaseBundleVersion:
    raise newException(ValueError,
      "unsupported two-phase bundle version " & $version)
  var pos = 6
  result.entryBytes = getBytes(data, pos, int(getU32(data, pos)))
  result.pathSetBytes = getBytes(data, pos, int(getU32(data, pos)))
  # Each identity / blob is at least its u32 length (repro_core/codec).
  let rawIds = getU32(data, pos)
  if not elementCountFits(rawIds, data.len - pos, 4):
    raise newException(ValueError,
      "two-phase bundle identity count exceeds remaining bytes")
  let ids = int(rawIds)
  if ids > MaxPathSetEntries:
    raise newException(ValueError, "two-phase bundle identity count too large")
  for _ in 0 ..< ids:
    let raw = getBytes(data, pos, int(getU32(data, pos)))
    var s = newString(raw.len)
    for i, b in raw:
      s[i] = char(b)
    result.identities.add(s)
  let rawBlobs = getU32(data, pos)
  if not elementCountFits(rawBlobs, data.len - pos, 4):
    raise newException(ValueError,
      "two-phase bundle blob count exceeds remaining bytes")
  let blobs = int(rawBlobs)
  if blobs > MaxMemoOutputs:
    raise newException(ValueError, "two-phase bundle blob count too large")
  for _ in 0 ..< blobs:
    result.blobs.add(getBytes(data, pos, int(getU32(data, pos))))
  if pos != data.len:
    raise newException(ValueError, "trailing bytes after two-phase bundle")

# ---------------------------------------------------------------------------
# Producer side.
# ---------------------------------------------------------------------------

proc contentHashOf(d: BlobDigest): ContentHash =
  toContentHash(bytes(d))

proc blobDigestOf(blob: CasBlobRef): BlobDigest =
  blobDigestFromBytes(blob.digest.bytes)

proc publishTwoPhase*(store: PeerMemoStore; cas: var CasStore;
                      record: ActionResultRecord;
                      ctx: TwoPhaseContext;
                      attestor: LeafProvider = nil;
                      evidenceLevel = elUnstated;
                      evidenceSource = UnstatedEvidence):
                      TwoPhasePublishOutcome =
  ## Publishes one freshly recorded execution into the two-phase stores.
  ##
  ## Refuses (returns `published = false` with a reason) rather than
  ## publishing anything it cannot stand behind:
  ##   * a record that may not leave this host at all
  ##     (`publicationRefusalOf`, campaign M17): made under `ffpTimestamp`,
  ##     a regular-file input without a content hash, monitor evidence other
  ##     than Level 0 (`evidenceLevel`, which the engine graded; a caller
  ##     that does not say is refused), an unstated evidence source
  ##     (`evidenceSource`, from the action's dependency policy), or no
  ##     observed input. Checked FIRST,
  ##     before any input is re-observed or hashed: publication never
  ##     computes content identities for such a record after the fact;
  ##   * a key that binds a `/nix/store` root by its path alone
  ##     (`TwoPhaseContext.unboundNixStoreRoot`): a consumer elsewhere could
  ##     match it with other bytes under that path;
  ##   * a record without CAS payloads (nothing a peer could restore);
  ##   * an output blob missing from the CAS;
  ##   * an input that no longer observes as recorded (edited since the
  ##     execution);
  ##   * an input that cannot be read (its identity would be meaningless).
  ##
  ##   * no issuer identity (`attestor` nil): an unattested entry is one
  ##     every consumer refuses (Distributed-Execution M7), so the memo
  ##     plane needs a node with a host identity (`tls=1`).
  ##
  ## On success the PathSet blob is in the CAS under its BLAKE3-256 digest,
  ## the memo entry is on disk under `(peerKey, strong)`, and `advertKeys`
  ## lists what the caller should advertise. Re-publishing the same
  ## execution is idempotent and never rewrites another selector's entry.
  let refusal = publicationRefusalOf(record, evidenceLevel, evidenceSource)
  if refusal.len > 0:
    return TwoPhasePublishOutcome(reason: "not published: " & refusal)
  let storeRefusal = unboundNixStoreRootRefusal(ctx.unboundNixStoreRoot)
  if storeRefusal.len > 0:
    return TwoPhasePublishOutcome(reason: "not published: " & storeRefusal)
  if attestor.isNil:
    return TwoPhasePublishOutcome(reason: "no issuer identity to attest " &
      "the entry with (the memoization plane requires tls=1)")
  if record.outputPayloadKind != opkCasBlobs:
    return TwoPhasePublishOutcome(reason: "record carries no output payloads")
  var outputDigests: seq[BlobDigest] = @[]
  for output in record.outputs:
    let d = blobDigestOf(output.blob)
    if not cas.casExists(contentHashOf(d)):
      return TwoPhasePublishOutcome(
        reason: "output blob missing from the CAS: " & output.path)
    outputDigests.add(d)
  let still = inputsStillMatch(record, ctx.cwd)
  if not still.ok:
    return TwoPhasePublishOutcome(
      reason: "input changed since execution: " & still.changed)
  let normalized =
    try:
      normalizeRecord(record, ctx)
    except CatchableError as err:
      return TwoPhasePublishOutcome(reason: "normalize failed: " & err.msg)
  # What a consumer receives is the NORMALIZED record, which drops the
  # workspace's ancestor existence probes; it has to pass the same rule the
  # consumer will apply to it. NOT redundant with the check above: a record
  # whose only inputs are such probes passes the rule as recorded and names
  # no observed input once normalized (`t_peer_cache_refuses_timestamp_
  # records_across_hosts`, "publishTwoPhase judges the NORMALIZED record").
  let normalizedRefusal = publicationRefusalOf(normalized, evidenceLevel,
    evidenceSource)
  if normalizedRefusal.len > 0:
    return TwoPhasePublishOutcome(reason: "not published: " &
      normalizedRefusal)
  let pathSet = pathSetOf(normalized, ctx)
  let pathSetBytes = encodePeerPathSet(pathSet)
  let pathSetDigest = digestOf(pathSetBytes)
  var identities: seq[string] = @[]
  for entry in pathSet:
    # The producer resolves names through its OWN root and cwd. A
    # normalized name rebases onto the producer root, which is where the
    # unnormalized record pointed.
    let id = entryIdentity(entry, ctx)
    if id == ReadOfUnreadable:
      return TwoPhasePublishOutcome(reason: "input unreadable: " & entry)
    identities.add(id)
  let stored = cas.casPut(pathSetBytes)
  if stored != contentHashOf(pathSetDigest):
    return TwoPhasePublishOutcome(reason: "CAS returned a different digest " &
      "for the path set blob")
  let strong = twoPhaseStrongFingerprint(ctx.peerKey, pathSetDigest, identities)
  var entry = MemoEntry(
    weakFingerprint: ctx.peerKey,
    pathSetDigest: pathSetDigest,
    strongFingerprint: strong,
    recordBytes: encodeActionResultRecord(normalized),
    outputDigests: outputDigests,
    evidenceLevel: evidenceLevel,
    evidenceSource: evidenceSource)
  try:
    attest(entry, attestor())
  except CatchableError as err:
    return TwoPhasePublishOutcome(reason: "cannot attest the entry: " &
      err.msg)
  result.newlyWritten = store.writeMemoEntry(entry)
  result.published = true
  result.entry = entry
  result.advertKeys.add(memoAdvertKey(ctx.peerKey))
  result.advertKeys.add(pathSetDigest)
  for d in outputDigests:
    result.advertKeys.add(d)

proc republishInstalled*(store: PeerMemoStore; cas: var CasStore;
                         bundle: TwoPhaseBundle): seq[BlobDigest] =
  ## After a successful install from a peer, keep serving what was fetched:
  ## the memo entry goes into this node's own memo store (unchanged, so its
  ## selector is the producer's) and the advertisement keys are returned.
  ## The PathSet and output blobs are already in the CAS. Never raises.
  try:
    let entry = decodeMemoEntry(bundle.entryBytes)
    if not cas.casExists(contentHashOf(entry.pathSetDigest)):
      return @[]
    for d in entry.outputDigests:
      if not cas.casExists(contentHashOf(d)):
        return @[]
    store.writeMemoEntry(entry)
    result.add(memoAdvertKey(entry.weakFingerprint))
    result.add(entry.pathSetDigest)
    for d in entry.outputDigests:
      result.add(d)
  except CatchableError:
    result = @[]

# ---------------------------------------------------------------------------
# Consumer side.
# ---------------------------------------------------------------------------

proc effective(limits: TwoPhaseLookupLimits): TwoPhaseLookupLimits =
  ## `limits` with every bound it leaves at zero (or below) at its default.
  const d = DefaultTwoPhaseLookupLimits
  result = limits
  if result.maxSelectors <= 0: result.maxSelectors = d.maxSelectors
  if result.maxPathSets <= 0: result.maxPathSets = d.maxPathSets
  if result.maxPathSetEntries <= 0:
    result.maxPathSetEntries = d.maxPathSetEntries
  if result.maxObservedEntries <= 0:
    result.maxObservedEntries = d.maxObservedEntries
  if result.maxHashedBytes <= 0: result.maxHashedBytes = d.maxHashedBytes
  if result.budgetMs <= 0: result.budgetMs = d.budgetMs

proc boundedOffer(offered: seq[PeerSelector]; cap: int): seq[PeerSelector] =
  ## At most `cap` of the `offered` selectors, taken round-robin across the
  ## peers that offered them, each peer's in the order it offered them, so
  ## one peer's long list does not crowd out the others. A list within the
  ## cap is kept as it is.
  if offered.len <= cap:
    return offered
  var peers: seq[PeerId] = @[]
  var lists: seq[seq[PeerSelector]] = @[]
  for item in offered:
    let at = peers.find(item.peerId)
    if at < 0:
      peers.add(item.peerId)
      lists.add(@[item])
    else:
      lists[at].add(item)
  var round = 0
  while result.len < cap:
    var took = false
    for list in lists:
      if round < list.len and result.len < cap:
        result.add(list[round])
        took = true
    if not took:
      break
    inc round

type
  LookupClock = ref object
    ## The wall-clock budget of one lookup, and what its peers left
    ## unanswered.
    started: MonoTime
    budgetMs: int
    outOfBudget: bool
      ## The lookup ran out of its budget: it stops.
    withheld: seq[PeerId]
      ## Peers that did not answer a request for something they offered in
      ## this lookup within the client's request timeout.

proc leftMs(clock: LookupClock): int =
  clock.budgetMs - int((getMonoTime() - clock.started).inMilliseconds)

proc awaitPeer(client: PeerCacheClient; clock: LookupClock; peerId: PeerId;
               asked: MonoTime; request: Future[Option[seq[byte]]]):
               Future[Option[seq[byte]]] {.async.} =
  ## The answer to one request of a lookup, `request`, which was made of
  ## `peerId` at `asked`, waited for no longer than the lookup has left.
  ## Empty when the lookup runs out of its budget first (`outOfBudget`);
  ## when it comes back empty only after the client's own request timeout,
  ## the peer did not answer, and is noted as withholding.
  let left = clock.leftMs()
  if left <= 0 or not await withTimeout(request, left):
    clock.outOfBudget = true
    return none(seq[byte])
  result = request.read()
  if result.isNone and
      (getMonoTime() - asked).inMilliseconds >= client.fetchTimeoutMs and
      peerId notin clock.withheld:
    clock.withheld.add(peerId)

proc fetchContent(client: PeerCacheClient; clock: LookupClock;
                  localRead: LocalStoreReader; offeredBy: seq[PeerId];
                  digest: BlobDigest): Future[Option[seq[byte]]] {.async.} =
  ## A content-plane blob: local store first, then each peer that offered
  ## the selector naming it, within the lookup's budget. Every peer reply
  ## is BLAKE3-verified by the client before it reaches us.
  if not localRead.isNil:
    let local = localRead(digest)
    if local.isSome and digestOf(local.get()) == digest:
      return local
  for peerId in offeredBy:
    if clock.leftMs() <= 0:
      clock.outOfBudget = true
      return none(seq[byte])
    let asked = getMonoTime()
    let fetched = await client.awaitPeer(clock, peerId, asked,
      client.requestFetchFrom(peerId, digest))
    if fetched.isSome or clock.outOfBudget:
      return fetched
  return none(seq[byte])

const
  BudgetCheckInterval = 64
    ## Entries placed or observed between two looks at the lookup's clock.

proc fetchTwoPhase*(client: PeerCacheClient; ctx: TwoPhaseContext;
                    localRead: LocalStoreReader = nil;
                    limits = DefaultTwoPhaseLookupLimits;
                    probe: ObservationProbe = nil):
                    Future[TwoPhaseFetchOutcome] {.async.} =
  ## Steps 1–4 of the two-phase lookup for one action (see the module doc).
  ## `localRead` consults the local CAS before the wire for PathSet and
  ## output blobs. Returns `hit = false` with a reason on every miss path;
  ## never raises for peer misbehaviour (a reply that fails a check is
  ## skipped and the next candidate tried).
  ##
  ## The serving peers choose the selectors, so everything the lookup does
  ## for them is bounded (`limits`, `TwoPhaseLookupLimits`): the selectors
  ## and PathSets it considers, the entries it places and observes, the
  ## bytes it hashes, and its wall-clock time. A PathSet is observed only
  ## when every name in it lies inside the action's input roots
  ## (`placeEntry`); otherwise it is a miss and nothing outside them is
  ## looked at. `probe` (tests only) sees every location the lookup looks
  ## at for a PathSet entry.
  var outcome = TwoPhaseFetchOutcome()
  if client.trustMode != tmTls:
    # Memo entries are accepted only with a verified issuer attestation,
    # which needs trust anchors; a CIDR-only node has none (and peers do
    # not answer an unauthenticated memo query).
    outcome.reason = "the memoization plane requires authenticated " &
      "issuers (tls=1)"
    return outcome
  let bounds = effective(limits)
  let clock = LookupClock(started: getMonoTime(), budgetMs: bounds.budgetMs)
  var reached: seq[string] = @[]
  let selectorsAsked = client.requestSelectors(ctx.peerKey)
  if not await withTimeout(selectorsAsked, bounds.budgetMs):
    outcome.limitReached = "time budget"
    outcome.reason = "no selectors within the lookup's time budget (" &
      $bounds.budgetMs & " ms)"
    return outcome
  let offered = selectorsAsked.read()
  outcome.selectorsOffered = offered.len
  if offered.len == 0:
    outcome.reason = "no peer holds a selector for this weak fingerprint"
    return outcome
  let considered = boundedOffer(offered, bounds.maxSelectors)
  if considered.len < offered.len:
    reached.add("selectors")
  var pathSetDigests: seq[BlobDigest] = @[]
  for item in considered:
    if item.selector.pathSetDigest notin pathSetDigests:
      if pathSetDigests.len >= bounds.maxPathSets:
        reached.add("path sets")
        break
      pathSetDigests.add(item.selector.pathSetDigest)
  let render = peerTargetRender(ctx)
  var roots: InputRoots
  var rootsKnown = false
  var placed = initTable[string, Placement]()
  var observed = initTable[string, string]()
  for psd in pathSetDigests:
    if clock.leftMs() <= 0:
      clock.outOfBudget = true
      break
    var offeringPeers: seq[PeerId] = @[]
    for item in considered:
      if item.selector.pathSetDigest == psd and item.peerId notin offeringPeers:
        offeringPeers.add(item.peerId)
    # Step 2: the PathSet blob, content-addressed.
    let psBytes = await client.fetchContent(clock, localRead, offeringPeers,
      psd)
    if clock.outOfBudget:
      break
    if psBytes.isNone:
      outcome.reason = "path set blob unavailable: " & $psd
      continue
    var pathSet: PeerPathSet
    try:
      pathSet = decodePeerPathSet(psBytes.get())
    except LegacyPeerFormatError as err:
      # An older producer's PathSet: well formed, never read across hosts
      # by this build (campaign M17 chunk 2). A miss, not a suspicion.
      inc outcome.legacyFormatMisses
      outcome.reason = "path set " & $psd & " is not used across hosts: " &
        err.msg
      continue
    except CatchableError as err:
      outcome.reason = "malformed path set " & $psd & ": " & err.msg
      continue
    if pathSet.len > bounds.maxPathSetEntries:
      if "path set entries" notin reached:
        reached.add("path set entries")
      outcome.reason = "path set " & $psd & " names " & $pathSet.len &
        " entries, more than one lookup looks at for one path set (" &
        $bounds.maxPathSetEntries & ")"
      continue
    var fresh = 0
    for entry in pathSet:
      if not placed.hasKey(entry):
        inc fresh
    if placed.len + fresh > bounds.maxObservedEntries:
      if "observed entries" notin reached:
        reached.add("observed entries")
      outcome.reason = "path set " & $psd & " would take the lookup past " &
        $bounds.maxObservedEntries & " entries looked at"
      continue
    if not rootsKnown:
      roots = inputRootsOf(ctx)
      rootsKnown = true
    # Where every name lies, before any identity is taken: a PathSet that
    # names anything outside the action's input roots is a miss as a
    # whole, and nothing outside them is looked at for it.
    var placements = newSeq[Placement](pathSet.len)
    var refusal = ""
    var newBytes = 0'i64
    try:
      for i, entry in pathSet:
        if placed.hasKey(entry):
          placements[i] = placed[entry]
        else:
          if placed.len mod BudgetCheckInterval == 0 and clock.leftMs() <= 0:
            clock.outOfBudget = true
            break
          let (enumerated, name, _) = splitPathSetEntry(entry)
          placements[i] = placeEntry(name, enumerated, ctx, roots, probe)
          placed[entry] = placements[i]
        if placements[i].refusal.len > 0:
          refusal = splitPathSetEntry(entry).name & ": " &
            placements[i].refusal
          break
        if not observed.hasKey(entry):
          newBytes += placements[i].bytes
    except CatchableError as err:
      outcome.reason = "cannot place path set " & $psd & ": " & err.msg
      continue
    if clock.outOfBudget:
      break
    if refusal.len > 0:
      inc outcome.confinementMisses
      outcome.reason = "path set " & $psd & " names " & refusal
      continue
    if outcome.bytesHashed + newBytes > bounds.maxHashedBytes:
      if "hashed bytes" notin reached:
        reached.add("hashed bytes")
      outcome.reason = "path set " & $psd & " would take the lookup past " &
        $bounds.maxHashedBytes & " bytes hashed"
      continue
    var identities = newSeq[string](pathSet.len)
    try:
      for i, entry in pathSet:
        if observed.hasKey(entry):
          identities[i] = observed[entry]
          continue
        if outcome.entriesObserved mod BudgetCheckInterval == 0 and
            clock.leftMs() <= 0:
          clock.outOfBudget = true
          break
        let location = placements[i].location
        if not probe.isNil:
          probe(location)
        identities[i] = observedIdentity(location,
          splitPathSetEntry(entry).enumerated, render)
        observed[entry] = identities[i]
        inc outcome.entriesObserved
        outcome.bytesHashed += placements[i].bytes
    except CatchableError as err:
      outcome.reason = "cannot observe path set " & $psd & ": " & err.msg
      continue
    if clock.outOfBudget:
      break
    inc outcome.pathSetsEvaluated
    # Step 3: the consumer's own strong fingerprint for this PathSet.
    let strong = twoPhaseStrongFingerprint(ctx.peerKey, psd, identities)
    var matching: seq[PeerSelector] = @[]
    for item in considered:
      if item.selector.pathSetDigest == psd and
          item.selector.strongFingerprint == strong:
        matching.add(item)
    if matching.len == 0:
      inc outcome.strongMisses
      outcome.reason = "strong fingerprint miss: no selector matches the " &
        "observed inputs of path set " & $psd
      continue
    # Step 4: the memo entry, then every output blob.
    for item in matching:
      if clock.leftMs() <= 0:
        clock.outOfBudget = true
        break
      let asked = getMonoTime()
      let entryBytes = await client.awaitPeer(clock, item.peerId, asked,
        client.requestMemoEntryFrom(item.peerId, ctx.peerKey, strong))
      if clock.outOfBudget:
        break
      if entryBytes.isNone:
        outcome.reason = "peer " & $item.peerId & " did not serve the entry"
        continue
      var entry: MemoEntry
      var record: ActionResultRecord
      # Every check below that fails is a REJECTION, REPORTED off-host, and
      # the serving peer is marked suspect (DET-2: a cache that quietly
      # drops a poisoned record teaches us nothing about who sent it).
      template report(trigger, why: string) =
        outcome.reason = why
        client.reportDetection(newEvidenceRecord(ecDetection,
          "peer-cache-memo", trigger,
          [("peer", $item.peerId), ("weakFingerprint", $ctx.peerKey),
           ("strongFingerprint", $strong), ("pathSetDigest", $psd),
           ("issuer", $entry.issuerHostId), ("reason", why)],
          payload = entryBytes.get()))
      template reject(trigger, why: string) =
        report(trigger, why)
        client.markPeerSuspect(item.peerId, trigger, why)
      var decodingRecord = false
      try:
        entry = decodeMemoEntry(entryBytes.get())
        decodingRecord = true
        record = decodeActionResultRecord(entry.recordBytes)
      except CatchableError as err:
        # A mixed-version fleet: an honest NEWER peer serves an entry (or a
        # record inside one) in a format this build does not read. Well
        # formed for its writer, so a plain miss — no detection, no
        # suspicion (Distributed-Execution M1). Anything else that fails to
        # decode is malformed or forged, and rejected as before.
        let newer =
          if decodingRecord: actionRecordIsNewerFormat(entry.recordBytes)
          else: memoEntryIsNewerFormat(entryBytes.get())
        if newer.newer:
          inc outcome.newerFormatMisses
          outcome.reason = "peer " & $item.peerId & " serves a " &
            (if decodingRecord: "record" else: "memo entry") &
            " in a newer format (version " & $newer.version &
            ") than this build reads: a miss"
          continue
        reject("selector-validation-failed", "malformed memo entry: " &
          err.msg)
        continue
      if entry.weakFingerprint != ctx.peerKey or
          entry.pathSetDigest != psd or entry.strongFingerprint != strong:
        reject("memo-selector-mismatch",
          "memo entry does not describe the requested selector")
        continue
      let verdict = verifyAttestation(entry, client.trustAnchorSet,
        client.revokedIssuers)
      if verdict.expired:
        # Judged at OUR clock the issuer's leaf has expired (threat model
        # G15). Refused and reported, but an expired attestation is not
        # evidence that the serving peer forged anything: no suspicion.
        report("memo-attestation-expired", verdict.reason)
        continue
      if not verdict.ok:
        reject("memo-issuer-unbound", verdict.reason)
        continue
      # The record's inputs are the PathSet's names, roles aside: compared
      # by name first, so no name of the record is resolved on this host
      # (`pathSetOf` asks which inputs are declared) unless the lookup
      # placed it.
      var recordEntries: seq[string] = @[]
      for input in record.inputs:
        recordEntries.add(pathSetEntryOf(input))
      if canonicalPathSet(recordEntries) != withoutRoles(pathSet):
        reject("selector-validation-failed",
          "memo entry record disagrees with its path set")
        continue
      let ownPathSet = pathSetOf(record, ctx)
      if record.outputPayloadKind != opkCasBlobs or
          record.outputs.len != entry.outputDigests.len:
        reject("selector-validation-failed",
          "memo entry carries no restorable outputs")
        continue
      var consistent = true
      for i, output in record.outputs:
        if blobDigestOf(output.blob) != entry.outputDigests[i]:
          consistent = false
      if not consistent:
        reject("selector-validation-failed",
          "memo entry output digests disagree with its record")
        continue
      # Campaign M17 (Edge-Derived-Identities.md §3.6): a record that may not
      # cross hosts is refused HERE, whatever produced it -- an older
      # producer that published timestamp-policy or Level-1 records, or a
      # non-conforming one. Judged after every consistency check above, so a
      # malformed or relabelled entry is still rejected and reported rather
      # than passing as a plain miss, and before any output blob is fetched,
      # so nothing it names is materialised. Not suspicion: an honest older
      # producer serves exactly this.
      let ruleRefusal = memoEntryRefusal(entry, record)
      if ruleRefusal.len > 0:
        inc outcome.publicationRuleMisses
        outcome.reason = "peer " & $item.peerId & " serves a record this " &
          "host does not accept from another host: " & ruleRefusal
        continue
      # The PathSet names its declared inputs by their role; this action's
      # own declared inputs must be the same ones (Edge-Derived-Identities.md
      # §3.1). A producer whose action declared others under the same weak
      # fingerprint is honest about a different action: a miss, no
      # suspicion.
      if ownPathSet != pathSet:
        inc outcome.declaredSetMisses
        outcome.reason = "peer " & $item.peerId & " serves a record whose " &
          "declared inputs are not this action's: a miss"
        continue
      var blobs: seq[seq[byte]] = @[]
      var complete = true
      for i, d in entry.outputDigests:
        let payload = await client.fetchContent(clock, localRead,
          @[item.peerId], d)
        if clock.outOfBudget:
          complete = false
          break
        if payload.isNone or
            uint64(payload.get().len) != record.outputs[i].blob.sizeBytes:
          complete = false
          outcome.reason = "output blob unavailable: " & $d
          break
        blobs.add(payload.get())
      if clock.outOfBudget:
        break
      if not complete:
        continue
      outcome.hit = true
      outcome.reason = ""
      outcome.peerId = item.peerId
      outcome.limitReached = reached.join(", ")
      outcome.bundle = TwoPhaseBundle(entryBytes: entryBytes.get(),
        pathSetBytes: psBytes.get(), identities: identities, blobs: blobs)
      return outcome
    if clock.outOfBudget:
      break
  if clock.outOfBudget:
    reached.add("time budget")
    outcome.reason = "the lookup ran out of its time budget (" &
      $bounds.budgetMs & " ms)"
    # A peer that offered selectors and then did not answer for what they
    # name held this lookup up: suspect, and reported. One that answered,
    # even without the blob, is not.
    for peerId in clock.withheld:
      client.markPeerSuspect(peerId, "selector-withheld",
        "offered selectors for " & $ctx.peerKey & ", then did not answer " &
        "for what they name within the lookup's time budget")
      outcome.withholdingPeers.add(peerId)
  outcome.limitReached = reached.join(", ")
  return outcome
