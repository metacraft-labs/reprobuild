## `ReprobuildBackend`: the operations the agent host delegates, performed
## with Reprobuild (ReproOS-Agent-Harbor-Integration M3 deliverable 3, M4's
## restart preview).
##
## - ownership: an installed path (or the active application's executable)
##   resolves through `ownership.resolveOwnership`;
## - checkout: `checkout.createCheckout` into the workspace the host made;
## - build and test: the `repro` binary, run in the workspace's package
##   directory with a PREVIEW store, so a build of the change publishes its
##   output beside, never over, the installed prefix;
## - preview (supervised restart): run the change's built executable from
##   the preview store with its own HOME and XDG directories, so the
##   preview neither reads nor writes the user's active state.
##
## Every child runs without a shell, with a bounded wall time, and with
## its output captured.

import std/[algorithm, json, os, osproc, posix, sets, strtabs, strutils, tables, times]

import repro_core/ambient_execution
import repro_agent_protocol
import repro_project_dsl/install_mirror_resolver

import repro_remix
from std/asyncdispatch import poll
import repro_remix_registry/submission
import repro_peer_cache/auth as peerAuth

import ./[ownership, checkout, preview_strategy, process_tree, stage]

type
  NamedRelease* = object
    ## A release `remix.capture` made for a registry.
    draft*: string          ## hex release id of the staged change
    manifestPath*: string

  ReprobuildBackend* = ref object of Backend
    reproExe*: string
      ## The `repro` binary of the active generation.
    storeRoot*: string
      ## The installed store, read only.
    catalogRoots*: seq[string]
      ## Recipes roots of the active generation.
    previewStoreRoot*: string
      ## Where builds of changes publish.
    activeAppPath*: string
      ## The focused application's executable, as the consent surface
      ## captured it at invocation (`context.active-app`).
    timeoutSeconds*: int
    checkouts*: Table[string, Checkout] ## by workspace root
    extraEnv*: seq[(string, string)]
      ## Added to every child environment (tool PATH, provisioning mode).
    driver*: GenerationDriver
      ## The generation system changes are activated in (M5).
    overlayRoot*: string
      ## Where staged overlays (signed draft Remix manifests and their
      ## patch blobs) are kept, private to this machine.
    remixKey*: PeerKeypair
      ## The local author key staged overlays are signed with.
    remixAccount*: Digest32
      ## The `PrincipalId` `remixKey` belongs to: the account releases are
      ## submitted as. The id of the key itself, unless the key was added
      ## to an older account.
    catalogSources*: Table[string, CatalogSource]
      ## Recipes root -> where it comes from. A release for a registry
      ## names its original by it; without an entry none is made.
    staged*: Table[string, StagedChange] ## by hex release id
    named*: Table[string, NamedRelease] ## by hex release id
    submitSeconds*: int = 60
      ## How long a registry may take for one record, connecting included.
    blocked*: HashSet[string]
      ## Hex release ids under a blocking verdict or revocation (Remix
      ## Invariant I-7), as trust policy reports them.
    compositionParents*: Table[string, seq[string]]
      ## Workspace root -> the releases a composed workspace was built from.
    hcr*: HcrAdvertisement
      ## What the focused application's HCR agent advertised, if one
      ## connected; decides between HCR and restart (`preview_strategy`).

proc newReprobuildBackend*(reproExe, storeRoot: string;
                           catalogRoots: seq[string];
                           previewStoreRoot: string;
                           timeoutSeconds = 1800): ReprobuildBackend =
  ReprobuildBackend(reproExe: reproExe, storeRoot: storeRoot,
                    catalogRoots: catalogRoots,
                    previewStoreRoot: previewStoreRoot,
                    timeoutSeconds: timeoutSeconds)

proc failed(detail: string): OpResult =
  OpResult(status: osFailed, detail: detail)

proc tail(s: string; n = 8192): string =
  if s.len <= n: s else: s[^n .. ^1]

const CancelGraceMs* = 2000
  ## How long a cancelled or timed-out operation's process tree has, after
  ## SIGTERM, to exit before it is killed.

proc run(b: ReprobuildBackend; exe: string; args: seq[string]; cwd: string;
         env: StringTableRef): tuple[code: int; output: string] =
  ## Run `exe` with `args`, capturing stdout and stderr together, killing it
  ## after `timeoutSeconds`. Output is drained as it arrives (`hasData` is a
  ## `select` on the pipe, and `posix.read` returns what is there), so a
  ## chatty child cannot fill the pipe and a silent one cannot outlive its
  ## deadline. It waits at the host's cancellation checkpoint, so a
  ## cancelled operation's whole process tree is sent SIGTERM, given
  ## `CancelGraceMs`, then killed (`process_tree`), and `OperationCancelled`
  ## raised; what it printed is discarded with
  ## it. A timeout stops the tree the same way. Ambient by necessity for now (see `checkout.git`):
  ## the executables are the active generation's.
  let p = uncontrolledStartProcess(exe, workingDir = cwd, args = args,
                                   env = env, options = {poStdErrToStdOut})
  defer: p.close()
  var output = ""
  var buf: array[4096, char]
  let fd = cint(p.outputHandle)
  let deadline = epochTime() + float(b.timeoutSeconds)
  template stopCancelled() =
    terminateProcessTree(p.processID, CancelGraceMs)
    discard p.waitForExit()
    b.raiseCancelled()
  while true:
    if p.hasData:
      let n = posix.read(fd, addr buf[0], buf.len)
      if n > 0:
        output.add buf.toOpenArray(0, n - 1).join("")
        if b.checkpoint(0):
          stopCancelled()
        continue
      if n == 0:
        break # EOF: the child closed its output
    elif not p.running:
      # Exited; drain whatever is still buffered.
      while p.hasData:
        let n = posix.read(fd, addr buf[0], buf.len)
        if n <= 0: break
        output.add buf.toOpenArray(0, n - 1).join("")
      break
    if epochTime() > deadline:
      terminateProcessTree(p.processID, CancelGraceMs)
      discard p.waitForExit()
      return (124, output & "\n[killed after " & $b.timeoutSeconds & "s]\n")
    if b.checkpoint():
      stopCancelled()
  (p.waitForExit(), output)

proc childEnv(b: ReprobuildBackend; overrides: openArray[(string, string)]):
    StringTableRef =
  result = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    result[k] = v
  for (k, v) in b.extraEnv:
    result[k] = v
  for (k, v) in overrides:
    result[k] = v

proc checkoutOf(b: ReprobuildBackend; ws: Workspace): Checkout =
  if not b.checkouts.hasKey(ws.root):
    raise newException(KeyError, "workspace " & ws.id & " has no checkout")
  b.checkouts[ws.root]

proc renderOwnershipDetail(r: OwnershipRecord): string =
  for (k, v) in [("package", r.package), ("version", r.version),
                 ("adapter", r.adapter), ("prefix", r.prefixId),
                 ("prefix-path", r.prefixPath), ("receipt", r.receiptDigest),
                 ("recipe", r.recipeName), ("recipe-dir", r.recipeDir),
                 ("recipe-tree", r.recipeTreeDigest)]:
    result.add k & "=" & v & "\n"
  for g in r.homeGenerations:
    result.add "home-generation=" & g & "\n"
  for p in r.pending:
    result.add "pending=" & p & "\n"

proc ownershipFor(b: ReprobuildBackend; target: string): OwnershipRecord =
  ## `active-app` resolves the focused application's executable; a package
  ## name resolves that package's recipe output in the catalog.
  if target == ActiveAppTarget:
    if b.activeAppPath.len == 0:
      raise newException(OwnershipError, "no active application was captured")
    return resolveOwnership(b.storeRoot, b.catalogRoots, b.activeAppPath)
  for root in b.catalogRoots:
    let info = readRealizationInfoFile(root, target)
    if info.storeRelativePath.len > 0:
      return resolveOwnership(b.storeRoot, b.catalogRoots,
                              b.storeRoot / info.storeRelativePath)
  raise newException(OwnershipError, "no-recipe: no installed output of " &
    target & " in the catalog roots")

method resolveOwnership*(b: ReprobuildBackend; target: string): OpResult =
  try:
    OpResult(status: osCompleted, output: renderOwnershipDetail(
      b.ownershipFor(target)))
  except OwnershipError as e:
    failed(e.msg)

method createCheckout*(b: ReprobuildBackend; package, root: string): OpResult =
  ## `package` is the recipe name the provider resolved ownership of.
  try:
    let rec = b.ownershipFor(package)
    let co = createCheckout(rec, root, storeRoot = b.storeRoot)
    b.checkouts[root] = co
    OpResult(status: osCompleted, output: "base=" & co.baseCommit & "\n" &
      renderOwnershipDetail(rec))
  except OwnershipError as e:
    failed(e.msg)
  except CheckoutError as e:
    failed(e.msg)

method diff*(b: ReprobuildBackend; ws: Workspace): OpResult =
  try:
    OpResult(status: osCompleted, output: diffAgainstBase(b.checkoutOf(ws).root))
  except CheckoutError, KeyError:
    failed(getCurrentExceptionMsg())

proc previewOutput(co: Checkout): string =
  ## The preview store path the latest build of the change published, from
  ## the sidecar the install mirror wrote beside the workspace's recipe.
  readRealizationInfoFile(co.root, co.ownership.recipeName).storeRelativePath

proc reproIn(b: ReprobuildBackend; co: Checkout; args: seq[string]): OpResult =
  let env = b.childEnv([("REPRO_STORE_ROOT", b.previewStoreRoot),
                        ("REPRO_INSTALL_MIRROR_MODE", "hashed")])
  let (code, output) = b.run(b.reproExe, args, co.packageDir, env)
  if code != 0:
    return OpResult(status: osFailed, detail: "repro " & args.join(" ") &
      " exited " & $code, output: output.tail)
  OpResult(status: osCompleted, detail: co.previewOutput, output: output.tail)

method runBuild*(b: ReprobuildBackend; ws: Workspace; op: Operation): OpResult =
  ## `repro build [target]` in the workspace. `detail` is the preview
  ## store path of the change's output.
  try:
    let co = b.checkoutOf(ws)
    var args = @["build"]
    if op.arg("target").len > 0:
      args.add op.arg("target")
    b.reproIn(co, args)
  except KeyError:
    failed(getCurrentExceptionMsg())

method runTest*(b: ReprobuildBackend; ws: Workspace; op: Operation): OpResult =
  ## `repro build <target>` for a named test edge (default `test`).
  try:
    let co = b.checkoutOf(ws)
    let target = if op.arg("target").len > 0: op.arg("target") else: "test"
    b.reproIn(co, @["build", target])
  except KeyError:
    failed(getCurrentExceptionMsg())

method preview*(b: ReprobuildBackend; ws: Workspace; op: Operation): OpResult =
  ## Preview the change. The strategy is decided first
  ## (`choosePreviewStrategy`) and reported in `detail` with its reason.
  ##
  ## Restart preview: run `executable` (prefix-relative, e.g. `bin/hello`)
  ## from the change's preview output with its own HOME and XDG directories
  ## under the workspace, so it neither reads nor writes the user's state.
  ## With `baseline=1` the same run uses the INSTALLED prefix instead: the
  ## "before" the user compares against. `preview.stop` has nothing to stop
  ## for a run-to-completion preview and succeeds.
  ##
  ## An HCR decision is reported and refused: driving `repro hcr
  ## coordinate` against the running application is not wired yet.
  if op.kind == okPreviewStop:
    return OpResult(status: osCompleted)
  try:
    let co = b.checkoutOf(ws)
    let baseline = op.arg("baseline") == "1"
    let decision =
      if baseline: PreviewDecision(strategy: psRestart,
                                   reason: "baseline of the installed package")
      else: choosePreviewStrategy(hostDirectProfile(), b.hcr,
                                  changedPathsOf(diffAgainstBase(co.root)))
    let head = "strategy=" & $decision.strategy & " reason=" &
               decision.reason.escape & " "
    if decision.strategy == psHcr:
      return failed(head & "hcr preview is not wired to the coordinator yet")
    let prefix =
      if baseline: co.ownership.prefixPath
      else:
        let rel = co.previewOutput
        if rel.len == 0:
          return failed(head & "the change has not been built")
        b.previewStoreRoot / rel
    let exeRel = op.arg("executable")
    if not isCanonicalRelPath(exeRel):
      return failed("path-escape: executable " & exeRel.escape)
    let exe = resolveBeneath(expandFilename(prefix), exeRel)
    let home = co.root / ".reproos-agent" / "preview-home"
    removeDir(home)
    for d in ["", "config", "data", "state", "cache", "run"]:
      createDir(home / d)
    let env = b.childEnv([("HOME", home),
      ("XDG_CONFIG_HOME", home / "config"), ("XDG_DATA_HOME", home / "data"),
      ("XDG_STATE_HOME", home / "state"), ("XDG_CACHE_HOME", home / "cache"),
      ("XDG_RUNTIME_DIR", home / "run")])
    var args: seq[string]
    if op.arg("args").len > 0:
      args = op.arg("args").split('\0')
    let (code, output) = b.run(exe, args, home, env)
    OpResult(status: (if code == 0: osCompleted else: osFailed),
             detail: head & "exit=" & $code & " prefix=" &
               prefix.relativePath(if baseline: b.storeRoot
                                   else: b.previewStoreRoot),
             output: output.tail)
  except AgentRefusal as e:
    failed($e.reason & ": " & e.msg)
  except CheckoutError, KeyError, OSError:
    failed(getCurrentExceptionMsg())

# ---------------------------------------------------------------------
# Generations (M5).

method activeGeneration*(b: ReprobuildBackend): string =
  if b.driver.isNil: "" else: b.driver.current()

proc runHealthCheck(b: ReprobuildBackend; h: HealthCheck): tuple[ok: bool;
                                                               why: string] =
  ## One declared check against the generation that is now current. Home
  ## generations have launchers and files, not units or sockets: those
  ## kinds need a system generation and are refused, never skipped.
  let bin = b.driver.launcherDir()
  case h.kind
  of hcCommandExitZero:
    let argv = h.target.split(' ')
    let cmd = bin / argv[0]
    if argv[0].len == 0 or '/' in argv[0] or not fileExists(cmd):
      return (false, "no launcher " & argv[0].escape & " in the generation")
    let saved = b.timeoutSeconds
    b.timeoutSeconds = int(h.timeoutSeconds)
    defer: b.timeoutSeconds = saved
    let (code, output) = b.run(cmd, argv[1 .. ^1], bin, b.childEnv([]))
    if code != 0:
      return (false, "command-exit-zero " & h.target.escape & " exited " &
        $code & ": " & output.tail(512))
    (true, "")
  of hcPathExists:
    if not isCanonicalRelPath(h.target):
      return (false, "path-exists target is not a relative path")
    if not fileExists(bin.parentDir / h.target) and
        not dirExists(bin.parentDir / h.target):
      return (false, "path-exists " & h.target & " is missing")
    (true, "")
  of hcUnitActive, hcUnitNotFailed, hcSocketListening:
    (false, $h.kind & " needs a system generation")

proc stageChange(b: ReprobuildBackend; ws: Workspace; op: Operation): OpResult =
  let co = b.checkoutOf(ws)
  let diff = diffAgainstBase(co.root)
  let patch = recipeRelativePatch(diff, co.ownership.recipeName)
  let health = parseHealthChecks(op.arg("health"))
  # The interface identity of the ORIGINAL recipe: what the overlay
  # patches. Read from a pristine checkout, never from the edited one.
  let pristine = co.root / ".reproos-agent" / "pristine"
  removeDir(pristine)
  discard createCheckout(co.ownership, pristine, storeRoot = b.storeRoot)
  let graphEnv = b.childEnv([("REPRO_STORE_ROOT", b.previewStoreRoot)])
  let (gcode, graph) = b.run(b.reproExe, @["graph", "--format=json"],
                             pristine / co.ownership.recipeName, graphEnv)
  if gcode != 0:
    return failed("repro graph exited " & $gcode & ": " & graph.tail(1024))
  let identity = interfaceIdentityFromGraphJson(graph)
  # Build the change into the installed store, beside the original.
  let env = b.childEnv([("REPRO_STORE_ROOT", b.storeRoot),
                        ("REPRO_INSTALL_MIRROR_MODE", "hashed")])
  var args = @["build"]
  if op.arg("target").len > 0:
    args.add op.arg("target")
  let (code, output) = b.run(b.reproExe, args, co.packageDir, env)
  if code != 0:
    return OpResult(status: osFailed, detail: "repro " & args.join(" ") &
      " exited " & $code, output: output.tail)
  let rel = co.previewOutput
  if rel.len == 0 or rel == co.ownership.prefixPath.relativePath(b.storeRoot):
    return failed("the change built no new prefix")
  var parents: seq[Digest32]
  for hex in b.compositionParents.getOrDefault(ws.root, @[]):
    parents.add Digest32(b.staged[hex].releaseId)
  let m = draftManifest(co.ownership, identity, patch, op.arg("intent"),
                        currentRealizationPlatformTag(), health,
                        keyIdOf(b.remixKey), parents)
  let (rid, path) = writeOverlay(b.overlayRoot, m, patch, b.remixKey)
  var change = StagedChange(package: co.ownership.recipeName,
    baseGeneration: b.activeGeneration(), patch: patch,
    catalogRoot: co.ownership.catalogRoot,
    workspaceRoots: @[ws.root],
    changedPaths: changedPathsOf(diff), prefixRel: rel,
    prefixPath: b.storeRoot / rel, releaseId: rid, manifestPath: path,
    healthChecks: m.healthChecks)
  if b.staged.hasKey(toHex(rid)):
    # The same change from another workspace is the same release.
    for root in b.staged[toHex(rid)].workspaceRoots:
      if root notin change.workspaceRoots: change.workspaceRoots.add root
  b.staged[toHex(rid)] = change
  OpResult(status: osCompleted, detail: "release=" & toHex(rid) &
    " prefix=" & rel, output: patch, release: toHex(rid))

proc verifiedAt(path: string): tuple[bytes: string; release: VerifiedManifest] =
  ## The signed release stored at `path`, checked, with the bytes checked.
  result.bytes = readFile(path)
  result.release = decodeAndVerify(
    result.bytes.toOpenArrayByte(0, result.bytes.high))

type Activation = object
  ## An activation past its commit point, as a later host needs it.
  release, manifestPath: string
  package, prefixPath: string
  base: string     ## the generation it started from
  previous: string ## the generation to go back to, `base` as a rule
  next: string     ## the generation switched to, "" until it is known
  checking: bool   ## a later host has begun to run the checks

proc encode(a: Activation): string = $(%*{"release": a.release,
  "manifest": a.manifestPath, "package": a.package, "prefix": a.prefixPath,
  "base": a.base, "previous": a.previous, "next": a.next,
  "checking": a.checking})

proc decodeActivation(s: string): Activation =
  let j = parseJson(s)
  Activation(release: j["release"].getStr, manifestPath: j["manifest"].getStr,
    package: j["package"].getStr, prefixPath: j["prefix"].getStr,
    base: j["base"].getStr, previous: j["previous"].getStr,
    next: j["next"].getStr, checking: j["checking"].getBool)

proc keepIfHealthy(b: ReprobuildBackend; checks: seq[HealthCheck];
                   previous: string): string =
  ## Run the checks against the generation switched to. The first that fails,
  ## or cannot be run, makes `previous` current again; returns why, "" for a
  ## healthy generation. Raises when the way back fails too.
  for h in checks:
    try:
      let (ok, why) = b.runHealthCheck(h)
      if not ok: result = why
    except CatchableError as e:
      result = "a health check could not run: " & e.msg
    if result.len > 0:
      b.driver.rollbackTo(previous)
      return

proc activate(b: ReprobuildBackend; op: Operation): OpResult =
  if not b.staged.hasKey(op.target):
    return failed("no staged change " & op.target)
  let change = b.staged[op.target]
  let base = b.driver.current()
  # A generation that failed its checks and could not be left is no place to
  # go back to: this activation then goes back where that one had to.
  var previous = base
  if not b.execution.isNil and b.execution.earlier.len > 0:
    let owed = decodeActivation(b.execution.earlier)
    if owed.next == base: previous = owed.previous
  var act = Activation(release: op.target, manifestPath: change.manifestPath,
    package: change.package, prefixPath: change.prefixPath,
    base: base, previous: previous)
  # The commit point (§"Cancellation"): cancelled before it, the active
  # generation is untouched; after it, the switch completes or rolls back,
  # in this host or, after a crash, in the next (`recover`).
  b.commit(act.encode)
  try:
    act.next = b.driver.switchTo(change)
  except CatchableError as e:
    act.next = b.driver.current()
    if act.next != previous:
      b.progress(act.encode)
      b.driver.rollbackTo(previous)
    b.settled()
    return failed("the switch failed: " & e.msg)
  b.progress(act.encode)
  let why = b.keepIfHealthy(change.healthChecks, previous)
  b.settled()
  if why.len > 0:
    return failed("health check failed (" & why & "); rolled back to " &
      "generation " & previous)
  OpResult(status: osCompleted, detail: "generation=" & act.next &
    " previous=" & previous, generation: act.next, previous: previous)

method recover*(b: ReprobuildBackend; recovery: string;
                progress: proc (recovery: string)): string =
  ## Finish an activation a crash interrupted (§"Crash recovery").
  if b.driver.isNil:
    raise newException(StageError, "this host has no generation driver")
  var act = decodeActivation(recovery)
  let now = b.driver.current()
  if now == act.previous:
    # Before the switch, or the way back was taken already.
    return if act.next.len == 0: "abandoned" else: "rolled-back"
  if act.next.len == 0 and now == act.base:
    b.driver.rollbackTo(act.previous) # still owed from the one before
    return "rolled-back"
  let candidate =
    if act.next.len > 0: now == act.next
    else: b.driver.uses(act.package, act.prefixPath)
  if not candidate:
    return "superseded" # another generation was made current since
  if act.checking:
    # An earlier start ended while it ran the checks, perhaps by them. The
    # host must come up for the user to reach it.
    b.driver.rollbackTo(act.previous)
    return "rolled-back"
  act.next = now
  act.checking = true
  progress(act.encode)
  # The checks of the release the user approved. Without them nothing shows
  # that the generation is healthy.
  var checks: seq[HealthCheck]
  try:
    let stored = verifiedAt(act.manifestPath).release
    if toHex(Digest32(stored.id)) != act.release:
      raise newException(StageError, "not the approved release")
    checks = stored.manifest.healthChecks
  except CatchableError:
    b.driver.rollbackTo(act.previous)
    return "rolled-back"
  if b.keepIfHealthy(checks, act.previous).len > 0: "rolled-back"
  else: "completed"

method generation*(b: ReprobuildBackend; ws: Workspace;
                   op: Operation): OpResult =
  if b.driver.isNil:
    return failed("this host has no generation driver")
  try:
    case op.kind
    of okGenerationStage: b.stageChange(ws, op)
    of okGenerationActivate: b.activate(op)
    of okGenerationRollback:
      let previous = b.driver.current()
      b.driver.rollbackTo(op.target)
      b.settled() # the user chose: no earlier activation is to be undone
      let now = b.driver.current()
      OpResult(status: osCompleted, detail: "generation=" & now,
               generation: now, previous: previous)
    else: failed("not a generation operation")
  except StageError, CheckoutError, RemixError, KeyError, OSError:
    failed(getCurrentExceptionMsg())

proc strOf(b: openArray[byte]): string =
  result = newString(b.len)
  for i, x in b: result[i] = char(x)

proc overlayDir(b: ReprobuildBackend; rid: string): string =
  b.staged[rid].manifestPath.parentDir

proc nameRelease(b: ReprobuildBackend; op: Operation): OpResult =
  ## `remix.capture` with a name: the staged change as a release of its own.
  let draftId = op.arg("release")
  let change = b.staged[draftId]
  let stored = verifiedAt(change.manifestPath).release
  if toHex(Digest32(stored.id)) != draftId:
    return failed("the stored change is not " & draftId)
  let draft = stored.manifest
  if draft.parents.len > 0:
    return failed("this change was composed from releases on this machine, " &
      "which no registry has")
  let m = registryManifest(draft, op.arg("name"), op.arg("version"),
    op.arg("license"), b.catalogSources.getOrDefault(change.catalogRoot))
  let (rid, path) = writeOverlay(b.overlayRoot, m, change.patch, b.remixKey)
  b.named[toHex(rid)] = NamedRelease(draft: draftId, manifestPath: path)
  # What publishing would make public, for the user to read before that.
  # Free text is quoted, so it can't pass for another line.
  let original = m.targets[0].original
  var text = "name=" & m.remixName & "\nversion=" & m.version &
    "\nlicense=" & m.license & "\noriginal=" & original.package & " from " &
    original.catalogRemote & " at " & original.catalogRevision &
    "\nintent=" & m.intent.escape & "\n"
  for h in m.healthChecks:
    text.add "health=" & $h.kind & " " & h.target.escape & "\n"
  OpResult(status: osCompleted, detail: "release=" & toHex(rid),
           output: text & "\n" & change.patch, release: toHex(rid))

proc accountId(b: ReprobuildBackend): string =
  toHex(if b.remixAccount == default(Digest32): Digest32(keyIdOf(b.remixKey))
        else: b.remixAccount)

proc submitRelease(b: ReprobuildBackend; ws: Workspace; op: Operation): OpResult =
  ## `remix.submit`: hand exactly the approved release to exactly the
  ## registry the plan names. The host keeps no registry credential yet, so
  ## a registry that asks for one refuses.
  let rid = op.arg("release")
  if not b.named.hasKey(rid):
    return failed("no release " & rid & " was made for a registry")
  let r = b.named[rid]
  if ws.root notin b.staged[r.draft].workspaceRoots:
    return failed("release " & rid & " is not of this workspace")
  if op.arg("account") != b.accountId:
    return failed("this host holds no key of account " & op.arg("account"))
  if rid in b.blocked or r.draft in b.blocked:
    return failed("release " & rid & " is blocked")
  let dir = r.manifestPath.parentDir
  let registry = op.arg("registry")
  # The bytes are checked again as they leave: the id the user approved is
  # the id of what is sent.
  let (envelope, verified) = verifiedAt(r.manifestPath)
  if toHex(Digest32(verified.id)) != rid:
    return failed("the stored release is not " & rid)
  if verified.authors != @[keyIdOf(b.remixKey)]:
    return failed("release " & rid & " was signed with another key than " &
      "the one this host holds for the account")
  let m = verified.manifest
  for (name, value) in {"name": m.remixName, "version": m.version,
                        "license": m.license}:
    if value != op.arg(name):
      return failed("the " & name & " of release " & rid & " is " & value)
  var records: seq[(string, string)]
  for p in m.patches:
    let blob = readFile(dir / "blobs" / toHex(p.blob.id))
    if blobId(blob.toOpenArrayByte(0, blob.high)) != p.blob.id:
      return failed("a stored patch of " & rid & " has changed")
    records.add ("blob", blob)
  records.add ("release", envelope)
  let target =
    try: openRegistry(registry)
    except CatchableError as e:
      return failed("nothing was sent to " & registry & ": " & e.msg.tail(512))
  # The commit point (§"Cancellation"): cancelled before it, nothing has
  # been sent; a record that is on its way can't be taken back.
  b.commit()
  let e = b.execution
  let wait = proc (ms: int) =
    # The host's own loop where there is one, so that it goes on serving.
    if e.isNil or not e.hasPump: poll(ms)
    else: discard b.checkpoint(ms)
  for i, (kind, bytes) in records:
    let a = target.sendRecord(kind, bytes, wait, b.submitSeconds)
    if a.status == 202:
      continue
    let http = " (HTTP " & $a.status & ")"
    var said =
      if not a.reached:
        "the " & kind & " was not sent to " & registry & ": " & a.problem.tail(512)
      elif a.status == 0:
        "no answer from " & registry & " for the " & kind &
          ", which may have arrived: " & a.problem.tail(512)
      elif a.status in 300 .. 399:
        registry & " points to another address, which is not followed" & http
      elif a.status in [401, 403]:
        registry & " wants a credential, and this host has none for it" & http
      elif a.status in 400 .. 499:
        registry & " refused the " & kind & http
      else:
        registry & " did not confirm the " & kind & ", which may have arrived" & http
    if i > 0:
      said.add "; it had received " & $i & " of " & $records.len & " records before"
    return failed(said)
  OpResult(status: osCompleted, detail: "received=" & rid,
           output: registry & " received the release and has yet to check " &
             "it; it is published once it appears there.\n")

method remix*(b: ReprobuildBackend; ws: Workspace; op: Operation): OpResult =
  ## `remix.capture` keeps the staged overlay private (staging already
  ## stored it) or, given a name, makes a release for a registry from it;
  ## `remix.export` writes a detached export bundle beside it;
  ## `remix.submit` sends a named release to the registry the plan names.
  try:
    if op.kind == okRemixSubmit:
      return b.submitRelease(ws, op)
    let rid = op.arg("release")
    if not b.staged.hasKey(rid):
      return failed("no staged change " & rid)
    let dir = b.overlayDir(rid)
    case op.kind
    of okRemixCapture:
      if not op.hasArg("name"):
        OpResult(status: osCompleted, detail: "overlay=" & dir)
      elif ws.root notin b.staged[rid].workspaceRoots:
        failed("release " & rid & " is not of this workspace")
      else: b.nameRelease(op)
    of okRemixExport:
      writeFile(dir / "export.bundle", strOf(exportOverlay(dir)))
      OpResult(status: osCompleted, detail: "bundle=" & dir / "export.bundle")
    else: failed("not a remix operation")
  except RemixError, StageError, OSError, IOError:
    failed(getCurrentExceptionMsg())

method reapplyCheckout*(b: ReprobuildBackend; package, root: string;
                        op: Operation): OpResult =
  ## Check out `package` as the catalog has it NOW (after an upstream
  ## update its recipe resolves to a newer output) and re-apply a staged
  ## change's patch to it (M5 deliverable 4). A clean apply leaves the
  ## change ready to rebuild and retest; a conflict is reported hunk by hunk
  ## (`git apply --reject` keeps every hunk that applies and writes the rest
  ## to `.rej` files beside their targets) and the workspace is kept, so the
  ## agent can reapply the change semantically and revalidate it.
  try:
    let rid = op.arg("release")
    if not b.staged.hasKey(rid):
      return failed("no staged change " & rid)
    let change = b.staged[rid]
    let rec = b.ownershipFor(package)
    let co = createCheckout(rec, root, storeRoot = b.storeRoot)
    b.checkouts[root] = co
    let patchFile = root / ".reproos-agent" / "reapply.patch"
    writeFile(patchFile, change.patch)
    try:
      discard git(root, ["apply", "-p1", "--directory=" & rec.recipeName,
                         "--reject", "--whitespace=nowarn", patchFile])
      # The host replaces `detail` with the new workspace id, so the
      # outcome is the first line of `output`.
      OpResult(status: osCompleted,
               output: "reapply=clean\nbase=" & co.baseCommit & "\n")
    except CheckoutError as e:
      var rejects: seq[string]
      for p in walkDirRec(co.packageDir, relative = true):
        if p.endsWith(".rej"):
          rejects.add rec.recipeName & "/" & p
      OpResult(status: osCompleted,
               output: "reapply=conflict\nbase=" & co.baseCommit & "\n" &
                 "rejected=" & rejects.join(",") & "\n" & e.msg.tail(4096))
  except OwnershipError, CheckoutError, KeyError, OSError, IOError:
    failed(getCurrentExceptionMsg())

proc releaseDir(b: ReprobuildBackend; hex: string): string =
  b.staged[hex].manifestPath.parentDir

method composeCheckout*(b: ReprobuildBackend; package, root: string;
                        op: Operation): OpResult =
  ## Compose staged Remixes for `package` (M6). Every member is read back
  ## and verified from its overlay; composition is `repro_remix.compose`,
  ## with the blocked set as trust policy and no permission grant (a local
  ## change declares none). A blocked member or any unresolved conflict
  ## refuses with the conflicts named, before any workspace exists. A ready
  ## composition is checked out fresh with every member's patch applied in
  ## the composition's canonical order, ready to build, test and stage as a
  ## release whose parents are its members.
  try:
    var members: seq[MemberSpec]
    var hexes: seq[string]
    for hex in op.arg("releases").split(','):
      if hex.len == 0: continue
      if not b.staged.hasKey(hex):
        return failed("no staged change " & hex)
      let raw = readFile(b.staged[hex].manifestPath)
      var bytes = newSeq[byte](raw.len)
      for i, c in raw: bytes[i] = byte(ord(c))
      members.add MemberSpec(release: decodeAndVerify(bytes))
      hexes.add hex
    if members.len < 2:
      return failed("a composition needs at least two releases")
    let blockedSet = b.blocked
    let staged = b.staged
    let comp = compose(ComposeInputs(members: members,
      blobs: proc (id: Digest32): (bool, seq[byte]) =
        for hex, c in staged:
          let p = c.manifestPath.parentDir / "blobs" / toHex(id)
          if fileExists(p):
            let raw = readFile(p)
            var bytes = newSeq[byte](raw.len)
            for i, ch in raw: bytes[i] = byte(ord(ch))
            return (true, bytes)
        (false, newSeq[byte]()),
      parents: proc (id: ReleaseId): (bool, seq[Digest32]) =
        let hex = toHex(Digest32(id))
        if staged.hasKey(hex): (true, newSeq[Digest32]()) else: (false, newSeq[Digest32]()),
      isBlocked: proc (id: Digest32): bool = toHex(id) in blockedSet,
      admittedLicenses: @["LicenseRef-Local-Change"]))
    if comp.status != csReady:
      # Spec words, not enum identifiers: `patch conflict on <target>:<path>`.
      proc words(e: string; prefix: string): string =
        var name = e[prefix.len .. ^1]
        for i, ch in name:
          if ch in {'A'..'Z'}:
            if i > 0: result.add '-'
            result.add ch.toLowerAscii
          else:
            result.add ch
      var why: seq[string]
      for c in comp.conflicts:
        if c.resolvedBy < 0:
          why.add words($c.class, "cc") & " conflict on " & c.subject
      return failed("composition " & words($comp.status, "cs") & ": " &
                    why.join("; "))
    let rec = b.ownershipFor(package)
    let co = createCheckout(rec, root, storeRoot = b.storeRoot)
    b.checkouts[root] = co
    for i, step in comp.plan.patches:
      var found = false
      for hex in hexes:
        let p = b.releaseDir(hex) / "blobs" / toHex(step.patch.blob.id)
        if fileExists(p):
          let file = root / ".reproos-agent" / ("compose-" & $i & ".patch")
          copyFile(p, file)
          discard git(root, ["apply", "-p" & $step.patch.strip,
                             "--directory=" & rec.recipeName, file])
          found = true
          break
      if not found:
        return failed("composition patch blob " & toHex(step.patch.blob.id) &
          " is unavailable")
    b.compositionParents[root] = hexes
    var perms: seq[string]
    for p in comp.plan.permissions:
      perms.add permissionText(p)
    OpResult(status: osCompleted, output: "composition=" & toHex(comp.id) &
      "\nmembers=" & hexes.sorted.join(",") &
      "\npermissions=" & perms.join(",") & "\n")
  except RemixError, OwnershipError, CheckoutError, KeyError, OSError, IOError:
    failed(getCurrentExceptionMsg())
