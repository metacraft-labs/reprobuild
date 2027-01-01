## An activation that a crash interrupts is finished by the next host
## (`ReproOS-Agent-Integration-Protocol.md` §"Crash recovery";
## ReproOS-Agent-Harbor-Integration M0, M5).
##
## Real: the host with its approvals, saved state and audit log, the
## backend, a signed release, health checks that run as processes, and the
## crash: the activation runs in a forked process that ends at the named
## point without any clean-up, and a new host starts over what it left on
## disk. `DirDriver` stands in for the generation system: generations are
## directories and the current one is a symbolic link replaced by a rename.
## The staged change is written with the staging library, without its build.

import std/[os, posix, strutils, tables, tempfiles, unittest]

import repro_agent_protocol
import repro_agent_backend
import repro_remix
import repro_peer_cache/auth as peerAuth

const
  PatchText = "--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n"
  Crashed = 9
  Refused = 7

type
  CrashPoint = enum
    cpNone, cpBeforeCommit, cpBeforeSwitch, cpAfterSwitch, cpInCheck

  DirDriver = ref object of GenerationDriver
    root: string
    crash: CrashPoint
    switched: bool
    stuck: bool ## the way back fails
    fresh: string ## the generation the next switch makes
    onCheck: proc () ## runs when a health check begins
    noProgram: bool ## the launcher of a new generation cannot be started

  Fixture = object
    root: string
    backend: ReprobuildBackend
    driver: DirDriver
    host: Host
    release: string
    prefix: string ## what the staged change installs

var crashInChecks = false ## set only in a process that is to end there

proc crashAt(d: DirDriver; p: CrashPoint) =
  if d.crash == p: exitnow(Crashed)

proc select(d: DirDriver; generation: string) =
  let tmp = d.root / "current.tmp"
  removeFile(tmp)
  createSymlink(generation, tmp)
  moveFile(tmp, d.root / "current")

proc writeGeneration(d: DirDriver; generation, prefix: string) =
  createDir(d.root / generation / "bin")
  writeFile(d.root / generation / "prefix", prefix)
  let app = d.root / generation / "bin" / "app"
  # Healthy while there is no file `broken`; counts its runs.
  writeFile(app, "#!/bin/sh\necho run >> " & quoteShell(d.root / "runs") &
    "\n! [ -e " & quoteShell(d.root / "broken") & " ]\n")
  setFilePermissions(app, {fpUserRead, fpUserWrite, fpUserExec})

method current(d: DirDriver): string =
  d.crashAt(cpBeforeCommit)
  expandSymlink(d.root / "current")

method switchTo(d: DirDriver; change: StagedChange): string =
  d.crashAt(cpBeforeSwitch)
  d.writeGeneration(d.fresh, change.prefixPath)
  if d.noProgram:
    setFilePermissions(d.root / d.fresh / "bin/app", {fpUserRead, fpUserWrite})
  d.select(d.fresh)
  d.switched = true
  d.crashAt(cpAfterSwitch)
  d.fresh

method uses(d: DirDriver; package, prefixPath: string): bool =
  readFile(d.root / "current" / "prefix") == prefixPath

method rollbackTo(d: DirDriver; generation: string) =
  if d.stuck: raise newException(StageError, "no way back")
  d.select(generation)

method launcherDir(d: DirDriver): string =
  if d.switched: d.crashAt(cpInCheck)
  if not d.onCheck.isNil: d.onCheck()
  d.root / "current" / "bin"

proc startHost(f: var Fixture) =
  ## A host over the state and the generations on disk, as after a restart:
  ## its backend remembers nothing.
  if not f.host.isNil: f.host.close()
  let overlays = f.root / "overlays"
  f.driver = DirDriver(root: f.root / "generations", fresh: "g2")
  if crashInChecks:
    f.driver.onCheck = proc () = exitnow(Crashed)
  let b = newReprobuildBackend("", f.root / "store", @[], f.root / "preview")
  b.overlayRoot = overlays
  b.remixKey = generateKeypair()
  b.driver = f.driver
  f.backend = b
  f.host = newHost(b, f.root / "workspaces", auditPath = f.root / "audit.log",
                   statePath = f.root / "state" / "host.state")

proc newFixture(): Fixture =
  result.root = createTempDir("activation-recovery-", "")
  createDir(result.root / "state")
  let d = DirDriver(root: result.root / "generations")
  createDir(d.root)
  for g in ["g1", "g3"]: d.writeGeneration(g, "/store/" & g)
  d.select("g1")
  result.prefix = "/store/change"
  result.startHost()

proc close(f: Fixture) =
  f.host.close()
  removeDir(f.root)

proc current(f: Fixture): string = expandSymlink(f.root / "generations/current")

proc perform(f: Fixture; o: Operation; capability: string;
             approved: proc () = nil): OpResult =
  ## The user approves `o`, `approved` happens, and it runs.
  let consent = newConnection(chConsent)
  let provider = newConnection(chProvider)
  for c in [consent, provider]:
    discard f.host.hello(c, ProtocolVersion, {low(Family) .. high(Family)})
  let (sid, secret) = f.host.createSession(consent, "agent-harbor",
    @[parseGrant("remix.publish:private")])
  f.host.attach(provider, sid, secret)
  let intent = f.host.captureIntent(consent, sid, "do it")
  let r = f.host.submitPlan(provider, repro_agent_protocol.Plan(
    sessionId: sid, intentId: intentId(intent), baseGeneration: f.current,
    operations: @[o], declaredCapabilities: @[parseGrant(capability)]))
  let approval = f.host.approvePlan(consent, r.planId.hex)
  if not approved.isNil: approved()
  f.host.execute(provider, r.planId.hex, approval).results[0]

proc rollBack(f: var Fixture; generation: string): OpResult =
  f.perform(Operation(kind: okGenerationRollback, target: generation),
            "system.generation:rollback")

proc activate(f: var Fixture; approved: proc () = nil): OpResult =
  ## The activation of a staged change.
  var id: Digest32
  id[0] = 1
  let m = draftManifest(
    OwnershipRecord(recipeName: "app", catalogRoot: "/recipes",
      recipeTreeDigest: repeat("0a", 32)),
    InterfaceIdentity(fingerprint: id, artifactDigest: id), PatchText,
    "Change it.", "x86_64-linux", parseHealthChecks("command-exit-zero:app:20"),
    keyIdOf(f.backend.remixKey))
  let (rid, path) = writeOverlay(f.backend.overlayRoot, m, PatchText,
                                 f.backend.remixKey)
  f.release = toHex(rid)
  f.backend.staged[f.release] = StagedChange(package: "app", patch: PatchText,
    releaseId: rid, manifestPath: path, prefixPath: f.prefix,
    healthChecks: m.healthChecks)
  f.perform(Operation(kind: okGenerationActivate, target: f.release),
            "system.generation:activate", approved)

proc crashDuringActivation(f: var Fixture; point: CrashPoint) =
  ## Run the activation in a process of its own that ends at `point`.
  let pid = fork()
  if pid == 0:
    try:
      let d = f.driver
      discard f.activate(proc () = d.crash = point)
    except CatchableError: discard
    exitnow(1)
  doAssert pid > 0, "fork failed"
  var status: cint
  doAssert waitpid(pid, status, 0) == pid
  doAssert WIFEXITED(status) and WEXITSTATUS(status) == Crashed,
    "the activation did not reach " & $point

proc runs(f: Fixture): int =
  ## How often a health check ran.
  let p = f.root / "generations" / "runs"
  if fileExists(p): readFile(p).countLines - 1 else: 0

proc recovered(f: Fixture): seq[string] =
  ## What the log says became of interrupted activations.
  for r in f.host.audit.records:
    if r.kind == "generation.activate" and r.decision == "recover":
      check r.planId.len == 64
      check r.provider == "agent-harbor"
      result.add r.reason

proc breakHealth(f: Fixture) = writeFile(f.root / "generations/broken", "")

suite "M0 — an interrupted activation is finished at the next start":

  test "without a crash the change becomes active and nothing is left to finish":
    var f = newFixture()
    defer: f.close()
    let r = f.activate()
    checkpoint r.detail
    check r.status == osCompleted
    check f.current == "g2"
    check f.runs == 1
    f.startHost()
    check f.recovered.len == 0
    check f.runs == 1

  test "after the switch, a healthy generation is checked and kept":
    for point in [cpAfterSwitch, cpInCheck]:
      checkpoint $point
      var f = newFixture()
      defer: f.close()
      f.crashDuringActivation(point)
      check f.current == "g2"
      check f.runs == 0 # never checked
      f.startHost()
      check f.current == "g2"
      check f.runs == 1
      check f.recovered == @["completed"]
      # Once: the next start has nothing to finish.
      f.startHost()
      check f.runs == 1
      check f.recovered == @["completed"]

  test "after the switch, a generation that fails its check is taken back":
    for point in [cpAfterSwitch, cpInCheck]:
      checkpoint $point
      var f = newFixture()
      defer: f.close()
      f.breakHealth()
      f.crashDuringActivation(point)
      check f.current == "g2"
      f.startHost()
      check f.current == "g1"
      check f.recovered == @["rolled-back"]

  test "before the switch, the previous generation stays":
    var f = newFixture()
    defer: f.close()
    f.crashDuringActivation(cpBeforeSwitch)
    f.startHost()
    check f.current == "g1"
    check f.runs == 0
    check f.recovered == @["abandoned"]

  test "before the commit point there is nothing to finish":
    var f = newFixture()
    defer: f.close()
    f.crashDuringActivation(cpBeforeCommit)
    f.startHost()
    check f.current == "g1"
    check f.recovered.len == 0

  test "a generation the user selected meanwhile is left alone":
    for point in [cpAfterSwitch, cpInCheck]:
      checkpoint $point
      var f = newFixture()
      defer: f.close()
      f.breakHealth()
      f.crashDuringActivation(point)
      DirDriver(root: f.root / "generations").select("g3")
      f.startHost()
      check f.current == "g3"
      check f.runs == 0
      check f.recovered == @["superseded"]

  test "so is one the user made with the same change in it":
    var f = newFixture()
    defer: f.close()
    f.breakHealth()
    f.crashDuringActivation(cpInCheck)
    let d = DirDriver(root: f.root / "generations")
    d.writeGeneration("g3", "/store/change")
    d.select("g3")
    f.startHost()
    check f.current == "g3"
    check f.recovered == @["superseded"]

  test "without the approved release's checks the change is taken back":
    var f = newFixture()
    defer: f.close()
    f.crashDuringActivation(cpAfterSwitch)
    removeDir(f.root / "overlays")
    f.startHost()
    check f.current == "g1"
    check f.recovered == @["rolled-back"]

  test "a way back that fails is tried again at the next start":
    var f = newFixture()
    defer: f.close()
    f.breakHealth()
    f.driver.stuck = true
    let r = f.activate()
    check r.status == osFailed
    check f.current == "g2"
    f.startHost()
    check f.current == "g1"
    check f.recovered == @["rolled-back"]

  test "an activation that cannot be saved does not switch":
    var f = newFixture()
    defer: f.close()
    let inTheWay = f.root / "state/host.state.tmp" # where the state is written
    let r = f.activate(proc () = createDir(inTheWay))
    checkpoint r.detail
    check r.status == osFailed
    check "operation-failed" in r.detail
    check not f.driver.switched
    check f.current == "g1"

  test "a health check that cannot be started takes the change back":
    var f = newFixture()
    defer: f.close()
    f.driver.noProgram = true
    let r = f.activate()
    checkpoint r.detail
    check r.status == osFailed
    check f.driver.switched
    check f.current == "g1"
    f.startHost()
    check f.recovered.len == 0

  test "an end that cannot be saved at once is saved with the next change":
    var f = newFixture()
    defer: f.close()
    let inTheWay = f.root / "state/host.state.tmp"
    f.driver.onCheck = proc () = createDir(inTheWay)
    check f.activate().status == osCompleted
    f.driver.onCheck = nil
    removeDir(inTheWay)
    let consent = newConnection(chConsent)
    discard f.host.hello(consent, ProtocolVersion,
                         {low(Family) .. high(Family)})
    discard f.host.createSession(consent, "agent-harbor",
      @[parseGrant("remix.publish:private")])
    # Long after, the program breaks for another reason.
    f.breakHealth()
    f.startHost()
    check f.current == "g2"
    check f.recovered.len == 0

  test "a generation the user goes back to is not undone later":
    var f = newFixture()
    defer: f.close()
    f.breakHealth()
    f.driver.stuck = true
    check f.activate().status == osFailed
    f.driver.stuck = false
    check f.rollBack("g3").status == osCompleted
    check f.rollBack("g2").status == osCompleted
    f.startHost()
    check f.current == "g2"
    check f.recovered.len == 0

  test "a later change that fails goes back past one that failed before":
    for crash in [false, true]:
      checkpoint $crash
      var f = newFixture()
      defer: f.close()
      f.breakHealth()
      f.driver.stuck = true
      check f.activate().status == osFailed
      check f.current == "g2"
      f.driver.stuck = false
      f.driver.fresh = "g4"
      f.prefix = "/store/later-change"
      if crash:
        f.crashDuringActivation(cpBeforeSwitch)
        check f.current == "g2"
        f.startHost()
      else:
        check f.activate().status == osFailed
      check f.current == "g1"

  test "a start that ends during the checks does not repeat them":
    var f = newFixture()
    defer: f.close()
    f.crashDuringActivation(cpInCheck)
    f.host.close()
    let pid = fork()
    if pid == 0:
      crashInChecks = true
      f.startHost()
      exitnow(1)
    doAssert pid > 0, "fork failed"
    var status: cint
    doAssert waitpid(pid, status, 0) == pid
    check WIFEXITED(status) and WEXITSTATUS(status) == Crashed
    check f.current == "g2"
    f.startHost()
    check f.current == "g1"
    check f.recovered == @["rolled-back"]

  test "a second host leaves an activation that is still running alone":
    var f = newFixture()
    defer: f.close()
    let saved = [f.root / "state" / "host.state", f.root / "audit.log"]
    var second: cint = -1
    var before, after: seq[string]
    var closed = true
    f.driver.onCheck = proc () =
      # Nor can the first host give the state up before the end.
      try: f.host.close()
      except IOError: closed = false
      for p in saved: before.add readFile(p)
      let pid = fork()
      if pid == 0:
        try:
          discard newHost(f.backend, f.root / "workspaces",
                          auditPath = saved[1], statePath = saved[0])
        except OSError: exitnow(Refused)
        except CatchableError: discard
        exitnow(1)
      doAssert pid > 0, "fork failed"
      doAssert waitpid(pid, second, 0) == pid
      for p in saved: after.add readFile(p)
    let r = f.activate()
    checkpoint r.detail
    check WIFEXITED(second) and WEXITSTATUS(second) == Refused
    check not closed
    check before.len == 2 and before == after
    check r.status == osCompleted
    check f.current == "g2"
    f.driver.onCheck = nil
    f.startHost()
    check f.recovered.len == 0
