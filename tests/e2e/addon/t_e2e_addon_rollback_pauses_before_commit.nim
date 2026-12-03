## Gate ``e2e_addon_rollback_pauses_before_commit`` (milestone A18; spec
## §9.3, "It writes every marker durably, under the host apply lock that
## every agent apply also takes, before it commits the rollback, and removes
## them again only when the rollback fails without committing").
##
## A guest is bootstrapped with the A8 deploy agent, which applies sequences
## 1 and 2 (generations gen1 and gen2, each writing its sequence into
## ``/etc/repro-a18-fixture/marker``). A second agent state directory is
## registered with the add-on, so a rollback has three markers to write:
## the A8 agent's
## (``/var/lib/repro/agent/state``), the fixture agent's, and the A8 units'
## well-known ``/var/lib/repro/agent``. The producer then publishes sequence
## 3, the "next sequence" an unpaused agent would apply over a rollback.
##
## 1. *killed between two marker writes.* `repro system rollback gen1` runs
##    in the seam build and is stopped at ``between-pause-markers`` (the
##    first marker written, not the second) and killed (SIGKILL to its whole
##    process group). The switch never ran: `current` still names gen2 and
##    the marker file still holds sequence 2. The A8 agent, whose marker was
##    written, ticks ``aoPaused`` and does not apply sequence 3. The
##    invariant checked is §9.3's: if the host was rolled back, every
##    registered agent is paused.
## 2. *killed after the commit.* After `repro system addon resume`, the same
##    rollback is stopped at ``after-commit`` (its generation committed, its
##    switch finished) and killed. `current` names a new generation, the
##    marker file holds sequence 1 again, every registered agent's marker
##    names gen1, and the A8 agent's tick reports ``aoPaused``, not an apply
##    of sequence 3. Positive control: after `resume` the next tick applies
##    sequence 3.
## 3. *a rollback that fails without committing takes its pauses back.*
##    The marker file is changed out of band; `repro system rollback gen1`
##    (no ``--reconcile-drift``) refuses the drift, `current` is unchanged,
##    and no agent is left paused.
##
## Falsifying mutation (``REPRO_ADDON_MUTATION=rollback-pauses-after-commit``):
## the markers are written after ``after-commit``, as before A18; killed
## there, the host is rolled back with every agent unpaused and the tick
## applies sequence 3: red.
##
## At reprobuild 0181fa1b94 (before A18) the rollback paused its agents only
## after its switch had returned and had no ``after-commit`` or
## ``between-pause-markers`` point: the seam never pauses there and step 1
## fails at its first assertion.
##
## Opt-in: ``REPRO_ADDON_VM_GATES=1`` (seam build). *Mocking.* None: a real
## guest, the static add-on binary, the agent's real units, manifests signed
## with the deploy agent's own code.

import std/[json, os, strutils, unittest]

import repro_test_support/reasoned_skip

import ./addon_testbed
import ./agent_e2e_support

const
  Gate = "e2e_addon_rollback_pauses_before_commit"
  MarkerFile = "/etc/repro-a18-fixture/marker"
    ## Not under ``/etc/repro``, which is read-only on an add-on host (step
    ## 3 changes this file by hand); the profile declares its directory a
    ## managed /etc prefix (``profileOf``).
  StateDir = "/var/lib/repro/system"
  FixtureAgent = "/var/lib/repro-a18-fixture-agent"
  AgentStates = ["/var/lib/repro/agent/state", FixtureAgent,
                 "/var/lib/repro/agent"]
    ## Every agent state a rollback pauses here, in the order it writes them:
    ## the registered ones (the A8 apply unit registers its own state on
    ## every tick, the gate the fixture's after it), then the A8 units'
    ## well-known directory (``agent_record.agentStatesToPause``).

proc profileOf(sequence: string): string =
  ## The producer's profile at a sequence: the marker file holds it.
  "addOn {\n  managedEtcPrefixes = [\"" & parentDir(MarkerFile) &
    "/\"]\n}\n\n" & canonicalFile(MarkerFile, sequence & "\n")

proc currentGen(g: Guest): string =
  g.run("basename \"$(readlink " & StateDir & "/current)\"").strip()

proc pauseOf(g: Guest; agentState: string): string =
  ## The marker's text, "" when there is none.
  g.exec("cat " & agentState & "/deploy-agent/pause 2>/dev/null").stdout

proc markerFile(g: Guest): string =
  g.exec("cat " & MarkerFile).stdout.strip()

proc rollbackPausedAt(g: Guest; repro, gen, point: string): ExecOut =
  g.startPausedAt(repro & " system rollback " & gen, point, timeoutSec = 1200)

proc body(g: Guest; repro: string; step: StepFn; record: JsonNode;
          producer: var Producer) =
  var gens: seq[string]
  for s in 1'u64 .. 2'u64:
    discard producer.publish(PublishSpec(sequence: s,
      profileText: profileOf($s)))
    let t = g.tickUnits()
    step("sequence " & $s & " is applied", t.outcome == "aoApplied",
         $t & t.applyLog)
    gens.add(g.currentGen())
  let (gen1, gen2) = (gens[0], gens[1])
  record["gen1"] = %gen1
  record["gen2"] = %gen2
  step("gen1 and gen2 are two generations", gen1.len > 0 and gen1 != gen2,
       gen1 & " / " & gen2)
  discard g.run("mkdir -p " & FixtureAgent & " && printf '%s\\n' " &
    FixtureAgent & " >> " & StateDir & "/addon/agent-state-dirs")
  # Step 1 reads the A8 agent as the one whose marker is written first: the
  # rollback pauses in registration order, then the well-known directory.
  # Should bootstrap ever register something before it, say so here rather
  # than fail step 1 for a reason that has nothing to do with A18.
  let registered = g.run("cat " & StateDir & "/addon/agent-state-dirs").
    strip().splitLines()
  record["registered"] = %registered
  step("precondition: the rollback pauses the A8 agent, then the fixture",
       registered == @[AgentStates[0], AgentStates[1]],
       registered.join(", "))
  discard producer.publish(PublishSpec(sequence: 3,
    profileText: profileOf("3")))

  # -- 1. killed between two marker writes -------------------------------
  let p1 = g.rollbackPausedAt(repro, gen1, "between-pause-markers")
  step("the rollback stopped between two marker writes", p1.exitCode == 0,
       p1.stdout & p1.stderr)
  g.killPausedCommand()
  let rolledBack1 = g.currentGen() != gen2
  record["betweenCurrent"] = %g.currentGen()
  var unpaused1: seq[string]
  for d in AgentStates:
    if g.pauseOf(d).len == 0: unpaused1.add(d)
  step("killed between two markers: never a rolled-back host with an " &
       "unpaused agent", not rolledBack1 or unpaused1.len == 0,
       "current " & g.currentGen() & "; unpaused: " & unpaused1.join(", "))
  step("killed between two markers: the switch never ran",
       not rolledBack1 and g.markerFile() == "2", g.markerFile())
  step("killed between two markers: the first marker names gen1",
       ("generation=" & gen1) in g.pauseOf(AgentStates[0]),
       g.pauseOf(AgentStates[0]))
  g.recordTimerBaseline()
  let t1 = g.tickUnits()
  step("killed between two markers: the A8 agent ticks aoPaused",
       t1.outcome == "aoPaused", $t1 & t1.applyLog)
  step("killed between two markers: sequence 3 is not applied",
       g.markerFile() == "2", g.markerFile())
  let r1 = g.exec(repro & " system addon resume")
  step("resume", r1.exitCode == 0, r1.stdout & r1.stderr)

  # -- 2. killed after the commit -----------------------------------------
  let p2 = g.rollbackPausedAt(repro, gen1, "after-commit")
  step("the rollback stopped after its commit", p2.exitCode == 0,
       p2.stdout & p2.stderr)
  g.killPausedCommand()
  let after = g.currentGen()
  record["afterCommitCurrent"] = %after
  step("killed after the commit: the rollback committed",
       after != gen2 and g.markerFile() == "1", after & ": " & g.markerFile())
  var unpaused2: seq[string]
  for d in AgentStates:
    if ("generation=" & gen1) notin g.pauseOf(d): unpaused2.add(d)
  step("killed after the commit: every registered agent is paused on gen1",
       unpaused2.len == 0, "unpaused: " & unpaused2.join(", "))
  g.recordTimerBaseline()
  let t2 = g.tickUnits()
  step("killed after the commit: the tick reports aoPaused",
       t2.outcome == "aoPaused", $t2 & t2.applyLog)
  step("killed after the commit: sequence 3 is not applied over the " &
       "rollback", g.markerFile() == "1", g.markerFile())
  # Positive control: what the pause held back is there to apply.
  let r2 = g.exec(repro & " system addon resume")
  step("resume", r2.exitCode == 0, r2.stdout & r2.stderr)
  let t3 = g.tickUnits()
  step("after resume the tick applies sequence 3",
       t3.outcome == "aoApplied" and g.markerFile() == "3",
       $t3 & ": " & g.markerFile())

  # -- 3. a rollback that does not commit takes its pauses back -----------
  let before = g.currentGen()
  discard g.run("rm " & MarkerFile & " && printf 'changed by hand\\n' > " &
                MarkerFile)
  let r3 = g.exec(repro & " system rollback " & gen1, timeoutSec = 1200)
  step("a drifted object refuses the rollback", r3.exitCode != 0,
       r3.stdout & r3.stderr)
  step("the refused rollback committed nothing", g.currentGen() == before,
       g.currentGen())
  var left: seq[string]
  for d in AgentStates:
    if g.pauseOf(d).len > 0: left.add(d)
  step("the refused rollback left no agent paused", left.len == 0,
       "paused: " & left.join(", "))

suite Gate:
  test "a local rollback pauses every agent before it commits":
    if not gatesEnabled():
      skip("add-on VM gate: set REPRO_ADDON_VM_GATES=1 (just " & Gate & ")")
    else:
      check gateMain(Gate, body).len == 0
