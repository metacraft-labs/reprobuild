## Shared pieces of the cases that run `repro build` inside another
## supervised tree: under a `runquota run` or `runquota acquire` lease, or
## inside a `runquota jobserver` bridge.
##
## NOTHING HERE IS A MOCK. The daemon is the real `runquotad` on an endpoint
## the case owns (`rqe_m15_width_fixture.startPrivateDaemon`), the outer
## supervisor is the shipped `runquota` CLI, and the build is the real
## `repro` binary building a recipe written by the case.
##
## WHAT IS OBSERVED, AND HOW. Two observers, so that a lease the build held
## for a moment cannot slip between them:
##
## * A POLLER in the test process runs `runquota leases --json` every
##   ~100 ms for as long as the outer command runs and keeps every answer.
##   "No second host lease is ever held" is read from all of them: a lease
##   whose `parent_lease_id` is 0 is one the host ledger holds (or queues).
## * The ACTION itself runs `runquota leases --json` while it holds whatever
##   the engine gave it, and records the RunQuota variables it received. That
##   snapshot is taken at the one moment the action's own lease must exist.
##
## A NESTED CLIENT THAT WAITS FOR EVER IS THE FAILURE UNDER TEST. The outer
## command runs under a bound (`runBounded`); when it runs out, the daemon
## the case started is stopped, which ends every client still waiting on it,
## and the run reads as timed out.
##
## ISOLATION. Every variable through which an enclosing supervisor could
## reach the clients under test is removed from this process first
## (`scrubInheritedSupervisor`). The suite is normally run under
## `runquota run`, so without that the cases would measure their runner.

import std/[json, monotimes, os, osproc, streams, strutils, times]

import repro_test_support
import rqe_m15_width_fixture

export rqe_m15_width_fixture

const InheritedSupervisorKeys* = ["RUNQUOTA_PARENT_LEASE",
  "RUNQUOTA_PARENT_CPU_MILLI", "RUNQUOTA_BRIDGE_LEASE",
  "RUNQUOTA_JOBSERVER_FIFO", "RUNQUOTA_JOBSERVER_TREE", "RUNQUOTA_RUN_WIDTH",
  "RUNQUOTA_RUN_STATS_KEY", "MAKEFLAGS", "MFLAGS", "CARGO_MAKEFLAGS",
  "REPROBUILD_NO_RUNQUOTA", "REPROBUILD_MAX_PARALLELISM", "RUNQUOTA_STRICT"]

proc scrubInheritedSupervisor*() =
  ## Removes every variable an enclosing supervisor (the suite's own
  ## runner) could have left in this process's environment.
  for key in InheritedSupervisorKeys:
    delEnv(key)

type
  BoundedRun* = object
    code*: int
    output*: string
    timedOut*: bool
    sawExtraHostLease*: bool
      ## Ended early: a snapshot showed more host leases than the case
      ## allows (`runBounded`'s `maxHostLeases`).
    elapsedMillis*: int64
    snapshots*: seq[JsonNode]
      ## Every `runquota leases --json` answer the poller read.

proc leasesNow*(runquotaCli: string): JsonNode =
  ## One `runquota leases --json` answer, or nil when there was none.
  try:
    let (text, code) = execCmdEx(quoteShell(runquotaCli) & " leases --json")
    if code != 0:
      return nil
    let start = text.find('{')
    if start < 0:
      return nil
    parseJson(text[start .. ^1])
  except CatchableError:
    nil

proc hostLeases*(snapshot: JsonNode): seq[JsonNode] =
  ## The leases of one answer that the host ledger holds or queues: those
  ## that are not sub-leases.
  if snapshot.isNil or not snapshot.hasKey("leases"):
    return
  for lease in snapshot["leases"]:
    if lease{"parent_lease_id"}.getBiggestInt() == 0:
      result.add lease

proc maxHostLeases*(run: BoundedRun): int =
  ## The most host leases any snapshot of the run showed at once.
  for snapshot in run.snapshots:
    result = max(result, snapshot.hostLeases.len)

proc hostLeaseLabels*(run: BoundedRun): seq[string] =
  ## Every distinct label a host lease carried in any snapshot of the run.
  for snapshot in run.snapshots:
    for lease in snapshot.hostLeases:
      let label = lease{"label"}.getStr()
      if label notin result:
        result.add label

proc leaseById*(snapshot: JsonNode; id: int64): JsonNode =
  if snapshot.isNil or not snapshot.hasKey("leases"):
    return nil
  for lease in snapshot["leases"]:
    if lease{"id"}.getBiggestInt() == id:
      return lease
  nil

proc runBounded*(daemon: var PrivateDaemon; runquotaCli: string;
                 args: openArray[string]; cwd: string;
                 seconds: int; maxHostLeases = -1): BoundedRun =
  ## `args` (argv) with stderr merged into stdout, polling the daemon's
  ## leases while it runs. A run still going after `seconds` is ended by
  ## stopping the daemon this case started, and reads as timed out. With
  ## `maxHostLeases` >= 0, a snapshot showing more host leases than that
  ## ends the run the same way at once (`sawExtraHostLease`): the case has
  ## already failed, and a client queued behind its parent would only wait
  ## out the bound.
  let started = getMonoTime()
  var process = startProcess(args[0], workingDir = cwd,
    args = args[1 .. ^1], options = {poStdErrToStdOut, poUsePath})
  # Drained by a reader thread would be tidier; the outputs here are small
  # and the pipe buffer holds them until the process ends.
  let deadline = started + initDuration(seconds = seconds)
  while process.running and getMonoTime() < deadline:
    let snapshot = leasesNow(runquotaCli)
    if not snapshot.isNil:
      result.snapshots.add snapshot
      if maxHostLeases >= 0 and snapshot.hostLeases.len > maxHostLeases:
        result.sawExtraHostLease = true
        break
    sleep(100)
  result.timedOut = process.running and not result.sawExtraHostLease
  if process.running:
    daemon.stop()
  result.output = process.outputStream.readAll()
  result.code = process.waitForExit(60_000)
  process.close()
  result.elapsedMillis = inMilliseconds(getMonoTime() - started)

proc writeOneActionProject*(project, actionScript: string;
                            actionCount = 1) =
  ## A recipe whose build is `actionCount` independent, uncacheable actions,
  ## each running `actionScript` with `sh` and its index as `$1`
  ## (`m26.action.<i>`, output `out/<i>.done`).
  let sh = findExe("sh")
  doAssert sh.len > 0, "no sh on PATH"
  createDir(project)
  # The action's PATH carries only the tools it declared; the script's own
  # helpers (mkdir, date, sleep) come from the PATH the case runs with.
  var script = actionScript
  let firstLine = script.find('\n')
  script.insert("export PATH=" & quoteShell(getEnv("PATH")) & "\n",
    firstLine + 1)
  writeFile(project / "action.sh", script)
  var actions = ""
  var ids: seq[string]
  for i in 0 ..< actionCount:
    let id = "m26.action." & $i
    ids.add "a" & $i
    actions.add "    let a" & $i & " = buildAction(" & escape(id) & ",\n" &
      "      inlineExecCall(@[" & escape(sh) & ", " &
        escape(project / "action.sh") & ", \"" & $i & "\"]),\n" &
      "      outputs = @[\"out/" & $i & ".done\"],\n" &
      "      cacheable = false)\n"
  writeFile(project / "repro.nim", "import repro_project_dsl\n\n" &
    "package m26_nested_engine:\n" &
    "  defaultToolProvisioning \"path\"\n\n" &
    "  build:\n" & actions &
    "    discard collect(\"default\", @[" & ids.join(", ") & "])\n")

proc reproBuildArgs*(reproBin, project, scratch: string): seq[string] =
  ## `repro build` of `project`, with its work and caches in `scratch`.
  @[reproBin, "build", project,
    "--daemon=off", "--tool-provisioning=path",
    "--work-root=" & (scratch / "work"),
    "--action-cache-root=" & (scratch / "cache"),
    "--progress=quiet"]
