## The bounds a queued-sleep build's build-wait pressure must fall within,
## derived from when its actions actually ran.
##
## `tests/integration/t_build_wait_pressure_reported*.nim` run three
## `fixture-sleep` actions of one CPU each against a one-CPU `runquotad`, so
## they run one after another and the build is held up (*some*) from the
## offer until the third action's grant. How long that is depends on how
## long each action took, monitor and process start-up included, and that
## depends on the host's load: a fixed window (2.8-4.5 s) failed on a loaded
## host where each action took about 2.5 s, although the measured *some* was
## right for the durations the actions had.
##
## So the fixture stamps its own start and end on the monotonic clock the
## engine's pressure tracker reads (`getMonoTime`: `CLOCK_MONOTONIC` on
## Linux, `mach_absolute_time` on macOS, `QueryPerformanceCounter` on
## Windows, each one clock for every process of the host), and the test
## takes one stamp of its own before `runBuild`.
##
## The definitions, as `repro_runquota/build_pressure` implements them: a
## command is held up at level 1 while it is ready (offered, waiting for
## its lease) and, while it runs, at its slowdown against the daemon's
## expected uncontended duration, or 0 when the daemon knows none (as here:
## capture is off, so the reports are queue-only). *some* integrates the
## largest level over the ready-or-running commands, *full* the smallest;
## an instant with none counts in neither. So:
##
## * The window *some* counts is [offer, grant of the last action]. The
##   offer comes after the test's stamp, and the last grant before its
##   action's process starts, so *some* <= start(third) - beforeBuild.
## * The last action is ready, so the build is held up, at least from the
##   first action's start until the second's end: its lease is granted only
##   after the second action's lease is released, which is after that
##   process exits. So *some* >= end(second) - start(first). This assumes
##   the engine marks all three ready before the first fixture's sleep
##   starts. It is not ordered by construction: the engine stamps an
##   offered batch ready after the offer returns, and by then the first
##   grant may have launched its process. It holds because starting a
##   monitored process and reaching the fixture's first stamp takes far
##   longer than the rest of that loop.
## * *full* counts only instants in which no command runs (a running
##   command's level is 0 while the daemon knows no expected duration, and
##   the minimum over ready-or-running commands is then 0). A command runs
##   at least while its process does, so *full* is at most the time in
##   [beforeBuild, start(third)] that no fixture process covers.
##
## Each bound is a fact about the schedule that actually ran, so it holds on
## a quiet host and a loaded one alike, and stays as tight as the schedule.

import std/[algorithm, monotimes, os, strutils, times]

type
  SleepSpan* = object
    ## One `fixture-sleep` run, in monotonic microseconds.
    startMicros*: int64
    endMicros*: int64

  QueuedSleepBounds* = object
    ## The bounds `queuedSleepBounds` derives for one build; every figure in
    ## microseconds.
    someLow*: int64
    someHigh*: int64
    fullHigh*: int64
    sequential*: bool
      ## The spans did not overlap: each began at or after the previous one
      ## ended. The bounds above assume it; a one-CPU budget enforces it.

const
  # The daemon integrates *some* and *full* in floating point and reports
  # whole microseconds; this absorbs that rounding and nothing else.
  RoundingSlackMicros = 1_000'i64

proc monotonicMicros*(): int64 =
  ## Now, on the clock the engine stamps its pressure tracker with
  ## (`repro_build_engine`'s `pressureNowMicros`).
  (getMonoTime() - MonoTime()).inMicroseconds

proc runSleepFixture*(millis: int; output: string) =
  ## The `fixture-sleep <millis> <output>` action: sleep, then write
  ## `<start> <end>` (monotonic microseconds) to `output`.
  let started = monotonicMicros()
  sleep(millis)
  let ended = monotonicMicros()
  writeFile(output, $started & " " & $ended & "\n")

proc readSleepSpan*(output: string): SleepSpan =
  ## The span a `runSleepFixture` run wrote to `output`. Raises `ValueError`
  ## when the file does not hold two integers.
  let fields = readFile(output).strip.splitWhitespace
  if fields.len != 2:
    raise newException(ValueError,
      "sleep fixture output is not '<start> <end>': " & output)
  SleepSpan(startMicros: parseBiggestInt(fields[0]),
    endMicros: parseBiggestInt(fields[1]))

proc queuedSleepBounds*(beforeBuildMicros: int64;
                        spans: openArray[SleepSpan]): QueuedSleepBounds =
  ## The bounds for a build of exactly three queued sleeps whose runs were
  ## `spans` (any order), started after `beforeBuildMicros`. Raises
  ## `ValueError` for any other number of spans.
  if spans.len != 3:
    raise newException(ValueError,
      "expected three sleep spans, got " & $spans.len)
  var ordered = @spans
  ordered.sort(proc (a, b: SleepSpan): int = cmp(a.startMicros, b.startMicros))
  result.sequential = ordered[0].startMicros >= beforeBuildMicros and
    ordered[1].startMicros >= ordered[0].endMicros and
    ordered[2].startMicros >= ordered[1].endMicros
  result.someLow = ordered[1].endMicros - ordered[0].startMicros -
    RoundingSlackMicros
  result.someHigh = ordered[2].startMicros - beforeBuildMicros +
    RoundingSlackMicros
  let running = (ordered[0].endMicros - ordered[0].startMicros) +
    (ordered[1].endMicros - ordered[1].startMicros)
  result.fullHigh = result.someHigh - running
