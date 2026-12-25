## Ending the process with a status that came from another process.
##
## Nim's ``quit`` narrows a POSIX exit code to the range of a signed byte: a
## code above 127 becomes 127. A command killed by a signal is reported as
## 128 + the signal, 137 for SIGKILL (the OOM killer) and 143 for SIGTERM, so
## a program that passes such a status on with ``quit`` tells its caller
## "command not found" instead. On Windows ``quit`` narrows to a signed 32-bit
## number, which turns a crash code such as 0xC0000005, held as a positive
## number, into 0x7FFFFFFF.
##
## Use ``exitWithStatus`` wherever the code is a child's, or may be one.
## ``quit`` stays right for a program's own codes, which are 127 or less.
##
## This module imports nothing: the small launchers use it too.

proc cExit(status: cint) {.importc: "exit", header: "<stdlib.h>", noreturn.}

proc statusForExit*(status: int; windows = defined(windows)): cint =
  ## What to hand to C's ``exit`` so that the caller sees ``status``.
  if windows:
    # Every 32-bit code, signed or unsigned, keeps its bits.
    return cast[cint](uint32(cast[uint](status) and 0xFFFF_FFFF'u))
  # POSIX passes on the low eight bits. A status that has none of them (256)
  # must not arrive as success, so what does not fit is 255, as is a negative
  # status, which is a caller's way of saying that no status was read.
  if status in 0 .. 255: cint(status) else: 255

proc exitWithStatus*(status: int) {.noreturn.} =
  ## End the process with ``status`` unchanged. Runs what ``quit`` runs: the
  ## registered exit procedures and C's own flush.
  stdout.flushFile()
  stderr.flushFile()
  cExit(statusForExit(status))
