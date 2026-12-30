## ``repro records publish`` never writes a record through a link that the
## store has committed.
##
## A store can commit a directory link (mode 120000) at ``locks`` or deeper,
## leading out of the checkout. git lists nothing below a link, so on a host
## without a trust file the record reads as not yet published. Before this
## check, the publisher then made the record's directories and wrote the
## record THROUGH the link: outside the checkout, wherever the link led.
## The publish failed afterwards, because git refuses a path beyond a link.
## Its clean-up then deleted the file through the link, but the directories
## it had made out there stayed. A file of the record's name that was
## already there was overwritten, then deleted.
##
## Each case commits such a link, pointing at a scratch directory outside the
## checkout. The publish must be refused (exit 2, naming the link), the
## directory the link leads to must stay empty, and the store must not move.
## The vacuity guard: the store's tip really has the link (mode 120000), and
## the directory it leads to exists, so a write through it would succeed.
##
## Two more shapes:
##
## * a DANGLING committed link at ``locks``. ``dirExists`` is false for it, so
##   only a check that looks at the link itself (``lstat``) sees it. Refused
##   (exit 2, naming the link), and nothing appears where it leads.
## * a link at the record's OWN path, dangling, leading out of the checkout.
##   Committed, it is refused by the store's listing (an unsafe git mode,
##   exit 2, naming the path). Left in the checkout as an ignored file (so
##   ``git status`` shows nothing and the store's tip lacks the record), it
##   reaches the write itself, which refuses it (exit 2, "has a link at"
##   naming it). Either way no file appears where it leads.
##
## Mutant (rebuild): the link check in the publisher's record write is
## dropped. The record's directories then appear in the outside directory;
## for the dangling links the publish ends on another error (not exit 2
## naming the link), or writes the record where the link leads.

import std/[os, strutils, unittest]
import records_publish_harness
import repro_test_support/reasoned_skip

proc commitLink(fx: PublishFixture; linkPath, target: string) =
  ## A directory link at ``linkPath`` in the store, committed and pushed.
  let st = fx.storeCheckout
  createDir(parentDir(st / linkPath))
  createSymlink(target, st / linkPath)
  discard must(q(fx.git) & " -C " & q(st) & " add -- " & q(linkPath))
  discard must(q(fx.git) & " -C " & q(st) & " commit -q -m " &
    q("a link at " & linkPath))
  discard must(q(fx.git) & " -C " & q(st) & " push -q origin main")

proc entriesBelow(dir: string): seq[string] =
  for p in walkDirRec(dir, yieldFilter = {pcFile, pcDir, pcLinkToFile,
                                          pcLinkToDir}):
    result.add(p)

template refusedWithoutWriting(slug, linkPath: string) =
  ## A template, not a proc: a ``check`` that fails inside a proc prints
  ## "Check failed" but leaves the case [OK].
  block:
    let fx = setupPublishFixture(slug)
    defer: removeDir(fx.scratch)
    let link = linkPath
    let outside = fx.scratch / "outside"
    createDir(outside)
    commitLink(fx, link, outside)
    # Vacuity guard: the tip holds the link itself, and it leads somewhere a
    # write would succeed.
    let entry = must(q(fx.git) & " -C " & q(fx.storeBare) &
      " ls-tree refs/heads/main -- " & q(link)).strip()
    checkpoint(entry)
    check entry.startsWith("120000 blob ")
    check dirExists(fx.storeCheckout / link)

    let h = goodHandoff(fx)
    let file = writeCopy(fx, "handoff.json", encodeHandoff(h))
    let before = storeCommitCount(fx)
    let res = publish(fx, defaultCall(fx, file))
    checkpoint(res.output)
    check res.code == 2
    check "link" in res.output
    check entriesBelow(outside).len == 0
    checkpoint($entriesBelow(outside))
    check storeCommitCount(fx) == before

suite "§18.4 records publish never writes through a committed link":
  test "a link at locks leading out of the checkout is refused":
    if hostHasTrustFile():
      skip(TrustFileSkipReason)
    else:
      refusedWithoutWriting("link-locks", "locks")

  test "a link deeper in locks leading out of the checkout is refused":
    if hostHasTrustFile():
      skip(TrustFileSkipReason)
    else:
      refusedWithoutWriting("link-project", "locks/lib-a")

  test "a dangling link at locks is refused":
    if hostHasTrustFile():
      skip(TrustFileSkipReason)
    else:
      let fx = setupPublishFixture("link-dangling")
      defer: removeDir(fx.scratch)
      let outside = fx.scratch / "outside"
      createDir(outside)
      let gone = outside / "gone"
      commitLink(fx, "locks", gone)
      # Vacuity guard: the tip holds the link, the checkout has it, and it
      # leads nowhere that exists, inside a directory that does.
      let entry = must(q(fx.git) & " -C " & q(fx.storeBare) &
        " ls-tree refs/heads/main -- locks").strip()
      checkpoint(entry)
      check entry.startsWith("120000 blob ")
      check symlinkExists(fx.storeCheckout / "locks")
      check not dirExists(fx.storeCheckout / "locks")
      check dirExists(outside)
      let h = goodHandoff(fx)
      let file = writeCopy(fx, "handoff.json", encodeHandoff(h))
      let before = storeCommitCount(fx)
      let res = publish(fx, defaultCall(fx, file))
      checkpoint(res.output)
      check res.code == 2
      check "has a link at locks;" in res.output
      checkpoint($entriesBelow(outside))
      check entriesBelow(outside).len == 0
      check storeCommitCount(fx) == before

  test "a committed link at the record's own path is refused":
    if hostHasTrustFile():
      skip(TrustFileSkipReason)
    else:
      let fx = setupPublishFixture("link-own-committed")
      defer: removeDir(fx.scratch)
      let outside = fx.scratch / "outside"
      createDir(outside)
      let rel = recordPath("lib-a", "lib-a", fx.tip)
      commitLink(fx, rel, outside / "victim.toml")
      let entry = must(q(fx.git) & " -C " & q(fx.storeBare) &
        " ls-tree refs/heads/main -- " & q(rel)).strip()
      checkpoint(entry)
      check entry.startsWith("120000 blob ")
      let h = goodHandoff(fx)
      check h.records[0].path == rel
      let file = writeCopy(fx, "handoff.json", encodeHandoff(h))
      let before = storeCommitCount(fx)
      let res = publish(fx, defaultCall(fx, file))
      checkpoint(res.output)
      check res.code == 2
      check ("the record at " & rel & " in the store has an unsafe git " &
        "mode or type") in res.output
      checkpoint($entriesBelow(outside))
      check entriesBelow(outside).len == 0
      check storeCommitCount(fx) == before

  test "a link left at the record's own path in the checkout is refused":
    if hostHasTrustFile():
      skip(TrustFileSkipReason)
    else:
      let fx = setupPublishFixture("link-own-ignored")
      defer: removeDir(fx.scratch)
      let outside = fx.scratch / "outside"
      createDir(outside)
      let rel = recordPath("lib-a", "lib-a", fx.tip)
      let st = fx.storeCheckout
      createDir(parentDir(st / rel))
      createSymlink(outside / "victim.toml", st / rel)
      # Ignored, so the checkout reads as clean and the write is reached.
      createDir(st / ".git" / "info")
      writeFile(st / ".git" / "info" / "exclude", rel & "\n")
      # Vacuity guard: git sees nothing to refuse, and the link is there.
      let status = must(q(fx.git) & " -C " & q(st) &
        " status --porcelain --untracked-files=all").strip()
      checkpoint("status: " & status)
      check status == ""
      check symlinkExists(st / rel)
      check not fileExists(outside / "victim.toml")
      let h = goodHandoff(fx)
      check h.records[0].path == rel
      let file = writeCopy(fx, "handoff.json", encodeHandoff(h))
      let before = storeCommitCount(fx)
      let res = publish(fx, defaultCall(fx, file))
      checkpoint(res.output)
      check res.code == 2
      check ("has a link at " & rel & ";") in res.output
      checkpoint($entriesBelow(outside))
      check entriesBelow(outside).len == 0
      check storeCommitCount(fx) == before
