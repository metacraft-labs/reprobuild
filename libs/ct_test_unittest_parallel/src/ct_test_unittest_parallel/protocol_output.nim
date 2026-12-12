## Preserve the process's real stdout before ``std/unittest`` initialises.
##
## The protocol-carrying codetracer Nim fork reserves stdout for its own
## ``--list``/``--list-json`` document when the program's first ``suite`` or
## ``test`` runs (earlier revisions did it at module initialisation): it
## duplicates descriptor 1, then points descriptor 1 at stderr so arbitrary
## suite-body output cannot corrupt the document.  ``ct_test_unittest_parallel`` owns a
## separate protocol registry and exit hook, so its document cannot use the
## fork's private saved descriptor.  This leaf module is deliberately imported
## before ``std/unittest`` and retains the same original stream for the shim.
##
## The shim reads its flags only when the first argument is not another's
## (``firstArgumentIsForAnother``): an Executable Protocol Note invocation
## (``--exec-protocol=<id>``, https://github.com/metacraft-labs/nim-exec-protocols)
## or nim-entrypoints' run-time selector (``--entrypoint=<name>``,
## https://github.com/metacraft-labs/nim-entrypoints). It then claims no
## stream, and keeps none; in a classic program without nim-entrypoints it
## refuses such a command line (``refuseNotAddressed``).

import std/[os, strutils]

when declared(stdout):
  when defined(windows):
    proc shimDupFd(fd: cint): cint {.importc: "_dup", header: "<io.h>".}
    proc shimCloseFd(fd: cint): cint {.importc: "_close", header: "<io.h>".}
  else:
    proc shimDupFd(fd: cint): cint {.importc: "dup", header: "<unistd.h>".}
    proc shimCloseFd(fd: cint): cint {.importc: "close", header: "<unistd.h>".}

  var
    shimProtocolStdout: File
    shimProtocolStdoutPreserved = false

  proc firstArgumentIsForAnother*(): bool =
    ## Whether the first argument hands the command line to a protocol or to
    ## an entry selector: ``--exec-protocol=<id>``, or nim-entrypoints'
    ## ``--entrypoint=<name>`` / ``--entrypoint <name>``. The shim's flags
    ## are then not the shim's to read: a ``--list`` after such an argument
    ## is the protocol's or the entry's. The same rule as the codetracer Nim
    ## fork's ``std/unittest`` (https://github.com/metacraft-labs/nim, branch
    ## ``codetracer``, ``lib/pure/unittest.nim``), so the two read the same
    ## command lines.
    if paramCount() >= 1:
      let first = paramStr(1)
      return first.startsWith("--exec-protocol=") or
        first.startsWith("--entrypoint=") or first == "--entrypoint"

  proc exitNow(code: cint) {.noreturn.} =
    ## Ends the process at once, without running exit procedures: one that
    ## a ``std/unittest`` of the program queued must not report a run that
    ## did not happen, or change the exit code.
    flushFile(stdout)
    flushFile(stderr)
    when defined(windows):
      proc cExit(code: cint) {.importc: "_exit", header: "<stdlib.h>",
        noreturn.}
    else:
      proc cExit(code: cint) {.importc: "_exit", header: "<unistd.h>",
        noreturn.}
    cExit(code)

  const NotAddressedExitCode* = 64
    ## ``EX_USAGE`` (``sysexits.h``): the exit code of a classic program
    ## given a command line that is not addressed to it.

  proc refuseNotAddressed*() =
    ## In a classic program without nim-entrypoints: when the first argument
    ## is another's (``firstArgumentIsForAnother``), say on standard error
    ## that the program is not a test-only build, naming the define
    ## ``-d:entrypoint=tests`` and the adapter import
    ## ``--import:unittest_entry`` a test-only build needs, and end the
    ## process with ``NotAddressedExitCode``, having run no test and written
    ## no answer. Otherwise do nothing. A caller reads that exit as no
    ## answer, never as a pass.
    if not firstArgumentIsForAnother():
      return
    var program = "program"
    try:
      program = getAppFilename().extractFilename
    except OSError:
      discard
    stderr.writeLine(program & ": " & paramStr(1) & ": this binary is " &
      "not a test-only build, so it answers no protocol and has no entry " &
      "selector; it ran no test and wrote no answer. A test-only build of " &
      "its tests needs both -d:entrypoint=tests and " &
      "--import:unittest_entry (the std/unittest adapter)")
    exitNow(NotAddressedExitCode)

  proc shimClaimsStdout(): bool =
    ## Match the shim's first-protocol-flag-wins parser.  Keeping the duplicate
    ## list-only avoids adding a spare descriptor to ordinary test execution.
    if firstArgumentIsForAnother():
      return false
    var i = 1
    while i <= paramCount():
      let argument = paramStr(i)
      if argument == "--list" or argument == "--list-json":
        return true
      if argument == "--run" or argument.startsWith("--run="):
        return false
      inc i

  proc preserveShimProtocolStdout() =
    if not shimClaimsStdout():
      return
    let outFd = cint(getFileHandle(stdout))
    let errFd = cint(getFileHandle(stderr))
    flushFile(stdout)
    let saved = shimDupFd(outFd)
    if saved < 0:
      return
    if saved == errFd:
      # stderr was closed, so the duplicate took descriptor 2.  Treat that as
      # an unavailable separate channel rather than confusing output streams.
      discard shimCloseFd(saved)
      return
    var preserved: File
    if not open(preserved, FileHandle(saved), fmWrite):
      discard shimCloseFd(saved)
      return
    shimProtocolStdout = preserved
    shimProtocolStdoutPreserved = true

  preserveShimProtocolStdout()

  proc writeShimProtocolLine*(line: string) =
    ## Write only the machine-readable document to the pre-redirection stream.
    if shimProtocolStdoutPreserved:
      shimProtocolStdout.write(line)
      shimProtocolStdout.write("\n")
      flushFile(shimProtocolStdout)
    else:
      echo line

else:
  proc firstArgumentIsForAnother*(): bool =
    ## No argument vector on this backend: no argument is another's.
    false

  proc refuseNotAddressed*() =
    ## No argument vector on this backend: nothing to refuse.
    discard

  proc writeShimProtocolLine*(line: string) =
    echo line
