## The credential self-test's forbidden-verb probes never share the
## appender's connection (reprobuild-pm issue
## ``2026-11-06-evidence-sink-raw-verb-test-client-segfaults-in-tls-recv``;
## A11 code review round 2).
##
## A ``drain`` that returns at its deadline leaves a flush in flight on the
## appender's connection. A probe that used that connection read it again
## after its own send, by which time the flush's error path (the sink
## refuses an unenrolled credential and closes) had set it to nil: SIGSEGV
## in ``tls.recv``. With an enrolled credential the two coroutines read one
## TLS stream, and a probe could take the flush's acknowledgement for an
## answer to a forbidden verb. The probe now opens a connection of its own.
##
## Each case repeats the round-2 reviewer's reproducer 150 times (an
## appender, one record, a drain whose deadline lands anywhere in a flush,
## then the four probes) in a CHILD process, so a crash is a failed case,
## not a dead test binary: unenrolled (the crash), enrolled (no probe reads
## as answered), and through ``runCredentialCheck`` itself.
##
## Falsifying build: ``probe-shares-connection`` (the old shared-connection
## probe): the first case goes red, every run (the probe closes and clears
## the appender's connection). The two 150-iteration cases go red under it
## only when the timing lands (measured at ``46c8151056``: one run in three
## each, a SIGSEGV in the child or a probe reading the flush's reply); they
## stay as the reviewer's reproducer, green with the fix.
##
## An undelivered probe (no connection, or no reply on it: every reply is
## read as refused or answered, so an undelivered one never had a reply) is
## the conservative outcome a loaded host can produce; it says nothing of
## the credential. The enrolled cases print its cause (``lastError``) and
## retry it once; it counts as wrong only when the retry is undelivered or
## answered too. A probe read as answered fails at once, never retried
## (A11 round 32: one undelivered probe in 600, on a host at load 45-65,
## had turned the case red with no cause recorded).
##
## Mocks: none. The sink is the real in-process sink fixture over real TLS.

import std/[asyncdispatch, os, osproc, sequtils, strtabs, strutils, unittest]

import repro_peer_cache/evidence
import repro_peer_cache/evidence_record

import repro_addon/evidence_ship

import ./addon_evidence_fixture

const Iterations = 150

proc childRun(mode: string): int =
  ## The reproducer; 0 when no probe crashed or read as answered.
  let root = getTempDir() / ("a11-probe-conn-" & mode & "-" &
                             $getCurrentProcessId())
  removeDir(root)
  createDir(root)
  defer: removeDir(root)
  let sink = startSink(root)
  defer: sink.server.stop()
  let h = newHost(root, "race", sink)
  if mode != "unenrolled": sink.enrol(h)
  # Wrong: a probe read as answered, or -- on an enrolled credential, whose
  # verbs the sink receives -- one that is not a confirmed refusal (A11
  # review round 3: an undelivered probe used to read as refused), after
  # one retry of an undelivered one.
  var wrong = 0
  for i in 0 ..< Iterations:
    if mode == "credential-check":
      var c = runCredentialCheck(h.site, h.conf, "race")
      if not credentialCheckOk(c) and
          not c.answered.anyIt(it[1] == poAnswered):
        # Only undelivered probes: their causes, then the check once more.
        echo "iteration ", i, ": undelivered, retried: ", c.answered, " ",
          c.probeErrors
        c = runCredentialCheck(h.site, h.conf, "race")
      if not credentialCheckOk(c):
        inc wrong
        echo "iteration ", i, ": ", c.answered, " ", c.probeErrors
      continue
    let a = openAppender(h.site, h.conf)
    a.append(newEvidenceRecord(ecAudit, "addon-evidence-ship",
      "credential-probe", [("host", "race")], nowMs = 1))
    discard a.drain(1 + (i * 7) mod 60)     # the deadline lands anywhere
    for op in ForbiddenOperation:
      var got = try: waitFor a.probeForbiddenOperation(op)
                except CatchableError: poUndelivered
      if mode == "enrolled" and got == poUndelivered:
        echo "iteration ", i, ": ", op, " undelivered (", a.lastError,
          "), retried"
        got = try: waitFor a.probeForbiddenOperation(op)
              except CatchableError: poUndelivered
        if got == poUndelivered:
          echo "iteration ", i, ": ", op, " undelivered again (", a.lastError, ")"
      if got == poAnswered or (mode == "enrolled" and got != poRefused):
        inc wrong
        echo "iteration ", i, ": ", op, " read as ", got
    a.close()
  if wrong == 0: 0 else: 1

proc inChild(mode: string): tuple[code: int; output: string] =
  let (o, c) = execCmdEx(quoteShell(getAppFilename()),
    env = newStringTable({"A11_PROBE_CONN_CHILD": mode,
                          "TMPDIR": getTempDir()}))
  (c, o)

if getEnv("A11_PROBE_CONN_CHILD").len > 0:
  quit(childRun(getEnv("A11_PROBE_CONN_CHILD")))

suite "a forbidden-verb probe owns its connection":
  test "a probe leaves the appender's own connection as it found it":
    # Deterministic: the appender is connected (its record acknowledged);
    # each probe must use a connection of its own, so the appender's stays
    # open and the next record goes out on it.
    let root = getTempDir() / ("a11-probe-own-" & $getCurrentProcessId())
    removeDir(root)
    createDir(root)
    defer: removeDir(root)
    let sink = startSink(root)
    defer: sink.server.stop()
    let h = newHost(root, "own", sink)
    sink.enrol(h)
    let a = openAppender(h.site, h.conf)
    a.append(newEvidenceRecord(ecAudit, "addon-evidence-ship",
      "credential-probe", [("host", "own")], nowMs = 1))
    check a.drain(20_000)
    check a.connected
    for op in ForbiddenOperation:
      check waitFor(a.probeForbiddenOperation(op)) == poRefused
      check a.connected
    a.append(newEvidenceRecord(ecAudit, "addon-evidence-ship", "after",
      [("host", "own")], nowMs = 2))
    check a.drain(20_000)
    check a.appended == 2
    a.close()

  test "unenrolled: probes after a timed-out drain never crash":
    let r = inChild("unenrolled")
    checkpoint r.output[max(0, r.output.len - 2000) .. ^1]
    check r.code == 0

  test "enrolled: no probe reads the flush's acknowledgement as an answer":
    let r = inChild("enrolled")
    checkpoint r.output[max(0, r.output.len - 2000) .. ^1]
    check r.code == 0

  test "the credential check itself, repeated, reports every verb refused":
    let r = inChild("credential-check")
    checkpoint r.output[max(0, r.output.len - 2000) .. ^1]
    check r.code == 0
