## ``repro records publish`` exits 0 (published, or already published
## identically), 2 (refused: the file or its content is wrong; never retried)
## or 75 (temporary: the store is unreachable), exactly; and on a host with no
## trust file, a retry after an exit 75 whose push had landed finds its own
## record, warns ``unverified store`` and exits 0.
## Unified-Locking-And-Hooks.md §18.4, §18.6 ``t_records_publish_exit_codes``
## and ``t_records_publish_retry_without_a_trust_file``.
##
## And a trusted sibling checkout whose git configuration cannot be read is
## "cannot tell" (75), never "no remotes" (2).
##
## Mutants (each must fail this test): exit 2 for an identical record on a
## host with no trust file; exit 0 for a refused file; exit 2 for an
## unreachable store; count a different record at the key as published;
## read a failed `git config` of a sibling as "no remotes".

import std/[os, strutils, unittest]
import records_publish_harness
import repro_test_support/reasoned_skip

suite "§18.4 records publish exit codes":
  test "t_records_publish_exit_codes":
    if hostHasTrustFile():
      skip(TrustFileSkipReason)
    else:
      let fx = setupPublishFixture("exit-codes")
      defer: removeDir(fx.scratch)
      let h = goodHandoff(fx)
      let file = writeCopy(fx, "handoff.json", encodeHandoff(h))
      let before = storeCommitCount(fx)

      # 0: published.
      let first = publish(fx, defaultCall(fx, file))
      checkpoint(first.output)
      check first.code == 0
      check storeHas(fx, h.records[0].path)
      check storeBlob(fx, h.records[0].path) == h.records[0].content
      check storeCommitCount(fx) == before + 1

      # 0: already published identically (the idempotent retry), with the
      # unverified-store warning on this host.
      let again = publish(fx, defaultCall(fx, file))
      checkpoint(again.output)
      check again.code == 0
      check "unverified store" in again.output
      check storeCommitCount(fx) == before + 1

      # 2: a wrong file.
      var bad = h
      bad.records[0].sha256 = sha256Hex("other bytes")
      let badFile = writeCopy(fx, "bad.json", encodeHandoff(bad))
      let refused = publish(fx, defaultCall(fx, badFile))
      checkpoint(refused.output)
      check refused.code == 2
      check storeCommitCount(fx) == before + 1

      # 2: a different record already at the same key (immutability). It
      # differs in a revision (records are compared by their path-to-revision
      # map, §18.4), and the other lib-b revision is published, so the
      # refusal is the collision's.
      let libB = fx.workspace / "lib-b"
      writeFile(libB / "other.txt", "other\n")
      discard must(q(fx.git) & " -C " & q(libB) & " add other.txt")
      discard must(q(fx.git) & " -C " & q(libB) & " -c user.name=T" &
        " -c user.email=t@example.invalid -c commit.gpgsign=false" &
        " commit -q -m other")
      discard must(q(fx.git) & " -C " & q(libB) & " push -q origin main")
      let otherLibB = must(q(fx.git) & " -C " & q(libB) &
        " rev-parse HEAD").strip()
      var other = h
      other.records[0] = newHandoffRecord(h.records[0].path,
        recordToml("lib-a", "lib-a", fx.tip, otherLibB))
      let otherFile = writeCopy(fx, "other.json", encodeHandoff(other))
      let collided = publish(fx, defaultCall(fx, otherFile))
      checkpoint(collided.output)
      check collided.code == 2
      check "already published" in collided.output
      check storeBlob(fx, h.records[0].path) == h.records[0].content

  test "an unreachable record store exits 75, and nothing is lost":
    if hostHasTrustFile():
      skip(TrustFileSkipReason)
    else:
      let fx = setupPublishFixture("unreachable")
      defer: removeDir(fx.scratch)
      let h = goodHandoff(fx)
      let file = writeCopy(fx, "handoff.json", encodeHandoff(h))
      moveDir(fx.storeBare, fx.storeBare & ".away")
      let res = publish(fx, defaultCall(fx, file))
      checkpoint(res.output)
      check res.code == 75
      moveDir(fx.storeBare & ".away", fx.storeBare)
      # The retry, from the same copy, publishes.
      let retry = publish(fx, defaultCall(fx, file))
      checkpoint(retry.output)
      check retry.code == 0
      check storeHas(fx, h.records[0].path)

  test "a sibling checkout whose git config cannot be read exits 75":
    if hostHasTrustFile():
      skip(TrustFileSkipReason)
    else:
      let fx = setupPublishFixture("sibling-config")
      defer: removeDir(fx.scratch)
      let h = goodHandoff(fx)
      let file = writeCopy(fx, "handoff.json", encodeHandoff(h))
      let config = fx.workspace / "lib-b" / ".git" / "config"
      let saved = readFile(config)
      # A line git cannot parse: `git config` then exits 128 with nothing on
      # stdout. That is no answer about the remotes.
      writeFile(config, saved & "[broken\n")
      let before = storeCommitCount(fx)
      let res = publish(fx, defaultCall(fx, file))
      checkpoint(res.output)
      check res.code == 75
      check storeCommitCount(fx) == before
      # Control: the same file with the configuration repaired publishes, so
      # the 75 was the configuration's.
      writeFile(config, saved)
      let retry = publish(fx, defaultCall(fx, file))
      checkpoint(retry.output)
      check retry.code == 0
      check storeCommitCount(fx) == before + 1

  test "t_records_publish_retry_without_a_trust_file":
    # The push landed but its acknowledgement was lost: the store already
    # holds this handoff's record. The retry exits 0 with the warning.
    if hostHasTrustFile():
      skip(TrustFileSkipReason)
    else:
      let fx = setupPublishFixture("retry")
      defer: removeDir(fx.scratch)
      let h = goodHandoff(fx)
      let seed = fx.scratch / "landed"
      discard must(q(fx.git) & " clone -q " & q(fileUrl(fx.storeBare)) & " " &
        q(seed))
      discard must(q(fx.git) & " -C " & q(seed) &
        " config user.email t@example.invalid")
      discard must(q(fx.git) & " -C " & q(seed) & " config user.name T")
      createDir(seed / h.records[0].path.parentDir)
      writeFile(seed / h.records[0].path, h.records[0].content)
      discard must(q(fx.git) & " -C " & q(seed) & " add locks")
      discard must(q(fx.git) & " -C " & q(seed) & " commit -q -m landed")
      discard must(q(fx.git) & " -C " & q(seed) & " push -q origin main")
      let count = storeCommitCount(fx)
      let file = writeCopy(fx, "handoff.json", encodeHandoff(h))
      let res = publish(fx, defaultCall(fx, file))
      checkpoint(res.output)
      check res.code == 0
      check "unverified store" in res.output
      check storeCommitCount(fx) == count
