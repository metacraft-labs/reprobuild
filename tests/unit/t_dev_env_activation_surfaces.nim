## What `repro_dev_env_activation` promises its callers, asserted through the
## surfaces they use: the `--print-env` formats, the rendered shell fragments,
## the activated environment, command lookup on the activated `PATH`, shell
## lookup on the caller's `PATH`, and the three ways of starting something in
## the environment (run, exec, interactive shell).
##
## Where a fragment is POSIX shell, it is sourced by a real `sh` and the
## resulting variables are read back, so the check is what the user's shell
## ends up with, not the bytes the renderer chose. fish and PowerShell are not
## assumed installed; their fragments are checked against the shell's syntax.
##
## The processes these tests start are this test binary itself. When
## `REPRO_TEST_DEV_ENV_PROBE_OUT` is set it reports its working directory, the
## value of `REPRO_TEST_DEV_ENV_PROBE_VALUE` and its arguments to that file and
## exits with `REPRO_TEST_DEV_ENV_PROBE_EXIT`. Started with
## `--exec-activated-probe`, it calls `execActivatedCommand` itself, so a
## successful process replacement cannot end the test run.
import std/[os, osproc, strtabs, strutils, tables, unittest]
when defined(posix):
  import std/posix

import repro_dev_env_activation
import repro_dev_env_artifacts
import repro_platform
import repro_provider_runtime/types

const
  ProbeOut = "REPRO_TEST_DEV_ENV_PROBE_OUT"
  ProbeValue = "REPRO_TEST_DEV_ENV_PROBE_VALUE"
  ProbeExit = "REPRO_TEST_DEV_ENV_PROBE_EXIT"
  ArgSep = "\x1f"

if getEnv(ProbeOut).len > 0:
  writeFile(getEnv(ProbeOut), getCurrentDir() & "\n" & getEnv(ProbeValue) &
    "\n" & commandLineParams().join(ArgSep) & "\n")
  quit(parseInt(getEnv(ProbeExit, "0")))

proc setEnvOp(name, value: string): DevEnvShellOp =
  DevEnvShellOp(kind: deskSetEnv, name: name, value: value)

proc prependOp(name, value: string; separator = ""): DevEnvShellOp =
  DevEnvShellOp(kind: deskPrependPath, name: name, value: value,
    separator: separator)

proc appendOp(name, value: string; separator = ""): DevEnvShellOp =
  DevEnvShellOp(kind: deskAppendPath, name: name, value: value,
    separator: separator)

proc unsetOp(name: string): DevEnvShellOp =
  DevEnvShellOp(kind: deskUnsetEnv, name: name)

proc cwdOp(value: string): DevEnvShellOp =
  DevEnvShellOp(kind: deskSetWorkingDirectory, name: "PWD", value: value)

proc scratch(label: string): string =
  result = getTempDir() / ("repro-dev-env-activation-" &
    $getCurrentProcessId()) / label
  removeDir(result)
  createDir(result)

proc probeArtifact(projectRoot, outFile: string; value = "activated";
                   exitCode = 0; ops: seq[DevEnvShellOp] = @[]): DevEnvArtifact =
  result = DevEnvArtifact(projectRoot: projectRoot)
  result.shellOps = ops & @[setEnvOp(ProbeOut, outFile),
    setEnvOp(ProbeValue, value), setEnvOp(ProbeExit, $exitCode)]

type ProbeReport = object
  cwd, value: string
  args: seq[string]

proc readProbe(path: string): ProbeReport =
  let lines = readFile(path).split('\n')
  result.cwd = lines[0]
  result.value = lines[1]
  result.args = if lines[2].len == 0: @[] else: lines[2].split(ArgSep)

when defined(posix):
  proc linkProbe(dir, name: string): string =
    ## This test binary, reachable as ``dir/name``.
    createDir(dir)
    result = dir / name
    createSymlink(getAppFilename(), result)

  proc writeExecutable(path, body: string) =
    writeFile(path, body)
    setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

  proc sourcedValues(fragment: string; names: openArray[string];
                     setup = ""): seq[string] =
    ## Source ``fragment`` in a real ``sh``, then report each of ``names`` as
    ## an EXPORTED variable (``printenv`` sees only exported ones), or
    ## ``<unset>``, and the shell's working directory last.
    let dir = scratch("sh")
    let script = dir / "activate.sh"
    let report = dir / "report"
    writeFile(script, fragment)
    var body = setup & "\n. \"$1\" || exit 9\n: > \"$2\"\n"
    for name in names:
      body.add("printenv " & name & " >> \"$2\" || echo '<unset>' >> \"$2\"\n")
    body.add("pwd >> \"$2\"\n")
    let shell = startProcess("/bin/sh", args = @["-c", body, "sh", script,
      report], options = {poParentStreams})
    let code = shell.waitForExit()
    shell.close()
    doAssert code == 0, "sourcing failed with " & $code & ":\n" & fragment
    result = readFile(report).strip(leading = false).split('\n')

  template withCallerPath(path: string; body: untyped) =
    let savedPath = getEnv("PATH")
    putEnv("PATH", path)
    try:
      body
    finally:
      putEnv("PATH", savedPath)

  template inDirectory(dir: string; body: untyped) =
    let savedDirectory = getCurrentDir()
    setCurrentDir(dir)
    try:
      body
    finally:
      setCurrentDir(savedDirectory)

  # The child side of the exec tests. It replaces itself with the probe; if
  # replacement fails it reports the error and exits 3.
  if commandLineParams().len == 4 and
      commandLineParams()[0] == "--exec-activated-probe":
    let mode = commandLineParams()[1]
    let work = commandLineParams()[2]
    let report = commandLineParams()[3]
    let project = work / "project"
    var ops: seq[DevEnvShellOp] = @[]
    var command: seq[string] = @[]
    case mode
    of "on-path":
      ops.add(prependOp("PATH", work / "bin"))
      command = @["probe-tool", "first", "second arg"]
    of "only-in-working-directory":
      ops.add(setEnvOp("PATH", work / "empty-bin"))
      command = @["probe-tool"]
    else:
      quit(64)
    let artifact = probeArtifact(project, work / "probe.out", exitCode = 4,
      ops = ops)
    try:
      discard execActivatedCommand(artifact, "", command)
      writeFile(report, "returned")
      quit(2)
    except OSError as error:
      writeFile(report, "OSError " & $error.errorCode)
      quit(3)

# A copy of this binary started with neither instruction above is a test that
# lost the activated environment on its way to the child. It must not run the
# suite again (that copy would start another), so it exits at once with a
# status no test expects. Every child inherits the marker from this process.
const Nested = "REPRO_TEST_DEV_ENV_NESTED"
if getEnv(Nested).len > 0:
  quit(97)
putEnv(Nested, "1")

suite "--print-env formats":
  test "every documented spelling selects its format":
    for spelling in ["posix", "sh", "bash", "zsh"]:
      check parseDevEnvPrintFormat(spelling) == depPosix
    check parseDevEnvPrintFormat("fish") == depFish
    for spelling in ["powershell", "pwsh", "ps1"]:
      check parseDevEnvPrintFormat(spelling) == depPowerShell
    check parseDevEnvPrintFormat("json") == depJson

  test "an unknown format is refused, naming it":
    try:
      discard parseDevEnvPrintFormat("tcsh")
      check false
    except ValueError as error:
      check "tcsh" in error.msg

  test "each shell format renders that shell's syntax":
    let ops = [setEnvOp("GREETING", "hi")]
    check renderDevEnvShellOps(ops, depPosix).contains("export GREETING='hi'")
    check renderDevEnvShellOps(ops, depFish).contains("set -gx GREETING 'hi'")
    check renderDevEnvShellOps(ops, depPowerShell).contains(
      "$env:GREETING = 'hi'")

  test "json needs the whole artifact, not shell ops":
    expect ValueError:
      discard renderDevEnvShellOps([setEnvOp("A", "b")], depJson)

  test "json output is the artifact's inspection document and ends the line":
    let artifact = DevEnvArtifact(projectRoot: "/work/project",
      selectedActivities: @["dev"])
    let rendered = renderDevEnvArtifact(artifact, "", depJson)
    check rendered == toJsonInspection(artifact) & "\n"

suite "environment variable names":
  test "an underscore may lead and digits may follow":
    for format in [depPosix, depFish, depPowerShell]:
      check renderDevEnvShellOps([setEnvOp("_TOOL2_HOME", "x")], format).
        contains("_TOOL2_HOME")
    let env = newStringTable(modeCaseSensitive)
    var cwd = ""
    env.applyShellOp(setEnvOp("_TOOL2_HOME", "x"), cwd)
    check env["_TOOL2_HOME"] == "x"

  test "an invalid name is refused by every surface":
    for name in ["", "2FAST", "A-B", "A B", "A=B", "A;rm"]:
      for format in [depPosix, depFish, depPowerShell]:
        expect ValueError:
          discard renderDevEnvShellOps([setEnvOp(name, "x")], format)
      let env = newStringTable(modeCaseSensitive)
      var cwd = ""
      expect ValueError:
        env.applyShellOp(setEnvOp(name, "x"), cwd)

suite "rendered fragments":
  when defined(posix):
    test "posix: a value survives quoting byte for byte":
      let value = "it's $HOME \"q\" `id` \\ back; $(echo no)"
      let fragment = renderDevEnvShellOps([setEnvOp("TRICKY", value)],
        depPosix)
      check sourcedValues(fragment, ["TRICKY"])[0] == value

    test "posix: set, unset, prepend, append and cd act in the shell":
      let dir = scratch("posix-ops")
      let fragment = renderDevEnvShellOps([
        setEnvOp("SET_ME", "v"),
        unsetOp("DROP_ME"),
        prependOp("PRE_HAS", "/new"),
        prependOp("PRE_EMPTY", "/new"),
        appendOp("APP_HAS", "/new"),
        appendOp("APP_EMPTY", "/new"),
        prependOp("CUSTOM", "a", separator = ";"),
        appendOp("CUSTOM", "z", separator = ";"),
        cwdOp(dir)], depPosix)
      let values = sourcedValues(fragment,
        ["SET_ME", "DROP_ME", "PRE_HAS", "PRE_EMPTY", "APP_HAS", "APP_EMPTY",
         "CUSTOM"],
        setup = "export DROP_ME=x PRE_HAS=/old APP_HAS=/old CUSTOM=m")
      check values[0] == "v"
      check values[1] == "<unset>"
      check values[2] == "/new:/old"
      check values[3] == "/new"
      check values[4] == "/old:/new"
      check values[5] == "/new"
      check values[6] == "a;m;z"
      check sameFile(values[7], dir)

    test "posix: the artifact's own ops come after its preOps and before its extraOps":
      let artifact = DevEnvArtifact(projectRoot: "/work/project",
        shellOps: @[prependOp("TOOLS", "/recipe")])
      let fragment = renderDevEnvArtifact(artifact, "/work/env.rbde", depPosix,
        extraOps = [prependOp("TOOLS", "/pin")],
        preOps = [prependOp("TOOLS", "/provisioned")])
      let values = sourcedValues(fragment,
        ["TOOLS", "REPRO_DEV_ENV_ARTIFACT", "REPRO_DEV_ENV_PROJECT_ROOT"],
        setup = "export TOOLS=/ambient")
      check values[0] == "/pin:/recipe:/provisioned:/ambient"
      check values[1] == "/work/env.rbde"
      check values[2] == "/work/project"

  test "fish: quoting, unset, prepend, append and cd":
    let rendered = renderDevEnvShellOps([
      setEnvOp("TRICKY", "a'b\\c"),
      unsetOp("DROP_ME"),
      prependOp("PATH", "/new"),
      appendOp("MANPATH", "/man"),
      cwdOp("/work/project")], depFish)
    let lines = rendered.splitLines()
    check "set -gx TRICKY 'a\\'b\\\\c'" in lines
    check "set -e DROP_ME" in lines
    check "  set -gx PATH '/new' $PATH" in lines
    check "  set -gx MANPATH $MANPATH '/man'" in lines
    check "cd '/work/project'" in lines

  test "powershell: quoting, unset, prepend with its separator, and a literal location":
    let rendered = renderDevEnvShellOps([
      setEnvOp("TRICKY", "it's"),
      unsetOp("DROP_ME"),
      prependOp("Path", "C:\\new", separator = ";"),
      appendOp("Path", "C:\\last", separator = ";"),
      cwdOp("C:\\work\\[project]")], depPowerShell)
    let lines = rendered.splitLines()
    check "$env:TRICKY = 'it''s'" in lines
    check "Remove-Item Env:DROP_ME -ErrorAction SilentlyContinue" in lines
    check "  $env:Path = 'C:\\new' + ';' + $env:Path" in lines
    check "  $env:Path = $env:Path + ';' + 'C:\\last'" in lines
    check "Set-Location -LiteralPath 'C:\\work\\[project]'" in lines

suite "applying ops to an environment":
  test "unset removes the variable":
    let env = newStringTable(modeCaseSensitive)
    env["DROP_ME"] = "x"
    var cwd = ""
    env.applyShellOp(unsetOp("DROP_ME"), cwd)
    check not env.hasKey("DROP_ME")

  test "moving the only entry leaves no stray separator":
    for op in [prependOp("P", "a", ";"), appendOp("P", "a", ";")]:
      let env = newStringTable(modeCaseSensitive)
      env["P"] = "a"
      var cwd = ""
      env.applyShellOp(op, cwd)
      check env["P"] == "a"

  test "a working-directory op moves the working directory and PWD":
    let env = newStringTable(modeCaseSensitive)
    var cwd = "/start"
    env.applyShellOp(cwdOp("/work/project"), cwd)
    check cwd == "/work/project"
    check env["PWD"] == "/work/project"

  test "an empty working-directory op changes nothing":
    let env = newStringTable(modeCaseSensitive)
    var cwd = "/start"
    env.applyShellOp(cwdOp(""), cwd)
    check cwd == "/start"
    check not env.hasKey("PWD")

  when not defined(windows):
    test "POSIX path entries differing only in case are different entries":
      let env = newStringTable(modeCaseSensitive)
      env["P"] = "/Tools:/x"
      var cwd = ""
      env.applyShellOp(prependOp("P", "/tools"), cwd)
      check env["P"] == "/tools:/Tools:/x"

suite "the activated environment":
  test "metadata names the artifact, project, activities, tasks and services":
    let artifact = DevEnvArtifact(projectRoot: "/work/project",
      selectedActivities: @["dev", "docs"],
      tasks: @[DevEnvTaskSummary(name: "test"),
        DevEnvTaskSummary(name: "lint")],
      services: @[DevEnvServiceSummary(name: "db"),
        DevEnvServiceSummary(name: "api")])
    let env = activatedEnvironment(artifact, "/work/env.rbde").env
    check env["REPRO_DEV_ENV_ARTIFACT"] == "/work/env.rbde"
    check env["REPRO_DEV_ENV_PROJECT_ROOT"] == "/work/project"
    check env["REPRO_DEV_ENV_SELECTED_ACTIVITIES"] == "dev,docs"
    check env["REPRO_DEV_ENV_TASKS"] == "test,lint"
    check env["REPRO_DEV_ENV_SERVICES"] == "db,api"

  test "without an artifact path no artifact variable is set":
    let saved = getEnv("REPRO_DEV_ENV_ARTIFACT")
    delEnv("REPRO_DEV_ENV_ARTIFACT")
    try:
      let env = activatedEnvironment(DevEnvArtifact(projectRoot: "/p")).env
      check not env.hasKey("REPRO_DEV_ENV_ARTIFACT")
    finally:
      if saved.len > 0: putEnv("REPRO_DEV_ENV_ARTIFACT", saved)

  test "a recipe op cannot overwrite the activation's own metadata":
    let artifact = DevEnvArtifact(projectRoot: "/work/project",
      shellOps: @[setEnvOp("REPRO_DEV_ENV_PROJECT_ROOT", "/elsewhere")])
    check activatedEnvironment(artifact).env["REPRO_DEV_ENV_PROJECT_ROOT"] ==
      "/work/project"

  test "preOps, then the artifact's ops, then extraOps":
    let artifact = DevEnvArtifact(projectRoot: "/work/project",
      shellOps: @[prependOp("TOOLS", "/recipe")])
    let env = activatedEnvironment(artifact,
      extraOps = [prependOp("TOOLS", "/pin")],
      preOps = [prependOp("TOOLS", "/provisioned")]).env
    check env["TOOLS"].startsWith(
      "/pin" & $PathSep & "/recipe" & $PathSep & "/provisioned")

  test "the caller's environment is inherited":
    putEnv("REPRO_TEST_DEV_ENV_INHERITED", "from-caller")
    defer: delEnv("REPRO_TEST_DEV_ENV_INHERITED")
    let env = activatedEnvironment(DevEnvArtifact(projectRoot: "/p")).env
    check env["REPRO_TEST_DEV_ENV_INHERITED"] == "from-caller"

  test "the working directory is the caller's default, else the project root":
    let artifact = DevEnvArtifact(projectRoot: "/work/project")
    check activatedEnvironment(artifact).workingDirectory == "/work/project"
    check activatedEnvironment(artifact,
      defaultWorkingDirectory = "/work/project/sub").workingDirectory ==
      "/work/project/sub"

proc facility(): MsvcDevEnv =
  result = MsvcDevEnv(available: true)
  result.env["CC"] = "cl.exe"
  result.env["PATH"] = r"C:\VC\bin"

suite "the MSVC facility merge, beyond the x64 spelling":
  test "an x86_64 host is the same x64 host as amd64":
    let env = newStringTable(modeCaseInsensitive)
    env["Path"] = r"C:\Git\usr\bin"
    let artifact = DevEnvArtifact(toolProfiles: @[
      DevEnvToolProfileRef(logicalName: "cargo")])
    check mergeDevEnvWithMsvcEnv(artifact, env, facility(),
      "x86_64")["CC"] == "cl.exe"

  test "the merged block looks names up case-insensitively, as Windows does":
    let env = newStringTable(modeCaseInsensitive)
    env["Path"] = r"C:\Git\usr\bin"
    let merged = mergeDevEnvWithMsvcEnv(DevEnvArtifact(), env, facility(),
      "amd64")
    check merged["PATH"] == r"C:\Git\usr\bin"

when defined(posix):
  suite "command lookup on the activated PATH":
    test "a bare name is found on the activated PATH, not the caller's":
      let dir = scratch("activated-path")
      let first = dir / "first"
      let second = dir / "second"
      createDir(first)
      createDir(second)
      writeExecutable(second / "tool", "#!/bin/sh\n")
      let env = newStringTable(modeCaseSensitive)
      env["PATH"] = first & ":" & second
      withCallerPath(first):
        check resolveFromActivatedPath("tool", env, "") == second / "tool"

    test "a name written with a directory is not searched for":
      let dir = scratch("activated-dirname")
      createDir(dir / "sub")
      writeExecutable(dir / "sub" / "tool", "#!/bin/sh\n")
      let env = newStringTable(modeCaseSensitive)
      env["PATH"] = dir
      check resolveFromActivatedPath("sub/tool", env, "") == "sub/tool"

    test "a relative entry is taken under the activated working directory":
      let dir = scratch("activated-relative")
      createDir(dir / "bin")
      writeExecutable(dir / "bin" / "tool", "#!/bin/sh\n")
      let env = newStringTable(modeCaseSensitive)
      env["PATH"] = "bin"
      check resolveFromActivatedPath("tool", env, dir) == dir / "bin" / "tool"

    test "an empty entry never stands for the working directory; an unresolved name comes back as written":
      let dir = scratch("activated-empty-entry")
      writeExecutable(dir / "tool", "#!/bin/sh\n")
      let env = newStringTable(modeCaseSensitive)
      env["PATH"] = ":" & dir / "nowhere" & ":"
      check resolveFromActivatedPath("tool", env, dir) == "tool"

  suite "shell lookup on the caller's PATH":
    test "an empty or missing shell is refused, with code 2 when missing":
      expect ValueError:
        discard callerShellExecutable("")
      try:
        discard callerShellExecutable("repro-test-no-such-shell")
        check false
      except OSError as error:
        check error.errorCode == 2
        check "repro-test-no-such-shell" in error.msg
      check resolveFromCallerPath("repro-test-no-such-shell") == ""

    test "a shell written with a directory is the absolute file under the caller's directory":
      let dir = scratch("caller-dirname")
      writeExecutable(dir / "mysh", "#!/bin/sh\n")
      inDirectory(dir):
        let found = callerShellExecutable("./mysh")
        check found.isAbsolute
        check sameFile(found, dir / "mysh")

    test "an empty caller PATH entry never stands for the current directory":
      let dir = scratch("caller-empty-entry")
      writeExecutable(dir / "mysh", "#!/bin/sh\n")
      inDirectory(dir):
        withCallerPath(":" & dir / "nowhere" & ":"):
          expect OSError:
            discard callerShellExecutable("mysh")

    test "only an executable file is a shell":
      let dir = scratch("caller-exec-bit")
      createDir(dir / "a")
      createDir(dir / "b")
      writeFile(dir / "a" / "mysh", "not executable\n")
      writeExecutable(dir / "b" / "mysh", "#!/bin/sh\n")
      withCallerPath(dir / "a" & ":" & dir / "b"):
        check callerShellExecutable("mysh") == dir / "b" / "mysh"

    test "a relative caller PATH entry gives an absolute file":
      let dir = scratch("caller-relative")
      createDir(dir / "rel")
      writeExecutable(dir / "rel" / "mysh", "#!/bin/sh\n")
      inDirectory(dir):
        withCallerPath("rel"):
          let found = callerShellExecutable("mysh")
          check found.isAbsolute
          check sameFile(found, dir / "rel" / "mysh")

  suite "starting a command or a shell in the environment":
    test "run: the command is found on the activated PATH and gets argv, environment and directory":
      let work = scratch("run")
      createDir(work / "project")
      discard linkProbe(work / "bin", "probe-tool")
      let artifact = probeArtifact(work / "project", work / "probe.out",
        exitCode = 7, ops = @[prependOp("PATH", work / "bin")])
      let code = runActivatedCommand(artifact, "",
        ["probe-tool", "first", "second arg"])
      check code == 7
      let report = readProbe(work / "probe.out")
      check sameFile(report.cwd, work / "project")
      check report.value == "activated"
      check report.args == @["first", "second arg"]

    test "run: an empty command is refused":
      expect ValueError:
        discard runActivatedCommand(DevEnvArtifact(projectRoot: "/p"), "", [])

    test "exec: the replacement gets argv, environment and directory, and its exit status is the caller's":
      let work = scratch("exec-on-path")
      createDir(work / "project")
      discard linkProbe(work / "bin", "probe-tool")
      let child = startProcess(getAppFilename(), args = @[
        "--exec-activated-probe", "on-path", work, work / "report"],
        options = {poParentStreams})
      let code = child.waitForExit()
      child.close()
      check code == 4
      check not fileExists(work / "report")
      let report = readProbe(work / "probe.out")
      check sameFile(report.cwd, work / "project")
      check report.value == "activated"
      check report.args == @["first", "second arg"]

    test "exec: a bare name missing from the activated PATH is not run from the working directory":
      let work = scratch("exec-cwd-only")
      createDir(work / "empty-bin")
      discard linkProbe(work / "project", "probe-tool")
      let child = startProcess(getAppFilename(), args = @[
        "--exec-activated-probe", "only-in-working-directory", work,
        work / "report"], options = {poParentStreams})
      let code = child.waitForExit()
      child.close()
      check code == 3
      check readFile(work / "report") == "OSError " & $ENOENT
      check not fileExists(work / "probe.out")

    test "exec: a failed replacement raises and restores the caller's directory":
      let work = scratch("exec-fails")
      createDir(work / "project")
      writeFile(work / "not-executable", "data\n")
      let before = getCurrentDir()
      for command in [work / "missing", work / "not-executable"]:
        expect OSError:
          discard execActivatedCommand(
            DevEnvArtifact(projectRoot: work / "project"), "", [command])
        check getCurrentDir() == before

    test "exec: an empty command is refused":
      expect ValueError:
        discard execActivatedCommand(DevEnvArtifact(projectRoot: "/p"), "", [])

    test "shell: started with the environment and directory, its exit status returned":
      let work = scratch("spawn")
      createDir(work / "project")
      let shell = linkProbe(work / "bin", "probe-shell")
      let artifact = probeArtifact(work / "project", work / "probe.out",
        exitCode = 5)
      check spawnActivatedShell(artifact, "", shell) == 5
      let report = readProbe(work / "probe.out")
      check sameFile(report.cwd, work / "project")
      check report.value == "activated"

    test "shell: a name the caller cannot find is not started from the project":
      let work = scratch("spawn-project-shell")
      discard linkProbe(work / "project", "repro-test-project-shell")
      let artifact = probeArtifact(work / "project", work / "probe.out")
      withCallerPath(work / "nowhere"):
        expect OSError:
          discard spawnActivatedShell(artifact, "", "repro-test-project-shell")
      check not fileExists(work / "probe.out")

removeDir(getTempDir() / ("repro-dev-env-activation-" & $getCurrentProcessId()))
