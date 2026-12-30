## ``repro records publish`` locates nothing from a record, binds the record's
## own identity, retries only its own failures, and leaves no state behind on
## a refusal. Unified-Locking-And-Hooks.md §18.4, §18.6:
##
## * ``t_records_publish_locates_nothing_from_a_record``
## * ``t_records_publish_binds_its_identity``
## * ``t_records_publish_retries_only_its_own_failures``
## * ``t_records_publish_leaves_no_state_on_refusal``
##
## Mutants: locate the sibling by the record's
## path; accept any remote of the trusted checkout; skip the identity
## comparison; an unknown sibling is exit 75; keep the staged commit on a
## refusal.

import std/[os, posix, strutils, unittest]
import records_publish_harness
import repro_test_support/reasoned_skip

proc handoffWith(fx: PublishFixture; body: proc (sha: string): string):
    LockHandoff =
  result = goodHandoff(fx)
  result.records.setLen(0)
  for sha in fx.merges & @[fx.tip]:
    result.records.add(newHandoffRecord(recordPath("lib-a", "lib-a", sha),
      body(sha)))

proc storeState(fx: PublishFixture): string =
  must(q(fx.git) & " -C " & q(fx.storeCheckout) & " rev-parse HEAD") &
    must(q(fx.git) & " -C " & q(fx.storeCheckout) &
      " status --porcelain --untracked-files=all")

suite "§18.4 records publish trusts only its arguments":
  test "t_records_publish_locates_nothing_from_a_record":
    if hostHasTrustFile(): skip(TrustFileSkipReason)
    else:
      let fx = setupPublishFixture("planted-repo")
      defer: removeDir(fx.scratch)
      # A bare repository planted in the candidate's tree, as the queue's
      # checkout of lib-a would hold it after landing: its configuration
      # runs a command on fetch, and a remote-tracking ref claims the pinned
      # revision is published.
      let planted = fx.workspace / "lib-a" / "pwn"
      let marker = fx.scratch / "planted-ran"
      discard must(q(fx.git) & " init -q --bare " & q(planted))
      discard must(q(fx.git) & " -C " & q(planted) & " config " &
        "remote.origin.url " & q(libBRemote))
      discard must(q(fx.git) & " -C " & q(planted) & " config " &
        "remote.origin.uploadpack " & q("sh -c 'touch " & marker & "; false'"))
      let fake = must(q(fx.git) & " -C " & q(planted) &
        " -c user.name=T -c user.email=t@example.invalid" &
        " commit-tree -m fake 4b825dc642cb6eb9a060e54bf8d69288fbee4904").strip()
      discard must(q(fx.git) & " -C " & q(planted) &
        " update-ref refs/remotes/origin/main " & fake)
      let pinned = fx.handoffWith(proc (sha: string): string =
        recordToml("lib-a", "lib-a", sha, fake, siblingPath = "lib-a/pwn"))
      let file = writeCopy(fx, "planted.json", encodeHandoff(pinned))
      let before = storeCommitCount(fx)
      let res = publish(fx, defaultCall(fx, file))
      checkpoint(res.output)
      check res.code == 2
      check not fileExists(marker)
      check storeCommitCount(fx) == before

      # A pin whose name has no --sibling.
      let unknown = fx.handoffWith(proc (sha: string): string =
        recordToml("lib-a", "lib-a", sha, fx.libBSha, siblingName = "lib-x",
          siblingPath = "lib-b"))
      let r2 = publish(fx, defaultCall(fx, writeCopy(fx, "unknown.json",
        encodeHandoff(unknown))))
      checkpoint(r2.output)
      check r2.code == 2

      # A fork the trusted checkout also has as a second remote: its refs
      # never count.
      let fork = fx.scratch / "fork-lib-b.git"
      discard must(q(fx.git) & " clone -q --bare " & q(fx.libBOrigin) & " " &
        q(fork))
      let libB = fx.workspace / "lib-b"
      writeFile(libB / "forked.txt", "fork\n")
      discard must(q(fx.git) & " -C " & q(libB) & " add forked.txt")
      discard must(q(fx.git) & " -C " & q(libB) & " commit -q -m fork")
      let forked = must(q(fx.git) & " -C " & q(libB) & " rev-parse HEAD").strip()
      discard must(q(fx.git) & " -C " & q(libB) & " remote add fork " &
        q(fileUrl(fork)))
      discard must(q(fx.git) & " -C " & q(libB) & " push -q --no-verify " &
        "fork HEAD:main")
      discard must(q(fx.git) & " -C " & q(libB) & " fetch -q fork")
      let viaFork = fx.handoffWith(proc (sha: string): string =
        recordToml("lib-a", "lib-a", sha, forked))
      let r3 = publish(fx, defaultCall(fx, writeCopy(fx, "fork.json",
        encodeHandoff(viaFork))))
      checkpoint(r3.output)
      check r3.code == 2
      # The same commit pinned on the fork's URL: not the --sibling remote.
      let onFork = fx.handoffWith(proc (sha: string): string =
        recordToml("lib-a", "lib-a", sha, forked,
          siblingRemote = "fork-org"))
      let r3b = publish(fx, defaultCall(fx, writeCopy(fx, "onfork.json",
        encodeHandoff(onFork))))
      checkpoint(r3b.output)
      check r3b.code == 2
      check "--sibling url-prefix" in r3b.output
      check storeCommitCount(fx) == before

      # Control: the same fixture publishes a record pinning lib-b's
      # published commit through the trusted checkout.
      let good = publish(fx, defaultCall(fx, writeCopy(fx, "good.json",
        encodeHandoff(goodHandoff(fx)))))
      checkpoint(good.output)
      check good.code == 0
      check storeCommitCount(fx) == before + 1

  test "t_records_publish_binds_its_identity":
    if hostHasTrustFile(): skip(TrustFileSkipReason)
    else:
      let fx = setupPublishFixture("identity")
      defer: removeDir(fx.scratch)
      let before = storeCommitCount(fx)
      template refused(name: string; body: proc (sha: string): string) =
        # A template, not a proc, like every helper with a ``check``.
        block:
          let n = name
          let h = fx.handoffWith(body)
          let res = publish(fx, defaultCall(fx, writeCopy(fx, n & ".json",
            encodeHandoff(h))))
          checkpoint(n & ": " & res.output)
          check res.code == 2
      # The own entry under another org's remote name.
      refused("other-org", proc (sha: string): string =
        recordToml("lib-a", "lib-a", sha, fx.libBSha,
          ownRemote = "someone-else"))
      # A same-prefix record whose entry for the tip is another repo's
      # (no entry named --repo-name): the pair, not the prefix, is the
      # identity.
      refused("same-prefix-other-name", proc (sha: string): string =
        rawRecordToml("lib-a", [("lib-c", "lib-c", RepoIdentity, sha),
          ("lib-b", "lib-b", LibBPrefix, fx.libBSha)]))
      # Two entries named --repo-name.
      refused("two-own", proc (sha: string): string =
        rawRecordToml("lib-a", [("lib-a", "lib-a", RepoIdentity, sha),
          ("lib-a", "lib-a2", RepoIdentity, sha),
          ("lib-b", "lib-b", LibBPrefix, fx.libBSha)]))
      # A pin under lib-b's prefix but with another repo name.
      refused("pin-other-name", proc (sha: string): string =
        rawRecordToml("lib-a", [("lib-a", "lib-a", RepoIdentity, sha),
          ("lib-c", "lib-c", LibBPrefix, fx.libBSha)]))
      check storeCommitCount(fx) == before
      # A --repo, --project or --repo-name outside the name grammar.
      for (field, value) in [("repo", "example.invalid/org"),
          ("repo", "https://example.invalid/lib-a"), ("repoName", ".."),
          ("project", "a b")]:
        var c = defaultCall(fx, writeCopy(fx, "grammar.json",
          encodeHandoff(goodHandoff(fx))))
        case field
        of "repo": c.repo = value
        of "repoName": c.repoName = value
        else: c.project = value
        let res = publish(fx, c)
        checkpoint(field & "=" & value & ": " & res.output)
        check res.code == 2
      # Control (vacuity guard): the real name-form record publishes.
      let good = publish(fx, defaultCall(fx, writeCopy(fx, "good.json",
        encodeHandoff(goodHandoff(fx)))))
      checkpoint(good.output)
      check good.code == 0
      check storeCommitCount(fx) == before + 1

  test "t_records_publish_retries_only_its_own_failures":
    if hostHasTrustFile(): skip(TrustFileSkipReason)
    else:
      let fx = setupPublishFixture("two-or-75")
      defer: removeDir(fx.scratch)
      let unpublished = fx.handoffWith(proc (sha: string): string =
        recordToml("lib-a", "lib-a", sha, repeat('e', 40)))
      let r1 = publish(fx, defaultCall(fx, writeCopy(fx, "unpub.json",
        encodeHandoff(unpublished))))
      checkpoint(r1.output)
      check r1.code == 2
      let unknown = fx.handoffWith(proc (sha: string): string =
        recordToml("lib-a", "lib-a", sha, fx.libBSha, siblingName = "lib-x"))
      let r2 = publish(fx, defaultCall(fx, writeCopy(fx, "unknown.json",
        encodeHandoff(unknown))))
      checkpoint(r2.output)
      check r2.code == 2
      # The trusted sibling's remote is unreachable: 75. The pin is not in
      # the checkout yet, so only a fetch could answer.
      let libB = fx.workspace / "lib-b"
      let side = fx.scratch / "side"
      discard must(q(fx.git) & " clone -q " & q(fx.libBOrigin) & " " & q(side))
      writeFile(side / "s.txt", "s\n")
      discard must(q(fx.git) & " -C " & q(side) & " add s.txt")
      discard must(q(fx.git) & " -C " & q(side) & " -c user.email=t@e.invalid " &
        "-c user.name=T commit -q -m s")
      discard must(q(fx.git) & " -C " & q(side) & " push -q --no-verify " &
        "origin HEAD:main")
      let newer = must(q(fx.git) & " -C " & q(side) & " rev-parse HEAD").strip()
      moveDir(fx.libBOrigin, fx.libBOrigin & ".away")
      let pinNewer = fx.handoffWith(proc (sha: string): string =
        recordToml("lib-a", "lib-a", sha, newer))
      let file = writeCopy(fx, "newer.json", encodeHandoff(pinNewer))
      let r3 = publish(fx, defaultCall(fx, file))
      checkpoint(r3.output)
      check r3.code == 75
      moveDir(fx.libBOrigin & ".away", fx.libBOrigin)
      let r4 = publish(fx, defaultCall(fx, file))
      checkpoint(r4.output)
      check r4.code == 0
      discard libB

  test "t_records_publish_leaves_no_state_on_refusal":
    if hostHasTrustFile(): skip(TrustFileSkipReason)
    else:
      let fx = setupPublishFixture("no-state")
      defer: removeDir(fx.scratch)
      let hook = fx.storeBare / "hooks" / "pre-receive"
      writeFile(hook, "#!/bin/sh\necho 'store says no' >&2\nexit 1\n")
      discard posix.chmod(hook.cstring, 0o755.Mode)
      let before = fx.storeState()
      let res = publish(fx, defaultCall(fx, writeCopy(fx, "h.json",
        encodeHandoff(goodHandoff(fx)))))
      checkpoint(res.output)
      check res.code != 0
      check fx.storeState() == before
      removeFile(hook)
      # A checkout found ahead of the fetched tip refuses, and is left so.
      writeFile(fx.storeCheckout / "stray.txt", "x\n")
      discard must(q(fx.git) & " -C " & q(fx.storeCheckout) & " add stray.txt")
      discard must(q(fx.git) & " -C " & q(fx.storeCheckout) &
        " commit -q -m stray")
      let aheadState = fx.storeState()
      let ahead = publish(fx, defaultCall(fx, writeCopy(fx, "h3.json",
        encodeHandoff(goodHandoff(fx)))))
      checkpoint(ahead.output)
      check ahead.code == 2
      check fx.storeState() == aheadState
      discard must(q(fx.git) & " -C " & q(fx.storeCheckout) &
        " reset -q --hard HEAD~1")
      # A later good call publishes only its own records.
      let count = storeCommitCount(fx)
      let good = publish(fx, defaultCall(fx, writeCopy(fx, "h2.json",
        encodeHandoff(goodHandoff(fx)))))
      checkpoint(good.output)
      check good.code == 0
      check storeCommitCount(fx) == count + 1
      check not storeHas(fx, "stray.txt")

suite "§18.4 records publish takes nothing from a record as an option":
  test "t_records_publish_takes_no_option_from_a_record":
    if hostHasTrustFile(): skip(TrustFileSkipReason)
    else:
      let fx = setupPublishFixture("no-option")
      defer: removeDir(fx.scratch)
      let marker = fx.scratch / "upload-pack-ran"
      let before = storeCommitCount(fx)
      for rev in ["--upload-pack=touch " & marker, fx.libBSha[0 ..< 12],
          fx.libBSha.toUpperAscii(), fx.libBSha & "0"]:
        let h = fx.handoffWith(proc (sha: string): string =
          recordToml("lib-a", "lib-a", sha, rev))
        let res = publish(fx, defaultCall(fx, writeCopy(fx, "rev.json",
          encodeHandoff(h))))
        checkpoint(rev & ": " & res.output)
        check res.code == 2
        check "not a full lower-case sha" in res.output
      check not fileExists(marker)
      check storeCommitCount(fx) == before

  test "t_records_publish_takes_no_option_from_a_record_remote":
    if hostHasTrustFile(): skip(TrustFileSkipReason)
    else:
      let fx = setupPublishFixture("no-option-remote")
      defer: removeDir(fx.scratch)
      let marker = fx.scratch / "upload-pack-ran"
      let evil = "--upload-pack=touch " & marker
      let before = storeCommitCount(fx)
      # As the record's own remote, and as a pin's remote.
      for which in ["own", "pin"]:
        let h = fx.handoffWith(proc (sha: string): string =
          if which == "own":
            recordToml("lib-a", "lib-a", sha, fx.libBSha, ownRemote = evil)
          else:
            recordToml("lib-a", "lib-a", sha, fx.libBSha,
              siblingRemote = evil))
        let res = publish(fx, defaultCall(fx, writeCopy(fx, which & ".json",
          encodeHandoff(h))))
        checkpoint(which & ": " & res.output)
        check res.code == 2
      check not fileExists(marker)
      check storeCommitCount(fx) == before

  test "t_records_publish_splits_a_sibling_on_three_equals":
    if hostHasTrustFile(): skip(TrustFileSkipReason)
    else:
      let fx = setupPublishFixture("three-equals")
      defer: removeDir(fx.scratch)
      # A URL holding "=": lib-b's origin moved to a path that contains one.
      let moved = fx.scratch / "origin=lib-b.git"
      moveDir(fx.libBOrigin, moved)
      let url = fileUrl(moved)
      let libB = fx.workspace / "lib-b"
      discard must(q(fx.git) & " -C " & q(libB) & " remote set-url origin " &
        q(url))
      let h = goodHandoff(fx)
      let file = writeCopy(fx, "eq.json", encodeHandoff(h))
      var c = defaultCall(fx, file)
      let before = storeCommitCount(fx)
      let p = LibBPrefix
      # Refused (exit 2): "=" in the name, in the url-prefix; a relative
      # checkout; an empty field.
      for bad in ["lib=b=" & p & "=" & libB & "=" & url,
          "lib-b=ex=org=" & libB & "=" & url,
          "lib-b=" & p & "=relative/lib-b=" & url,
          "lib-b==" & libB & "=" & url, "=" & p & "=" & libB & "=" & url,
          "lib-b=" & p & "==" & url, "lib-b=" & p & "=" & libB & "="]:
        c.siblings = @[bad]
        let res = publish(fx, c)
        checkpoint(bad & ": " & res.output)
        check res.code == 2
      # The old three-field form refuses, as itself: no fallback. Its URL has
      # no "=" here, so the value really has three fields.
      c.siblings = @["lib-b=" & libB & "=file:///nonexistent/lib-b.git"]
      let old = publish(fx, c)
      checkpoint(old.output)
      check old.code == 2
      check "is not <name>=<url-prefix>=<checkout>=<url>" in old.output
      # With "=" in the URL the old form reads as four fields, the checkout
      # in the url-prefix slot; it still refuses.
      c.siblings = @["lib-b=" & libB & "=" & url]
      let oldEq = publish(fx, c)
      checkpoint(oldEq.output)
      check oldEq.code == 2
      # "=" in the checkout cannot be told apart from a split: it is never
      # taken as that checkout, and nothing is published. The checkout named
      # is `<lib-b>=x`; the split takes lib-b's real checkout and leaves
      # `x=<url>` as the URL, which is no remote of it: refused (exit 2).
      # (The part before the "=" is a real repository so that the refusal is
      # this one: a directory that is no repository is "cannot tell", 75.)
      c.siblings = @["lib-b=" & p & "=" & libB & "=x=" & url]
      let inCheckout = publish(fx, c)
      checkpoint(inCheckout.output)
      check inCheckout.code == 2
      check ("is no remote of " & libB) in inCheckout.output
      check storeCommitCount(fx) == before
      # Used whole: the URL after the third "=" keeps its own "=".
      c.siblings = @["lib-b=" & p & "=" & libB & "=" & url]
      let good = publish(fx, c)
      checkpoint(good.output)
      check good.code == 0
