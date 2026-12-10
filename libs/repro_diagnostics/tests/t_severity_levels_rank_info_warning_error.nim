## ``Severity`` is the level a diagnostic is reported at. There are three
## levels, and they rank in the order a reader escalates them:
## ``sevInfo`` < ``sevWarning`` < ``sevError``.

import std/unittest

import ../src/repro_diagnostics/types

proc levelName(s: Severity): string =
  # No ``else`` branch: a ``case`` over the levels is exhaustive, so a level
  # added or removed is a compile error here, as it would be for any consumer
  # that switches over them.
  case s
  of sevInfo: "info"
  of sevWarning: "warning"
  of sevError: "error"

suite "repro_diagnostics: Severity":

  test "the levels rank info < warning < error":
    check sevInfo < sevWarning
    check sevWarning < sevError
    check sevInfo < sevError

  test "info is the lowest level and error the highest":
    check low(Severity) == sevInfo
    check high(Severity) == sevError

  test "each level is one step above the one before it":
    check succ(sevInfo) == sevWarning
    check succ(sevWarning) == sevError
    check pred(sevError) == sevWarning
    check pred(sevWarning) == sevInfo

  test "there are exactly three levels, in ascending order":
    var seen: seq[string]
    for s in Severity:
      seen.add levelName(s)
    check seen == @["info", "warning", "error"]
