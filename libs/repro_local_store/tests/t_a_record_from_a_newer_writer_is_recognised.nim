## A cached action-record frame whose version word is at or above
## `firstUnknownActionRecordVersion` is one a NEWER `repro` wrote
## (`actionRecordIsNewerFormat`): well formed for its writer, unreadable
## here, and a plain miss rather than a reason to suspect the peer that
## served it. A version this build reads is not newer.
##
## The frame is built by hand: its first four bytes are the record magic
## (`RBAR`) and the next two the little-endian version word.

import std/unittest
import repro_local_store

proc frameWithVersion(version: uint16): seq[byte] =
  for ch in "RBAR": result.add(byte(ord(ch)))
  result.add(byte(version and 0xff))
  result.add(byte(version shr 8))
  result.add([0'u8, 0, 0, 0])

suite "a record from a newer writer is recognised":

  test "the first unknown version is newer, and reports its version":
    let first = firstUnknownActionRecordVersion()
    let verdict = actionRecordIsNewerFormat(frameWithVersion(first))
    check verdict.newer
    check verdict.version == first

  test "a later version is newer too":
    check actionRecordIsNewerFormat(
      frameWithVersion(firstUnknownActionRecordVersion() + 7)).newer

  test "the newest version this build knows is not newer":
    let known = firstUnknownActionRecordVersion() - 1
    let verdict = actionRecordIsNewerFormat(frameWithVersion(known))
    check not verdict.newer
    check verdict.version == known

  test "a frame without the record magic is not a newer record":
    var frame = frameWithVersion(firstUnknownActionRecordVersion())
    frame[0] = byte(ord('X'))
    check not actionRecordIsNewerFormat(frame).newer
