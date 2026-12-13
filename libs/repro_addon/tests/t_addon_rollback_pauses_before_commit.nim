## A local rollback pauses the deploy agents before it commits (ReproOS
## Add-On Mode §9.3, milestone A18), unit level. The VM gate
## ``e2e_addon_rollback_pauses_before_commit`` drives the same code through
## a real `repro system rollback` that is killed at the two points below;
## this file pins the ordering and the clean-up rule, which need neither
## root nor a guest:
##
## * every agent's marker is on disk, naming the rollback's generation and
##   operator, before the switch runs (``commit`` sees them);
## * killed at ``after-commit`` (the generation committed), every agent is
##   paused, and an agent's tick reports ``aoPaused``, not an apply of the
##   producer's next sequence;
## * killed at ``between-pause-markers``, nothing has committed, the marker
##   written before the kill stays, and no agent is unpaused on a
##   rolled-back host (the switch never ran);
## * a switch that fails without committing takes every pause back: a
##   marker this rollback created is removed, one an agent already had (an
##   earlier rollback's) is put back byte for byte. A failure that was
##   reverted (``AddonRolledBack``) did not commit either. A failure after
##   the commit, or one that leaves the pending marker for a recovery,
##   keeps the agents paused and says so in its error; a pause that cannot
##   be taken back is named in the error;
## * a marker path that is a link, or has a link on the way, refuses the
##   rollback before the switch runs, writing nothing through it and taking
##   back the markers already written;
## * the full engine's deploy agent (``tick_evidence.engineAgentTick``)
##   decides whether it is paused under the host apply lock the rollback
##   holds, as the add-on's own agent does: while another holder has the
##   lock its tick neither reads its marker nor applies, and the tick that
##   gave up waiting is recorded like any failed tick.
##
## Falsifying mutations (``scripts/run_addon_unit_mutation.sh
## t_addon_rollback_pauses_before_commit <mutation> [case...]``):
## ``rollback-pauses-after-commit`` -- the markers follow the commit, as they
## did before A18; eight of the twelve cases go red, the first three among
## them.
## ``engine-tick-pause-check-unlocked`` -- the engine's tick takes no host
## apply lock of its own, only its apply hook's; the last case goes red.
## ``engine-tick-unrecorded`` -- a tick records nothing; the last case goes
## red on its record of the tick that could not take the lock.
##
## At reprobuild 0181fa1b94 (before this change) ``pauseAroundCommit`` did
## not exist -- ``runAddonRollback`` paused the agents after its switch had
## returned, and ``repro system rollback`` paused the A8 agent after that --
## so this file does not compile there. The engine's tick took no host
## apply lock before its apply hook there either. Reprobuild 855844643 (A19)
## put the engine's whole tick under the host apply lock, for its sequence
## floor, and that hold also covers the pause check. A18 keeps it and adds
## the falsifying mutation, and makes a tick that cannot take the lock a
## raised, recorded tick.
##
## MOCK JUSTIFICATION. The rollback's switch (``runAddonApply``) is replaced
## by a closure that moves `current` (the commit point, as the real switch's
## infra apply does) or raises what the real switch raises: a real switch
## needs root, systemd and a bootstrapped host, which the VM gate provides.
## A kill is ``record_dir.crashPointHook`` raising ``CrashPointKill``, the
## add-on's existing convention. The markers, the deploy agent's tick and
## the state layout are the production ones, on the real filesystem.

import std/[os, strutils, tempfiles, unittest]
from std/posix import geteuid

import repro_test_support/reasoned_skip

import repro_core/file_lock
import repro_core/host_apply_lock
import repro_deploy_agent
import repro_infra
import repro_peer_cache/auth as peerAuth
import repro_addon/addon_apply
import repro_addon/addon_rollback
import repro_addon/agent_record
import repro_addon/evidence as addonEvidence
import repro_addon/floor_record
import repro_addon/record_dir
import repro_addon/static_tree
import repro_addon/tick_evidence

const
  FromGen = "g2"       ## `current` before the rollback
  ToGen = "g1"         ## the generation the rollback re-applies
  Operator = "zahary"

type Bed = object
  root, stateDir: string
  agents: seq[string]   ## agent state directories, in pause order

proc setCurrent(stateDir, gen: string) =
  let p = currentPath(stateDir)
  createDir(stateDir / "generations" / gen)
  if symlinkExists(p) or fileExists(p): removeFile(p)
  createSymlink(stateDir / "generations" / gen, p)

proc newBed(name: string): Bed =
  result.root = createTempDir("addon-rollback-" & name & "-", "")
  result.stateDir = result.root / "system"
  createDir(result.stateDir / "addon")
  setCurrent(result.stateDir, FromGen)
  for a in ["agent-a", "agent-b", "agent-c"]:
    let d = result.root / a
    createDir(d)
    registerAgentState(result.stateDir, d)
    result.agents.add(d)
  # agent-c was paused by an earlier rollback; that pause is not ours to lift.
  writePauseMarker(result.agents[2], "g0", "earlier")

proc priorOfC(b: Bed): string = readFile(pauseMarkerPath(b.agents[2]))

proc allPausedOn(b: Bed; gen: string): bool =
  result = true
  for d in b.agents:
    let p = readPauseMarker(d)
    if not (p.paused and p.generation == gen and p.operator == Operator):
      return false

proc run(b: Bed; commit: proc ()): seq[string] =
  pauseAroundCommit(b.stateDir, FromGen, agentStatesToPause(b.stateDir),
                    ToGen, Operator, commit)

proc killAt(point: string) {.nimcall.} =
  ## The hook a case installs: the process "dies" at ``point``.
  if point == getEnv("A18_KILL_AT"):
    raise newException(CrashPointKill, "killed at " & point)

proc withKillAt(point: string; body: proc ()) =
  putEnv("A18_KILL_AT", point)
  crashPointHook = killAt
  try: body()
  finally:
    crashPointHook = nil
    delEnv("A18_KILL_AT")

proc nextSequenceAgent(agentState: string; applied: ref int):
    tuple[cfg: AgentConfig; deps: AgentDeps] =
  ## The deploy agent whose state is ``agentState``, against a producer that
  ## publishes sequence 3 (the "next sequence"); ``applied`` counts the
  ## applies its hook was asked for.
  let signer = peerAuth.generateKeypair()
  var m = DeployManifest(target: "addon-tb", sequence: 3,
    deploymentId: "d3", profileText: "x")
  signManifest(signer, m)
  let enc = encodeManifest(m)
  var bytes = newString(enc.len)
  for i, x in enc: bytes[i] = char(x)
  let src = agentState / "m3.rdm"
  writeFile(src, bytes)
  result.cfg = AgentConfig(target: "addon-tb", sources: @[src],
    anchors: anchorsFromKeypairs(@[signer.publicKey]), stateDir: agentState)
  result.deps = AgentDeps(
    apply: proc(m: DeployManifest): tuple[ok: bool; message: string]
        {.gcsafe.} =
      {.cast(gcsafe).}:
        inc applied[]
        (true, ""))

proc tickOutcome(agentState: string; applied: var int): AgentOutcome =
  ## One tick of that agent.
  let n = new int
  let (cfg, deps) = nextSequenceAgent(agentState, n)
  result = runAgentTick(cfg, deps)
  applied = n[]

suite "a local rollback pauses its agents before it commits":
  test "every marker is on disk before the switch runs, and stays":
    let b = newBed("order")
    defer: removeDir(b.root)
    var sawPaused = false
    let paused = b.run(proc () =
      # The switch's view: every agent is already paused on the target.
      sawPaused = b.allPausedOn(ToGen)
      setCurrent(b.stateDir, "g3"))
    check sawPaused
    check paused == b.agents
    check b.allPausedOn(ToGen)
    for d in b.agents:
      let mode = getFilePermissions(pauseMarkerPath(d))
      check fpOthersWrite notin mode and fpGroupWrite notin mode
      for _, f in walkDir(d / "deploy-agent"):
        check ".tmp" notin f       # no temporary left beside the marker

  test "killed after the commit, every agent is paused and a tick reports aoPaused":
    let b = newBed("after-commit")
    defer: removeDir(b.root)
    var committed = false
    withKillAt("after-commit", proc () =
      expect CrashPointKill:
        discard b.run(proc () =
          setCurrent(b.stateDir, "g3")
          committed = true))
    check committed
    check readCurrentGenerationId(b.stateDir) == "g3"
    check b.allPausedOn(ToGen)
    for d in b.agents:
      var applied = 0
      let o = tickOutcome(d, applied)
      check o.kind == aoPaused
      check applied == 0

  test "killed between two marker writes, nothing committed and no agent is unpaused on a rolled-back host":
    let b = newBed("between")
    defer: removeDir(b.root)
    var switchRan = false
    withKillAt("between-pause-markers", proc () =
      expect CrashPointKill:
        discard b.run(proc () =
          switchRan = true
          setCurrent(b.stateDir, "g3")))
    # The invariant of §9.3: the host is rolled back only with every agent
    # paused. Here the switch never ran.
    check not switchRan
    check readCurrentGenerationId(b.stateDir) == FromGen
    let a = readPauseMarker(b.agents[0])
    check a.paused and a.generation == ToGen
    var applied = 0
    check tickOutcome(b.agents[0], applied).kind == aoPaused
    check applied == 0
    # agent-b's marker was not written yet, and agent-c keeps its own.
    check not readPauseMarker(b.agents[1]).paused
    check readPauseMarker(b.agents[2]).generation == "g0"

  test "a switch that fails without committing takes every pause back":
    let b = newBed("fail")
    defer: removeDir(b.root)
    let prior = b.priorOfC()
    expect AddonApplyError:
      discard b.run(proc () =
        raise newException(AddonApplyError, "drift refuses the rollback"))
    check readCurrentGenerationId(b.stateDir) == FromGen
    check not readPauseMarker(b.agents[0]).paused
    check not readPauseMarker(b.agents[1]).paused
    check b.priorOfC() == prior     # the earlier pause, byte for byte

  test "a switch that was reverted did not commit: the pauses are taken back":
    let b = newBed("reverted")
    defer: removeDir(b.root)
    let prior = b.priorOfC()
    expect AddonRolledBack:
      discard b.run(proc () =
        # The revert commits its own generation, re-applying g2's profiles.
        setCurrent(b.stateDir, "g4")
        raise newException(AddonRolledBack, "health check failed; reverted"))
    check not readPauseMarker(b.agents[0]).paused
    check not readPauseMarker(b.agents[1]).paused
    check b.priorOfC() == prior

  test "a failure after the commit keeps every agent paused":
    let b = newBed("fail-after-commit")
    defer: removeDir(b.root)
    var msg = ""
    try:
      discard b.run(proc () =
        setCurrent(b.stateDir, "g3")
        raise newException(AddonApplyError, "failed after its commit"))
    except AddonApplyError as e:
      msg = e.msg
    check msg.startsWith("failed after its commit")
    check b.allPausedOn(ToGen)
    # The operator learns that the agents stay paused, and how to resume.
    check "stays paused" in msg and "repro system addon resume" in msg
    for d in b.agents: check d in msg

  test "a failure that leaves the pending marker keeps every agent paused":
    let b = newBed("pending")
    defer: removeDir(b.root)
    expect AddonApplyError:
      discard b.run(proc () =
        writeFile(pendingMarkerPath(b.stateDir), "in flight\n")
        raise newException(AddonApplyError, "interrupted; recover"))
    check readCurrentGenerationId(b.stateDir) == FromGen
    check b.allPausedOn(ToGen)

  test "a pause the failed rollback cannot take back is named in its error":
    if geteuid() == 0:
      skip("a read-only directory does not stop root from removing the marker; this case needs an unprivileged run")
    else:
      let b = newBed("stuck")
      defer:
        setFilePermissions(b.agents[1] / "deploy-agent",
          {fpUserRead, fpUserWrite, fpUserExec})
        removeDir(b.root)
      var msg = ""
      try:
        discard b.run(proc () =
          # agent-b's marker can no longer be removed (its directory is
          # read-only), then the switch refuses without committing.
          setFilePermissions(b.agents[1] / "deploy-agent",
            {fpUserRead, fpUserExec})
          raise newException(AddonApplyError, "drift refuses the rollback"))
      except AddonApplyError as e:
        msg = e.msg
      check readCurrentGenerationId(b.stateDir) == FromGen
      check not readPauseMarker(b.agents[0]).paused   # taken back
      check readPauseMarker(b.agents[1]).paused       # could not be
      check "could not be taken back" in msg
      check b.agents[1] in msg
      check b.agents[0] notin msg

  test "a link at a marker path refuses the rollback before its switch":
    let b = newBed("link-leaf")
    defer: removeDir(b.root)
    let elsewhere = b.root / "elsewhere"
    writeFile(elsewhere, "untouched\n")
    createDir(b.agents[1] / "deploy-agent")
    createSymlink(elsewhere, pauseMarkerPath(b.agents[1]))
    var switchRan = false
    expect CatchableError:
      discard b.run(proc () = switchRan = true)
    check not switchRan
    check readFile(elsewhere) == "untouched\n"
    check not readPauseMarker(b.agents[0]).paused   # taken back

  test "a link on the way to a marker is never written through":
    let b = newBed("link-dir")
    defer: removeDir(b.root)
    let elsewhere = b.root / "elsewhere-dir"
    createDir(elsewhere)
    createSymlink(elsewhere, b.agents[1] / "deploy-agent")
    var switchRan = false
    expect CatchableError:
      discard b.run(proc () = switchRan = true)
    check not switchRan
    check not fileExists(elsewhere / "pause")
    check not readPauseMarker(b.agents[0]).paused

  test "rollbackCommitted reads the switch's outcome":
    let b = newBed("classify")
    defer: removeDir(b.root)
    let plain = newException(AddonApplyError, "x")
    check not rollbackCommitted(b.stateDir, FromGen, plain)
    check not rollbackCommitted(b.stateDir, FromGen,
                                newException(AddonRolledBack, "x"))
    setCurrent(b.stateDir, "g3")
    check rollbackCommitted(b.stateDir, FromGen, plain)
    setCurrent(b.stateDir, FromGen)
    writeFile(pendingMarkerPath(b.stateDir), "in flight\n")
    check rollbackCommitted(b.stateDir, FromGen, plain)
    check rollbackCommitted(b.stateDir, FromGen,
                            newException(AddonRolledBack, "x"))

  test "the full engine's agent decides whether it is paused under the host apply lock":
    # A rollback holds the host apply lock while it writes the markers and
    # commits (``runAddonRollback``). The engine's tick must not read its
    # marker until the lock is free, or it can find the agent unpaused,
    # wait for the lock only at its apply, and apply the next sequence over
    # the rollback that finished in between.
    let b = newBed("engine-lock")
    defer: removeDir(b.root)
    let lockPath = b.root / "host-apply.lock"
    putEnv(HostApplyLockEnvVar, lockPath)
    putEnv(HostApplyLockWaitEnvVar, "0")
    defer:
      delEnv(HostApplyLockEnvVar)
      delEnv(HostApplyLockWaitEnvVar)
    let site = EvidenceSite(stateDir: b.stateDir, dir: b.root / "evidence",
      outbox: b.root / "evidence" / "outbox", confPath: b.root / "sink.conf",
      attestationKey: b.root / "no-key", host: "addon-tb", journal: false)
    let applied = new int
    let (cfg, deps) = nextSequenceAgent(b.agents[0], applied)
    # The engine's tick on an add-on host requires the sequence floor (spec
    # §9.1); a bed without one would refuse ``aoFloorMissing`` before it
    # read its marker.
    discard initialiseFloor(cfg)
    # The rollback's hold: another open file description, as another
    # process's would be (``flock`` excludes per description).
    var rollbackHold = acquireExclusiveLockWithin(lockPath, 0)
    # A host with an Evidence sink, so the tick's heartbeat is shipped
    # (an off-host-only record) and the outbox shows it.
    writeFile(site.confPath, "")
    proc recorded(): int =
      if dirExists(site.outbox):
        for _ in walkDirRec(site.outbox): inc result
    let before = recorded()
    let held = engineAgentTick(cfg, deps, site)
    check held.raised             # it waited for the lock, then gave up
    check applied[] == 0
    # A tick that could not take the lock is recorded like any failed tick.
    check recorded() > before
    # The rollback paused the agent before it let go of the lock.
    writePauseMarker(b.agents[0], ToGen, Operator)
    releaseExclusiveFileLock(rollbackHold)
    let after = engineAgentTick(cfg, deps, site)
    check not after.raised
    check after.outcome.kind == aoPaused
    check applied[] == 0
    check not hostApplyLockHeldHere()   # every reference was released
