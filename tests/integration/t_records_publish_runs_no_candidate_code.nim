## The publisher evaluates nothing: a candidate tree whose ``repro.nim``,
## git hooks and scripts each touch a marker file is published from its
## handoff, and no marker appears. And the record store's own managed hooks,
## which run on the publisher's push, judge the records as data: a record
## naming a revision whose ``repro.nim`` touches a marker is published through
## a store clone with the managed hooks installed, no marker appears, and that
## revision is never checked out. Positive control: a plain ``git push``
## from that store clone of a commit rewriting the published record is
## refused by the same hooks, so they do run there.
## Unified-Locking-And-Hooks.md §18.4 "It evaluates nothing", §18.6
## ``t_records_publish_runs_no_candidate_code`` and
## ``t_records_publish_store_hook_evaluates_no_named_revision``.

import std/[os, strutils, unittest]
import records_publish_harness
import repro_test_support/reasoned_skip

proc markerScript(marker: string): string =
  "#!/bin/sh\ntouch " & q(marker) & "\n"

proc plantCandidateCode(fx: PublishFixture; marker: string): string =
  ## Commit a hostile tree on lib-a and publish it: every place a careless
  ## publisher could run code from touches ``marker``.
  let a = fx.workspace / "lib-a"
  writeFile(a / "repro.nim",
    "import std/os\nwriteFile(" & escape(marker) & ", \"repro.nim ran\")\n")
  createDir(a / "scripts")
  for name in ["scripts/publish.sh", "scripts/records.sh", "build.sh"]:
    writeFile(a / name, markerScript(marker))
    discard must("chmod +x " & q(a / name))
  discard must(q(fx.git) & " -C " & q(a) & " add -A")
  discard must(q(fx.git) & " -C " & q(a) & " commit -q -m hostile")
  discard must(q(fx.git) & " -C " & q(a) & " push -q origin main")
  for hook in ["pre-commit", "post-commit", "pre-push", "post-checkout",
               "post-merge", "reference-transaction"]:
    writeFile(a / ".git" / "hooks" / hook, markerScript(marker))
    discard must("chmod +x " & q(a / ".git" / "hooks" / hook))
  must(q(fx.git) & " -C " & q(a) & " rev-parse HEAD").strip()

suite "§18.4 the publisher runs no candidate code":
  test "t_records_publish_runs_no_candidate_code":
    if hostHasTrustFile():
      skip(TrustFileSkipReason)
    else:
      var fx = setupPublishFixture("no-code")
      defer: removeDir(fx.scratch)
      let marker = fx.scratch / "MARKER"
      let previous = fx.tip
      fx.tip = plantCandidateCode(fx, marker)
      fx.base = previous
      let h = goodHandoff(fx)
      let file = writeCopy(fx, "handoff.json", encodeHandoff(h))
      let res = publish(fx, defaultCall(fx, file))
      checkpoint(res.output)
      check res.code == 0                 # vacuity guard: it did publish
      check storeHas(fx, h.records[0].path)
      check not fileExists(marker)

  test "t_records_publish_store_hook_evaluates_no_named_revision":
    if hostHasTrustFile():
      skip(TrustFileSkipReason)
    else:
      var fx = setupPublishFixture("store-hooks")
      defer: removeDir(fx.scratch)
      let marker = fx.scratch / "MARKER"
      let previous = fx.tip
      fx.tip = plantCandidateCode(fx, marker)
      fx.base = previous
      # The record store clone carries the managed hooks, as a queue's does.
      let ensure = run(q(fx.repro) & " hooks ensure --record-store " &
        q(fx.storeCheckout))
      checkpoint("hooks ensure: " & ensure.output)
      check ensure.code == 0
      check fileExists(fx.storeCheckout / ".git" / "hooks" / "pre-push")
      let h = goodHandoff(fx)
      let file = writeCopy(fx, "handoff.json", encodeHandoff(h))
      let res = publish(fx, defaultCall(fx, file))
      checkpoint(res.output)
      check res.code == 0
      check storeHas(fx, h.records[0].path)
      check not fileExists(marker)
      # The named revision was never checked out anywhere: lib-a's HEAD is
      # where the test left it and its reflog has no checkout of it beyond
      # the commit itself.
      let reflog = must(q(fx.git) & " -C " & q(fx.workspace / "lib-a") &
        " reflog --format=%gs")
      check "checkout:" notin reflog

      # Positive control: the store's managed pre-push hook really runs when
      # a plain `git push` runs it there. A commit that rewrites the record
      # just published is refused by that hook, and the store does not move.
      # So the hooks were in place during the publish above, and the marker's
      # absence is their judging the records as data, not their absence.
      let rel = h.records[0].path
      writeFile(fx.storeCheckout / rel, "rewritten\n")
      discard must(q(fx.git) & " -C " & q(fx.storeCheckout) &
        " -c commit.gpgsign=false commit -q -a -m " & q("rewrite a record"))
      let storeBefore = storeCommitCount(fx)
      let pushed = run(q(fx.git) & " -C " & q(fx.storeCheckout) &
        " push origin HEAD:refs/heads/main")
      checkpoint("plain git push: " & pushed.output)
      check pushed.code == 1
      check ("repro hooks: immutable record-store push refused: " &
        "refs/heads/main changes published record " & rel) in pushed.output
      check storeCommitCount(fx) == storeBefore
