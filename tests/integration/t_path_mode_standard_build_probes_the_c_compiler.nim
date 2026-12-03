## A path-mode build of a C recipe refuses a `gcc` on PATH that cannot
## compile the C conventions' command line, before any action runs.
##
## The defect: `--tool-provisioning=path` built `examples/hello-world-c`
## (a bare `uses: "gcc"`, no version range) with the first `gcc` on PATH.
## On a Windows host whose PATH lists Free Pascal's bundled gcc 2.95 first,
## the compile action failed with gcc's own
##   gcc: cannot specify -o with -c or -S and multiple compilations
## and nothing said which `gcc` had run. gcc 2.95 reads the conventions'
## `-MD` as its old no-argument form and the `-MF` operand as a second
## input. A path-mode build of a convention project resolves no tool
## identities (its actions run the caller's PATH), so the compiler driver
## is now checked on that route too, and the build is refused with the
## driver's path, its version and its own error.
##
## This drives the real `repro` binary on a copy of the real example. The
## only stand-ins are the two `gcc` scripts put first on PATH, and both run
## this host's real C compiler, so the probe compiles real headers:
##   * the FPC-style one answers `--version` with `2.95` and fails the
##     `-MD -MF <file>` command line the way gcc 2.95 does. Without `-MF` it
##     compiles, so what refuses it is the conventions' command line, as on
##     the host in the issue. gcc 2.95 itself cannot be run on this host, so
##     only its handling of those flags is imitated;
##   * the control answers `--version` like a current gcc and compiles
##     everything, so the same build succeeds with it.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, osproc, strtabs, strutils, tempfiles, unittest]
import repro_core/process_env
import repro_test_support/reasoned_skip

const RepoMarker = "repro.nim"

proc findRepoRoot(): string =
  var dir = currentSourcePath().parentDir
  while dir.len > 0:
    if fileExists(dir / RepoMarker) and fileExists(dir / "repro_tests.nim"):
      return dir
    let parent = dir.parentDir
    if parent == dir:
      break
    dir = parent
  raise newException(IOError,
    "cannot locate reprobuild repo root from " & currentSourcePath())

let repoRoot = findRepoRoot()
let reproBin = getEnv("REPROBUILD_REPRO",
  repoRoot / "build" / "bin" / addFileExt("repro", ExeExt))

proc hostCCompiler(): string =
  ## The real C compiler the fixture drivers delegate to.
  result = findExe("cc")
  if result.len == 0:
    result = findExe("gcc")

proc writeGcc(dir, versionOutput, realCc: string; fpcStyle: bool) =
  ## A `gcc` whose `--version` prints ``versionOutput`` and which compiles
  ## with ``realCc``. ``fpcStyle``: it fails `-MF` the way gcc 2.95 does.
  createDir(dir)
  var body = "#!/bin/sh\n" &
    "if [ \"$1\" = --version ]; then echo '" & versionOutput &
    "'; exit 0; fi\n"
  if fpcStyle:
    body.add("for arg in \"$@\"; do if [ \"$arg\" = -MF ]; then echo " &
      "'gcc: cannot specify -o with -c or -S and multiple compilations' " &
      ">&2; exit 1; fi; done\n")
  body.add("exec " & quoteShell(realCc) & " \"$@\"\n")
  let path = dir / "gcc"
  writeFile(path, body)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec,
    fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})

proc buildHello(project, gccDir: string): tuple[output: string; exitCode: int] =
  ## `repro build --tool-provisioning=path` in ``project`` with ``gccDir``
  ## first on PATH.
  let env = inheritedEnvTable()
  env["PATH"] = gccDir & $PathSep & getEnv("PATH")
  # The build must not adopt or start the user's shared RunQuota daemon.
  env["REPROBUILD_NO_RUNQUOTA"] = "1"
  let res = execCmdEx(quoteShellCommand([reproBin, "build", "--daemon=off",
    "--tool-provisioning=path"]), env = env, workingDir = project)
  checkpoint("repro build exit " & $res.exitCode & ":\n" & res.output)
  (output: res.output, exitCode: res.exitCode)

when defined(windows):
  suite "path-mode C build probes its gcc":
    test "POSIX only":
      skip("the fixture gcc drivers are POSIX shell scripts; the engine " &
        "check is the same code on Windows and is covered there by " &
        "libs/repro_tool_profiles/tests/t_uses_realization_version_range.nim")
else:
  suite "path-mode C build probes its gcc":
    setup:
      let root = createTempDir("repro-path-gcc-probe-", "")
      let realCc = hostCCompiler()
      let fpcBin = root / "fpc" / "bin"
      let currentBin = root / "current" / "bin"
      if realCc.len > 0:
        writeGcc(fpcBin, "2.95", realCc, fpcStyle = true)
        writeGcc(currentBin, "gcc (GCC) 13.2.0", realCc, fpcStyle = false)

    teardown:
      removeDir(root)

    test "gcc 2.95 first on PATH is refused by name before any action runs":
      require fileExists(reproBin)
      require realCc.len > 0
      let project = root / "hello"
      copyDir(repoRoot / "examples" / "hello-world-c", project)
      let res = buildHello(project, fpcBin)
      check res.exitCode != 0
      check (fpcBin / "gcc") in res.output              # which gcc
      check "version 2.95" in res.output                # its version
      check "-MD -MF" in res.output                     # what it was asked
      check "cannot specify -o with -c or -S" in res.output  # its own error
      check "ahead of it on PATH" in res.output         # the remedy
      # Refused before the graph ran: no compile action failed.
      check "action failed" notin res.output
      check not fileExists(project / ".repro" / "build" / "hello-world-c" /
        "obj" / "main.o")

    test "control: a usable gcc first on PATH builds the example":
      require fileExists(reproBin)
      require realCc.len > 0
      let project = root / "hello"
      copyDir(repoRoot / "examples" / "hello-world-c", project)
      let res = buildHello(project, currentBin)
      check res.exitCode == 0
      check "UnusableCCompilerOnPath" notin res.output
      check "cannot compile a trivial C file" notin res.output
