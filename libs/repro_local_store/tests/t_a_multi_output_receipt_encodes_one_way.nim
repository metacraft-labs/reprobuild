## A multi-output receipt names its sibling outputs' prefixes
## (`RealizationReceipt.outputPrefixes`). Its encoding -- and so its digest,
## which the store index records -- is the same whatever order and capacity
## the table was built with: a multi-output realize emits the same bytes
## whichever output's receipt it sealed first.

import std/[tables, unittest]
import repro_local_store

proc receiptWith(siblings: Table[string, string]): RealizationReceipt =
  result.packageName = "multi"
  result.version = "1.0"
  result.outputName = "out"
  result.outputPrefixes = siblings

suite "a multi-output receipt encodes one way":

  test "the sibling table's fill order and capacity do not change the bytes":
    var names: seq[string]
    for i in 0 ..< 48:
      names.add("output-" & $i)
    # Filled forward into a table that grows from its default size, and
    # backward into one sized up front: the two iterate in different orders.
    var forward = initTable[string, string]()
    for name in names:
      forward[name] = "prefixes/multi-" & name & "/1.0-x"
    var backward = initTable[string, string](1024)
    for i in countdown(names.high, 0):
      backward[names[i]] = "prefixes/multi-" & names[i] & "/1.0-x"
    check forward == backward
    let a = encodeReceipt(receiptWith(forward))
    let b = encodeReceipt(receiptWith(backward))
    check a == b
    check decodeReceipt(a).outputPrefixes == forward
