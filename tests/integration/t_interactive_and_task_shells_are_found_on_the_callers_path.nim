## The shell `repro shell` starts, and the shell that runs a dev-env task,
## are found on the CALLER's side before they are started -- never by the
## operating system's own lookup. The shell is the caller's choice
## (`--shell`, `$SHELL`), so a bare name is looked up on the caller's `PATH`
## only, with empty entries ignored, and a relative one names a file under
## the directory `repro` was started from; a shell the caller's environment
## does not provide is an error and nothing is started.
##
## ## The defect this locks out
##
## Before the fix, `spawnActivatedShell`, the `repro run` task runner and
## the `repro dev` watch cycle (which runs its tasks with `sh`) handed the
## shell's name to `startProcess` with `poUsePath`. On POSIX that start changes into
## the development environment's working directory (the project) and only then
## runs `execvp`, whose search turns an empty `PATH` entry into "the current
## directory". A caller whose `PATH` holds an empty entry (a trailing `:` is
## the usual way to get one) therefore ran a file of the shell's name FROM THE
## PROJECT -- in neither the caller's nor the activated `PATH` -- and a
## relative `--shell=./name` named a file under the project instead of under
## the directory `repro` was started from. On Windows `CreateProcessW` adds
## the engine's directory, the current directory and the system directories.
##
## Every case below plants a decoy of the shell's name in the project and,
## where the shell should start, the real one where the caller names it. On
## unfixed code the decoy runs; fixed, the caller's shell runs, or nothing
## runs and `repro` fails naming the shell.
##
## No mocks: every case runs the real built `repro` against a real fixture
## project whose development environment is really computed. The "shells" are
## real executable scripts that record that they ran (a marker file); that is
## what lets a case prove which file was started, or that none was. Spawn mode
## needs a terminal on standard input, so those cases run under a real
## pseudo-terminal (`terminal_fixtures`). POSIX only: the decoy relies on the
## POSIX `execvp` search, and the Windows half of the fix (`COMSPEC` and the
## `powershell` default) cannot be driven from this host.

import std/[os, osproc, strtabs, strutils, tempfiles, times, unittest]

import repro_core/process_env
import repro_test_support
when defined(posix):
  import repro_test_support/terminal_fixtures

const
  ShellName = "lookup-probe-shell"
  TaskName = "lookup-probe-task"

proc q(value: string): string =
  "'" & value.replace("'", "'\\''") & "'"

proc reproBinary(): string =
  requireBinary(getCurrentDir() / "build" / "bin" / addFileExt("repro", ExeExt),
    "reprobuild.apps.repro")

proc makeExecutable(path: string) =
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec,
    fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})

type
  ShellCase = object
    tempRoot: string
    projectRoot: string    ## the dev env's working directory
    callerBin: string      ## a directory only the caller's PATH names
    callerCwd: string      ## the directory `repro` is started from
    repoRoot: string
    reproBin: string
    shim: string

proc writeShell(path, marker: string) =
  ## A "shell" that records that it ran in ``marker`` and exits 0, whether it
  ## is started interactively (no arguments) or as `<shell> -c <line> -- ...`.
  createDir(path.parentDir)
  writeFile(path, "#!/bin/sh\nprintf 'ran\\n' > " & q(marker) & "\n")
  makeExecutable(path)

proc decoyMarker(c: ShellCase): string = c.tempRoot / "decoy.marker"
proc callerMarker(c: ShellCase): string = c.tempRoot / "caller.marker"
proc taskMarker(c: ShellCase): string = c.tempRoot / "task.marker"

proc prepareCase(prefix: string): ShellCase =
  result.repoRoot = getCurrentDir()
  result.tempRoot = expandFilename(createTempDir(prefix, ""))
  result.projectRoot = result.tempRoot / "project"
  doAssert '"' notin result.tempRoot and '\\' notin result.tempRoot and
    ' ' notin result.tempRoot,
    "the scratch path cannot be written into the task command: " &
      result.tempRoot
  result.callerBin = result.tempRoot / "caller-bin"
  result.callerCwd = result.tempRoot / "caller-cwd"
  createDir(result.projectRoot)
  createDir(result.callerBin)
  createDir(result.callerCwd)
  writeFile(result.projectRoot / "reprobuild.nim",
    "import repro_project_dsl\n\n" &
    "package fixture:\n" &
    "  defaultToolProvisioning \"path\"\n" &
    "  devEnv:\n" &
    "    activity \"default\"\n" &
    "    setEnv \"FIXTURE_MODE\", \"dev\"\n" &
    "    task \"" & TaskName & "\", command = \"touch " &
      result.taskMarker & "\"\n")
  # The decoy: a file of the shell's name in the project, which is the
  # working directory the dev env's processes start in. Neither PATH names
  # this directory, so it must never run.
  writeShell(result.projectRoot / ShellName, result.decoyMarker)
  # The watch cycle of `repro dev` runs its tasks with `sh`.
  writeShell(result.projectRoot / "sh", result.decoyMarker)
  result.reproBin = reproBinary()
  when isIoMonitorSupported:
    let monitor = prepareMonitorTools(result.repoRoot, result.tempRoot,
      "shell-lookup")
    result.shim = monitor.shim

proc envFor(c: ShellCase; pathValue: string): StringTableRef =
  result = inheritedEnvTable()
  result["REPROBUILD_SOURCE_ROOT"] = c.repoRoot
  if c.shim.len > 0:
    result["REPRO_MONITOR_SHIM_LIB"] = c.shim
  result["REPROBUILD_NO_RUNQUOTA"] = "1"
  result["REPROBUILD_PROGRESS"] = "quiet"
  result["SHELL"] = "/bin/sh"
  result["PATH"] = pathValue

proc withEmptyEntryFirst(entries: varargs[string]): string =
  ## A caller PATH that starts with an empty entry, so the operating system's
  ## search tries the current directory before anything else.
  result = ""
  for entry in entries:
    result.add(PathSep & entry)
  result.add(PathSep & getEnv("PATH"))

when defined(posix):
  suite "the interactive shell of repro shell is found on the caller's side":
    test "a bare --shell name runs the caller's file, not one in the project":
      let c = prepareCase("repro-shell-lookup-bare")
      defer: removeDir(c.tempRoot)
      writeShell(c.callerBin / ShellName, c.callerMarker)
      let res = runWithTerminalStdin(c.reproBin,
        @["shell", c.projectRoot, "--shell=" & ShellName], c.callerCwd,
        c.tempRoot, c.envFor(withEmptyEntryFirst(c.callerBin)))
      checkpoint(res.stderr)
      check res.code == 0
      check fileExists(c.callerMarker)
      check not fileExists(c.decoyMarker)

    test "a bare --shell name the caller's PATH lacks is not started":
      let c = prepareCase("repro-shell-lookup-missing")
      defer: removeDir(c.tempRoot)
      let res = runWithTerminalStdin(c.reproBin,
        @["shell", c.projectRoot, "--shell=" & ShellName], c.callerCwd,
        c.tempRoot, c.envFor(withEmptyEntryFirst()))
      checkpoint(res.stderr)
      check res.code != 0
      check not fileExists(c.decoyMarker)
      check res.stderr.contains(ShellName)

    test "a relative --shell names a file under the caller's directory":
      let c = prepareCase("repro-shell-lookup-relative")
      defer: removeDir(c.tempRoot)
      writeShell(c.callerCwd / ShellName, c.callerMarker)
      let res = runWithTerminalStdin(c.reproBin,
        @["shell", c.projectRoot, "--shell=." & DirSep & ShellName],
        c.callerCwd, c.tempRoot, c.envFor(getEnv("PATH")))
      checkpoint(res.stderr)
      check res.code == 0
      check fileExists(c.callerMarker)
      check not fileExists(c.decoyMarker)

  suite "the shell that runs a dev-env task is found on the caller's side":
    proc runTask(c: ShellCase; env: StringTableRef): tuple[code: int;
        stdout, stderr: string] =
      let res = runProgramSplit(c.reproBin, @["run", "task:" & TaskName],
        c.projectRoot, env, timeoutMs = 600_000)
      (code: res.code, stdout: res.stdout, stderr: res.stderr)

    test "a bare $SHELL runs the caller's file, not one in the project":
      let c = prepareCase("repro-task-shell-lookup-bare")
      defer: removeDir(c.tempRoot)
      writeShell(c.callerBin / ShellName, c.callerMarker)
      var env = c.envFor(withEmptyEntryFirst(c.callerBin))
      env["SHELL"] = ShellName
      let res = c.runTask(env)
      checkpoint(res.stderr)
      check res.code == 0
      check fileExists(c.callerMarker)
      check not fileExists(c.decoyMarker)

    test "a bare $SHELL the caller's PATH lacks is not started":
      let c = prepareCase("repro-task-shell-lookup-missing")
      defer: removeDir(c.tempRoot)
      var env = c.envFor(withEmptyEntryFirst())
      env["SHELL"] = ShellName
      let res = c.runTask(env)
      checkpoint(res.stderr)
      check res.code != 0
      check not fileExists(c.decoyMarker)
      check res.stderr.contains(ShellName)

  suite "the shell that runs a repro dev watch-cycle task is found on the caller's side":
    test "the task runs under the caller's sh, not a file named sh in the project":
      let c = prepareCase("repro-dev-task-shell-lookup")
      defer: removeDir(c.tempRoot)
      let devLog = c.tempRoot / "repro-dev.log"
      # Output to a file, not a pipe: `repro dev` starts helpers that keep
      # an inherited pipe open (see t_e2e_repro_dev_sessions).
      var devProcess = startProcess("/bin/sh",
        args = @["-c", "exec \"$0\" \"$@\" > " & q(devLog) & " 2>&1",
          c.reproBin, "dev", c.projectRoot, "--foreground"],
        workingDir = c.callerCwd,
        env = c.envFor(withEmptyEntryFirst()),
        options = {poParentStreams})
      defer:
        try:
          if devProcess.running():
            devProcess.terminate()
            discard devProcess.waitForExit()
        except CatchableError:
          discard
        devProcess.close()
      # The first watch cycle runs the task once the session is up, after a
      # cold provider compile; the cap is only a backstop for a stuck
      # supervisor, and the wait ends as soon as either shell has run.
      let started = epochTime()
      while not fileExists(c.taskMarker) and not fileExists(c.decoyMarker) and
          devProcess.running() and epochTime() - started < 900.0:
        sleep(100)
      if fileExists(devLog):
        checkpoint(readFile(devLog))
      check fileExists(c.taskMarker)
      check not fileExists(c.decoyMarker)
