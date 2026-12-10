## A displaced pre-commit dispatcher must not re-enter itself through a
## wrapped framework shim — through real Git and real prek.
##
## The layout, seen on 2026-12-09 in a nim-everywhere checkout: prek moved
## the dispatcher to `pre-commit.legacy`; a dev shell's install script then
## wrote its own wrapper, which execs `prek hook-impl` under its own header,
## both into the slot and as `pre-commit.repro-local`. A commit then ran:
##
##   wrapper -> prek hook-impl -> pre-commit.legacy (the dispatcher)
##     -> .repro-local (the same wrapper, not recognised as a shim, with the
##        migration guards unset) -> prek hook-impl -> pre-commit.legacy -> ...
##
## On nixos-ci-bare-002 one `git commit` forked ~18,700 processes in 33
## minutes before it was killed.
##
## ## What is asserted
##
##   1. **The wrapper from the issue.** A `git commit` in that layout finishes
##      (under a 120 s timeout) and exits 0. The displaced dispatcher reports
##      itself at most twice, and the configured check runs a bounded number
##      of times.
##   2. **A wrapper the classifier cannot recognise.** It reaches
##      `prek hook-impl` through a variable, so only the recursion marker
##      (REPRO_HOOK_DISPATCHING) can stop it. The commit still finishes, and
##      the dispatcher says it was re-entered.
##
## Falsifiability: with the dispatcher body from before this change, case 1
## loops until the timeout kills it (exit 124). Case 2 loops even with the
## classifier alone.
##
## Skips (with the reason printed) only when `git`, `prek` or `timeout` is not
## on PATH; the reprobuild dev shell provides all three.

import repro_test_support/binary_cache_route
import std/[os, osproc, strutils, tempfiles, unittest]
import repro_test_support/reasoned_skip
import repro_test_support

proc q(value: string): string = quoteShell(value)

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

proc reproBinary(): string =
  requireBinary(repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt),
    "reprobuild.apps.repro")

type Fixture = object
  scratch, repo, hooks, prek, reproBin, envPrefix, ranFile: string

proc run(f: Fixture; command: string): tuple[code: int; output: string] =
  let res = execCmdEx(f.envPrefix & " " & command, workingDir = f.repo)
  (code: res.exitCode, output: res.output)

proc mustRun(f: Fixture; command: string): string =
  let res = f.run(command)
  if res.code != 0:
    checkpoint("command failed: " & command & "\nexit=" & $res.code & "\n" &
      res.output)
    raise newException(AssertionDefect, "command failed: " & command)
  res.output

proc slot(f: Fixture; name: string): string = f.hooks / name

proc isDispatcher(path: string): bool =
  fileExists(path) and readFile(path).contains("reprobuild hook dispatcher")

proc ranCount(f: Fixture): int =
  if not fileExists(f.ranFile): 0
  else: readFile(f.ranFile).countLines() - 1

proc setup(): Fixture =
  result.scratch = createTempDir("repro-dispatcher-reentry-", "")
  result.repo = result.scratch / "repo"
  result.prek = findExe("prek")
  result.reproBin = reproBinary()
  result.ranFile = result.scratch / "checks-ran.txt"
  createDir(result.scratch / "prek-home")
  result.envPrefix = "env REPROBUILD_REPRO=" & q(result.reproBin) &
    " PREK_HOME=" & q(result.scratch / "prek-home") &
    " PATH=" & q(result.reproBin.parentDir & PathSep & getEnv("PATH"))
  createDir(result.repo)
  discard result.mustRun("git init -q -b main .")
  discard result.mustRun("git config user.email tester@example.invalid")
  discard result.mustRun("git config user.name Tester")
  writeFile(result.repo / ".pre-commit-config.yaml",
    "repos:\n" &
    "- repo: local\n" &
    "  hooks:\n" &
    "  - id: record\n" &
    "    name: record\n" &
    "    entry: sh -c 'echo ran >> " & result.ranFile & "'\n" &
    "    language: system\n" &
    "    pass_filenames: false\n" &
    "    always_run: true\n")
  discard result.mustRun("git add .pre-commit-config.yaml")
  discard result.mustRun("git commit -q --no-verify -m fixture")
  result.hooks = result.mustRun(
    "git rev-parse --path-format=absolute --git-path hooks").strip()
  # The steady state: prek installed, then `ensure` chains it behind the
  # dispatcher.
  discard result.mustRun(q(result.prek) & " install -c .pre-commit-config.yaml " &
    "-t pre-commit")
  discard result.mustRun(q(result.reproBin) & " hooks ensure --vcs " &
    q(result.repo))
  doAssert isDispatcher(result.slot("pre-commit"))

proc displaceWith(f: Fixture; wrapper: string) =
  ## The issue's layout: the dispatcher displaced to `.legacy`, the wrapper
  ## in the slot AND as `.repro-local`.
  moveFile(f.slot("pre-commit"), f.slot("pre-commit.legacy"))
  for name in ["pre-commit", "pre-commit.repro-local"]:
    writeFile(f.slot(name), wrapper)
    setFilePermissions(f.slot(name), {fpUserRead, fpUserWrite, fpUserExec,
      fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})
  doAssert isDispatcher(f.slot("pre-commit.legacy"))

proc boundedCommit(f: Fixture; message: string): tuple[code: int; output: string] =
  writeFile(f.repo / "change.txt", message & "\n")
  discard f.mustRun("git add change.txt")
  f.run("timeout 120 git commit -m " & q(message))

suite "a displaced dispatcher does not re-enter a wrapped shim":

  test "t_displaced_dispatcher_does_not_reenter_a_wrapped_shim":
    if findExe("git").len == 0 or findExe("prek").len == 0 or
        findExe("timeout").len == 0:
      skip("needs git, prek and timeout on PATH (the reprobuild dev shell " &
        "has them)")
    else:
      var f = setup()
      defer: removeDir(f.scratch)

      # ---- (1) the wrapper from the issue ---------------------------------
      let wrapper = "#!/usr/bin/env bash\n" &
        "# git-hooks: generated by scripts/install-git-hooks.sh\n" &
        "exec " & q(f.prek) & " hook-impl --config .pre-commit-config.yaml " &
        "--hook-type pre-commit --hook-dir " & q(f.hooks) & " -- \"$@\"\n"
      f.displaceWith(wrapper)
      let before1 = f.ranCount()
      let c1 = f.boundedCommit("wrapped")
      checkpoint("exit=" & $c1.code & "\n" & c1.output)
      check c1.code == 0
      check c1.output.count("is running as pre-commit.legacy") <= 2
      check f.ranCount() - before1 in 1 .. 2

      # ---- (2) a wrapper only the recursion marker can stop ---------------
      let hidden = "#!/usr/bin/env bash\n" &
        "# a hand-rolled wrapper\n" &
        "tool=" & q(f.prek) & "\n" &
        "sub=hook-impl\n" &
        "\"$tool\" \"$sub\" --config .pre-commit-config.yaml " &
        "--hook-type pre-commit --hook-dir " & q(f.hooks) & " -- \"$@\"\n"
      var g = setup()
      defer: removeDir(g.scratch)
      g.displaceWith(hidden.replace(f.hooks, g.hooks))
      let before2 = g.ranCount()
      let c2 = g.boundedCommit("hidden wrapper")
      checkpoint("exit=" & $c2.code & "\n" & c2.output)
      check c2.code == 0
      check c2.output.contains("re-entered through its own chained hook")
      check c2.output.count("is running as pre-commit.legacy") <= 2
      check g.ranCount() - before2 in 1 .. 3
