## Naming a RunQuota session the build engine could not open, in a form the
## pre-push gate and `repro lock refresh` can recognise without reading the
## engine's wording.
##
## A recipe's dependency-set derivation compiles the recipe's provider and
## runs its interface extraction as leased edges. Under a provisioning mode
## that may not run an edge unleased (`fallbackToRunQuotaBypass` false, for
## example `tarball`), an engine that cannot open a RunQuota session refuses
## with "runquota daemon unreachable and bypass is disabled"
## (`repro_runquota.runQuotaSessionUnreachableMessage`), and before that,
## under any mode, `repro`'s auto-start refuses an endpoint that exists but
## cannot be used (`EACCES` for a session that lacks the endpoint's group)
## rather than replace it. The recipe is
## readable; the daemon did not serve this process's connection, so neither
## the gate nor the refresh may say "make the recipe readable" or "could not
## read the solve of <recipe>" (Unified-Locking-And-Hooks.md §13.5, "A solve
## RunQuota could not serve", amended 2026-12-04 and 2026-12-07).
##
## This module is that rule's one implementation of the format, so the
## writer (the engine, whose refusal may reach the reader through a child
## process's text) and the reader (the gate and `repro lock refresh`) cannot
## drift:
##
## * `runQuotaSessionUnavailableRecord` writes one machine-readable record
##   line (`RunQuotaSessionUnavailableRecordPrefix`, hex payload of
##   `key=value\n` lines, so no path or error text can end it early).
## * `parseRunQuotaSessionUnavailable` reads it back from any text that
##   carries it. Callers never re-parse the engine's sentences.
## * `runQuotaSessionUnavailableSentence` is what the gate's evidence and the
##   refresh's report lead with.
##
## Pure string code (std/strutils only), so it can be unit-tested without a
## daemon and imported by both `repro_runquota` and `repro_cli_support`
## without adding a dependency between libraries.
##
## The same shape as `repro_interface_artifacts/engine_sdk_mismatch`, the
## record of the sibling rule "An engine the recipe's SDK does not match".

import std/strutils

const
  RunQuotaSessionUnavailableRecordPrefix* =
    "[runquota-session-unavailable v1 "
    ## Opens the record line `runQuotaSessionUnavailableRecord` writes; the
    ## line ends with `]`. The payload between them is hex.

type
  RunQuotaSessionUnavailable* = object
    ## A RunQuota session the engine needed (no bypass was allowed) and could
    ## not open.
    endpoint*: string      ## the endpoint the session used, or ""
    daemonBinary*: string  ## the `runquotad` this invocation found, or ""
    underlying*: string    ## the session's error

proc oneLine(value: string): string =
  ## A value never spans lines in the payload, whose lines are its fields: a
  ## line break in an error becomes a space. Paths carry none in practice.
  value.replace("\r\n", " ").replace('\n', ' ').replace('\r', ' ')

proc runQuotaSessionUnavailableRecord*(u: RunQuotaSessionUnavailable):
    string =
  ## The record line `parseRunQuotaSessionUnavailable` reads. The engine ends
  ## its refusal with it, on a line of its own.
  var payload = ""
  for (key, value) in [("endpoint", u.endpoint),
                       ("daemon-binary", u.daemonBinary),
                       ("underlying", u.underlying)]:
    payload.add(key & "=" & oneLine(value) & "\n")
  RunQuotaSessionUnavailableRecordPrefix & toHex(payload) & "]"

proc parseRunQuotaSessionUnavailable*(text: string):
    tuple[found: bool; unavailable: RunQuotaSessionUnavailable] =
  ## The unavailable session a failure's text reports, read from the record
  ## line `runQuotaSessionUnavailableRecord` wrote. `found` is false when the
  ## text carries none (the failure had another cause) or the record is
  ## damaged: no closing `]`, a payload that is not hex, or one without the
  ## `underlying` field every record carries.
  let start = text.find(RunQuotaSessionUnavailableRecordPrefix)
  if start < 0:
    return
  let payloadStart = start + RunQuotaSessionUnavailableRecordPrefix.len
  let close = text.find(']', payloadStart)
  if close < 0:
    return
  var payload: string
  try:
    payload = parseHexStr(text[payloadStart ..< close])
  except ValueError:
    return
  var sawUnderlying = false
  for line in payload.splitLines():
    let eq = line.find('=')
    if eq <= 0:
      continue
    let value = line[eq + 1 .. ^1]
    case line[0 ..< eq]
    of "endpoint": result.unavailable.endpoint = value
    of "daemon-binary": result.unavailable.daemonBinary = value
    of "underlying":
      result.unavailable.underlying = value
      sawUnderlying = true
    else: discard
  # The writer always emits `underlying`, even when empty; a payload without
  # it was not written by `runQuotaSessionUnavailableRecord`.
  result.found = sawUnderlying

proc runQuotaSessionUnavailableSentence*(recipe: string): string =
  ## What happened, for a derivation of `recipe`'s solve: RunQuota could not
  ## serve it, and the recipe is not at fault. The gate's evidence and the
  ## refresh's report lead with it, so a reader is not sent to the recipe.
  "RunQuota could not serve the solve of " & recipe & ": compiling the " &
    "recipe's provider and running its interface extraction need the " &
    "RunQuota daemon this process selected, and it did not serve this " &
    "process, so the recipe is not at fault"

proc runQuotaSessionUnavailableFields*(u: RunQuotaSessionUnavailable):
    string =
  ## The evidence's field list (§13.5): `endpoint=<path> underlying=<error>`.
  ## An endpoint the session did not know is written `unknown`.
  "endpoint=" & (if u.endpoint.len > 0: u.endpoint else: "unknown") &
    " underlying=" & u.underlying
