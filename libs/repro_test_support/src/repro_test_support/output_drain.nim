## Read a child's output while the test waits for something else.
##
## A test that starts a process with ``startProcess`` and then polls a file,
## a socket or a status record before reading ``outputStream`` deadlocks as
## soon as the child writes more than the pipe holds: the child blocks in
## ``write`` and never reaches the state the test is waiting for. The pipe
## is not reliably 64 KiB. Linux gives a new pipe a single page once the
## user's pipe buffers pass ``fs.pipe-user-pages-soft`` (pipe(7)), which a
## busy CI host does reach. On 2026-11-16 a ``repro up`` blocked after 8 KiB
## of dev-env progress lines, and two dev-session tests hung on it.
##
## ``startOutputDrain`` reads the stream to its end on a thread of its own
## from the moment the process starts; ``collect`` joins that thread and
## returns everything the child wrote.
##
##   # `up` is the Process the test started
##   let drain = startOutputDrain(up)
##   ... wait for whatever the test needs ...
##   discard up.waitForExit()
##   let output = drain.collect()   # before up.close()
##
## ``collect`` returns once every holder of the pipe's write end has closed
## it. Usually that is the child exiting, but a grandchild that inherited
## the pipe also counts. So call it after the child has exited or been
## terminated, and always before ``close`` on the process (closing the
## stream under a reading thread is undefined).

## The reader thread never holds the output in a Nim string: a string built
## there belongs to that thread's allocator region, and freeing it after the
## thread has exited writes into released memory (a crash on Windows; see
## "WHAT THE READER THREAD READS IS NEVER HELD IN A NIM STRING" in
## ``repro_core/process_streams``). The bytes wait in C-heap memory, and
## ``collect`` copies them into a string on the caller's thread after the
## join -- ``process_streams``' ``BackgroundStreamDrain`` does both.

import repro_core/process_streams
import std/osproc

when not compileOption("threads"):
  {.error: "repro_test_support/output_drain needs --threads:on".}

type
  OutputDrainObj = object
    reader: BackgroundStreamDrain
      ## The reader thread points into this field, so it lives in the ref
      ## object below and never moves.
    finished: bool
    result: BackgroundDrainResult
  OutputDrain* = ref OutputDrainObj
    ## A child's merged output, being read on a thread of its own.

proc startOutputDrain*(process: Process): OutputDrain =
  ## Start reading ``process.outputStream`` to its end in the background.
  ## If a read fails, the reader kills ``process`` so it cannot stay
  ## blocked writing to a pipe nobody reads, and ``collect`` raises.
  result = OutputDrain()
  result.reader.startBackgroundDrain(process.outputStream, process)

proc collect*(drain: OutputDrain): string =
  ## Wait for the child's output to end and return all of it, as a string
  ## owned by the calling thread. Safe to call more than once: each call
  ## returns (or raises) the same thing.
  ##
  ## Raises ``IOError`` when the output could not be read whole -- a read
  ## failed, or the C allocator ran out -- rather than returning a prefix
  ## as if it were everything.
  if not drain.finished:
    drain.result = drain.reader.finishBackgroundDrain()
    drain.finished = true
  if drain.result.readFailed:
    raise newException(IOError, "reading child output: " &
      (if drain.result.failure.len > 0: drain.result.failure
       else: "read failed"))
  if drain.result.outOfMemory:
    raise newException(IOError, "reading child output: out of memory " &
      "after " & $drain.result.text.len & " bytes")
  drain.result.text
