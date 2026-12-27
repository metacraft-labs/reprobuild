## An action that asks for more units than its pool holds is refused by name
## before it is queued, on the bypass path and under RunQuota alike.
##
## Such an action can never start: however long the build waits, the pool does
## not grow. So the engine compares every action's `poolUnits` with the
## capacity of its pool. For the actions the recipe declares it does so before
## anything runs. For an action that a `create-action` record adds while the
## build runs (the fragment an edge names in `dynamicDepsFile`) it does so when
## the record is read.
##
## THE DEFECT. Created actions were not compared. On the bypass path the build
## ran whatever else was ready and then ended with "ready queue is blocked by
## pool capacity", which names nothing. Under RunQuota the action was offered
## and denied again until the denial deadline, and failed every action that was
## offered in the same batch.
##
## A pool the graph does not declare holds one unit per action the build may run
## at once, so one action can fit in one build and not in another. The refusal has
## to say so, and one case builds the same graph with both widths.
##
## NO MOCKS: the real engine, `/bin/sh` subprocesses, and a real `runquotad` on a
## private endpoint. `REPRO_RUNQUOTA_DENIAL_TIMEOUT` is shortened, so that a
## request which does reach the daemon ends in seconds. It decides when the
## denial becomes final, not whether.
##
## FALSIFYING MUTATIONS: not checking the created action, not checking the
## declared ones, refusing an action exactly as wide as its pool, and giving an
## undeclared pool another capacity than the build's width each fail a case.

# The test owns its binary-cache route: the import removes the caller's cache
# variables and switches the cache off.
import repro_test_support/binary_cache_route
from repro_cli_support/runquota_helper_cli import runRunQuotaHelperArgs,
  selectsRunQuotaHelper
import std/[algorithm, json, os, osproc, strutils, tables, tempfiles, unittest]

import repro_build_engine
import repro_runquota

import repro_test_support
import repro_test_support/process_fixtures

when isMainModule:
  let params = commandLineParams()
  if selectsRunQuotaHelper(params):
    quit runRunQuotaHelperArgs(params)

proc writes(root, id: string; pool = ""; units = 1'u32;
            fragment = ""): BuildAction =
  ## A shell edge that leaves `<id>.txt` behind when it runs.
  action(id, ["/bin/sh", "-c", "echo ran > " & id & ".txt"], cwd = root,
    outputs = [id & ".txt"], pool = pool, poolUnits = units,
    dynamicDepsFile = fragment,
    governingLockIdentity = lockIdentityOutsideSolvedGraph())

proc ran(root, id: string): bool = fileExists(root / (id & ".txt"))

proc writeFragment(root: string; units: int; pool = "link") =
  ## The record that adds `created` to the running graph.
  writeFile(root / "frag.rbdyn", "repro-dynamic-graph-v1\ncreate-action\t" &
    $(%*{"id": "created", "cwd": root, "outputs": ["created.txt"],
         "argv": ["/bin/sh", "-c", "echo ran > created.txt"],
         "pool": pool, "poolUnits": units}) &
    "\ndep\tconsumer\tcreated\n")

proc bypass(root: string; width = 8'u32): BuildEngineConfig =
  result = defaultBuildEngineConfig(root / "cache")
  result.bypassRunQuota = true
  result.maxParallelism = width

proc refusal(g: BuildGraph; config: BuildEngineConfig): string =
  ## The message the build is refused with, or "" when it was not refused.
  try:
    let res = runBuild(g, config)
    for item in res.results:
      checkpoint item.id & ": " & $item.status & " " & item.reason &
        " " & item.stderr
  except BuildEngineError as err:
    result = err.msg
  checkpoint "refusal: " & result

proc outcomes(g: BuildGraph; config: BuildEngineConfig): seq[string] =
  ## "<id> <status>" of every action, sorted.
  for item in runBuild(g, config).results:
    checkpoint item.id & ": " & $item.status & " " & item.reason & " " &
      item.stderr
    result.add item.id & " " & $item.status
  result.sort()

template inTempRoot(body: untyped) =
  let root {.inject.} = createTempDir("repro-wide-action-", "")
  defer: removeDir(root)
  body

template underRunQuota(body: untyped) =
  ## `body` with a private daemon and a config that takes its leases there.
  const names = ["RUNQUOTA_SOCKET", "RUNQUOTA_ENDPOINT_SCOPE",
    "REPRO_RUNQUOTA_DENIAL_TIMEOUT"]
  var prior = initTable[string, string]()
  for name in names:
    if existsEnv(name): prior[name] = getEnv(name)
  defer:
    for name in names:
      if prior.hasKey(name): putEnv(name, prior[name])
      else: delEnv(name)
  let root {.inject.} = createTempDir("repro-wide-action-", "")
  defer: removeDir(root)
  let socket = runquotaSocketEndpoint("repro-wide-action-" &
    $getCurrentProcessId())
  when defined(posix):
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    releaseDirAtProcessExit(socket.parentDir)
  if fileExists(socket): removeFile(socket)
  putEnv("RUNQUOTA_SOCKET", socket)
  putEnv("REPRO_RUNQUOTA_DENIAL_TIMEOUT", "2000")
  writeFile(root / "runquotad.toml",
    "schema = \"runquota.host-config.v1\"\n")
  var daemon = startProcess(requireRunQuotaDaemonBin(getCurrentDir()),
    args = ["--socket", socket, "--host-config", root / "runquotad.toml",
      "--host-identity-file", root / "host-id",
      "--ambient-sample-interval-millis", "0",
      "--memory-pressure-source", "unavailable"],
    options = {poUsePath, poParentStreams})
  when defined(posix):
    terminateAtProcessExit(processID(daemon))
  defer:
    daemon.terminate()
    discard daemon.waitForExit(5000)
    daemon.close()
  var reachable = false
  for _ in 0 ..< 600:
    reachable = isRunQuotaDaemonReachable()
    if reachable: break
    sleep(50)
  require reachable
  let config {.inject.} = BuildEngineConfig(cacheRoot: root / "cache",
    runQuotaCliPath: getAppFilename(), maxParallelism: 8'u32,
    stdoutLimit: 64 * 1024, stderrLimit: 64 * 1024, inlineRunQuota: true)
  body

proc tooWideDeclared(root: string): BuildGraph =
  ## `wide` asks its pool for twice what it holds; `first` could run.
  graph([writes(root, "first"), writes(root, "wide", "link", 2)],
    [pool("link", 1)])

proc withCreated(root: string; capacity: uint32): BuildGraph =
  ## `consumer`, whose fragment adds `created` with two units of `link`.
  writeFragment(root, units = 2)
  graph([writes(root, "consumer", fragment = "frag.rbdyn")],
    [pool("link", capacity)])

suite "an action wider than its pool":

  test "a declared action is refused before anything runs, without RunQuota":
    inTempRoot:
      let said = refusal(tooWideDeclared(root), bypass(root))
      check "action wide requests 2 units from pool link with capacity 1" in said
      check not ran(root, "wide")
      # Refused before anything runs, the action ahead of it included.
      check not ran(root, "first")

  test "a created action is refused by name, without RunQuota":
    inTempRoot:
      let said = refusal(withCreated(root, capacity = 1), bypass(root))
      check "action created requests 2 units from pool link with capacity 1" in said
      check "record from consumer" in said
      check not ran(root, "created")
      check not ran(root, "consumer")

  test "an action exactly as wide as its pool runs, declared or created":
    inTempRoot:
      writeFragment(root, units = 2)
      let g = graph([writes(root, "wide", "link", 2),
        writes(root, "consumer", fragment = "frag.rbdyn")], [pool("link", 2)])
      let got = outcomes(g, bypass(root))
      check got == @["consumer asSucceeded", "created asSucceeded",
        "wide asSucceeded"]

  test "a pool without a declared capacity depends on the build's width":
    inTempRoot:
      let g = graph([writes(root, "wide", "link", 4)])
      let said = refusal(g, bypass(root, width = 2))
      check "action wide requests 4 units from pool link with capacity 2" in said
      check "declares no capacity for pool link" in said
      check "may fit in a build that runs more actions at once" in said
      check not ran(root, "wide")
      let got = outcomes(g, bypass(root, width = 4))
      check got == @["wide asSucceeded"]

  test "a pool with a declared capacity does not depend on the build's width":
    inTempRoot:
      let g = graph([writes(root, "wide", "link", 4)], [pool("link", 4)])
      let got = outcomes(g, bypass(root, width = 2))
      check got == @["wide asSucceeded"]
      let narrow = graph([writes(root, "wide", "link", 5)], [pool("link", 4)])
      let said = refusal(narrow, bypass(root, width = 8))
      check "requests 5 units from pool link with capacity 4" in said
      check "declares no capacity" notin said

  test "units without a pool are refused with a message that says so":
    inTempRoot:
      let said = refusal(graph([writes(root, "wide", units = 4)]),
        bypass(root, width = 2))
      check "action wide requests 4 units but names no pool" in said
      check "runs at most 2 actions at once" in said

  test "a declared action is refused before anything runs, under RunQuota":
    underRunQuota:
      let said = refusal(tooWideDeclared(root), config)
      check "action wide requests 2 units from pool link with capacity 1" in said
      check not ran(root, "wide")
      # Refused before anything runs, the action ahead of it included.
      check not ran(root, "first")

  test "a created action is refused by name, under RunQuota":
    underRunQuota:
      let said = refusal(withCreated(root, capacity = 1), config)
      check "action created requests 2 units from pool link with capacity 1" in said
      check "record from consumer" in said
      check not ran(root, "created")
      check not ran(root, "consumer")

  test "a created action exactly as wide as its pool runs under RunQuota":
    underRunQuota:
      let got = outcomes(withCreated(root, capacity = 2), config)
      check got == @["consumer asSucceeded", "created asSucceeded"]
