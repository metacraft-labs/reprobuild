## The record a RunQuota session the engine could not open is named by
## (Unified-Locking-And-Hooks.md §13.5, "A solve RunQuota could not serve",
## amended 2026-12-04), at the layer the engine and the pre-push gate share:
## `runQuotaSessionUnavailableRecord` writes it,
## `runQuotaSessionUnreachableMessage` ends the engine's refusal with it, and
## `parseRunQuotaSessionUnavailable` reads it back from any text that carries
## it -- including paths and errors that would end a naive delimiter early.
## A damaged record is not found, so a failure is never classified from half
## a record.
##
## The end-to-end behaviour (a real engine that cannot open a session, the
## gate's `gate_runquota_unavailable` and `repro lock refresh`'s lead) is
## covered by
## `tests/integration/t_a_solve_runquota_could_not_serve_does_not_blame_the_recipe.nim`.
##
## FALSIFIABILITY. Against reprobuild `077256076` this file does not compile:
## the module does not exist, and the engine's refusal carries no record.
##
## Test-double policy: no mocks. Pure string code; the refusal is the one
## `runQuotaSessionUnreachableMessage` writes.

import std/[strutils, unittest]

import repro_runquota
import repro_runquota/session_unavailable

suite "the runquota-session-unavailable record":

  test "a record round-trips, whatever its values contain":
    let written = RunQuotaSessionUnavailable(
      endpoint: "/run/user/1000/rq]odd dir/runquotad.sock",
      daemonBinary: "/opt/runquota [x]/bin/runquotad",
      underlying: "daemon closed the RQSP connection]\nsecond line")
    let record = runQuotaSessionUnavailableRecord(written)
    check record.startsWith(RunQuotaSessionUnavailableRecordPrefix)
    check record.endsWith("]")
    # One line, so it cannot be split by a reader that works per line.
    check '\n' notin record
    let parsed = parseRunQuotaSessionUnavailable("leading text\n" & record &
      "\ntrailing text ]")
    check parsed.found
    check parsed.unavailable.endpoint == written.endpoint
    check parsed.unavailable.daemonBinary == written.daemonBinary
    # A line break in the error becomes a space; nothing after it is lost.
    check parsed.unavailable.underlying ==
      "daemon closed the RQSP connection] second line"

  test "empty values are a record too":
    let parsed = parseRunQuotaSessionUnavailable(
      runQuotaSessionUnavailableRecord(RunQuotaSessionUnavailable()))
    check parsed.found
    check parsed.unavailable.endpoint == ""
    check parsed.unavailable.daemonBinary == ""
    check parsed.unavailable.underlying == ""

  test "a damaged record or none is not found":
    check not parseRunQuotaSessionUnavailable(
      "runquota daemon unreachable and bypass is disabled.").found
    let record = runQuotaSessionUnavailableRecord(RunQuotaSessionUnavailable(
      endpoint: "/e", underlying: "boom"))
    # No closing bracket.
    check not parseRunQuotaSessionUnavailable(record[0 ..< record.len - 1]).found
    # A payload that is not hex.
    check not parseRunQuotaSessionUnavailable(
      RunQuotaSessionUnavailableRecordPrefix & "zz]").found
    # Hex of a payload without the `underlying` field every record carries.
    check not parseRunQuotaSessionUnavailable(
      RunQuotaSessionUnavailableRecordPrefix & toHex("endpoint=/e\n") &
      "]").found
    # Truncated mid-payload: an odd number of hex digits.
    let prefixEnd = RunQuotaSessionUnavailableRecordPrefix.len
    check not parseRunQuotaSessionUnavailable(
      record[0 ..< prefixEnd + 3] & "]").found

  test "the engine's refusal ends with the record and keeps its first sentence":
    for daemon in ["", "/nix/store/x-runquota/bin/runquotad"]:
      let message = runQuotaSessionUnreachableMessage("No such file or " &
        "directory", "/run/user/1000/runquotad.sock", daemon)
      # Release smoke checks look for this sentence.
      check message.startsWith("runquota daemon unreachable and bypass is " &
        "disabled. Underlying error: No such file or directory. ")
      let lastLine = message.splitLines()[^1]
      check lastLine.startsWith(RunQuotaSessionUnavailableRecordPrefix)
      let parsed = parseRunQuotaSessionUnavailable(message)
      check parsed.found
      check parsed.unavailable.endpoint == "/run/user/1000/runquotad.sock"
      check parsed.unavailable.daemonBinary == daemon
      check parsed.unavailable.underlying == "No such file or directory"

  test "a refused endpoint's refusal ends with the record too":
    # The must-lease refusal for an endpoint that refused this process's
    # credentials (`runQuotaSessionRefusedMessage`) did not get a session
    # either; the gate must not blame the recipe for it.
    let failure = RunQuotaEndpointFailure(kind: refRefused,
      endpoint: "/nonexistent-rq-endpoint/runquotad.sock", errorName: "EACCES",
      detail: "Permission denied")
    let message = runQuotaSessionRefusedMessage(failure)
    check message.startsWith("runquota daemon unreachable and bypass is " &
      "disabled. Underlying error: cannot use the RunQuota daemon at " &
      "/nonexistent-rq-endpoint/runquotad.sock: EACCES (Permission denied).")
    check message.splitLines()[^1].startsWith(
      RunQuotaSessionUnavailableRecordPrefix)
    let parsed = parseRunQuotaSessionUnavailable(message)
    check parsed.found
    check parsed.unavailable.endpoint ==
      "/nonexistent-rq-endpoint/runquotad.sock"
    check parsed.unavailable.daemonBinary == ""
    check parsed.unavailable.underlying == "cannot use the RunQuota daemon " &
      "at /nonexistent-rq-endpoint/runquotad.sock: EACCES (Permission denied)"

  test "the field list names the endpoint and the error":
    check runQuotaSessionUnavailableFields(RunQuotaSessionUnavailable(
      endpoint: "/e/runquotad.sock", underlying: "boom")) ==
      "endpoint=/e/runquotad.sock underlying=boom"
    check runQuotaSessionUnavailableFields(RunQuotaSessionUnavailable(
      underlying: "boom")) == "endpoint=unknown underlying=boom"
    let sentence = runQuotaSessionUnavailableSentence("/w/app/repro.nim")
    check "RunQuota could not serve the solve of /w/app/repro.nim" in sentence
    check "the recipe is not at fault" in sentence
