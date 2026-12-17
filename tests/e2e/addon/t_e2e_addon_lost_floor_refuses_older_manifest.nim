## Gate ``e2e_addon_lost_floor_refuses_older_manifest`` (milestone A19;
## spec §9.1 "The sequence floor"; threat model T2, C2, G58).
##
## The gate creates its own Evidence sink, bootstraps the guest with the
## deploy agent and that sink, enrols the guest's credential, and lets the
## sink operator's ``addon-check --update-hosts`` learn the host's
## attestation key. The host applies sequence 5. Then:
##
## 1. NEGATIVE CONTROL. With the floor file present, the producer serves a
##    validly signed, unexpired sequence 3: the tick refuses it by the floor
##    (C2, ``aoConverged`` "not newer"), applies nothing, and no
##    ``floor-missing`` record reaches the sink.
##    The producer's log shows the fetch unit fetched the manifest (the
##    positive control of step 2's "fetched nothing").
## 2. THE LOST FLOOR. ``<target>.seq`` is deleted (it stands for a disk
##    restore) while sequence 3 is still served: the fetch unit's root
##    first step (``agent-floor-gate``) finds the floor missing, the fetch
##    makes no request of the producer and stages no manifest, only its
##    refusal; the tick refuses (``aoFloorMissing``, exit 2,
##    ``floor_missing``), the current generation and the managed file are
##    unchanged, the ``addon-rollback`` / ``floor-missing`` detection
##    reaches the sink, and the sink's ``addon-check`` raises DET-AO-7
##    ``floor-missing``.
## 3. RECOVERY. On the sink host, ``repro-evidence-sink addon-floor``
##    exports the host's highest reported floor (5); in the guest
##    ``repro system addon floor-recover`` re-establishes it. Sequence 3 is
##    then refused by the floor, and sequence 6 applies.
##
## Falsifying mutations, each compiled into the add-on binary:
## ``REPRO_ADDON_MUTATION=floor-missing-reads-as-zero`` (an agent
## mutation): the enrolled agent reads its lost floor as 0, so step 2
## applies sequence 3 -- red. ``agent-fetch-ignores-floor-gate``: the fetch
## unit fetches whatever root's floor gate says, so in step 2 the producer
## serves the manifest and the fetch stages it -- red (the apply unit's own
## check still refuses it).
##
## Opt-in: ``REPRO_ADDON_VM_GATES=1``.
##
## *Mocking.* None: the guest's real agent units, a real producer over
## HTTP, a real sink, its own command line on the sink host.

import std/[json, os, sequtils, strutils, unittest]

import repro_test_support/reasoned_skip
import repro_peer_cache/evidence
import repro_peer_cache/types

import ./addon_testbed
import ./agent_e2e_support
import ./evidence_e2e_support

const
  Gate = "e2e_addon_lost_floor_refuses_older_manifest"
  Managed = "/etc/repro/a19-floor"
  FetchStaging = "/var/lib/private/repro-agent-fetch/staging"
  GuestExport = "/root/addon/floor.export"

proc currentGeneration(g: Guest): string =
  extractFilename(g.run("readlink /var/lib/repro/system/current").strip())

proc body(g: Guest; repro: string; step: StepFn; record: JsonNode;
          producer: var Producer) =
  let bs = g.bootstrapShipping(repro, step, producer)
  let sink = bs.sink
  defer: sink.stop()
  if not bs.ok: return
  let host = bs.host
  record["guestHost"] = %host
  let hostsFile = g.runDir / "hosts"
  writeFile(hostsFile, host & " " & AgentTarget & "\n")
  proc ship() = discard g.exec("systemctl start repro-addon-evidence.service")
  proc addonCheck(): tuple[code: int; output: string] =
    sink.sinkCli("addon-check --dir " & quoteShell(sink.storeDir) &
      " --hosts " & quoteShell(hostsFile) & " --update-hosts")
  proc floorMissingRecords(since: uint64): int =
    sink.entries().countIt(it.kind == ekRecord and it.seq > since and
      $it.senderHostId == host and it.record.detector == "addon-rollback" and
      it.record.trigger == "floor-missing")
  proc managedText(): string = g.exec("cat " & Managed).stdout
  proc manifestRequests(): int =
    ## The requests for the target's manifest the producer has served.
    let log = g.runDir / "producer.log"
    if not fileExists(log): return 0
    readFile(log).splitLines().countIt(
      ("GET /" & AgentTarget & "/latest.rdm") in it)
  proc stagedLatest(): tuple[manifest: bool; result: string] =
    let latest = FetchStaging & "/$(cat " & FetchStaging & "/latest)"
    (g.exec("test -e " & latest & "/manifest.rdm").exitCode == 0,
     g.exec("head -n 1 " & latest & "/result 2>/dev/null").stdout.strip())
  proc floorText(): string = g.exec("cat " & SeqFloor).stdout.strip()

  let enrolled = addonCheck()
  record["enrolCheck"] = %enrolled.output
  step("--update-hosts enrols the host's attestation key",
       readFile(hostsFile).splitWhitespace().len >= 3,
       readFile(hostsFile) & enrolled.output)

  discard producer.publish(PublishSpec(sequence: 5,
    profileText: canonicalFile(Managed, "five\n")))
  let t5 = g.tickUnits()
  step("sequence 5 is applied", t5.outcome == "aoApplied", $t5 & t5.applyLog)
  step("the floor names 5", floorText() == "5", floorText())
  ship()
  discard sink.waitFor(host, "addon-agent-tick", "", 180)
  let gen5 = g.currentGeneration()
  record["generation5"] = %gen5

  # 1. NEGATIVE CONTROL: the floor is there; an older, validly signed,
  # unexpired sequence is refused by it.
  var since = sink.headSeq()
  discard producer.publish(PublishSpec(sequence: 3,
    profileText: canonicalFile(Managed, "three\n")))
  let requestsBefore = manifestRequests()
  let tc = g.tickUnits()
  record["controlRequests"] = %(manifestRequests() - requestsBefore)
  step("control: with the floor present, the fetch unit fetched the manifest",
       manifestRequests() > requestsBefore and stagedLatest().manifest,
       $(manifestRequests() - requestsBefore) & " requests; " & tc.fetchLog)
  step("control: with the floor present, sequence 3 is refused by the floor",
       tc.outcome == "aoConverged" and "not newer" in tc.message, $tc)
  ship()
  step("control: the refusing tick's heartbeat reached the sink",
       sink.waitFor(host, "addon-agent-tick", "", 180, since = since), "")
  step("control: no floor-missing record", floorMissingRecords(since) == 0,
       $floorMissingRecords(since))
  step("control: nothing applied", g.currentGeneration() == gen5 and
       managedText() == "five\n", g.currentGeneration() & " " & managedText())

  # 2. THE LOST FLOOR: a restore without the floor, sequence 3 still served.
  since = sink.headSeq()
  discard g.exec("rm -f " & SeqFloor)
  let lostBefore = manifestRequests()
  let tm = g.tickUnits()
  discard g.exec("systemctl reset-failed repro-agent-apply.service")
  record["lostFloorTick"] = %($tm)
  record["lostFloorRequests"] = %(manifestRequests() - lostBefore)
  record["lostFloorFetchLog"] = %tm.fetchLog
  step("the fetch unit's root floor gate found the floor missing",
       "agent-floor-gate: the sequence floor " & SeqFloor & " is missing" in
         tm.fetchLog, tm.fetchLog)
  step("the fetch unit fetched no manifest: the producer served it no request",
       manifestRequests() == lostBefore,
       $(manifestRequests() - lostBefore) & " requests; " & tm.fetchLog)
  let staged = stagedLatest()
  step("the fetch unit staged no manifest, only its refusal",
       not staged.manifest and staged.result == "aoFloorMissing",
       $staged & " " & tm.fetchLog)
  step("the tick refuses with the floor lost (aoFloorMissing, exit 2)",
       tm.outcome == "aoFloorMissing" and tm.exitCode == 2 and
         tm.errorCode == "floor_missing", $tm & tm.applyLog)
  step("nothing applied: the generation and the managed file are unchanged",
       g.currentGeneration() == gen5 and managedText() == "five\n",
       g.currentGeneration() & " " & managedText())
  step("the floor is still absent (no tick wrote one)",
       g.exec("test -e " & SeqFloor).exitCode != 0, floorText())
  ship()
  step("the floor-missing detection reached the sink",
       sink.waitFor(host, "addon-rollback", "floor-missing", 180,
                    since = since), "")
  let missing = addonCheck()
  record["lostFloorCheck"] = %missing.output
  step("addon-check raises DET-AO-7 floor-missing for the host",
       missing.output.splitLines().anyIt(it.startsWith("ALERT " & host &
         " DET-AO-7 floor-missing")), missing.output)

  # 3. RECOVERY: the sink's export, then floor-recover in the guest.
  let exportPath = g.runDir / "floor.export"
  let ex = sink.sinkCli("addon-floor --dir " & quoteShell(sink.storeDir) &
    " --hosts " & quoteShell(hostsFile) & " --host " & host & " --target " &
    AgentTarget & " --out " & quoteShell(exportPath))
  record["export"] = %ex.output
  step("addon-floor exports the host's floor 5",
       ex.code == 0 and ex.output.startsWith("floor 5 "), ex.output)
  if ex.code != 0: return
  g.copyTo(exportPath, GuestExport)
  let rc = g.exec(repro & " system addon floor-recover --target " &
    AgentTarget & " --from " & GuestExport)
  record["recover"] = %(rc.stdout & rc.stderr)
  step("floor-recover re-establishes the floor at 5",
       rc.exitCode == 0 and floorText() == "5", rc.stdout & rc.stderr)
  since = sink.headSeq()
  let t3 = g.tickUnits()
  step("after recovery, sequence 3 is refused by the floor",
       t3.outcome == "aoConverged" and "not newer" in t3.message, $t3)
  step("after recovery, nothing applied", g.currentGeneration() == gen5 and
       managedText() == "five\n", g.currentGeneration() & " " & managedText())
  discard producer.publish(PublishSpec(sequence: 6,
    profileText: canonicalFile(Managed, "six\n")))
  let t6 = g.tickUnits()
  step("sequence 6 applies", t6.outcome == "aoApplied" and
       managedText() == "six\n" and floorText() == "6",
       $t6 & " " & managedText() & " floor " & floorText())
  ship()
  discard sink.waitFor(host, "addon-agent-tick", "", 180, since = since)
  step("no floor-missing record after the recovery",
       floorMissingRecords(since) == 0, $floorMissingRecords(since))
  step("the recovery left its floor-recovered record at the sink",
       sink.waitFor(host, "addon-rollback", "floor-recovered", 60), "")

suite Gate:
  test "a lost floor refuses an older manifest until it is recovered":
    if not gatesEnabled():
      skip("add-on VM gate: set REPRO_ADDON_VM_GATES=1 (just " & Gate & ")")
    else:
      check gateMain(Gate, body, bootstrap = false).len == 0
