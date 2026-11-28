## A path a successful rename moved away is one of the action's changes
## (`PathSetEvidence.renamedAway`), on both shapes io-mon reports a rename
## in.
##
## The portable recorder takes an attempted read outside every root that
## found nothing for a probe of an absent path, unless the action changed
## the path (`computePortableFingerprint`'s `changed`). A file the action
## read and then renamed away is absent afterwards but was read with
## content, so the rename must count. io-mon reports it two ways:
##
## * Linux (`recordRenameMutation`): a READ of the source, detail
##   `rename source` / `renameat ... source` / `renameat2 ... source`, then a
##   write of the destination; a link's source (`link source`) stays where
##   it was;
## * macOS (`recordRename`): only a WRITE of the destination, the source in
##   the detail as `from=<source>`, and the call's result.
##
## Every detail ends with the writer's `run=<id>` stamp, which the
## classifiers must look past.
##
## Falsifying mutation: `isRenameSource` testing the raw detail (with its
## run stamp) for ` source`, or the `mrFileWrite` arm not reading
## `renameWriteSource`, leaves a source out of `renamedAway`.
##
## Mocks: none. The records are the shapes io-mon emits, read by the
## engine's own fold.

import std/unittest

import repro_build_engine
import io_mon/types

proc observed(kind: MonitorRecordKind; observation: MonitorObservationKind;
              path, detail: string; callResult = 0'i64): MonitorRecord =
  MonitorRecord(kind: kind, observationKind: observation, osPid: 4242,
    threadId: 4242, path: path, detail: detail & " run=1-4242-1",
    result: callResult)

proc fold(records: openArray[MonitorRecord]): PathSetEvidence =
  var seen: EvidenceSeenSets
  discard foldMonitorRecordsEvidence(records, "/work", result, seen)

suite "a renamed-away path is a change":

  test "Linux: a rename's source read is renamed away, a link's is not":
    let evidence = fold([
      observed(mrFileRead, moFileRead, "/host/a", "rename source"),
      observed(mrFileRead, moFileRead, "/host/b",
        "renameat olddirfd=-100 newdirfd=-100 source"),
      observed(mrFileRead, moFileRead, "/host/c",
        "renameat2 olddirfd=-100 newdirfd=-100 flags=0 source"),
      observed(mrFileRead, moFileRead, "/host/d", "link source"),
      observed(mrFileRead, moFileRead, "/host/e", "")])
    check evidence.renamedAway == @["/host/a", "/host/b", "/host/c"]

  test "macOS: a rename's destination write names the source":
    let evidence = fold([
      observed(mrFileWrite, moFileWrite, "/work/out", "rename from=/host/f"),
      observed(mrFileWrite, moFileWrite, "/work/out2",
        "renameat fromfd=-2 tofd=-2 from=/host/g h"),
      observed(mrFileWrite, moFileWrite, "/work/out3",
        "rename from=/host/failed", callResult = -1),
      observed(mrFileWrite, moFileWrite, "/work/plain", "")])
    check evidence.renamedAway == @["/host/f", "/host/g h"]

  test "the run stamp is looked past, and only a trailing one":
    check withoutRunStamp("rename source run=1-2-3") == "rename source"
    check withoutRunStamp("rename source") == "rename source"
    check withoutRunStamp("from=/x run=y z") == "from=/x run=y z"
    check isRenameSource("rename source run=1-2-3")
    check not isRenameSource("link source run=1-2-3")
    check renameWriteSource("rename from=/a b run=9") == "/a b"
    check renameWriteSource("open from=/a run=9") == ""
