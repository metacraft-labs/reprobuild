## Named-Targets M2 verification: end-to-end build of a single named
## target via the existing local-build-engine fixture pattern. Asserts
## that the binary lands at the expected path AND the action-cache key
## matches the path-selector equivalent — i.e. the same edge is reached
## regardless of whether the CLI received an implicit name or the
## ``<path>#<action>`` fragment form.
##
## The fixture project defines a single typed-tool wrapper with an
## ``outputs output`` statement, so the engine's M1 wiring computes
## ``targetNames == @["app"]`` for an edge producing ``build/app``.
## The resolver in ``runBuildCommand`` should pick the edge up by the
## bare name ``app`` and route it through the same action-id path that
## ``<projectRoot>#build-app`` follows.

import std/[os, osproc, strutils, tempfiles, unittest]

import repro_test_support

proc pathExists(path: string): bool =
  try:
    discard getFileInfo(path, followSymlink = false)
    true
  except OSError:
    false

proc ensureRunQuotaDaemon(repoRoot: string): tuple[process: owned(Process);
    socket: string] =
  let daemonBin = requireRunQuotaDaemonBin(repoRoot)
  let socketPath = runquotaSocketEndpoint(
    "repro-m2-named-rq-" & $getCurrentProcessId())
  if fileExists(socketPath):
    removeFile(socketPath)
  let daemon = startProcess(daemonBin, args = [
    "--socket", socketPath,
    "--cpu-milli", "16000",
    "--memory-bytes", "17179869184",
    # Test daemon: keep it out of the host-wide observation store, which
    # it would otherwise open (and write) before it binds its socket.
    "--no-write-stats"
  ], options = {poUsePath})
  putEnv("RUNQUOTA_SOCKET", socketPath)
  for _ in 0 ..< 200:
    if pathExists(socketPath):
      return (process: daemon, socket: socketPath)
    sleep(25)
  daemon.terminate()
  raise newException(OSError, "runquotad socket did not appear")

proc reproBinary(repoRoot: string): string =
  ## Test-Fixtures-In-Build-Graph M1: ``repro`` is a build-graph artifact
  ## (``reprobuild.apps.repro`` → ``build/bin/repro``, built by
  ## ``just bootstrap`` / the apps collection before tests run). Assert it
  ## exists and drive it instead of recompiling ``apps/repro/repro.nim`` at
  ## test runtime.
  requireBinary(repoRoot / "build" / "bin" / addFileExt("repro", ExeExt),
    "reprobuild.apps.repro")

proc writeExecutable(path, content: string) =
  createDir(path.splitPath.head)
  writeFile(path, content)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec,
    fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})

proc writeM2Tool(binDir: string) =
  ## Tiny shell-based tool that copies the input file to the output and
  ## stamps a marker so we can assert exactly which edges fired.
  writeExecutable(binDir / "m2-tool",
    "#!/bin/sh\n" &
    "set -eu\n" &
    "if [ \"${1:-}\" = \"--version\" ]; then echo 'm2-tool 1.0.0'; exit 0; fi\n" &
    "input= output= marker=\n" &
    "while [ \"$#\" -gt 0 ]; do\n" &
    "  case \"$1\" in\n" &
    "    --input) input=$2; shift 2 ;;\n" &
    "    --output) output=$2; shift 2 ;;\n" &
    "    --marker) marker=$2; shift 2 ;;\n" &
    "    *) echo \"unknown arg $1\" >&2; exit 64 ;;\n" &
    "  esac\n" &
    "done\n" &
    "mkdir -p \"$(dirname \"$output\")\" \"$(dirname \"$marker\")\"\n" &
    "cp \"$input\" \"$output\"\n" &
    "printf '%s\\n' \"$output\" >> \"$marker\"\n")

proc writeM2ToolPackage(projectRoot: string) =
  ## The typed-tool wrapper both fixture projects below import. Its
  ## ``outputs output`` statement is what makes the engine record the
  ## basename of the call's ``--output`` value as the edge's implicit
  ## name.
  createDir(projectRoot / "reprobuild" / "packages")
  writeFile(projectRoot / "reprobuild" / "packages" / "m2_tool.nim",
    "import repro_project_dsl\n\n" &
    "defineCliInterface m2Tool, \"m2-tool\":\n" &
    "  call:\n" &
    "    flag input is string, alias = \"--input\",\n" &
    "      role = input, required = true\n" &
    "    flag output is string, alias = \"--output\",\n" &
    "      role = output, required = true\n" &
    "    flag marker is string, alias = \"--marker\", required = true\n" &
    "    outputs output\n")

proc writeNamedTargetProject(path: string) =
  ## The project defines a typed-tool wrapper carrying an
  ## ``outputs output`` statement so the engine records the basename of
  ## the call's ``--output`` value as the edge's implicit name. The
  ## ``build:`` body fires one call producing ``build/app``, whose
  ## implicit name becomes ``app``.
  let projectRoot = path.splitPath.head
  writeM2ToolPackage(projectRoot)
  writeFile(path,
    "import repro_project_dsl\n\n" &
    "package m2NamedPkg:\n" &
    "  usesImportPath \"reprobuild/packages\"\n" &
    "  uses:\n" &
    "    \"m2-tool >=1.0 <2.0\"\n\n" &
    "  build:\n" &
    "    let marker = \".repro/m2-runs.log\"\n" &
    "    m2Tool(actionId = \"build-app\",\n" &
    "      input = \"src/main.txt\",\n" &
    "      output = \"build/app\",\n" &
    "      marker = marker)\n")

proc writeDualNameProject(path: string) =
  ## A single edge carrying BOTH a plain ``target`` rename and an
  ## ``aggregate`` that names it — the shape CodeTracer's recipe has
  ## (`target("ct-binary", ct)` beside `aggregate("ct", actions = @[ct],
  ## targets = ctStartupAssets)`) whenever the aggregate's other members
  ## are conditional and turn out absent.
  ##
  ## The graph linker used to REFUSE this outright:
  ##
  ##   repro build: error: action build-app has multiple direct target
  ##   aliases: app-binary and app-all
  ##
  ## and refused it at LOAD time, so no selector at all could be built in
  ## a project that contained the pair.
  let projectRoot = path.splitPath.head
  writeM2ToolPackage(projectRoot)
  writeFile(path,
    "import repro_project_dsl\n\n" &
    "package m2DualNamePkg:\n" &
    "  usesImportPath \"reprobuild/packages\"\n" &
    "  uses:\n" &
    "    \"m2-tool >=1.0 <2.0\"\n\n" &
    "  build:\n" &
    "    let marker = \".repro/m2-runs.log\"\n" &
    "    let app = m2Tool(actionId = \"build-app\",\n" &
    "      input = \"src/main.txt\",\n" &
    "      output = \"build/app\",\n" &
    "      marker = marker)\n" &
    "    target(\"app-binary\", app)\n" &
    "    aggregate(\"app-all\", actions = @[app])\n")

proc valueAfter(output, prefix: string): string =
  for line in output.splitLines:
    if line.startsWith(prefix):
      return line[prefix.len .. ^1].strip()
  ""

proc nonEmptyLines(path: string): seq[string] =
  if not fileExists(path):
    return @[]
  for line in readFile(path).splitLines:
    let stripped = line.strip()
    if stripped.len > 0:
      result.add(stripped)

proc runBuild(reproBin, repoRoot, pathValue: string;
              cwd: string;
              extraArgs: openArray[string]): string =
  ## Run ``repro build <args>`` from ``cwd`` and return the merged
  ## stdout/stderr. Asserts success so the test fails fast on any
  ## non-zero exit code.
  ##
  ## Pin ``--daemon=off`` so the test exercises the build engine in
  ## direct mode without coupling to whichever user-daemon happens to
  ## be running on the host. The default ``--daemon=auto`` either
  ## reuses a pre-existing ``repro-daemon`` (whose forwarded env may
  ## carry stale PATH entries from a previous unrelated test) or
  ## launches a new daemon that subsequent tests inherit. Either
  ## coupling produces hangs / spurious cache misses that are not
  ## bugs in the Named-Targets M2 resolver this test guards. Mirrors
  ## the pin applied in ``t_e2e_m51_dsl_stdlib_file_ops.nim``
  ## (commit 091cba4) and ``t_e2e_local_reprobuild_project_build.nim``
  ## (commit 448b887).
  var args = @[reproBin, "build"]
  for a in extraArgs:
    args.add(a)
  args.add("--daemon=off")
  args.add("--tool-provisioning=path")
  args.add("--log=actions")
  let entries = @[("PATH", pathValue)]
  requireSuccess(shellCommand(args, entries), cwd)

suite "t_e2e_repro_build_named_target":

  test "t_e2e_repro_build_named_target":
    let repoRoot = getCurrentDir()
    let tempRoot = createTempDir("repro-m2-named-target", "")
    defer: removeDir(tempRoot)

    var daemon = ensureRunQuotaDaemon(repoRoot)
    defer:
      daemon.process.terminate()
      discard daemon.process.waitForExit()
      daemon.process.close()
      if pathExists(daemon.socket):
        removeFile(daemon.socket)

    let reproBin = reproBinary(repoRoot)

    let binDir = tempRoot / "bin"
    writeM2Tool(binDir)
    let pathValue = binDir & $PathSep & getEnv("PATH")

    # Single project directory exercises both selector forms so the
    # action-cache key parity check below is an apples-to-apples
    # comparison: any reused cache entry must have been deposited by
    # the previous run against the SAME on-disk cache scope.
    #
    # The SAME spelling, too. A process edge that is not relocatable keys
    # its cwd's path and its argv in its weak fingerprint, and the engine
    # does not resolve symlinks in a path it is given. The second run below
    # reaches the project through its working directory, which the OS
    # reports resolved: on macOS ``createTempDir`` returns
    # ``/var/folders/...`` and ``getcwd`` ``/private/var/...``. Handing the
    # first run the unresolved spelling compared two spellings rather than
    # two selector forms, and the name-form run missed on macOS for that
    # reason alone. Off macOS, setting ``TMPDIR`` to a symlinked directory
    # reproduces that mismatch if this line goes back to ``tempRoot``.
    let projectRoot = expandFilename(tempRoot) / "project"
    createDir(projectRoot / "src")
    writeFile(projectRoot / "src" / "main.txt", "main v1\n")
    writeNamedTargetProject(projectRoot / "reprobuild.nim")

    # First run: build via path/fragment selector — the legacy form
    # already supported by ``parseBuildTarget``. This populates the
    # action cache with the ``build-app`` edge's entry under whatever
    # cache key the engine derived.
    let pathRun = runBuild(reproBin, repoRoot, pathValue, repoRoot,
      [projectRoot & "#build-app"])
    check pathRun.contains("selectedTarget: build-app")
    check pathRun.contains("scheduler: actions=1")
    check pathRun.contains(
      "action: build-app status=asSucceeded launched=true")
    check fileExists(projectRoot / "build" / "app")
    check nonEmptyLines(projectRoot / ".repro" / "m2-runs.log").len == 1

    # Second run: invoke the SAME edge by its IMPLICIT NAME (``app``)
    # via ``cd <projectRoot> && repro build app``. The M2 resolver must
    # route the bare name through the M1 target-export table to the
    # same ``build-app`` action. Because the cache was populated by the
    # path-form run above, this run must be a cache HIT — proving that
    # the action-cache key derived from the name-selector path is
    # identical to the one derived from the path/fragment selector.
    let nameRun = runBuild(reproBin, repoRoot, pathValue, projectRoot,
      ["app"])
    # ``selectedTarget`` echoes the user-facing selector
    # (``parseBuildTarget`` stashed ``app`` as the fragment) — the
    # resolver translates it to ``build-app`` only inside
    # ``lowerProviderSnapshot``. The cache-parity check below is the
    # authoritative same-edge assertion.
    check nameRun.contains("selectedTarget: app") or
      nameRun.contains("selectedTarget: build-app")
    check nameRun.contains("scheduler: actions=1")
    # asUpToDate or asCacheHit leaves launched=false. EITHER cache
    # effective status proves the previous (path-selector) run's cache
    # entry was reused — i.e. the action-cache key matched.
    check nameRun.contains(
      "action: build-app status=asCacheHit launched=false") or
      nameRun.contains(
      "action: build-app status=asUpToDate launched=false")
    check fileExists(projectRoot / "build" / "app")
    # Marker still has exactly one line — the tool was not relaunched
    # by the name-selector run.
    check nonEmptyLines(projectRoot / ".repro" / "m2-runs.log").len == 1

  test "one edge carries a target rename and an aggregate naming it":
    ## An edge may have more than one public name. `Named-Targets.
    ## milestones.org` §M1 constrains only the other direction ("an edge
    ## with multiple `targetNames` produces one entry per name, all
    ## pointing at the same edge ... the collision within one edge is
    ## allowed; the duplicate name still resolves to a single edge so
    ## selection is unambiguous"), and the graph linker's refusal of the
    ## pair had no spec behind it.
    ##
    ## What the refusal WAS protecting is real and is asserted below: the
    ## chosen name is mixed into the action's weak fingerprint, so it has
    ## to be single-valued. Two names must therefore resolve to ONE public
    ## id and ONE cache key, and not a key that depends on which name the
    ## caller happened to type.
    let repoRoot = getCurrentDir()
    let tempRoot = createTempDir("repro-dual-name-target", "")
    defer: removeDir(tempRoot)

    var daemon = ensureRunQuotaDaemon(repoRoot)
    defer:
      daemon.process.terminate()
      discard daemon.process.waitForExit()
      daemon.process.close()
      if pathExists(daemon.socket):
        removeFile(daemon.socket)

    let reproBin = reproBinary(repoRoot)

    let binDir = tempRoot / "bin"
    writeM2Tool(binDir)
    let pathValue = binDir & $PathSep & getEnv("PATH")

    let projectRoot = tempRoot / "project"
    createDir(projectRoot / "src")
    writeFile(projectRoot / "src" / "main.txt", "main v1\n")
    writeDualNameProject(projectRoot / "reprobuild.nim")

    # Select through the AGGREGATE. The aggregate resolves — it is a
    # selector — but it does not rename the edge: `target` is the call
    # that renames ("rename an edge whose implicit name collides with
    # something more useful", Package-Model.md §"Explicit Names and
    # Aggregates"), while an aggregate is "primarily a selection and
    # grouping construct" (Glossary.md). A set of one is still a set.
    let aggregateRun = runBuild(reproBin, repoRoot, pathValue, repoRoot,
      [projectRoot & "#app-all"])
    check aggregateRun.contains("selectedTarget: app-all")
    check aggregateRun.contains("scheduler: actions=1")
    check aggregateRun.contains(
      "action: app-binary status=asSucceeded launched=true")
    check not aggregateRun.contains("action: app-all status=")
    check fileExists(projectRoot / "build" / "app")
    check nonEmptyLines(projectRoot / ".repro" / "m2-runs.log").len == 1

    # Select the SAME edge through the rename. A cache-effective result
    # here is the single-valued-key assertion: had the two selectors
    # produced different public ids, the weak fingerprints would differ
    # and this run would be a miss that relaunched the tool and appended
    # a second marker line.
    let renameRun = runBuild(reproBin, repoRoot, pathValue, repoRoot,
      [projectRoot & "#app-binary"])
    check renameRun.contains("scheduler: actions=1")
    check renameRun.contains(
      "action: app-binary status=asCacheHit launched=false") or
      renameRun.contains(
      "action: app-binary status=asUpToDate launched=false")
    check nonEmptyLines(projectRoot / ".repro" / "m2-runs.log").len == 1
