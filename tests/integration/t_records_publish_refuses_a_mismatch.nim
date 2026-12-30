## The publisher refuses (exit 2) every mismatch between the handoff and the
## update the queue gated, and publishes nothing. Also the revision binding
## and the binding of the records' directory to --project and --repo-name.
## Unified-Locking-And-Hooks.md §18.4, §18.6
## ``t_records_publish_refuses_a_mismatch``,
## ``t_records_publish_binds_revisions`` and
## ``t_records_publish_binds_the_repo_directory``.
##
## Mutants (each must fail this test): drop any one comparison; take the
## project or the repo name from the handoff instead of the arguments.

import std/[os, posix, strutils, unittest]
import records_publish_harness
import repro_test_support/reasoned_skip

template expectRefused(fx: PublishFixture; c: PublishCall; what: string) =
  ## A template, not a proc: a ``check`` that fails inside a proc prints
  ## "Check failed" but leaves the case [OK].
  block:
    let call = c
    let before = storeCommitCount(fx)
    let res = publish(fx, call)
    checkpoint(what & ": " & res.output)
    check res.code == 2
    check storeCommitCount(fx) == before

suite "§18.4 the publisher refuses a mismatch":
  test "t_records_publish_refuses_a_mismatch":
    if hostHasTrustFile():
      skip(TrustFileSkipReason)
    else:
      let fx = setupPublishFixture("mismatch", mergesBelowTip = 1)
      defer: removeDir(fx.scratch)
      let h = goodHandoff(fx)
      let file = writeCopy(fx, "good.json", encodeHandoff(h))
      let ok = defaultCall(fx, file)
      let wrongSha = "9999999999999999999999999999999999999999"

      var c = ok; c.sha = wrongSha
      expectRefused(fx, c, "wrong --sha")
      # A --sha the handoff HAS a record for, with the tip listed as a
      # --revision: the record bindings all pass, so only the comparison with
      # the pushed new value can refuse.
      c = ok; c.sha = fx.merges[0]; c.revisions = @[fx.tip]
      expectRefused(fx, c, "--sha is a listed revision, not the pushed tip")
      c = ok; c.old = wrongSha
      expectRefused(fx, c, "wrong --old")
      c = ok; c.refName = "refs/heads/other"
      expectRefused(fx, c, "wrong --ref")
      # A --repo in the name grammar, so the comparisons are reached.
      c = ok; c.repo = "other-org"
      expectRefused(fx, c, "wrong --repo")
      # The handoff's own repo differs while every record files lib-a under
      # --repo: only the comparison of the handoff's repo can refuse.
      var otherHandoffRepo = h
      otherHandoffRepo.repo = "other-org"
      expectRefused(fx, defaultCall(fx, writeCopy(fx, "otherhrepo.json",
        encodeHandoff(otherHandoffRepo))), "the handoff names another repo")
      c = ok; c.remoteUrl = fileUrl(fx.libBOrigin)
      expectRefused(fx, c, "wrong --remote-url")

      var two = h
      two.pushed.add(HandoffPushed(refName: "refs/heads/x", oldSha: fx.base,
        newSha: fx.tip))
      expectRefused(fx, defaultCall(fx, writeCopy(fx, "two.json",
        encodeHandoff(two))), "a second update")

      var otherRepo = h
      otherRepo.records[^1] = newHandoffRecord(h.records[^1].path,
        recordToml("lib-a", "lib-z", fx.tip, fx.libBSha))
      expectRefused(fx, defaultCall(fx, writeCopy(fx, "otherrepo.json",
        encodeHandoff(otherRepo))), "TOML names another repo")

      var otherRev = h
      otherRev.records[^1] = newHandoffRecord(h.records[^1].path,
        recordToml("lib-a", "lib-a", fx.base, fx.libBSha))
      expectRefused(fx, defaultCall(fx, writeCopy(fx, "otherrev.json",
        encodeHandoff(otherRev))), "TOML names another revision")

      # The record's own [[repo]] path is not canonical: refused as a
      # mismatch (2), never left to the store check (which answered 75).
      for bad in ["lib-a/", "./lib-a", "lib-a//x"]:
        var badPath = h
        badPath.records[^1] = newHandoffRecord(h.records[^1].path,
          rawRecordToml("lib-a", [("lib-a", bad, RepoIdentity, fx.tip),
            ("lib-b", "lib-b", LibBPrefix, fx.libBSha)]))
        expectRefused(fx, defaultCall(fx, writeCopy(fx, "badpath.json",
          encodeHandoff(badPath))), "own path '" & bad & "'")

      var unpublished = h
      unpublished.records[^1] = newHandoffRecord(h.records[^1].path,
        recordToml("lib-a", "lib-a", fx.tip, wrongSha))
      expectRefused(fx, defaultCall(fx, writeCopy(fx, "unpub.json",
        encodeHandoff(unpublished))), "an unpublished sibling pin")

      let text = encodeHandoff(h)
      expectRefused(fx, defaultCall(fx, writeCopy(fx, "dup.json",
        text.replace("\"repo\":", "\"repo\": \"x\", \"repo\":"))),
        "duplicate JSON keys")
      # The non-UTF-8 byte goes into producer.revision, a field that nothing
      # binds, so the refusal can only be the encoding's: the same file
      # without the byte publishes (below). In a bound field such as "repo"
      # the byte would also be a wrong repo, and that refusal would hide a
      # missing UTF-8 check. The injection must land: a pattern that matches
      # nothing would hand the publisher the good file.
      var marked = h
      marked.producer.revision = "utf8-probe"
      let markedText = encodeHandoff(marked)
      let badUtf8 = markedText.replace("utf8-probe", "utf8-probe\xff")
      doAssert badUtf8 != markedText, "the non-UTF-8 injection matched nothing"
      block:
        let before = storeCommitCount(fx)
        let res = publish(fx, defaultCall(fx, writeCopy(fx, "utf8.json",
          badUtf8)))
        checkpoint("non-UTF-8: " & res.output)
        check res.code == 2
        check "not valid UTF-8" in res.output
        check storeCommitCount(fx) == before

      createSymlink(file, fx.scratch / "link.json")
      expectRefused(fx, defaultCall(fx, fx.scratch / "link.json"), "a link")
      c = ok; c.owner = "root"
      if getuid() != 0: expectRefused(fx, c, "another owner")
      c = ok; c.group = "root"
      if getgid() != 0: expectRefused(fx, c, "another group")
      expectRefused(fx, defaultCall(fx, writeCopy(fx, "mode.json", text,
        0o640)), "another mode")
      c = defaultCall(fx, writeCopy(fx, "world.json", text, 0o644))
      c.mode = "0644"
      expectRefused(fx, c, "a world-readable file")

      # The vacuity guard: the same fixture, unmodified, publishes.
      let good = publish(fx, ok)
      checkpoint("good: " & good.output)
      check good.code == 0
      # And the probe's file without the bad byte is accepted too (already
      # published identically): producer.revision binds nothing, so the
      # non-UTF-8 refusal above was the encoding's alone.
      let probe = publish(fx, defaultCall(fx, writeCopy(fx, "probe.json",
        markedText)))
      checkpoint("probe: " & probe.output)
      check probe.code == 0

  test "t_records_publish_binds_revisions":
    if hostHasTrustFile():
      skip(TrustFileSkipReason)
    else:
      let fx = setupPublishFixture("revisions", mergesBelowTip = 2)
      defer: removeDir(fx.scratch)
      let h = goodHandoff(fx)
      let file = writeCopy(fx, "good.json", encodeHandoff(h))
      # A record whose revision is neither --sha nor a listed --revision.
      var c = defaultCall(fx, file)
      c.revisions = @[fx.merges[0]]
      expectRefused(fx, c, "an unlisted record revision")
      # A listed --revision with no record.
      var fewer = h
      fewer.records.delete(0)
      c = defaultCall(fx, writeCopy(fx, "fewer.json", encodeHandoff(fewer)))
      expectRefused(fx, c, "a listed revision without a record")
      # No record for the tip.
      var noTip = h
      noTip.records.setLen(noTip.records.len - 1)
      expectRefused(fx, defaultCall(fx, writeCopy(fx, "notip.json",
        encodeHandoff(noTip))), "no record for the tip")
      let good = publish(fx, defaultCall(fx, file))
      checkpoint("good: " & good.output)
      check good.code == 0
      for r in h.records: check storeHas(fx, r.path)

  test "t_records_publish_binds_the_repo_directory":
    if hostHasTrustFile():
      skip(TrustFileSkipReason)
    else:
      let fx = setupPublishFixture("directory")
      defer: removeDir(fx.scratch)
      # A well-formed handoff aimed at ANOTHER project's directory, and one
      # aimed at another repo name's, each with a tip record that names that
      # other place consistently. Only the arguments can catch them.
      var otherProject = goodHandoff(fx)
      otherProject.records[0] = newHandoffRecord(
        recordPath("victim", "lib-a", fx.tip),
        recordToml("victim", "lib-a", fx.tip, fx.libBSha))
      expectRefused(fx, defaultCall(fx, writeCopy(fx, "proj.json",
        encodeHandoff(otherProject))), "another project's directory")
      var otherName = goodHandoff(fx)
      otherName.records[0] = newHandoffRecord(
        recordPath("lib-a", "victim", fx.tip),
        recordToml("lib-a", "victim", fx.tip, fx.libBSha))
      expectRefused(fx, defaultCall(fx, writeCopy(fx, "name.json",
        encodeHandoff(otherName))), "another repo name's directory")
      check not storeHas(fx, recordPath("victim", "lib-a", fx.tip))
      check not storeHas(fx, recordPath("lib-a", "victim", fx.tip))
