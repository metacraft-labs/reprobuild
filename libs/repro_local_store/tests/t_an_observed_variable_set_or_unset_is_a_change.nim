## An observed environment variable that is unset and one that is set to the
## empty string are DIFFERENT states (`EnvFingerprint.present`), so a record
## made with one is not served under the other (`envInputChanged`): a
## program that branches on whether the variable exists sees the
## difference even though both read as "".
##
## Pure: each case builds the record and the resolver it needs.

import std/unittest
import repro_local_store

type Reading = tuple[present: bool; value: string]

proc recordReading(name: string; present: bool): ActionResultRecord =
  result.envInputs.add(EnvFingerprint(name: name, present: present))

proc unsetResolver(name: string): Reading {.gcsafe, raises: [].} =
  (false, "")

proc emptyResolver(name: string): Reading {.gcsafe, raises: [].} =
  (true, "")

suite "an observed variable set or unset is a change":

  test "the same state is not a change":
    var changed = ""
    check not recordReading("CFLAGS", present = false).envInputChanged(
      unsetResolver, changed)
    check not recordReading("CFLAGS", present = true).envInputChanged(
      emptyResolver, changed)

  test "unset at record time, empty now, is a change":
    var changed = ""
    check recordReading("CFLAGS", present = false).envInputChanged(
      emptyResolver, changed)
    check changed == "CFLAGS"

  test "empty at record time, unset now, is a change":
    var changed = ""
    check recordReading("CFLAGS", present = true).envInputChanged(
      unsetResolver, changed)
    check changed == "CFLAGS"
