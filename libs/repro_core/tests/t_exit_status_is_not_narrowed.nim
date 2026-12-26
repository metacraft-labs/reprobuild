## `exitWithStatus` ends a process with the status it is given: 128 + a signal
## is not turned into 127, "command not found", as Nim's `quit` does.
##
## Each case is a real process: this test's own executable, asked to end with
## one status. CONTROL: the same through `quit` gives 127 for 137 on POSIX. If
## that case fails, `quit` has stopped narrowing and the helper can go.
## Mutation: end through `quit(status)` in `exitWithStatus`; the 137 and 143
## cases fail.
import std/[exitprocs, os, osproc, strutils, unittest]

import repro_core/exit_status

const EndVerb = "fixture-end-with"

when isMainModule:
  let params = commandLineParams()
  if params.len == 3 and params[0] == EndVerb:
    addExitProc(proc () = stdout.write("exit procedure ran"))
    let status = parseInt(params[2])
    if params[1] == "quit": quit(status) else: exitWithStatus(status)

proc ended(how: string; status: int): tuple[output: string; exitCode: int] =
  execCmdEx(quoteShellCommand([getAppFilename(), EndVerb, how, $status]))

suite "a status passed on is not narrowed":
  test "every status a child can end with arrives unchanged":
    for status in [0, 1, 2, 126, 127, 128, 137, 143, 255]:
      let run = ended("helper", status)
      checkpoint $status & " arrived as " & $run.exitCode
      check run.exitCode == status
      check run.output.strip() == "exit procedure ran"

  test "a failure never arrives as success":
    # 256 has none of the eight bits POSIX passes on.
    check ended("helper", 256).exitCode notin [0, 127]
    check ended("helper", -1).exitCode notin [0, 127]

  test "control: quit narrows it":
    when defined(posix):
      check ended("quit", 137).exitCode == 127
    else:
      check ended("quit", 137).exitCode == 137

  test "the rule for each platform":
    check statusForExit(137, windows = false) == 137
    check statusForExit(256, windows = false) == 255
    check statusForExit(-1, windows = false) == 255
    # 0xC0000005, an access violation, as a positive and a negative number.
    check statusForExit(0xC0000005, windows = true) == -1073741819
    check statusForExit(-1073741819, windows = true) == -1073741819
    check statusForExit(137, windows = true) == 137
