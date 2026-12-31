## `repro records publish` compares a record already published at the same
## key by its path-to-revision map, as the ordinary lock writer does, never
## by its bytes. `created_at` is the time of each run, so a second
## verify-only run over a published commit hands off the same coordinates in
## different bytes: that is success, and nothing is written. The same key
## with other revisions is refused (immutability).
## Unified-Locking-And-Hooks.md §18.4 ("It publishes under the existing
## rules"), §18.2.
##
## * ``t_records_publish_second_run_over_a_published_commit_succeeds``:
##   published once; the same coordinates with another `created_at` exit 0,
##   the store gains no commit and keeps the first bytes.
## * ``t_records_publish_other_revisions_at_a_published_key_are_refused``:
##   the same key with lib-b at another published revision exits 2, and the
##   store is unchanged. The other revision is published, so the refusal is
##   the collision's.

import std/[os, strutils, unittest]
import records_publish_harness
import repro_test_support/reasoned_skip

const FirstRun = "2026-12-19T00:00:00Z"
const SecondRun = "2026-12-25T12:00:00Z"

proc atAnotherTime(h: LockHandoff): LockHandoff =
  ## The same records, as a later run writes them: only `created_at` differs.
  result = h
  for i, rec in h.records:
    doAssert FirstRun in rec.content
    result.records[i] = newHandoffRecord(rec.path,
      rec.content.replace(FirstRun, SecondRun))

proc publishLibB(fx: PublishFixture; file: string): string =
  ## A new lib-b commit, published on its origin.
  let libB = fx.workspace / "lib-b"
  writeFile(libB / file, file & "\n")
  discard must(q(fx.git) & " -C " & q(libB) & " add " & q(file))
  discard must(q(fx.git) & " -C " & q(libB) &
    " -c user.name=T -c user.email=t@example.invalid -c commit.gpgsign=false" &
    " commit -q -m " & q(file))
  discard must(q(fx.git) & " -C " & q(libB) & " push -q origin main")
  must(q(fx.git) & " -C " & q(libB) & " rev-parse HEAD").strip()

suite "§18.4 records publish compares coordinates, not bytes":
  test "t_records_publish_second_run_over_a_published_commit_succeeds":
    if hostHasTrustFile():
      skip(TrustFileSkipReason)
    else:
      let fx = setupPublishFixture("coords-again")
      defer: removeDir(fx.scratch)
      let h = goodHandoff(fx)
      let first = publish(fx, defaultCall(fx,
        writeCopy(fx, "first.json", encodeHandoff(h))))
      checkpoint(first.output)
      check first.code == 0
      let count = storeCommitCount(fx)
      let again = atAnotherTime(h)
      check again.records[0].content != h.records[0].content   # other bytes
      let second = publish(fx, defaultCall(fx,
        writeCopy(fx, "second.json", encodeHandoff(again))))
      checkpoint(second.output)
      check second.code == 0
      check storeCommitCount(fx) == count    # nothing written
      check storeBlob(fx, h.records[0].path) == h.records[0].content

  test "t_records_publish_other_revisions_at_a_published_key_are_refused":
    if hostHasTrustFile():
      skip(TrustFileSkipReason)
    else:
      let fx = setupPublishFixture("coords-other")
      defer: removeDir(fx.scratch)
      let h = goodHandoff(fx)
      let first = publish(fx, defaultCall(fx,
        writeCopy(fx, "first.json", encodeHandoff(h))))
      checkpoint(first.output)
      check first.code == 0
      let count = storeCommitCount(fx)
      let moved = fx.publishLibB("moved.txt")
      check moved != fx.libBSha
      var other = atAnotherTime(h)
      other.records[^1] = newHandoffRecord(h.records[^1].path,
        recordToml("lib-a", "lib-a", fx.tip, moved).replace(FirstRun,
          SecondRun))
      let res = publish(fx, defaultCall(fx,
        writeCopy(fx, "other.json", encodeHandoff(other))))
      checkpoint(res.output)
      check res.code == 2
      check "already published" in res.output   # the collision, not a pin
      check storeCommitCount(fx) == count
      check storeBlob(fx, h.records[^1].path) == h.records[^1].content
