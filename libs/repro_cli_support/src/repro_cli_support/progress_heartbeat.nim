## A "still working" line for a build whose progress is written to a log.
##
## When stderr is not a terminal (a CI log, a pipe, ``2>&1`` into a file) the
## build's phases are written as whole lines (``renderPhase``), so the log
## says which step the time went to. One step can still run for a long time
## on its own: on a loaded CI runner the interface extraction of a single
## cross-repo producer, a ``nim c`` of its ``repro.nim``, took four minutes,
## and a cold codetracer build extracts one per sibling. Measured 2026-11-28
## on codetracer CI (repro 0.2.36): a ``ct-build`` job sat on one
## "loading project interface" line for 88 minutes until its bound killed it,
## and a ``story-parity`` job printed nothing for 45 minutes. Both were
## working, and neither log could tell that from a hang.
##
## This module keeps one background thread that, while a phase is current
## and nothing else has been written for ``interval``, writes
##
##   repro: still <phase> (<elapsed> in this step)
##
## and repeats it every ``interval``. It knows nothing about the build: the
## renderer reports each phase (``noteHeartbeatPhase``) and every other line
## it writes (``noteHeartbeatOutput``), and clears the phase when the build's
## progress output ends (``clearHeartbeatPhase``).
##
## ``REPRO_PROGRESS_HEARTBEAT_SECONDS`` sets the interval (default 60);
## ``0`` turns the heartbeat off.
##
## The state crosses threads, so it is plain data under one lock: the phase
## is a fixed-size byte buffer rather than a garbage-collected string.

import std/[locks, monotimes, os, strutils, times]

const
  heartbeatEnvVar* = "REPRO_PROGRESS_HEARTBEAT_SECONDS"
  defaultHeartbeatSeconds* = 60
  heartbeatPrefix* = "repro: still "
  maxPhaseBytes = 512

type
  HeartbeatState = object
    lock: Lock
    phase: array[maxPhaseBytes, char]
    phaseLen: int
    phaseSinceNs: int64
    lastOutputNs: int64
    intervalNs: int64
    started: bool

var
  heartbeat: HeartbeatState
  heartbeatThread: Thread[void]
  heartbeatInit {.global.} = false

proc heartbeatIntervalSeconds*(): int =
  ## ``REPRO_PROGRESS_HEARTBEAT_SECONDS`` when it is a non-negative integer,
  ## otherwise the default. ``0`` disables the heartbeat.
  let raw = getEnv(heartbeatEnvVar, "").strip()
  if raw.len == 0:
    return defaultHeartbeatSeconds
  try:
    let parsed = parseInt(raw)
    if parsed >= 0: parsed else: defaultHeartbeatSeconds
  except ValueError:
    defaultHeartbeatSeconds

proc nowNs(): int64 = getMonoTime().ticks

proc formatElapsed*(ns: int64): string =
  ## ``45s``, ``4m05s``, ``1h28m``.
  let secs = int(ns div 1_000_000_000)
  if secs < 60:
    $secs & "s"
  elif secs < 3600:
    $(secs div 60) & "m" & align($(secs mod 60), 2, '0') & "s"
  else:
    $(secs div 3600) & "h" & align($((secs mod 3600) div 60), 2, '0') & "m"

proc heartbeatLine*(phase: string; elapsedNs: int64): string =
  heartbeatPrefix & phase & " (" & formatElapsed(elapsedNs) & " in this step)"

proc heartbeatLoop() {.thread.} =
  while true:
    sleep(1000)
    var line = ""
    withLock heartbeat.lock:
      if heartbeat.phaseLen > 0 and heartbeat.intervalNs > 0:
        let now = nowNs()
        if now - heartbeat.lastOutputNs >= heartbeat.intervalNs:
          var phase = newString(heartbeat.phaseLen)
          for i in 0 ..< heartbeat.phaseLen:
            phase[i] = heartbeat.phase[i]
          line = heartbeatLine(phase, now - heartbeat.phaseSinceNs)
          heartbeat.lastOutputNs = now
    if line.len > 0:
      try:
        stderr.writeLine(line)
        stderr.flushFile()
      except IOError, OSError:
        discard

proc ensureHeartbeat(): bool =
  ## Starts the thread on first use. False when the heartbeat is disabled.
  if not heartbeatInit:
    initLock(heartbeat.lock)
    heartbeatInit = true
  let seconds = heartbeatIntervalSeconds()
  withLock heartbeat.lock:
    heartbeat.intervalNs = int64(seconds) * 1_000_000_000
  if seconds <= 0:
    return false
  if not heartbeat.started:
    heartbeat.started = true
    createThread(heartbeatThread, heartbeatLoop)
  true

proc noteHeartbeatPhase*(phase: string) =
  ## ``phase`` is now current; its clock starts now.
  if not ensureHeartbeat():
    return
  withLock heartbeat.lock:
    let n = min(phase.len, maxPhaseBytes)
    for i in 0 ..< n:
      heartbeat.phase[i] = phase[i]
    heartbeat.phaseLen = n
    let now = nowNs()
    heartbeat.phaseSinceNs = now
    heartbeat.lastOutputNs = now

proc noteHeartbeatOutput*() =
  ## Something else was written: the next heartbeat is a full interval away.
  if not heartbeatInit:
    return
  withLock heartbeat.lock:
    heartbeat.lastOutputNs = nowNs()

proc clearHeartbeatPhase*() =
  ## No phase is current: the thread stays idle until the next one.
  if not heartbeatInit:
    return
  withLock heartbeat.lock:
    heartbeat.phaseLen = 0
