## Running a host Nix command (`nix-store`, `nix`) in BOUNDED time.
##
## ## Why this module exists
##
## A Nix store operation can wait, silently and for as long as it takes,
## behind Nix's garbage collector. Two host conditions cause it:
##
## * another garbage collection holds the global GC lock, and the operation
##   needs it (`--delete`, a collection, a temporary root while a collector
##   runs); Nix prints `waiting for the big garbage collector lock...`;
## * free space on the store is below Nix's `min-free` setting, so EVERY
##   store operation that adds or builds a path first starts an automatic
##   collection (`running auto-GC to free <n> bytes`) and then waits for the
##   GC lock while any other collection on the host holds it. See `min-free`
##   and `max-free` in
##   https://nix.dev/manual/nix/latest/command-ref/conf-file.html#conf-min-free
##
## Nothing in the caller can see either condition. Before this module every
## `nix-store` call reprobuild made — registering GC roots, a worker's lease
## closure, a bundle's Nix half — and every test fixture that added a path
## waited with no bound and no report: a test ran into its per-test timeout
## and an engine step looked hung.
##
## ## What it does
##
## `runHostNix` runs the command directly (`argv`, no shell), with the
## caller's environment minus loader controls (`hostNixEnvironment`), and
## reads its output WHILE it runs, so it can see Nix announce the wait. Two
## bounds apply:
##
## * the GC-wait bound (`nixGcWaitLimit`, default `DefaultNixGcWaitLimit`,
##   overridden by `REPRO_NIX_GC_WAIT_LIMIT_S`): once the output shows one of
##   `NixGcWaitMarkers`, the process must exit within the bound or it is
##   stopped (SIGTERM, then SIGKILL after `NixStopGrace`);
## * an optional overall bound, for calls that are cheap by contract (root
##   registration of existing paths, `-qR`, `--check-validity`, a fixture's
##   `--add` of a small file): `DefaultCheapNixCallLimit`.
##
## The result says which bound tripped, if any, and quotes the GC line Nix
## printed. `boundDiagnostic` renders the report: the command, how long it
## waited, the quoted line, the host condition and the remedy. A call whose
## overall bound trips WITHOUT a GC line is reported as a stall of the call
## itself; the garbage collector is not blamed for it.
##
## Stopping the client is safe: a `nix-store` waiting for the GC lock holds
## nothing, and Nix treats SIGTERM as an interrupt that it cleans up after
## (an interrupted collection leaves the store consistent; it is how
## `nix-collect-garbage` is cancelled with Ctrl-C).
##
## ## What it does not do
##
## It never runs a collection, never changes `min-free`, and never retries:
## a call that tripped a bound is reported, and the caller decides (root
## registration treats it as a traced rooting failure, a fixture fails with
## the diagnostic).
##
## On a non-POSIX host (Windows) the command runs to completion without the
## bounds: Nix's store CLI does not run there natively, so no caller reaches
## this path on Windows today; the fallback keeps the module compiling.

import std/[monotimes, os, osproc, streams, strtabs, strutils, times]
when defined(posix):
  import std/posix

import ./ambient_execution
import ./process_close
import ./process_env
when not defined(posix):
  from ./process_streams import drainStream
  when compileOption("threads"):
    from ./process_streams import drainStdoutAndStderr

const
  NixGcWaitLimitEnv* = "REPRO_NIX_GC_WAIT_LIMIT_S"
    ## Seconds (a positive decimal number) a host Nix call may keep running
    ## after it printed a GC wait line. Unset, empty, non-numeric or not
    ## positive: `DefaultNixGcWaitLimit`. Tests set it short so a fake
    ## `nix-store` that waits forever is stopped quickly.
  DefaultNixGcWaitLimit* = initDuration(seconds = 120)
    ## Long enough for a collection that is merely finishing to let the call
    ## through (measured on a host below `min-free`: four `--add-root` calls
    ## printed both lines and completed within seconds once the other
    ## collection ended), and short enough to leave a test's 600 s per-test
    ## bound (`scripts/run_tests.sh`) room to report what happened instead of
    ## being killed silently. A host that needs longer is one whose every
    ## store call waits that long; that is the condition worth reporting.
  DefaultCheapNixCallLimit* = initDuration(seconds = 300)
    ## The overall bound for calls that are cheap by contract: registering
    ## roots for paths that already exist, `-qR`, `--check-validity`, adding
    ## a small file. Each is a database lookup or a small write that takes
    ## well under a second on a healthy host, even for a closure of thousands
    ## of paths, so five minutes is two orders of magnitude of headroom: only
    ## a stalled call reaches it. Longer than the GC-wait bound, so a call
    ## that is waiting for the collector is reported as that.
  NixStopGrace* = initDuration(seconds = 5)
    ## Between SIGTERM and SIGKILL when a bound trips: time for Nix to handle
    ## the interrupt and exit on its own.
  NixGcWaitMarkers* = [
    "waiting for the big garbage collector lock",
    "running auto-GC to free",
    "waiting for auto-GC to finish"]
    ## What Nix prints when a store operation waits for, or starts, a
    ## garbage collection (`src/libstore/gc.cc`,
    ## https://github.com/NixOS/nix/blob/master/src/libstore/gc.cc). Matched
    ## as substrings of the output.
  PollSliceMs = 100
    ## Longest single `poll`: how often an exited child or a passed deadline
    ## is noticed when the child is silent.
  PostExitDrainLimit = initDuration(seconds = 2)
    ## After the child exited, how long to keep reading a pipe that has not
    ## reached end of input. A descendant that inherited the pipe can keep it
    ## open past the child's exit; the call's outcome is decided by then.

type
  HostNixBound* = enum
    ## Which bound stopped a call.
    hnbNone = "none"
      ## None: the call exited on its own.
    hnbGcWait = "gc-wait"
      ## Nix printed a GC wait line and the call outlived the GC-wait bound.
    hnbOverall = "overall"
      ## The call outlived its overall bound.

  HostNixResult* = object
    ## What `runHostNix` saw.
    command*: seq[string]
      ## `exe` and its arguments, for the diagnostic.
    output*: string
      ## stdout, with stderr merged into it when the call merged them.
    errorOutput*: string
      ## stderr, when the call kept it separate; "" otherwise.
    exitCode*: int
      ## The exit code; for a child stopped by a signal, 128 + the signal
      ## (osproc's `exitStatusLikeShell`).
    tripped*: HostNixBound
      ## Which bound stopped the call, `hnbNone` when none did.
    gcWaitLine*: string
      ## The first output line carrying a `NixGcWaitMarkers` entry, "" when
      ## Nix printed none.
    gcWaitSeenAfter*: Duration
      ## When `gcWaitLine` appeared, from the start of the call.
    elapsed*: Duration
      ## From the start of the call until it was reaped.
    gcWaitLimit*: Duration
      ## The GC-wait bound in force (non-positive: none).
    overallLimit*: Duration
      ## The overall bound in force (non-positive: none).

  HostNixBoundError* = object of CatchableError
    ## Raised by `runHostNixOrRaise` when a bound tripped; the message is
    ## `boundDiagnostic`.

proc hostNixEnvironment*(): StringTableRef =
  ## The caller's environment minus loader controls. A build may run with a
  ## provisioned profile's `LD_LIBRARY_PATH` / `DYLD_*` exported, and Nix is
  ## a host bootstrap tool that must not load those libraries (the same
  ## reason `repro_tool_profiles.systemToolEnv` drops them).
  result = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    result[key] = value
  dropLoaderControls(result)

proc parseGcWaitLimit*(text: string): Duration =
  ## `text` as a `REPRO_NIX_GC_WAIT_LIMIT_S` value: seconds, a positive
  ## decimal number. Anything else is `DefaultNixGcWaitLimit`: a malformed
  ## override must not turn the bound off.
  let t = text.strip()
  if t.len == 0:
    return DefaultNixGcWaitLimit
  try:
    let seconds = parseFloat(t)
    if seconds > 0 and seconds < 1e9:
      return initDuration(milliseconds = int64(seconds * 1000.0 + 0.5))
  except ValueError:
    discard
  DefaultNixGcWaitLimit

proc nixGcWaitLimit*(): Duration =
  ## The GC-wait bound in force: `REPRO_NIX_GC_WAIT_LIMIT_S`, else
  ## `DefaultNixGcWaitLimit`. Read per call, so a test that sets the variable
  ## affects the calls it makes after.
  parseGcWaitLimit(getEnv(NixGcWaitLimitEnv))

proc findGcWaitLine(text: string; scanFrom: int): string =
  ## The full line of `text` holding the first `NixGcWaitMarkers` entry that
  ## starts at or after `scanFrom`, or "". The caller passes the previous
  ## length minus the longest marker, so a marker split across two reads is
  ## still found and nothing is scanned twice more than that.
  var best = -1
  for marker in NixGcWaitMarkers:
    let at = text.find(marker, max(0, scanFrom))
    if at >= 0 and (best < 0 or at < best):
      best = at
  if best < 0:
    return ""
  var first = best
  while first > 0 and text[first - 1] notin {'\n', '\r'}:
    dec first
  var last = best
  while last < text.len and text[last] notin {'\n', '\r'}:
    inc last
  text[first ..< last].strip()

const LongestMarker = max([NixGcWaitMarkers[0].len, NixGcWaitMarkers[1].len,
                           NixGcWaitMarkers[2].len])

proc seconds(d: Duration): string =
  ## `d` as seconds with one decimal ("120.0 s").
  formatFloat(d.inMilliseconds.float / 1000.0, ffDecimal, 1) & " s"

proc commandLine*(command: openArray[string]; maxArgs = 8): string =
  ## `command` for a diagnostic: shell-quoted, with the arguments after the
  ## first `maxArgs` summarised (a root registration carries hundreds of
  ## store paths).
  for i, a in command:
    if i > maxArgs:
      result.add(" … (" & $(command.len - i) & " more argument" &
        (if command.len - i == 1: "" else: "s") & ")")
      break
    if i > 0:
      result.add(' ')
    result.add(quoteShell(a))

proc outputTail(r: HostNixResult; lines = 6): string =
  ## The last `lines` non-empty lines of what the call printed (stderr when
  ## kept separate, it is where Nix reports), for the diagnostic.
  let text = if r.errorOutput.strip().len > 0: r.errorOutput else: r.output
  var kept: seq[string] = @[]
  for line in text.strip().splitLines():
    if line.strip().len > 0:
      kept.add(line)
  kept[max(0, kept.len - lines) .. ^1].join("\n")

proc boundDiagnostic*(r: HostNixResult): string =
  ## What to tell the operator about a call a bound stopped, or "" when none
  ## did. Names the command, how long it ran, the GC line Nix printed (when
  ## it printed one), the host condition behind such a line and the remedy.
  ## A call the overall bound stopped without a GC line is reported as a
  ## stall of the call itself.
  if r.tripped == hnbNone:
    return ""
  let cmd = "`" & commandLine(r.command) & "`"
  if r.gcWaitLine.len > 0:
    let which =
      if r.tripped == hnbGcWait:
        "the GC-wait bound of " & seconds(r.gcWaitLimit) & " (" &
          NixGcWaitLimitEnv & " overrides it)"
      else:
        "its overall bound of " & seconds(r.overallLimit)
    result = cmd & " was stopped after " & seconds(r.elapsed) &
      ": it was waiting for Nix's garbage collector. Nix printed \"" &
      r.gcWaitLine & "\" " & seconds(r.gcWaitSeenAfter) &
      " into the call, and the call had not finished within " & which &
      ". Host condition: another garbage collection holds Nix's GC lock, " &
      "or free space on the Nix store is below Nix's `min-free` setting, " &
      "so every store operation starts an automatic collection and waits " &
      "for that lock (https://nix.dev/manual/nix/latest/command-ref/" &
      "conf-file.html#conf-min-free). Remedy: wait for the running " &
      "collection to finish, or lower `min-free` below the store's normal " &
      "free space (in nix.conf), then retry."
  else:
    result = cmd & " did not finish within its overall bound of " &
      seconds(r.overallLimit) & " and was stopped. Nix printed no " &
      "garbage-collector wait, so the garbage collector is not what it was " &
      "waiting for: the call itself stalled."
  let tail = outputTail(r)
  if tail.len > 0:
    result.add(" Last output:\n" & tail)

when defined(posix):
  proc setNonBlocking(fd: cint) =
    ## O_NONBLOCK on `fd`, so a write never blocks the loop. Raises OSError.
    let flags = fcntl(fd, F_GETFL)
    if flags < 0 or fcntl(fd, F_SETFL, flags or O_NONBLOCK) < 0:
      raiseOSError(osLastError())

  proc signalChild(p: Process; hard: bool) =
    ## SIGTERM (`hard = false`) or SIGKILL. A child that already exited
    ## makes `kill` fail; that is the outcome wanted, so it is not an error.
    try:
      if hard: p.kill() else: p.terminate()
    except OSError:
      discard

  type
    Reader = object
      fd: cint          ## -1 once end of input was read
      text: string

  proc readAvailable(r: var Reader) =
    ## One `read` from a pipe `poll` reported readable (or hung up). End of
    ## input or an error other than EINTR/EAGAIN ends the reader.
    var buffer: array[32 * 1024, char]
    let n = posix.read(r.fd, addr buffer[0], buffer.len)
    if n > 0:
      let used = r.text.len
      r.text.setLen(used + n)
      copyMem(addr r.text[used], addr buffer[0], n)
    elif n == 0:
      r.fd = -1
    else:
      let err = errno
      if err != EINTR and err != EAGAIN and err != EWOULDBLOCK:
        r.fd = -1

  proc runPosix(exe: string; args: openArray[string]; stdinData: string;
                mergeStderr: bool; overallLimit, gcWaitLimit: Duration;
                env: StringTableRef; result: var HostNixResult) =
    var options: set[ProcessOption] = {poUsePath}
    if mergeStderr:
      options.incl(poStdErrToStdOut)
    var p = uncontrolledStartProcess(exe, args = args, env = env,
      options = options)
    # SIGPIPE: a child that exits without reading its stdin turns our write
    # into SIGPIPE, whose default action kills THIS process. The signal is
    # sent to the writing thread, so it is blocked on this thread only (never
    # a process-wide disposition change, which would race the engine's other
    # threads) and a SIGPIPE it left pending is consumed before unblocking.
    var pipeSet, previousMask: Sigset
    discard sigemptyset(pipeSet)
    discard sigaddset(pipeSet, SIGPIPE)
    let masked = stdinData.len > 0 and
      pthread_sigmask(SIG_BLOCK, pipeSet, previousMask) == 0
    try:
      let start = getMonoTime()
      var output = Reader(fd: p.outputHandle.cint)
      var errors = Reader(fd: if mergeStderr: -1.cint else: p.errorHandle.cint)
      # Input: written from the loop, never all at once, so a child that
      # prints before it reads cannot deadlock against a full stdin pipe.
      var inputFd = -1.cint
      var written = 0
      if stdinData.len > 0:
        inputFd = p.inputHandle.cint
        setNonBlocking(inputFd)
      else:
        # EOF at once: Nix never waits on an input it was given nothing for.
        p.inputStream.close()
      var scanned = 0
      var exited = false
      var exitedAt: MonoTime
      var stopAt: MonoTime        # when SIGTERM was sent, if it was
      var stopping = false
      var killed = false
      while true:
        # 1. Did the child exit? (osproc records the status; `waitForExit`
        #    below then returns it without waiting again.)
        if not exited and p.peekExitCode() != -1:
          exited = true
          exitedAt = getMonoTime()
        let now = getMonoTime()
        if exited:
          if output.fd < 0 and errors.fd < 0:
            break
          if now - exitedAt > PostExitDrainLimit:
            break
        # 2. A GC wait line? Scan only what arrived since the last scan.
        if result.gcWaitLine.len == 0:
          let watched = if mergeStderr: output.text else: errors.text
          if watched.len > scanned:
            let line = findGcWaitLine(watched, scanned - LongestMarker)
            if line.len > 0:
              result.gcWaitLine = line
              result.gcWaitSeenAfter = now - start
            scanned = watched.len
        # 3. A bound passed? Stop the child: SIGTERM, SIGKILL after the grace.
        if not exited:
          if not stopping:
            if result.gcWaitLine.len > 0 and gcWaitLimit > DurationZero and
                now - start - result.gcWaitSeenAfter > gcWaitLimit:
              result.tripped = hnbGcWait
            elif overallLimit > DurationZero and now - start > overallLimit:
              result.tripped = hnbOverall
            if result.tripped != hnbNone:
              stopping = true
              stopAt = now
              signalChild(p, hard = false)
          elif not killed and now - stopAt > NixStopGrace:
            killed = true
            signalChild(p, hard = true)
        # 4. Service the pipes for at most one slice.
        var fds: array[3, TPollfd]
        var count = 0
        var outSlot, errSlot, inSlot = -1
        if output.fd >= 0:
          fds[count] = TPollfd(fd: output.fd, events: POLLIN)
          outSlot = count
          inc count
        if errors.fd >= 0:
          fds[count] = TPollfd(fd: errors.fd, events: POLLIN)
          errSlot = count
          inc count
        if inputFd >= 0:
          fds[count] = TPollfd(fd: inputFd, events: POLLOUT)
          inSlot = count
          inc count
        if count == 0:
          # Nothing left to read or write: only the exit is awaited.
          sleep(10)
          continue
        let ready = poll(addr fds[0], Tnfds(count), PollSliceMs.cint)
        if ready < 0:
          if errno == EINTR:
            continue
          raiseOSError(osLastError())
        if ready == 0:
          continue
        if outSlot >= 0 and fds[outSlot].revents != 0:
          output.readAvailable()
        if errSlot >= 0 and fds[errSlot].revents != 0:
          errors.readAvailable()
        if inSlot >= 0 and fds[inSlot].revents != 0:
          var closeInput = (fds[inSlot].revents and (POLLERR or POLLHUP)) != 0
          if not closeInput:
            let n = posix.write(inputFd, unsafeAddr stdinData[written],
              stdinData.len - written)
            if n > 0:
              written += n
              closeInput = written >= stdinData.len
            elif n < 0 and errno notin [EINTR, EAGAIN, EWOULDBLOCK]:
              # EPIPE (the child closed its stdin) or worse: stop writing;
              # the exit code is the verdict.
              closeInput = true
          if closeInput:
            inputFd = -1
            # Through the stream, so `closeProcessOnce` later finds it
            # closed and does not close the descriptor a second time.
            try:
              p.inputStream.close()
            except CatchableError:
              discard
      result.exitCode = p.waitForExit()
      result.elapsed = getMonoTime() - start
      result.output = move(output.text)
      result.errorOutput = move(errors.text)
      if result.gcWaitLine.len == 0:
        # A line that arrived in the final reads, after the last scan.
        let watched = if mergeStderr: result.output else: result.errorOutput
        let line = findGcWaitLine(watched, scanned - LongestMarker)
        if line.len > 0:
          result.gcWaitLine = line
          result.gcWaitSeenAfter = result.elapsed
    except CatchableError:
      # Never leave a child running behind an exception.
      signalChild(p, hard = true)
      try:
        discard p.waitForExit()
      except CatchableError:
        discard
      raise
    finally:
      if masked:
        if sigismember(previousMask, SIGPIPE) == 0:
          var pending: Sigset
          if sigpending(pending) == 0 and sigismember(pending, SIGPIPE) == 1:
            var sig: cint
            discard sigwait(pipeSet, sig)
        var ignored: Sigset
        discard pthread_sigmask(SIG_SETMASK, previousMask, ignored)
      closeProcessOnce(p)

proc runHostNix*(exe: string; args: openArray[string]; stdinData = "";
                 mergeStderr = true; overallLimit = DurationZero;
                 gcWaitLimit = nixGcWaitLimit();
                 env: StringTableRef = nil): HostNixResult =
  ## Run the host Nix command `exe args…` directly (no shell), feeding it
  ## `stdinData`, and return what it printed and how it ended.
  ##
  ## * `mergeStderr`: stderr goes into `output` (the default, for calls whose
  ##   output is only shown); false keeps it in `errorOutput`, for a caller
  ##   that parses stdout. Either way both pipes are drained while the child
  ##   runs, so a chatty child never blocks on a full pipe.
  ## * `overallLimit`: positive for a call that is cheap by contract
  ##   (`DefaultCheapNixCallLimit`); `DurationZero` for none.
  ## * `gcWaitLimit`: the GC-wait bound; `nixGcWaitLimit()` unless a caller
  ##   has a reason to differ. Non-positive turns it off.
  ## * `env`: `hostNixEnvironment()` when nil.
  ##
  ## Raises OSError when the command cannot be started. A bound that trips
  ## is NOT an exception: `tripped` says so and `boundDiagnostic` renders it
  ## (`runHostNixOrRaise` raises it instead).
  ##
  ## Released with `closeProcessOnce`: the build engine roots outputs from
  ## its scheduler thread while the worker pool is live, where
  ## `osproc.close`'s second close of a merged descriptor can close another
  ## thread's file (see `process_close`).
  ##
  ## Uncontrolled deliberately: this is the developer's own Nix, talking to
  ## the developer's own store, and no execution profile exists for it.
  result.command = @[exe] & @args
  result.overallLimit = overallLimit
  result.gcWaitLimit = gcWaitLimit
  let childEnv = if env.isNil: hostNixEnvironment() else: env
  when defined(posix):
    runPosix(exe, args, stdinData, mergeStderr, overallLimit, gcWaitLimit,
      childEnv, result)
  else:
    let start = getMonoTime()
    var options: set[ProcessOption] = {poUsePath}
    when compileOption("threads"):
      if mergeStderr:
        options.incl(poStdErrToStdOut)
    else:
      options.incl(poStdErrToStdOut)
    var p = uncontrolledStartProcess(exe, args = args, env = childEnv,
      options = options)
    try:
      if stdinData.len > 0:
        p.inputStream.write(stdinData)
      p.inputStream.close()
      if poStdErrToStdOut in options:
        result.output = drainStream(p.outputStream)
      else:
        when compileOption("threads"):
          (result.output, result.errorOutput) = drainStdoutAndStderr(p)
      result.exitCode = p.waitForExit()
      result.elapsed = getMonoTime() - start
    finally:
      closeProcessOnce(p)

proc runHostNixOrRaise*(exe: string; args: openArray[string]; stdinData = "";
                        mergeStderr = true; overallLimit = DurationZero;
                        gcWaitLimit = nixGcWaitLimit();
                        env: StringTableRef = nil): HostNixResult =
  ## `runHostNix`, raising `HostNixBoundError` with `boundDiagnostic` when a
  ## bound tripped. For callers, test fixtures among them, for which a
  ## stopped call is a failure to report as it is; the exit code of a call
  ## that ran to completion is still the caller's to judge.
  result = runHostNix(exe, args, stdinData, mergeStderr, overallLimit,
    gcWaitLimit, env)
  if result.tripped != hnbNone:
    raise newException(HostNixBoundError, boundDiagnostic(result))
