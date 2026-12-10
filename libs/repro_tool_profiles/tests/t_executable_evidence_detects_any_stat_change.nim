## The stat evidence a cached tool profile keeps for its resolved executable
## (`executable_evidence`) lets a later hit skip re-hashing the file. That is
## only sound when the evidence answers two questions exactly:
##
##   * `sameFileState`: is this the same file in the same state? Every stat
##     field must be equal -- size, modification time, change time, volume
##     and file id -- and evidence that was never recorded is never the same
##     state as anything.
##   * `racy`: was the file written so close to the moment hashing started
##     that a later write in the same timestamp tick could leave every field
##     unchanged? A modification OR change time closer than `RacyWindowNs`
##     to that moment is racy; one exactly `RacyWindowNs` before it is not.
##
## Both are asserted on evidence values built field by field, so each field
## is varied alone, and `statExecutable` on a real file supplies the
## evidence a rewrite must invalidate.

import std/[os, tempfiles, unittest]

import repro_tool_profiles

proc evidence(): ExecutableEvidence =
  ExecutableEvidence(recorded: true, size: 10, mtimeNs: 1_000,
    ctimeNs: 2_000, volume: 3, fileIdHigh: 4, fileIdLow: 5,
    recordedAtNs: 100 * RacyWindowNs)

suite "executable stat evidence":

  test "every stat field takes part in the comparison":
    # Mutations: ignoring the modification time, or the file id.
    let base = evidence()
    check sameFileState(base, base)
    var other = base
    other.recordedAtNs = 0  # not a file field
    check sameFileState(base, other)
    for field in 0 .. 5:
      var changed = base
      case field
      of 0: changed.size = 11
      of 1: changed.mtimeNs = 1_001
      of 2: changed.ctimeNs = 2_001
      of 3: changed.volume = 6
      of 4: changed.fileIdHigh = 7
      else: changed.fileIdLow = 8
      check not sameFileState(base, changed)
      check not sameFileState(changed, base)

  test "unrecorded evidence is never the same state":
    # Mutation: comparing the fields of evidence that was never recorded.
    var unrecorded = evidence()
    unrecorded.recorded = false
    check not sameFileState(unrecorded, unrecorded)
    check not sameFileState(unrecorded, evidence())
    check not sameFileState(evidence(), unrecorded)
    check not sameFileState(ExecutableEvidence(), ExecutableEvidence())

  test "a recent modification or change time is racy; one a full window " &
      "earlier is not":
    # Mutations: reading only the modification time, or treating a time
    # exactly one window before hashing started as racy.
    let start = 100 * RacyWindowNs
    var old = evidence()
    old.mtimeNs = start - 10 * RacyWindowNs
    old.ctimeNs = start - 10 * RacyWindowNs
    check not old.racy
    var changedRecently = old
    changedRecently.ctimeNs = start - 1
    check changedRecently.racy
    var writtenRecently = old
    writtenRecently.mtimeNs = start - 1
    check writtenRecently.racy
    var atTheBoundary = old
    atTheBoundary.mtimeNs = start - RacyWindowNs
    atTheBoundary.ctimeNs = start - RacyWindowNs
    check not atTheBoundary.racy
    atTheBoundary.ctimeNs = start - RacyWindowNs + 1
    check atTheBoundary.racy

  test "a rewritten file is not the same state as before":
    let root = createTempDir("repro-exec-evidence-", "")
    defer: removeDir(root)
    let path = root / "tool"
    const firstBytes = "#!/bin/sh\necho one\n"
    writeFile(path, firstBytes)
    let first = statExecutable(path)
    check first.ok
    check first.evidence.recorded
    check first.evidence.size == int64(firstBytes.len)
    check sameFileState(first.evidence, statExecutable(path).evidence)
    writeFile(path, "#!/bin/sh\necho second\n")
    let second = statExecutable(path)
    check second.ok
    check not sameFileState(first.evidence, second.evidence)
    check not statExecutable(root / "absent").ok
