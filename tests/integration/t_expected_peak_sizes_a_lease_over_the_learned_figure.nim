## An edge that states the peak it expects is leased at that size, whatever
## RunQuota learned for its command id, and still runs on a host whose budget
## could never hold the stated peak.
##
## THE DEFECT. Every project's interface extraction runs under one command
## id and reserved 1 GiB, which a learned figure raises. One unusual run
## under that id then sized all of them: extractions that need under 2 GiB
## waited for 18.5 GiB, and so did each pre-push gate that ran one.
##
## THE PROPERTIES, each against a real `runquotad` on a private endpoint:
## * with a learned figure of 6.25 GiB, a request that states 2.5 GiB is
##   leased at 2.5 GiB. The control in the same case: the same request
##   without a stated peak is leased at the learned figure;
## * on a budget of 2 GiB, which can never hold 2.5 GiB, the request runs at
##   its 1 GiB reservation. A request that is refused only later, while it
##   waits, does too; one that stated no peak keeps its refusal;
## * the RunQuota helper's command line carries the stated peak, and is
##   unchanged for a request that states none.
## That the interface extraction does state it is checked where the edge
## runs, in `t_pre_push_recipe_compiles_wait_for_host_memory`.
##
## The daemon, its admission and every lease are real, and the learned
## figure is taught by finishes a real client reports.
##
## THE ONE STAND-IN: the late refusal, which a daemon sends when a reloaded
## budget can never hold a queued request, is built by the test. The budget
## of this daemon is given by a flag, which a reload leaves alone. The offer
## that answers the refusal goes to the real daemon.
##
## FALSIFYING MUTATIONS: `toRunQuotaRequest` not attaching the stated peak
## fails the first case (6.25 GiB); a denied request keeping it
## (`withoutExpectedMemory` returning its argument) fails the second with a
## static-capacity deadlock.

import std/[json, options, os, osproc, strtabs, strutils, tempfiles, unittest]

import repro_runquota
import repro_test_support
import repro_test_support/process_fixtures
import runquota_client

const
  GiB = 1024'u64 * 1024'u64 * 1024'u64
  StatsId = "expected peak edge"
  Reservation = GiB
  Stated = 5'u64 * GiB div 2
  TaughtPeak = 5'u64 * GiB
  LearnedFigure = TaughtPeak * 125'u64 div 100'u64

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

proc startDaemon(root: string; memoryBytes: uint64): Process =
  ## A private `runquotad` with a fresh estimate store. The host's own memory
  ## is not sampled, so only the budget and the learned figure decide.
  let socket = runquotaSocketEndpoint("repro-expected-" &
    $getCurrentProcessId())
  when defined(posix):
    releaseDirAtProcessExit(socket.parentDir)
  if fileExists(socket):
    removeFile(socket)
  # The daemon grants nothing while the host's load is above `load-limit`, which
  # is on unless the file says otherwise. This test is not about the load, and
  # a busy host must not decide it.
  writeFile(root / "runquotad.toml", "schema = \"runquota.host-config.v1\"\n\n" &
    "[admission]\nload-limit = \"off\"\n")
  putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
  putEnv("RUNQUOTA_SOCKET", socket)
  let env = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    env[key] = value
  result = startProcess(requireRunQuotaDaemonBin(repoRoot()), args = [
    "--socket", socket, "--host-config", root / "runquotad.toml",
    "--host-identity-file", root / "host-id",
    "--estimate-db", root / "estimates.sqlite3",
    "--memory-pressure-source", "unavailable",
    "--ambient-sample-interval-millis", "0", "--no-write-stats",
    "--memory-bytes", $memoryBytes, "--cpu-milli", "8000"],
    env = env, options = {poUsePath, poParentStreams})
  when defined(posix):
    terminateAtProcessExit(processID(result))
  for _ in 0 ..< 600:
    if isRunQuotaDaemonReachable():
      return
    sleep(50)
  raise newException(OSError, "runquotad did not become reachable")

proc teachPeak(peakBytes: uint64) =
  ## Three successful finishes at one peak, under the session name every
  ## reprobuild lease uses: enough for the daemon to learn a figure.
  var client = connectDefault()
  defer: client.close()
  var session = client.registerSession("reprobuild action", "0.1.0")
  for _ in 0 ..< 3:
    let request = ReproResourceRequest(label: "teach", commandStatsId: StatsId,
      cpuMilli: 1000, memoryBytes: Reservation).toRunQuotaRequest()
    var lease = session.requestLease(request)
    lease.markStarting()
    lease.markRunning()
    lease.finish(peakMemoryBytes = peakBytes, processCount = 1)
  session.closeSession()

proc request(label: string; statedPeak: uint64): ReproResourceRequest =
  ReproResourceRequest(label: label, commandStatsId: StatsId, cpuMilli: 1000,
    memoryBytes: Reservation, expectedMemoryBytes: statedPeak)

proc longCommand(): ReproCommandSpec =
  ReproCommandSpec(argv: @[findExe("sleep"), "60"], stdoutLimit: 1024,
    stderrLimit: 1024)

proc heldBytes(label: string): uint64 =
  ## The memory the daemon holds for the running lease called `label`.
  var client = connectDefault()
  defer: client.close()
  for lease in parseJson(client.inspectionJson("leases"))["leases"]:
    if lease["label"].getStr() == label and
        lease["state"].getStr() == "running":
      return uint64(lease["resources"]["memory_bytes"].getBiggestInt())
  raiseAssert "the daemon lists no running lease " & label

proc leasedBytes(label: string; statedPeak: uint64): uint64 =
  ## The memory the daemon holds for one started command that asks for
  ## `Reservation` and states `statedPeak`.
  let session = openRunQuotaSession()
  defer: session.close()
  # The batch offer is how the engine asks for its edges' leases.
  var offers = session.offerWithRunQuotaBatch([request(label, statedPeak)],
    [longCommand()])
  var offer = offers[0]
  doAssert offer.kind == rqokStarted, "the command was queued, not started"
  defer: discard offer.running.cancelAndWait()
  heldBytes(label)

template withDaemon(memoryBytes: uint64; body: untyped) =
  let scratch = createTempDir("repro-expected-", "")
  defer: removeDir(scratch)
  var prior: seq[(string, string)]
  for name in ["RUNQUOTA_SOCKET", "RUNQUOTA_ENDPOINT_SCOPE",
      "RUNQUOTA_PARENT_LEASE"]:
    if existsEnv(name): prior.add((name, getEnv(name)))
  # A lease this test itself runs under would turn every request below into
  # a sub-lease, which carries no memory.
  delEnv("RUNQUOTA_PARENT_LEASE")
  defer:
    for name in ["RUNQUOTA_SOCKET", "RUNQUOTA_ENDPOINT_SCOPE"]: delEnv(name)
    for (name, value) in prior: putEnv(name, value)
  var daemon = startDaemon(scratch, memoryBytes)
  defer:
    daemon.terminate()
    discard daemon.waitForExit(5000)
    daemon.close()
  body

suite "a stated peak sizes the lease":
  test "t_a_stated_peak_wins_over_a_larger_learned_figure":
    withDaemon(32'u64 * GiB):
      teachPeak(TaughtPeak)
      check leasedBytes("states nothing", 0'u64) == LearnedFigure
      check leasedBytes("states its peak", Stated) == Stated

  test "t_a_budget_that_cannot_hold_the_stated_peak_leases_the_reservation":
    withDaemon(2'u64 * GiB):
      check leasedBytes("states too much", Stated) == Reservation

  test "t_a_queued_request_refused_later_is_offered_without_its_peak":
    withDaemon(3'u64 * GiB):
      let session = openRunQuotaSession()
      defer: session.close()
      var holder = session.offerWithRunQuota(request("holder", 0'u64),
        longCommand())
      require holder.kind == rqokStarted
      defer: discard holder.running.cancelAndWait()
      var waiting = session.offerWithRunQuota(request("waits", Stated),
        longCommand())
      # 1 GiB is held of 3, so 2.5 GiB waits; 1 GiB would have started.
      require waiting.kind == rqokQueued
      # The refusal is built here: see the header.
      let refusal = ReproRunQuotaGrant(candidateId: waiting.queued.candidateId,
        active: false, diagnostic: "lease request exceeds machine memory budget")
      # The daemon would have removed the lease; this one still holds it.
      let refused = waiting.queued
      var again = session.reofferRefusedQueued(waiting.queued, refusal)
      require again.isSome
      var offer = again.get()
      require offer.kind == rqokStarted
      check heldBytes("waits") == Reservation
      discard offer.running.cancelAndWait()
      var stale = refused
      stale.cancelQueued()
      # A request that stated no peak keeps its refusal.
      var plain = session.offerWithRunQuota(
        ReproResourceRequest(label: "plain", commandStatsId: StatsId,
          cpuMilli: 1000, memoryBytes: Stated), longCommand())
      require plain.kind == rqokQueued
      check session.reofferRefusedQueued(plain.queued, ReproRunQuotaGrant(
        candidateId: plain.queued.candidateId, active: false,
        diagnostic: refusal.diagnostic)).isNone
      plain.queued.cancelQueued()

  test "t_the_helper_command_line_carries_a_stated_peak":
    let command = ReproCommandSpec(argv: @["true"])
    let plain = helperCliArgs(ReproResourceRequest(label: "a"), command, "r")
    let stating = helperCliArgs(ReproResourceRequest(label: "a",
      expectedMemoryBytes: Stated), command, "r")
    check "--expect-mem=" & $Stated in stating
    for word in plain:
      check not word.startsWith("--expect-mem")
    check stating.len == plain.len + 1
