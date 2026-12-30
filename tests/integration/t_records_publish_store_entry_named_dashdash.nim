## ``repro records publish`` reads what the store holds at the record's own
## path, never an entry the store happens to hold under the name ``--``.
##
## The publisher asks git for the record's tree entry with ``ls-tree
## --end-of-options <tip> <path>``. A ``--`` after ``--end-of-options`` is not
## a separator: git has stopped parsing options there, so it would be one
## more PATH, and a store whose tip has a top-level entry named ``--`` would
## have that entry listed first, in place of the record. The publisher would
## then compare the record with that entry's bytes: a different record
## "already published" (exit 2) for every publish, or a false "already
## published identically" (exit 0) when the bytes match.
##
## The store here has such an entry. The first publish of an ordinary
## handoff must still publish the record (exit 0, one new store commit, the
## record's bytes at its path).
##
## Mutant (rebuild): give the store's ``ls-tree`` back its ``--`` after
## ``--end-of-options``. The publish is then refused with exit 2.

import std/[os, unittest]
import records_publish_harness
import repro_test_support/reasoned_skip

suite "§18.4 records publish reads the record at its own path":
  test "a store entry named -- is never read as the record":
    if hostHasTrustFile():
      skip(TrustFileSkipReason)
    else:
      let fx = setupPublishFixture("dashdash")
      defer: removeDir(fx.scratch)
      let st = fx.storeCheckout
      writeFile(st / "--", "not a record\n")
      discard must(q(fx.git) & " -C " & q(st) & " add -- --")
      discard must(q(fx.git) & " -C " & q(st) & " commit -q -m " &
        q("an entry named --"))
      discard must(q(fx.git) & " -C " & q(st) & " push -q origin main")
      check storeHas(fx, "--")

      let h = goodHandoff(fx)
      let file = writeCopy(fx, "handoff.json", encodeHandoff(h))
      let before = storeCommitCount(fx)
      let res = publish(fx, defaultCall(fx, file))
      checkpoint(res.output)
      check res.code == 0
      check storeHas(fx, h.records[0].path)
      check storeBlob(fx, h.records[0].path) == h.records[0].content
      check storeCommitCount(fx) == before + 1
