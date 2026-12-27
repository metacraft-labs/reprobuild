## The pre-push gate's recipe compiles reserve 1 GiB each, so RunQuota holds
## them while the host's available memory cannot cover one. An action whose
## memory use is not yet measured must reserve conservatively, and a
## reservation at or above RunQuota's memory-heavy threshold is admitted only
## while the host's available memory covers it plus a floor.
##
## THE DEFECT. `repro check --mode=pre-push` derives the pushed repo's
## dependency set by compiling its recipe and every sibling recipe the
## recipe reaches: an interface extraction (`repro interface extract edge`)
## and a provider compile (`repro provider compile edge@<project>`) per
## recipe, each
## a Nim compile that peaks at 0.5-1.0 GiB. Both took a RunQuota lease but
## declared no memory, so the client sent its 128 MiB default. RunQuota
## consults the host's available memory only for a request at or above the
## memory-heavy threshold (default 512 MiB), so no host memory figure ever
## held a recipe compile, and a gate over a closure of 80+ repos ran a host
## out of memory twice in one day.
##
## THE PROPERTY. Each recipe compile reserves 1 GiB, so on a host whose
## available memory does not cover 1 GiB plus the floor (default 2 GiB) the
## gate's first recipe compile waits in RunQuota's queue with "waiting on
## host memory", and the gate does not finish; once memory frees up, the
## compile is granted and the same gate completes and passes. The interface
## extraction states an expected peak beside its reservation, and its lease
## is that size. Each
## provider compile's lease names its project (`...@app`, `...@lib-b`), so
## RunQuota learns each project's compile peak on its own.
##
## WHAT THIS RUNS (built `./build/bin/repro`, black-box). A manifest
## workspace whose pushed repo `app` has a `repro.nim` that `uses:` the
## sibling `lib-b`, which has a recipe of its own; app's committed lock is
## current (written by `repro lock refresh`, as the passing case of
## `t_pre_push_dependency_closure_comes_from_repro_nim` does). The gate runs
## against a real `runquotad` on a private endpoint, with a fresh action
## cache and a fresh estimate store, and with both recipes carrying a
## per-run comment, so neither recipe compile can be served from any cache
## and no learned estimate can stand in for the declared reservation.
##
## THE ONE STAND-IN: the daemon reads the host's memory figures from a
## scratch directory laid out as `/proc` (`RUNQUOTA_PROC_ROOT`, honoured
## only under `RUNQUOTA_ENDPOINT_SCOPE=private`) instead of this host's
## `/proc`. Justified because the property is about the host's available
## memory: the case needs it to be an exact figure that is short of one
## compile plus the floor, and then to change on cue while the gate waits,
## and the real `/proc/meminfo` of a shared machine is neither (making it
## short for real would starve the host this test runs on). The file is in
## the kernel's format (proc_meminfo(5)), and the daemon, its sampler, the
## gate, the engine and the compiles are the shipped ones: only the root the
## sampler reads is replaced, as in runquota's own
## `tests/integration/t_host_memory_fit_admission.nim`. The figures keep the
## host below the warning level (69% in use), so only the fit rule
## (available >= request + floor) can hold a request.
##
## FALSIFYING MUTATION: dropping the reservation from the recipe-compile
## edges (`RecipeCompileMemoryReservationBytes`) sends 128 MiB again. The
## extraction is still held, by the peak it states; the provider compiles'
## leases, which state none, are then below 1 GiB and the case fails on them.
##
## Linux only: the stand-in is a Linux `/proc` layout. On macOS the daemon
## samples the real host, whose free memory no test controls.

import std/[json, os, osproc, strtabs, strutils, tempfiles, times, unittest]

import repro_interface_artifacts
import repro_interface_artifacts/provider_compile_stats_id
import repro_runquota
import repro_test_support
import repro_test_support/[process_fixtures, recipe_dependencies]
import repro_test_support/reasoned_skip
import runquota_client

const
  KiB = 1024'u64
  GiB = 1024'u64 * 1024'u64 * 1024'u64
  InterfaceExtractStatsId = "repro interface extract edge"
  ProviderCompileStatsIds = [ProviderCompileStatsIdBase & "@app",
    ProviderCompileStatsIdBase & "@lib-b"]
    ## One per project: the provider compile's id names the recipe's
    ## directory.
  ShortAvailable = 5'u64 * GiB div 2
    ## 2.5 GiB: short of a 1 GiB compile plus the 2 GiB floor.
  PlentyAvailable = 7'u64 * GiB
  HostTotal = 8'u64 * GiB
    ## 2.5 GiB available of 8 GiB is 69% in use, below the default warning
    ## level (90%): the hold can only be the fit rule's.

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

proc writeMeminfo(procRoot: string; total, available: uint64) =
  ## proc_meminfo(5): figures in kibibytes, written `kB`. Replaced by a
  ## rename, so the daemon never reads half a file.
  let tmp = procRoot / "meminfo.tmp"
  writeFile(tmp, "MemTotal:       " & $(total div KiB) & " kB\n" &
    "MemFree:        " & $(available div (2'u64 * KiB)) & " kB\n" &
    "MemAvailable:   " & $(available div KiB) & " kB\n" &
    "Buffers:          10240 kB\n" &
    "Cached:          204800 kB\n")
  moveFile(tmp, procRoot / "meminfo")

proc startDaemon(root, procRoot: string): Process =
  ## A private `runquotad` on an endpoint this test owns, sampling host
  ## memory from `procRoot`. Its budgets are far above anything the gate
  ## asks for, so the ledger never holds a request: every hold is the
  ## memory-fit rule's. A fresh estimate store, so no learned figure from
  ## this host raises (or stands in for) a compile's reservation.
  let socket = runquotaSocketEndpoint("repro-gate-memfit-" &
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
  env["RUNQUOTA_PROC_ROOT"] = procRoot
  result = startProcess(requireRunQuotaDaemonBin(repoRoot()), args = [
    "--socket", socket, "--host-config", root / "runquotad.toml",
    "--host-identity-file", root / "host-id",
    "--estimate-db", root / "estimates.sqlite3",
    "--ambient-sample-interval-millis", "0", "--no-write-stats",
    "--memory-bytes", $(256'u64 * GiB), "--cpu-milli", "64000"],
    env = env, options = {poUsePath, poParentStreams})
  when defined(posix):
    terminateAtProcessExit(processID(result))
  for _ in 0 ..< 600:
    if isRunQuotaDaemonReachable():
      return
    sleep(50)
  raise newException(OSError, "runquotad did not become reachable")

type Fixture = object
  scratch, ws, reproBin, gitBin: string

proc requireGit(fx: Fixture; repo: string; args: varargs[string]): string =
  var argv = @[fx.gitBin, "-C", fx.ws / repo]
  for a in args: argv.add(a)
  let res = runShell(shellCommand(argv))
  if res.code != 0:
    raise newException(OSError, "git -C " & repo & " " & args.join(" ") &
      " failed:\n" & res.output)
  res.output.strip()

proc commitAndPublish(fx: Fixture; repo, message: string) =
  discard fx.requireGit(repo, "add", "-A")
  discard fx.requireGit(repo, "commit", "-q", "-m", message)
  discard fx.requireGit(repo, "push", "-q", "origin", "HEAD:main")

proc seedRepo(fx: Fixture; name, recipe: string): string =
  ## A clone of a fresh bare origin carrying ``recipe``, committed and
  ## published. Returns the origin's file URL.
  let origin = fx.scratch / ("origin-" & name & ".git")
  discard runShell(shellCommand(@[fx.gitBin, "init", "-q", "--bare", "-b",
    "main", origin]))
  discard runShell(shellCommand(@[fx.gitBin, "clone", "-q", fileUrl(origin),
    fx.ws / name]))
  discard fx.requireGit(name, "config", "user.email", "tester@example.invalid")
  discard fx.requireGit(name, "config", "user.name", "Gate Tester")
  discard fx.requireGit(name, "config", "commit.gpgsign", "false")
  discard fx.requireGit(name, "symbolic-ref", "HEAD", "refs/heads/main")
  writeFile(fx.ws / name / "repro.nim", recipe)
  writeFile(fx.ws / name / ".gitignore", ".repro/\n")
  fx.commitAndPublish(name, "seed " & name)
  fileUrl(origin)

proc buildFixture(scratch: string): Fixture =
  ## app uses lib-b; both are members of project `app`; app's committed lock
  ## is current. The refresh writes through an action cache of its own, and
  ## the recipes' `.repro/` trees are removed afterwards, so the gate starts
  ## with nothing compiled.
  result.gitBin = findExe("git")
  result.reproBin = requireBinary(repoRoot() / "build" / "bin" /
    addFileExt("repro", ExeExt), "reprobuild.apps.repro")
  result.scratch = scratch
  result.ws = scratch / "workspace"
  createDir(result.ws / "projects")
  createDir(result.ws / "repos")
  createDir(result.ws / ".repro")
  writeFile(result.ws / ".repro" / "workspace-state.toml",
    "schema = \"reprobuild.workspace.state.v1\"\n\n[workspace]\n" &
    "project = \"app\"\nbranch = \"main\"\n")
  # A comment unique to this run: the recipes' bytes key their compiles, so
  # no cache this host or a remote holds can serve them.
  let nonce = "\n# fixture run " & $getCurrentProcessId() & "-" &
    $epochTime() & "\n"
  let appUrl = result.seedRepo("app",
    dependencyRecipe("app", ["lib-b"], library = false) & nonce)
  let libBUrl = result.seedRepo("lib-b", dependencyRecipe("lib-b", []) & nonce)
  writeFile(result.ws / "projects" / "app.toml",
    "schema = \"reprobuild.workspace.project.v1\"\n\n[project]\n" &
    "name = \"app\"\n\n[[remote]]\nname = \"app-origin\"\nfetch = \"" &
    appUrl & "\"\n\n[[remote]]\nname = \"lib-b-origin\"\nfetch = \"" &
    libBUrl & "\"\n\nincludes = [\n  \"repos/app.toml\",\n" &
    "  \"repos/lib-b.toml\",\n]\n")
  for name in ["app", "lib-b"]:
    writeFile(result.ws / "repos" / (name & ".toml"),
      "schema = \"reprobuild.workspace.repo.v2\"\n\n[repo]\n" &
      "name = \"" & name & "\"\npath = \"" & name & "\"\n" &
      "remote = \"" & name & "-origin\"\nmainline = \"main\"\n")
  let refresh = runShell(shellCommand(@[result.reproBin, "lock", "refresh"], [
    ("REPROBUILD_NO_RUNQUOTA", "1"),
    ("REPROBUILD_ACTION_CACHE_ROOT", scratch / "refresh-cache"),
    ("REPROBUILD_STORE_ROOT", scratch / "store"),
    ("REPRO_STORE_ROOT", scratch / "store")]), cwd = result.ws / "app")
  if refresh.code != 0:
    raise newException(OSError, "repro lock refresh exited " &
      $refresh.code & ":\n" & refresh.output)
  if "lib-b" notin readFile(result.ws / "app" / "repro.lock"):
    raise newException(OSError, "the refreshed lock does not pin lib-b")
  result.commitAndPublish("app", "pin lib-b")
  for name in ["app", "lib-b"]:
    removeDir(result.ws / name / ".repro")

proc startGate(fx: Fixture; outputPath: string): Process =
  ## `repro check --mode=pre-push` for app's HEAD, in the background, its
  ## output to ``outputPath``. Under the test's daemon: the suite runner's
  ## `REPROBUILD_NO_RUNQUOTA` is removed, and `RUNQUOTA_SOCKET` names the
  ## daemon (an inherited socket that answers is adopted as it is).
  let refsFile = fx.scratch / "pushed-refs.txt"
  writeFile(refsFile, "refs/heads/main " & fx.requireGit("app", "rev-parse",
    "HEAD") & " refs/heads/main " & repeat('0', 40) & "\n")
  let argv = @[fx.reproBin, "check", "--mode=pre-push",
    "--workspace-root=" & fx.ws, "--current-repo=" & fx.ws / "app",
    "--pushed-refs=" & refsFile, "--json"]
  let env = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    if key != "REPROBUILD_NO_RUNQUOTA":
      env[key] = value
  env["REPROBUILD_ACTION_CACHE_ROOT"] = fx.scratch / "gate-cache"
  env["REPROBUILD_STORE_ROOT"] = fx.scratch / "store"
  env["REPRO_STORE_ROOT"] = fx.scratch / "store"
  env["REPRO_DAEMON"] = "off"
  startProcess("/bin/sh", args = ["-c", "exec " & quoteShellCommand(argv) &
    " > " & quoteShell(outputPath) & " 2>&1"], env = env,
    workingDir = fx.ws / "app", options = {})

proc compileLeases(): seq[JsonNode] =
  ## The daemon's leases (queued ones included) of the two recipe-compile
  ## edges. A provider compile is recognised by its id's shared part, so a
  ## lease under an unexpected project name is still seen, and reported.
  var client = connectDefault()
  defer: client.close()
  for lease in parseJson(client.inspectionJson("leases"))["leases"]:
    let id = lease["command_stats_id"].getStr()
    if id == InterfaceExtractStatsId or
        id.startsWith(ProviderCompileStatsIdBase):
      result.add(lease)

proc isProviderCompile(lease: JsonNode): bool =
  lease["command_stats_id"].getStr().startsWith(ProviderCompileStatsIdBase)

proc heldOnHostMemory(lease: JsonNode): bool =
  lease["state"].getStr() == "queued" and
    lease["diagnostic"]["message"].getStr() == "waiting on host memory" and
    uint64(lease["resources"]["memory_bytes"].getBiggestInt()) >= GiB

proc describe(lease: JsonNode): string =
  lease["label"].getStr() & " [" & lease["command_stats_id"].getStr() &
    "] state=" & lease["state"].getStr() & " memory_bytes=" &
    $lease["resources"]["memory_bytes"].getBiggestInt() & " diagnostic=" &
    lease["diagnostic"]["message"].getStr()

proc readOutput(path: string): string =
  try: readFile(path) except IOError, OSError: ""

when defined(linux):
  suite "the pre-push gate's recipe compiles wait for host memory":
    test "t_a_recipe_compile_is_held_while_host_memory_is_short":
      if findExe("git").len == 0:
        skip("git not on PATH; this case builds a workspace of git repositories")
      else:
        let scratch = createTempDir("repro-gate-memfit-", "")
        releaseDirAtProcessExit(scratch)
        defer: removeDir(scratch)
        let saved = @["RUNQUOTA_SOCKET", "RUNQUOTA_ENDPOINT_SCOPE"]
        var prior: seq[(string, string)]
        for name in saved:
          if existsEnv(name): prior.add((name, getEnv(name)))
        defer:
          for name in saved: delEnv(name)
          for (name, value) in prior: putEnv(name, value)
        let fx = buildFixture(scratch)
        let procRoot = scratch / "proc"
        createDir(procRoot)
        writeMeminfo(procRoot, HostTotal, ShortAvailable)
        var daemon = startDaemon(scratch, procRoot)
        defer:
          daemon.terminate()
          discard daemon.waitForExit(5000)
          daemon.close()

        let outputPath = scratch / "gate-output.txt"
        var gate = startGate(fx, outputPath)
        defer:
          if gate.running:
            gate.terminate()
            discard gate.waitForExit(10_000)
          gate.close()

        # Until a recipe compile is held, one runs, or the gate ends. While
        # memory is short NO recipe compile may run: the gate's first one,
        # requested before any compile has finished and so before the daemon
        # has learned anything about either edge, is the one the reservation
        # must hold. (Later compiles of an edge can be held without the fix
        # too, once the daemon has learned a peak above the memory-heavy
        # threshold from the first; that is the learned estimate working,
        # not the reservation.) Bounded at ten minutes: the first compile is
        # requested after the gate's git and manifest stages, which take
        # seconds, not minutes.
        var held: JsonNode = nil
        var seen, ungated: seq[string]
        let deadline = epochTime() + 600.0
        while held.isNil and ungated.len == 0 and gate.running and
            epochTime() < deadline:
          for lease in compileLeases():
            let line = describe(lease)
            if line notin seen: seen.add(line)
            if lease["state"].getStr() in ["granted", "starting", "running",
                "finished"]:
              ungated.add(line)
            elif lease.heldOnHostMemory and held.isNil:
              held = lease
          if held.isNil and ungated.len == 0: sleep(200)
        checkpoint "recipe-compile leases seen while memory was short:\n  " &
          seen.join("\n  ")
        let gateRunning = gate.running
        if not gateRunning:
          checkpoint "gate exited " & $gate.peekExitCode() &
            " while memory was short:\n" & readOutput(outputPath)
        checkpoint "recipe compiles granted while memory was short:\n  " &
          ungated.join("\n  ")
        check ungated.len == 0
        require not held.isNil
        check gateRunning
        # The gate's first compile is an interface extraction, which states
        # its expected peak: the lease is that size, not the 1 GiB
        # reservation's.
        check held["command_stats_id"].getStr() == InterfaceExtractStatsId
        check uint64(held["resources"]["memory_bytes"].getBiggestInt()) ==
          InterfaceExtractExpectedMemoryBytes
        # The hold persists while nothing changes: the compile is still
        # queued over several admission passes and the gate still waits.
        for _ in 0 ..< 5:
          sleep(400)
          var stillHeld = false
          for lease in compileLeases():
            if lease["id"].getInt() == held["id"].getInt():
              stillHeld = lease.heldOnHostMemory
          check stillHeld
          check gate.running

        # Memory frees up outside RunQuota: the compile is granted at the
        # next admission pass and the gate completes, and passes.
        writeMeminfo(procRoot, HostTotal, PlentyAvailable)
        # While the gate finishes, collect the provider compiles' ids: one
        # per project, each naming its recipe's directory.
        var providerIds, underReserved: seq[string]
        let finishBy = epochTime() + 30.0 * 60.0
        while gate.running and epochTime() < finishBy:
          for lease in compileLeases():
            if lease.isProviderCompile:
              let id = lease["command_stats_id"].getStr()
              if id notin providerIds: providerIds.add(id)
              # A queued or running provider compile holds its reservation.
              if lease["state"].getStr() in ["queued", "running"] and
                  uint64(lease["resources"]["memory_bytes"].getBiggestInt()) <
                  GiB and describe(lease) notin underReserved:
                underReserved.add(describe(lease))
          sleep(200)
        let code = gate.waitForExit(10_000)
        checkpoint "provider-compile ids seen: " & providerIds.join(", ")
        require providerIds.len > 0
        checkpoint "provider compiles below 1 GiB: " & underReserved.join("; ")
        check underReserved.len == 0
        for id in providerIds:
          check id in ProviderCompileStatsIds
        let output = readOutput(outputPath)
        checkpoint "gate exited " & $code & ":\n" & output
        check code == 0
        let start = output.find('{')
        require start >= 0
        let report = parseJson(output[start .. ^1])
        check report{"failures"}.isNil or report["failures"].len == 0
else:
  suite "the pre-push gate's recipe compiles wait for host memory":
    test "t_a_recipe_compile_is_held_while_host_memory_is_short":
      # The stand-in is a Linux `/proc` layout; elsewhere the daemon samples
      # the real host, whose free memory no test controls.
      skip("the host-memory stand-in is a Linux /proc layout; Linux hosts only")
