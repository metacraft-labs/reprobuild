## BLO-M1: what a real build records in RunQuota can be attributed and
## carries its content and its cache hits.
##
## What a build records in RunQuota, held by one ``test`` each:
##
## * ``t_repro_build_rows_are_attributed`` -- a fixture build inside a git
##   checkout, under a real daemon, leaves rows that all carry a non-empty
##   stats key, the checkout's commit and workspace id, and a task whose
##   repository is the fixture's. VACUITY GUARD: at least three executed
##   actions, none of which declares a stats key in the recipe. FALSIFYING
##   MUTATIONS: the engine sending the empty key (``actionStatsKey``
##   returning ""), or ``finishCompleted`` declaring no task (``taskOf``
##   returning ""). The key an action that names none is derived from is
##   held by ``t_action_compatibility_key`` (``derivedStatsKey`` returning
##   "" turns it red).
## * ``t_ext_repro_action_v2_section_bytes`` -- the object compiled with
##   ``-g`` has role ``object`` and code and debug bytes equal to an
##   independent ``size -A`` count; the archive, the executable and a text
##   output get their roles, the text output NULL bytes. NEGATIVE CONTROL:
##   the same source compiled without ``-g`` has ``output_debug_bytes`` 0,
##   not NULL. FALSIFYING MUTATION: classifying ``.debug_*`` as data.
## * ``t_ext_repro_run_cache_counts_hits`` -- a second, fully cached build
##   records one run-cache row per compatibility key with its hits and
##   restored bytes, and no execution rows. FALSIFYING MUTATION: not
##   emitting the run-cache rows (``emitRunCacheRows`` returning at once).
##
## NO MOCKS: the real ``runquotad`` over a real socket, the real ``repro``
## building a real project with the host's ``cc``, ``ar`` and ``git``, read
## back through RunQuota's query interface. The fixture is synthetic: its
## remote is ``example.invalid``.

import std/[json, options, os, osproc, posix, sequtils, sets, streams,
    strutils, tables, tempfiles, times, unittest]

import repro_test_support

import runquota_client
import runquota_core
import runquota_core/identity_ids
import runquota_protocol

const
  FixtureRemote = "https://example.invalid/blo-m1/fixture.git"
  FixtureCanonical = "example.invalid/blo-m1/fixture"
  RunQuotaActiveLine = "runQuota: active (lease authority)"
  ActionColumns = ["action_id", "compatibility_key", "cache_outcome",
    "cache_miss_reason",
    "output_bytes", "output_role", "output_code_bytes", "output_data_bytes",
    "output_debug_bytes"]
  RunCacheColumns = ["compatibility_key", "action_kind", "output_role",
    "hits", "restored_bytes"]
  NullMarker = "~"
    ## How RunQuota's query interface answers an SQL NULL in an extension
    ## cell (the store's ``nullMarker``), so NULL stays distinguishable from
    ## the empty string and from 0.
  ActionIds = ["blo-cc-debug", "blo-cc-plain", "blo-cc-main", "blo-ar",
    "blo-link", "blo-copy"]

proc repoRoot(): string = getCurrentDir()

proc publicReproBin(): string =
  ## Spelled with the literal ``build/bin/repro``: the edge generator reads
  ## it to make the built binary an input of this test (see
  ## ``t_ext_repro_action_rows``).
  requireBinary(repoRoot() / addFileExt("build/bin/repro", ExeExt),
    "reprobuild.apps.repro")

proc socketIsBound(path: string): bool =
  var info: Stat
  lstat(path.cstring, info) == 0 and S_ISSOCK(info.st_mode)

type DaemonHandle = object
  process: Process

proc startRunQuotaDaemon(socketPath, identityFile: string): DaemonHandle =
  ## The daemon writes to this test's own stdout and stderr
  ## (``poParentStreams``), so nothing here ever reads from it: a read of
  ## its output blocks for as long as the daemon stays quiet, and a daemon
  ## that printed less than expected hung the test instead of failing it.
  ## Readiness is the bound socket, waited for with a deadline; a daemon
  ## that exits or never binds fails the test with its exit status.
  let process = startProcess(requireRunQuotaDaemonBin(repoRoot()),
    args = @["--socket", socketPath,
             "--host-identity-file", identityFile,
             "--measurement", "capture=on",
             "--ambient-sample-interval-millis", "0"],
    options = {poParentStreams})
  var bound = false
  for _ in 0 ..< 400:
    if socketIsBound(socketPath):
      bound = true
      break
    if not process.running:
      break
    sleep(25)
  if not bound:
    let status =
      if process.running: "still running"
      else: "exited with " & $process.peekExitCode()
    if process.running:
      process.kill()
      discard process.waitForExit(5000)
    process.close()
    raise newException(AssertionDefect, "runquotad did not bind " &
      socketPath & " within 10 s (" & status & ")")
  DaemonHandle(process: process)

proc stop(handle: var DaemonHandle) =
  if handle.process.running:
    handle.process.terminate()
    discard handle.process.waitForExit(5000)
  if handle.process.running:
    handle.process.kill()
    discard handle.process.waitForExit(5000)
  handle.process.close()

proc git(dir: string; args: varargs[string]): string =
  var argv = @["git", "-C", dir]
  for arg in args: argv.add(arg)
  let (output, code) = execCmdEx(argv.mapIt(quoteShell(it)).join(" "))
  doAssert code == 0, "git " & args.join(" ") & " failed: " & output
  output.strip()

proc shAction(id, script: string; inputs, outputs: openArray[string];
              toolchain = false): string =
  ## One process action running ``script`` under ``sh -c``, declaring NO
  ## stats key: the vacuity guard of the attribution test is that none of
  ## the fixture's actions names one.
  ##
  ## A ``toolchain`` action (cc, ar) BLESSES ITS ENTROPY. The compiler reads
  ## randomness (its temporary names), which the engine records; an
  ## unblessed action is never published to the action cache
  ## (``cache-publish-skipped: reasons=unblessed-entropy``), so the second
  ## build of the run-cache test could not hit it. Reprobuild's own provider
  ## compile edges bless the same way, and the outputs are compared byte for
  ## byte below, so the blessing hides nothing this test asserts.
  result = "      discard buildAction(" & id.escape & ",\n" &
    "        bloFixture.executable(\"sh\").subcmd_2d_c(\n" &
    "          args = @[" & script.escape & "]),\n" &
    "        inputs = @[" & inputs.mapIt(it.escape).join(", ") & "],\n" &
    "        outputs = @[" & outputs.mapIt(it.escape).join(", ") & "],\n"
  if toolchain:
    result.add "        nonDeterminism = ndpEntropyBlessed,\n" &
      "        nonDeterminismJustification = " &
      "\"the C toolchain reads entropy for its temporary names\",\n"
  result.add "        cacheable = true)\n"

proc writeFixture(projectRoot: string) =
  ## A C object with ``-g`` and the same source without it, an archive of
  ## the first, an executable linking a main object against the archive,
  ## and a plain text copy -- each a process action, so each takes a lease.
  createDir(projectRoot / "src")
  writeFile(projectRoot / "src" / "lib.c",
    "static int table[64] = {1, 2, 3};\n" &
    "int blo_lib(int x) {\n  int s = 0;\n" &
    "  for (int i = 0; i < x && i < 64; i++) s += table[i] * i;\n" &
    "  return s;\n}\n")
  writeFile(projectRoot / "src" / "main.c",
    "int blo_lib(int x);\nint main(void) { return blo_lib(3) == 0; }\n")
  writeFile(projectRoot / "src" / "notes.txt", "not an object file\n")
  var body = "import repro_project_dsl\n\n" &
    "package bloFixture:\n" &
    "  uses:\n" &
    "    \"sh >=1\"\n\n" &
    "  executable shTool:\n" &
    "    name \"sh\"\n" &
    "    cli:\n" &
    "      subcmd \"-c\":\n" &
    "        pos args, seq[string], position = 0\n\n" &
    "    build:\n"
  body.add shAction("blo-cc-debug",
    "mkdir -p out && cc -c -g -O0 src/lib.c -o out/lib-debug.o",
    ["src/lib.c"], ["out/lib-debug.o"], toolchain = true)
  body.add shAction("blo-cc-plain",
    "mkdir -p out && cc -c -O0 src/lib.c -o out/lib-plain.o",
    ["src/lib.c"], ["out/lib-plain.o"], toolchain = true)
  body.add shAction("blo-cc-main",
    "mkdir -p out && cc -c -O0 src/main.c -o out/main.o",
    ["src/main.c"], ["out/main.o"], toolchain = true)
  body.add shAction("blo-ar",
    "rm -f out/libblo.a && ar rcs out/libblo.a out/lib-debug.o",
    ["out/lib-debug.o"], ["out/libblo.a"], toolchain = true)
  body.add shAction("blo-link",
    "cc out/main.o out/libblo.a -o out/blo-app",
    ["out/main.o", "out/libblo.a"], ["out/blo-app"], toolchain = true)
  body.add shAction("blo-copy",
    "mkdir -p out && cat src/notes.txt > out/notes.txt",
    ["src/notes.txt"], ["out/notes.txt"])
  writeFile(projectRoot / "reprobuild.nim", body)
  discard git(projectRoot, "init", "-q", "-b", "main")
  discard git(projectRoot, "config", "user.email", "fixture@example.invalid")
  discard git(projectRoot, "config", "user.name", "BLO-M1 fixture")
  discard git(projectRoot, "remote", "add", "origin", FixtureRemote)
  discard git(projectRoot, "add", "-A")
  discard git(projectRoot, "commit", "-q", "-m", "fixture")

var buildSerial = 0

proc runBuild(projectRoot, tempRoot, socketPath: string): string =
  ## Through RunQuota, and checked to be: the diagnostics name this test's
  ## daemon (see ``t_ext_repro_action_rows.runBuild``). Run from the
  ## repository's root, NOT the fixture's, so attribution must come from the
  ## project directory and not from where ``repro`` was started.
  inc buildSerial
  let diagnostics = tempRoot / ("diagnostics-" & $buildSerial & ".txt")
  let output = requireSuccess(shellCommand(@[
    publicReproBin(), "build", projectRoot,
    "--daemon=off",
    "--tool-provisioning=path",
    "--work-root=" & tempRoot / "work",
    "--action-cache-root=" & tempRoot / "action-cache",
    "--write-diagnostics=" & diagnostics,
    "--progress=quiet",
    "--log=quiet",
    "--measure=none"
  ], @[("RUNQUOTA_SOCKET", socketPath)]), repoRoot())
  let recorded =
    if fileExists(diagnostics): readFile(diagnostics) else: ""
  doAssert RunQuotaActiveLine in recorded and
      ("runQuotaSocket: " & socketPath) in recorded,
    "the build did not lease from this test's runquotad at " & socketPath &
    "; diagnostics:\n" & recorded & "\noutput:\n" & output
  output

proc withClient[T](socketPath: string; body: proc (c: var RunQuotaClient): T): T =
  putEnv("RUNQUOTA_SOCKET", socketPath)
  var client = connectDefault()
  defer: client.close()
  body(client)

proc exportRows(socketPath: string): seq[JsonNode] =
  ## Every execution of this user, as `stats export` renders it.
  withClient(socketPath, proc (c: var RunQuotaClient): seq[JsonNode] =
    for entry in c.queryStats(statsSubjectExport).extensionRows:
      result.add(parseJson(entry.values[0])))

proc extensionRows(socketPath, extensionId: string;
                   columns: openArray[string]): seq[Table[string, string]] =
  let wanted = @columns
  withClient(socketPath, proc (c: var RunQuotaClient):
      seq[Table[string, string]] =
    for entry in c.queryStats(statsSubjectExtensionRows,
        extensionId = extensionId, extensionColumns = wanted).extensionRows:
      var row = initTable[string, string]()
      for i, name in entry.columns:
        row[name] = entry.values[i]
      row["__execution_id"] = entry.executionId
      result.add(row))

proc waitFor[T](probe: proc (): seq[T]; atLeast: int): seq[T] =
  ## Polls for a MINIMUM: the observation writer drains on a tick.
  let deadline = epochTime() + 30.0
  while epochTime() < deadline:
    result = probe()
    if result.len >= atLeast:
      return
    sleep(100)

proc actionRowFor(rows: seq[Table[string, string]];
                  actionId: string): Table[string, string] =
  for row in rows:
    if row.getOrDefault("action_id") == actionId:
      return row
  raise newException(ValueError, "no ext_repro_action row for " & actionId)

proc sizeSections(path: string): seq[(string, int64)] =
  ## ``size -A``: the INDEPENDENT count. Its own reading of the object's
  ## section table, sharing no code with Reprobuild's classifier.
  let (output, code) = execCmdEx("size -A " & quoteShell(path))
  doAssert code == 0, "size -A failed: " & output
  for line in output.splitLines():
    let fields = line.splitWhitespace()
    if fields.len >= 2 and fields[0].startsWith("."):
      try:
        result.add((fields[0], parseBiggestInt(fields[1])))
      except ValueError:
        discard

proc sizeBytes(path: string; isRole: proc (name: string): bool): int64 =
  for (name, bytes) in sizeSections(path):
    if isRole(name):
      result += bytes

proc isCodeSection(name: string): bool =
  name == ".text" or name.startsWith(".text.")

proc isDebugSection(name: string): bool =
  name.startsWith(".debug_")

type Fixture = object
  tempRoot, projectRoot, socketRoot, socketPath: string
  daemon: DaemonHandle
  previousSocket: string

proc openFixture(tag: string): Fixture =
  result.tempRoot = createTempDir("repro-blo-m1-" & tag, "")
  result.previousSocket = getEnv("RUNQUOTA_SOCKET", "")
  result.socketRoot = getTempDir() / ("rq-blo-" & tag & "-" &
    $getCurrentProcessId())
  removeDir(result.socketRoot)
  createDir(result.socketRoot)
  result.socketPath = runquotaRendezvousDir(result.socketRoot) / "d.sock"
  createDir(result.socketRoot / "state")
  result.daemon = startRunQuotaDaemon(result.socketPath,
    result.socketRoot / "state" / "host-id")
  result.projectRoot = result.tempRoot / "project"
  writeFixture(result.projectRoot)

proc close(fixture: var Fixture) =
  fixture.daemon.stop()
  putEnv("RUNQUOTA_SOCKET", fixture.previousSocket)
  removeDir(fixture.socketRoot)
  removeDir(fixture.tempRoot)

suite "BLO-M1 build telemetry":
  when isNixSupported:
    test "t_repro_build_rows_are_attributed":
      var fixture = openFixture("attrib")
      defer: fixture.close()
      discard runBuild(fixture.projectRoot, fixture.tempRoot,
        fixture.socketPath)
      let head = git(fixture.projectRoot, "rev-parse", "HEAD")
      let repository = repositoryId(FixtureCanonical)

      let actions = waitFor(proc (): seq[Table[string, string]] =
        extensionRows(fixture.socketPath, "repro_action", ActionColumns),
        ActionIds.len)
      var actionOf = initTable[string, string]()
      for row in actions:
        actionOf[row["__execution_id"]] = row["action_id"]
      # VACUITY GUARD: at least three executed actions with no stats key in
      # the recipe (``shAction`` writes none) -- all six of the fixture's.
      # The build also runs its recipe's own compile edges under leases;
      # their rows are held to the same attribution below.
      let fixtureRuns = toSeq(actionOf.values).filterIt(it in ActionIds)
      check fixtureRuns.len >= 3
      check fixtureRuns.toHashSet == ActionIds.toHashSet

      let rows = exportRows(fixture.socketPath)
      check rows.len == actions.len
      for row in rows:
        let executionId = row["execution_id"].getStr
        checkpoint "execution " & executionId & " stats key " &
          row["command_stats_id"].getStr
        check executionId in actionOf
        let actionId = actionOf.getOrDefault(executionId)
        # A NON-EMPTY STATS KEY on every row, though the fixture's recipe
        # names none: the DSL keys a recipe action by its id, and the engine
        # derives one (``derivedStatsKey``, unit-tested in
        # ``t_action_compatibility_key``) for an action that reaches it with
        # none. The engine sending an empty key turns this red.
        check row["command_stats_id"].getStr.len > 0
        # THE CHECKOUT'S COMMIT AND WORKSPACE, read back from the store.
        check row["run_git_commit"].getStr == head
        check row["run_git_branch"].getStr == "main"
        check row["run_workspace_id"].getStr == repository
        # A TASK WHOSE REPOSITORY IS THE FIXTURE'S, named by the action.
        check row["task_id"].getStr == taskId(repository, "action", actionId)
      # Different actions are different keys: no key is one constant for
      # every action, which is what the empty key was.
      check rows.filterIt(actionOf.getOrDefault(it["execution_id"].getStr) in
        ActionIds).mapIt(it["command_stats_id"].getStr).toHashSet.len >= 2

    test "t_ext_repro_action_v2_section_bytes":
      var fixture = openFixture("sections")
      defer: fixture.close()
      discard runBuild(fixture.projectRoot, fixture.tempRoot,
        fixture.socketPath)
      let rows = waitFor(proc (): seq[Table[string, string]] =
        extensionRows(fixture.socketPath, "repro_action", ActionColumns),
        ActionIds.len)
      check rows.filterIt(it["action_id"] in ActionIds).len == ActionIds.len
      let outDir = fixture.projectRoot / "out"

      let debugObject = rows.actionRowFor("blo-cc-debug")
      check debugObject["output_role"] == "object"
      let codeBytes = sizeBytes(outDir / "lib-debug.o", isCodeSection)
      let debugBytes = sizeBytes(outDir / "lib-debug.o", isDebugSection)
      # The independent count found something to compare with.
      check codeBytes > 0
      check debugBytes > 0
      check debugObject["output_code_bytes"] == $codeBytes
      check debugObject["output_debug_bytes"] == $debugBytes
      check debugObject["output_data_bytes"] != NullMarker

      # NEGATIVE CONTROL: no -g is zero debug bytes, a measurement, not NULL.
      let plainObject = rows.actionRowFor("blo-cc-plain")
      check plainObject["output_role"] == "object"
      check plainObject["output_debug_bytes"] == "0"
      check plainObject["output_code_bytes"] ==
        $sizeBytes(outDir / "lib-plain.o", isCodeSection)

      check rows.actionRowFor("blo-ar")["output_role"] == "archive"
      check rows.actionRowFor("blo-ar")["output_code_bytes"] == NullMarker
      check rows.actionRowFor("blo-link")["output_role"] == "executable"
      # A non-image output: NULL section bytes.
      let copy = rows.actionRowFor("blo-copy")
      check copy["output_role"] == "other"
      check copy["output_code_bytes"] == NullMarker
      check copy["output_data_bytes"] == NullMarker
      check copy["output_debug_bytes"] == NullMarker

    test "t_ext_repro_run_cache_counts_hits":
      var fixture = openFixture("cache")
      defer: fixture.close()
      discard runBuild(fixture.projectRoot, fixture.tempRoot,
        fixture.socketPath)
      # THE FIXTURE'S OWN ACTIONS. The build also runs its recipe's compile
      # edges under leases, in a session of their own, and re-runs some of
      # them on every build; they are not the fixture's work and are left
      # out of what "fully cached" means.
      proc fixtureActionRows(): seq[Table[string, string]] =
        extensionRows(fixture.socketPath, "repro_action",
          ActionColumns).filterIt(it["action_id"] in ActionIds)
      let first = waitFor(fixtureActionRows, ActionIds.len)
      check first.len == ActionIds.len
      var firstExecutions = initHashSet[string]()
      for row in first:
        firstExecutions.incl(row["__execution_id"])

      # THE SECOND BUILD IS FULLY CACHED: same work root, same cache root,
      # nothing edited.
      discard runBuild(fixture.projectRoot, fixture.tempRoot,
        fixture.socketPath)
      var expectedHits = initTable[string, int]()
      var expectedBytes = initTable[string, int64]()
      for row in first:
        let key = row["compatibility_key"]
        expectedHits[key] = expectedHits.getOrDefault(key) + 1
        expectedBytes[key] = expectedBytes.getOrDefault(key) +
          parseBiggestInt(row["output_bytes"])
      proc fixtureCacheRows(): seq[Table[string, string]] =
        extensionRows(fixture.socketPath, "repro_run_cache",
          RunCacheColumns).filterIt(it["compatibility_key"] in expectedHits)
      let cacheRows = waitFor(fixtureCacheRows, expectedHits.len)

      # NO EXECUTION ROWS for the fixture's actions: the second build ran
      # none of them, so no action row beyond the first build's exists.
      let after = fixtureActionRows()
      check after.len == ActionIds.len
      for row in after:
        checkpoint "action " & row["action_id"] & " " &
          row["cache_outcome"] & ": " & row["cache_miss_reason"]
        check row["__execution_id"] in firstExecutions

      # One run, the second: the first build had no hits. And that run has
      # no execution of the fixture's: no fixture row names it.
      let cacheRuns = cacheRows.mapIt(it["run_id"]).toHashSet
      check cacheRuns.len == 1
      var fixtureExecutionRuns = initHashSet[string]()
      for row in exportRows(fixture.socketPath):
        if row["execution_id"].getStr in firstExecutions:
          fixtureExecutionRuns.incl(row["run_id"].getStr)
      check fixtureExecutionRuns.len >= 1
      check (fixtureExecutionRuns * cacheRuns).len == 0
      # One row per compatibility key of the first build's actions.
      check cacheRows.len == expectedHits.len
      var indexes = initHashSet[string]()
      var totalHits = 0
      for row in cacheRows:
        let key = row["compatibility_key"]
        checkpoint "key " & key
        check parseInt(row["hits"]) == expectedHits.getOrDefault(key)
        check parseBiggestInt(row["restored_bytes"]) ==
          expectedBytes.getOrDefault(key)
        totalHits += parseInt(row["hits"])
        indexes.incl(row["row_index"])
      check totalHits == ActionIds.len
      check indexes.len == cacheRows.len
