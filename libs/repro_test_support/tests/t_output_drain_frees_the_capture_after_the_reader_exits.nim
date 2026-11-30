## REGRESSION: ``output_drain`` must not build the child's output on its
## reader thread's heap. ``startOutputDrain`` reads the
## child's output on a thread of its own and ``collect`` hands it to the
## caller after ``joinThread``. If the reader builds that output as a Nim
## string, the string's chunks belong to the READER's allocator region, a
## thread-local variable. Freeing the string after the reader has exited
## makes ORC's ``rawDealloc`` write into the dead thread's region
## (``addToSharedFreeList`` / ``addToSharedFreeListBigChunks``), which is
## released memory. ``repro_core/process_streams`` explains the mechanism.
##
## How the fault is made deterministic on every platform:
##
## * On Windows the loader frees a thread's TLS block at thread exit, so the
##   free faults in a fresh process (measured for the same defect in
##   ``libs/repro_core/tests/t_n51_drain_process_stream.nim``).
## * On Linux, glibc keeps the static TLS block inside the thread's stack
##   mapping and normally CACHES exited threads' stacks (40 MiB by default),
##   so the write lands in still-mapped memory and silently corrupts it.
##   The child below runs with ``GLIBC_TUNABLES=glibc.pthread.stack_cache_size=0``
##   (glibc >= 2.34, https://www.gnu.org/software/libc/manual/html_node/POSIX-Thread-Tunables.html),
##   which makes ``pthread_join`` unmap the reader's stack -- and its TLS --
##   at once, so the same write faults with SIGSEGV. Other platforms ignore
##   the variable.
##
## Which case faults where: measured on x86_64-linux (glibc 2.40, the
## reprobuild dev shell's Nim 2.3.1) against the unfixed drain at reprobuild
## ``56cb17f99``, "a few bytes" died with SIGSEGV in ``addToSharedFreeList``
## in all five fresh processes. "empty output" allocates nothing on the
## reader and so has nothing to free across threads, and the 600 KB capture
## is a big chunk whose cross-thread free did not fault there; both stay as
## coverage of the copy-out (every byte, and the second ``collect``), and the
## big one is the shape the issue names for Windows.
##
## No mocks: a real child process writes real bytes through a real pipe,
## and the observable is whether the capturing process survives the free.
## Each capture runs in a FRESH process (``--capture-once``) because
## whether a write into released memory faults depends on the heap's state;
## the capturing process's exit code is the assertion, and its byte
## comparison keeps the capture honest.
import std/[os, osproc, strtabs, strutils, unittest]
from repro_core/process_streams import drainStream
import repro_test_support/output_drain

const PieceBytes = 4096

proc expected(bytes: int): string = repeat('d', bytes)

if paramCount() == 2 and paramStr(1) == "--emit":
  # The grandchild: write the requested bytes to stdout in pipe-sized pieces.
  var left = parseInt(paramStr(2))
  while left > 0:
    let n = min(left, PieceBytes)
    stdout.write(repeat('d', n))
    left -= n
  stdout.flushFile()
  quit(0)

proc captureOnce(bytes: int): int =
  ## The capturing child: drain a grandchild with ``startOutputDrain``,
  ## check every byte, then let the captured string be destroyed when this
  ## proc returns -- AFTER the reader thread has been joined and has exited.
  ## That destruction is the free that faults when the reader owns it.
  let p = startProcess(getAppFilename(), args = @["--emit", $bytes],
    options = {})
  try:
    let drain = startOutputDrain(p)
    let exitCode = p.waitForExit()
    let output = drain.collect()
    if exitCode != 0:
      echo "emitter exited ", exitCode
      return 2
    if output != expected(bytes):
      echo "capture differs: ", output.len, " of ", bytes, " bytes"
      return 3
    # A second ``collect`` returns the same bytes (documented as safe).
    if drain.collect() != output:
      echo "second collect differs"
      return 4
  finally:
    p.close()
  0

if paramCount() == 2 and paramStr(1) == "--capture-once":
  quit(captureOnce(parseInt(paramStr(2))))

const FreshProcessRuns = 5

proc captureInFreshProcesses(bytes: int):
    seq[tuple[output: string; exitCode: int]] =
  var env = newStringTable(modeCaseSensitive)
  for name, value in envPairs():
    env[name] = value
  env["GLIBC_TUNABLES"] = "glibc.pthread.stack_cache_size=0"
  for _ in 1 .. FreshProcessRuns:
    let p = startProcess(getAppFilename(), args = @["--capture-once", $bytes],
      env = env, options = {poStdErrToStdOut})
    try:
      let output = drainStream(p.outputStream)
      result.add((output: output, exitCode: p.waitForExit()))
    finally:
      p.close()

suite "repro_test_support/output_drain: the capture outlives the reader":
  test "empty output":
    for run in captureInFreshProcesses(0):
      checkpoint(run.output)
      check run.exitCode == 0

  test "a few bytes":
    for run in captureInFreshProcesses(100):
      checkpoint(run.output)
      check run.exitCode == 0

  test "several allocator chunks, past any pipe buffer":
    # 600 KB: past the 64 KiB pipe buffer, and big enough that the string's
    # storage is a big chunk of the reader's region.
    for run in captureInFreshProcesses(600_000):
      checkpoint(run.output)
      check run.exitCode == 0
