## Reading a running child's merged output pipe WHILE the parent waits for it.
##
## THE DEADLOCK THIS EXISTS FOR
## ============================
##
## A parent that starts a child with its output on a pipe and then waits for
## the child to exit before reading that pipe deadlocks as soon as the child
## has written more than the pipe holds: the child blocks in ``write``, so it
## never exits, and the parent, waiting for the exit, never reads. How much a
## pipe holds is not a constant. Linux gives a new pipe 16 pages (64 KiB), but
## only two pages (8 KiB; one page, 4 KiB, before Linux 5.14) once the user
## owns more pipe pages than
## ``fs.pipe-user-pages-soft`` allows (pipe(7), "/proc/sys/fs/pipe-user-pages-
## soft"), which is an ordinary state on a busy build host. Windows sizes an
## anonymous pipe at ``CreatePipe``'s request, a few KiB for ``osproc``'s
## default. So "the child only prints a few lines" is not a safe argument on
## any host.
##
## WHAT THIS MODULE DOES
## ---------------------
##
## ``ChildOutputPump`` wraps the read end of one pipe. ``pumpAvailable`` takes
## the bytes queued in it NOW, without ever blocking, so a parent that polls a
## child for its exit (a scheduler loop, a deadline loop) calls it on each pass
## and the child can always make progress. ``pumpUntilExit`` is the same loop
## for a caller with nothing else to do.
##
## Two properties the callers rely on:
##
## * BOUNDED MEMORY. The pump keeps the first ``headLimit`` bytes and the last
##   ``tailLimit`` bytes (holding up to twice that before it trims) and counts
##   what it dropped in between; ``text`` joins
##   the two with a line that says how much is missing. The start of a
##   diagnostic is usually its cause and the end its verdict, and a child that
##   writes without end cannot make the parent's memory grow with it.
## * THE END OF THE CHILD, NOT THE END OF THE PIPE. Every process that
##   inherited the write end holds the pipe open, so EOF can come long after
##   the child has exited (a descendant it left running), or never. Once the
##   child has exited, everything IT wrote is already queued in the pipe:
##   ``pumpUntilExit`` takes exactly that, without waiting for EOF, the rule
##   ``process_exec.drainPipesUntilChildExits`` follows for the same reason.
##
## The pump reads the pipe's descriptor or handle directly. A caller that
## uses one must not also read the same ``Process``'s ``outputStream``: the
## stream's own buffer would hold bytes the pump never sees.
##
## References: pipe(7) "Pipe capacity" https://man7.org/linux/man-pages/man7/pipe.7.html;
## poll(2) https://man7.org/linux/man-pages/man2/poll.2.html;
## PeekNamedPipe https://learn.microsoft.com/windows/win32/api/namedpipeapi/nf-namedpipeapi-peeknamedpipe
## (it also reports the bytes queued in an anonymous pipe, and fails with
## ERROR_BROKEN_PIPE once every write handle is closed).

import std/[oserrors, osproc]
from std/os import sleep
from std/times import epochTime

when defined(windows):
  import std/winlean

  proc peekNamedPipe(hNamedPipe: Handle; lpBuffer: pointer;
                     nBufferSize: int32; lpBytesRead: ptr int32;
                     lpTotalBytesAvail: ptr int32;
                     lpBytesLeftThisMessage: ptr int32): int32 {.
    stdcall, dynlib: "kernel32", importc: "PeekNamedPipe", sideEffect.}

  const ErrorBrokenPipe = 109'i32
else:
  import std/posix

const
  DefaultHeadLimit* = 64 * 1024
    ## What ``initChildOutputPump`` keeps of the start of the output.
  DefaultTailLimit* = 64 * 1024
    ## What it keeps of the end.
  ReadChunk = 64 * 1024
  MaxBytesPerPump = 1024 * 1024
    ## One ``pumpAvailable`` call reads at most this much, so a child that
    ## writes without pause cannot keep a scheduler loop inside one call.

type
  ChildOutputPump* = object
    ## The read end of one child pipe, and what has been read from it.
    when defined(windows):
      handle: Handle
    else:
      fd: cint
    active: bool
    headLimit: int
    tailLimit: int
    head: string
    tail: string
    dropped: int64
    total*: int64
      ## Every byte read so far, kept or not.
    eof*: bool
      ## Every write end is closed: nothing more can arrive.

proc initChildOutputPump*(p: Process; headLimit = DefaultHeadLimit;
                          tailLimit = DefaultTailLimit): ChildOutputPump =
  ## A pump over ``p``'s output pipe (stdout, which carries stderr too when
  ## ``p`` was started with ``poStdErrToStdOut``). ``p`` must have been
  ## started without ``poParentStreams``.
  result.headLimit = max(0, headLimit)
  result.tailLimit = max(0, tailLimit)
  when defined(windows):
    result.handle = Handle(outputHandle(p))
  else:
    result.fd = cint(outputHandle(p))
  result.active = true

proc keep(pump: var ChildOutputPump; data: openArray[char]) =
  ## Account ``data`` into the head, then the tail, dropping the middle.
  pump.total += data.len
  var start = 0
  if pump.head.len < pump.headLimit:
    let take = min(pump.headLimit - pump.head.len, data.len)
    let used = pump.head.len
    pump.head.setLen(used + take)
    if take > 0:
      copyMem(addr pump.head[used], unsafeAddr data[0], take)
    start = take
  let rest = data.len - start
  if rest <= 0:
    return
  let used = pump.tail.len
  pump.tail.setLen(used + rest)
  copyMem(addr pump.tail[used], unsafeAddr data[start], rest)
  # Trimmed only once it is twice the limit, so a long run of small reads
  # does not move the tail's bytes on every one.
  if pump.tail.len > 2 * pump.tailLimit:
    let excess = pump.tail.len - pump.tailLimit
    pump.dropped += excess
    if pump.tailLimit > 0:
      moveMem(addr pump.tail[0], addr pump.tail[excess], pump.tailLimit)
    pump.tail.setLen(pump.tailLimit)

proc pumpAvailable*(pump: var ChildOutputPump): int {.raises: [OSError].} =
  ## Read what is queued in the pipe now, never blocking, and return how many
  ## bytes were read (0 when nothing was waiting). Sets ``eof`` once every
  ## write end is closed.
  if not pump.active or pump.eof:
    return 0
  var buf {.noinit.}: array[ReadChunk, char]
  while result < MaxBytesPerPump:
    when defined(windows):
      var available: int32 = 0
      if peekNamedPipe(pump.handle, nil, 0, nil, addr available, nil) == 0:
        let error = osLastError()
        if int32(error) == ErrorBrokenPipe:
          pump.eof = true
          return
        raiseOSError(error)
      if available <= 0:
        return
      var count: int32 = 0
      # At most what PeekNamedPipe reported, so ReadFile returns at once.
      if readFile(pump.handle, addr buf[0], min(int32(ReadChunk), available),
          addr count, nil) == 0:
        let error = osLastError()
        if int32(error) == ErrorBrokenPipe:
          pump.eof = true
          return
        raiseOSError(error)
      if count <= 0:
        return
      pump.keep(buf.toOpenArray(0, int(count) - 1))
      result += int(count)
    else:
      var pfd = TPollfd(fd: pump.fd, events: POLLIN)
      let ready = posix.poll(addr pfd, Tnfds(1), 0)
      if ready < 0:
        if errno == EINTR: continue
        raiseOSError(osLastError())
      if ready == 0 or pfd.revents == 0:
        return
      # POLLIN, POLLHUP or POLLERR: the read returns data, EOF or the error
      # without blocking.
      let n = posix.read(pump.fd, addr buf[0], ReadChunk)
      if n < 0:
        if errno == EINTR: continue
        raiseOSError(osLastError())
      if n == 0:
        pump.eof = true
        return
      pump.keep(buf.toOpenArray(0, n - 1))
      result += n

proc pumpUntilExit*(pump: var ChildOutputPump; p: Process;
                    deadline = 0.0): int {.raises: [OSError].} =
  ## Read ``p``'s pipe while waiting for ``p`` to exit, and return its exit
  ## code. After the exit, take the bytes still queued and stop, without
  ## waiting for EOF (see the module comment). ``deadline`` > 0 is an
  ## ``epochTime()`` instant after which -1 is returned with ``p`` still
  ## running, for the caller to end; 0 waits for as long as ``p`` runs.
  while true:
    let read = pump.pumpAvailable()
    # ``peekExitCode`` reaps on POSIX; ``osproc`` keeps the status, so a
    # later ``waitForExit`` on ``p`` returns the same code at once.
    let code = peekExitCode(p)
    if code != -1:
      # Everything the child wrote before exiting is in the pipe now. One
      # pass can stop at ``MaxBytesPerPump``, so take a few more; the number
      # is bounded because a descendant still holding the write end may keep
      # writing, and what it writes after the child's exit is not the
      # child's output. 16 passes cover 16 MiB, past Linux's default
      # ``fs.pipe-max-size`` of 1 MiB many times over.
      for _ in 0 ..< 16:
        if pump.pumpAvailable() == 0:
          break
      return code
    if deadline > 0.0 and epochTime() >= deadline:
      return -1
    if read == 0:
      sleep(1)

proc text*(pump: ChildOutputPump): string =
  ## What was kept: the head, then a line naming the dropped bytes, if any,
  ## then the last ``tailLimit`` bytes. (``keep`` lets the tail grow to twice
  ## its limit before trimming it; the excess is cut here, so the text never
  ## holds more than ``headLimit + tailLimit`` bytes of output.)
  let excess = max(0, pump.tail.len - pump.tailLimit)
  let dropped = pump.dropped + excess
  result = pump.head
  if dropped > 0:
    if result.len > 0 and result[^1] != '\n':
      result.add('\n')
    result.add("[... " & $dropped & " bytes of output omitted ...]\n")
  if excess < pump.tail.len:
    result.add(pump.tail[excess .. ^1])
