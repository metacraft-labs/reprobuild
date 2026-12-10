## An add-on test fixture removes only scratch it created itself.
##
## THE PROPERTY. A fixture that needs a scratch tree makes a fresh one and,
## at most, removes that one. It never deletes a path that already existed
## when it started: such a path belongs to somebody else -- a concurrent run
## of the suite, another case of the same binary, a crashed run's leftover a
## human is inspecting -- and deleting it pulls the tree out from under its
## owner, whose cases then fail for no reason of their own (a directory that
## "does not exist", a symlink that "is not there").
##
## THE SHAPE THAT BROKE IT. Several fixtures in this directory built their
## root as ``getTempDir() / ("<tag>-" & $getCurrentProcessId())`` and then ran
## ``removeDir(root)`` before ``createDir``: a name anyone can predict, and a
## delete of whatever was found there. Process ids repeat (pid reuse between
## runs, a second run sharing the same TMPDIR), so the name is not this
## process's to delete. The remedy is the contract of
## ``repro_test_support/process_fixtures.freshScratchDirAtProcessExit``: an
## unpredictable name, exclusive creation by ``mkdir(2)``, and registration
## for removal only after that create succeeded.
##
## HOW THIS PROVOKES IT. For each fixture binary below, the test forks a
## child that stops itself (``SIGSTOP``) before it ``exec``s the fixture, so
## the fixture's process id is known before a single line of its module
## runs -- ``exec`` keeps the pid. While the child is stopped, the test plants
## another owner's tree, with a sentinel file, at EVERY pid-keyed name the
## fixture has used for its scratch, under a private TMPDIR it hands the
## child. It then resumes the child, waits for the fixture's whole run, and
## requires every planted sentinel to still be there, byte for byte. The
## fixture's own exit status is checked too: its cases must still pass with
## another owner's tree beside its own.
##
## The fixtures are compiled from this checkout with the repository's own
## ``config.nims``, so what runs is the tree under test, never an older build.
##
## MOCK POLICY: nothing is mocked. The subjects are the real fixture binaries
## and the real file system; the "other owner" is a directory tree, which is
## all another run's scratch is.

import std/[os, osproc, strutils, tempfiles, unittest]
import repro_test_support/reasoned_skip

when defined(posix):
  import std/posix

const PlantedText = "another owner's scratch; not the fixture's to delete\n"

const Fixtures: seq[tuple[name: string; pidKeyedTags: seq[string]]] = @[
  # (fixture source under libs/repro_addon/tests, the name prefixes its
  # scratch roots were keyed on, each followed by the process id)
  ("t_addon_etc_write_never_follows_symlinks", @["repro-addon-etcwrite-"]),
  ("t_addon_switch_planning", @["repro-addon-nofollow-",
                                "repro-addon-marker-"]),
  ("t_addon_collision", @["repro-addon-collision-", "repro-addon-noinfo-"]),
  ("t_addon_agent_split", @["addon-agent-split-"]),
  ("t_addon_agent_install_staged_outputs", @["addon-install-staged-"]),
  ("t_addon_crash_recovery_records", @["repro-addon-recovery-"]),
]

const FixtureDeadlineMs = 600_000
  ## A fixture binary that has not exited by then is killed and the case
  ## fails: a hang must not stall the suite.

proc findRepoRoot(): string =
  var dir = currentSourcePath().parentDir
  while dir.len > 0:
    if fileExists(dir / "repro.nim") and fileExists(dir / "repro_tests.nim"):
      return dir
    let parent = dir.parentDir
    if parent == dir:
      break
    dir = parent
  raise newException(IOError,
    "cannot locate the reprobuild repository root from " &
    currentSourcePath())

proc compileFixture(nim, repoRoot, scratch, name: string): string =
  ## Build ``libs/repro_addon/tests/<name>.nim`` from this checkout; the
  ## binary's path, or "" with the compiler's errors as a checkpoint.
  result = scratch / "bin" / name
  createDir(scratch / "bin")
  let (output, exitCode) = execCmdEx(quoteShellCommand([nim, "c",
    "--hints:off", "--warnings:off",
    "--nimcache:" & scratch / "nimcache" / name,
    "--out:" & result,
    "libs/repro_addon/tests" / name & ".nim"]), workingDir = repoRoot)
  if exitCode != 0:
    var errors: seq[string] = @[]
    for line in output.splitLines():
      if "Error:" in line:
        errors.add(line)
    checkpoint(name & ": nim c exited " & $exitCode & "\n" &
      (if errors.len > 0: errors.join("\n") else: output))
    result = ""

when defined(posix):
  type FixtureRun = object
    pid: int
    exitCode: int          ## -1: it did not exit normally (signal, deadline)
    planted: seq[string]   ## the sentinel files planted for this run
    log: string

  proc runWithPlantedTrees(binary, tmp, logPath: string;
                           tags: seq[string]): FixtureRun =
    ## Start ``binary`` with ``TMPDIR`` = ``tmp``; before any of its code
    ## runs, plant another owner's tree at ``tmp / (tag & $pid)`` for each
    ## ``tag``; then let it run to completion.
    var env: seq[string] = @[]
    for key, value in envPairs():
      if key notin ["TMPDIR", "TMP", "TEMP"]:
        env.add(key & "=" & value)
    for key in ["TMPDIR", "TMP", "TEMP"]:
      env.add(key & "=" & tmp)
    # Everything the child touches is prepared BEFORE fork: between fork and
    # exec it only makes system calls.
    let argv = allocCStringArray([binary])
    let envp = allocCStringArray(env)
    let path = binary.cstring
    let logFd = posix.open(logPath.cstring, O_WRONLY or O_CREAT or O_TRUNC,
                           Mode(0o600))
    doAssert logFd >= 0, "open " & logPath
    let pid = fork()
    if pid == 0:
      discard dup2(logFd, 1)
      discard dup2(logFd, 2)
      # Hold still until the parent has planted the trees for THIS pid.
      discard kill(getpid(), SIGSTOP)
      discard execve(path, argv, envp)
      exitnow(127)
    discard posix.close(logFd)
    deallocCStringArray(argv)
    deallocCStringArray(envp)
    doAssert pid > 0, "fork failed"
    result.pid = int(pid)
    var status: cint
    doAssert waitpid(pid, status, WUNTRACED) == pid
    doAssert WIFSTOPPED(status), "the child did not stop before exec"
    for tag in tags:
      let held = tmp / (tag & $pid) / "held"
      createDir(held)
      writeFile(held / "sentinel", PlantedText)
      result.planted.add(held / "sentinel")
    doAssert kill(pid, SIGCONT) == 0
    var waited = 0
    result.exitCode = -1
    while true:
      let r = waitpid(pid, status, WNOHANG)
      if r == pid:
        if WIFEXITED(status):
          result.exitCode = int(WEXITSTATUS(status))
        break
      if waited >= FixtureDeadlineMs:
        discard kill(pid, SIGKILL)
        discard waitpid(pid, status, 0)
        checkpoint(binary & " did not exit within " &
          $(FixtureDeadlineMs div 1000) & " s; killed")
        break
      sleep(50)
      waited += 50
    try:
      result.log = readFile(logPath)
    except CatchableError as err:
      result.log = "(could not read " & logPath & ": " & err.msg & ")"

proc tailOf(text: string; lines = 40): string =
  let all = text.strip().splitLines()
  all[max(0, all.len - lines) .. ^1].join("\n")

suite "an add-on fixture removes only the scratch it created":

  test "a tree already at a fixture's old pid-keyed scratch name survives its run":
    when not defined(posix):
      skip("fork/SIGSTOP/exec, which pins the fixture's pid before it " &
        "runs, is POSIX-only; the fixtures it runs are POSIX-only too")
    else:
      let repoRoot = findRepoRoot()
      let nim = findExe("nim")
      if nim.len == 0:
        # Never a silent pass: without the compiler this test says nothing.
        checkpoint("nim is not on PATH; run inside the reprobuild dev shell")
        fail()
      else:
        let scratch = createTempDir("repro-addon-fixture-owner-", "")
        defer: removeDir(scratch)
        for (name, tags) in Fixtures:
          let binary = compileFixture(nim, repoRoot, scratch, name)
          check binary.len > 0
          if binary.len == 0:
            continue
          # A private TMPDIR per fixture: whatever is in it afterwards is
          # attributable to that fixture and to the trees planted here.
          let tmp = createTempDir("tmp-" & name[0 .. min(name.high, 20)] & "-",
                                  "", scratch)
          let run = runWithPlantedTrees(binary, tmp,
                                        scratch / (name & ".log"), tags)
          var removed: seq[string] = @[]
          for sentinel in run.planted:
            if not fileExists(sentinel) or readFile(sentinel) != PlantedText:
              removed.add(sentinel.parentDir.parentDir)
          if removed.len > 0:
            checkpoint(name & " (pid " & $run.pid & ") removed " &
              $removed.len & " tree(s) it did not create:\n  " &
              removed.join("\n  "))
          check removed.len == 0
          if run.exitCode != 0:
            checkpoint(name & " exited " & $run.exitCode &
              " with another owner's tree beside its scratch; output tail:\n" &
              tailOf(run.log))
          check run.exitCode == 0
