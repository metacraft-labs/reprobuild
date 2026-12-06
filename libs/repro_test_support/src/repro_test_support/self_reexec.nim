## Re-execute this test binary under a wrapper (``unshare``, ``systemd-run``,
## ...) without breaking the runner protocol.
##
## Some tests can only run inside an environment the test process has to
## create around itself: a user namespace in which a second uid exists, a
## network namespace, a delegated cgroup. They re-run their own binary under
## a wrapper that creates it. Two things about WHEN and HOW they do that
## decide whether the runner can still drive the binary:
##
## * NOT AT MODULE INITIALIZATION. In ``--list``, ``--list-json`` and
##   ``--catalog -`` mode the protocol-carrying ``std/unittest`` points the
##   process's descriptor 1 at standard error before the test module's body
##   runs, and keeps the real standard output for the document. A copy
##   started from module scope inherits the redirected descriptor, so its
##   catalog lands on standard error and the runner's probe reads "no catalog
##   document"; a wrapper that does not forward the arguments instead RUNS
##   the cases when it was asked to list them. A listing needs no namespace,
##   so the re-execution belongs to the first case that runs: call this from
##   a suite's ``setup``. Nothing runs a case in a listing, so the listing is
##   answered by this process, from its own registered tests.
## * BY ``exec``, NOT BY SPAWN-AND-``quit``. Replacing the process image
##   leaves exactly one process answering the command line: its exit code is
##   the runner's verdict, its ``NIMTEST_RESULT_FILE`` is the only one
##   written, and no exit hook of this process runs afterwards to add a
##   protocol document or a result of its own.
##
## The copy gets this process's full command line (``--run "<suite>::<test>"``
## or the positional filters), so it runs exactly the cases this one was asked
## to run. The caller marks the copy (an environment variable) so that it does
## not re-execute again.

import std/os

when defined(posix):
  import std/posix

  proc reexecSelfUnder*(wrapper: openArray[string]) =
    ## Replace this process with ``wrapper & [this binary] & its arguments``.
    ## ``wrapper[0]`` is looked up on ``PATH``. Returns only by raising
    ## ``OSError`` when the ``exec`` itself fails.
    doAssert wrapper.len > 0, "reexecSelfUnder needs a wrapper command"
    var argv = @wrapper
    argv.add(getAppFilename())
    argv.add(commandLineParams())
    flushFile(stdout)
    flushFile(stderr)
    let cargv = allocCStringArray(argv)
    discard execvp(cargv[0], cargv)
    let err = osLastError()
    deallocCStringArray(cargv)
    raiseOSError(err, "exec " & argv[0])
