## The pre-push gate refuses a push whose committed `repro.lock` has a self
## entry that is not an ancestor of the pushed commit
## (Unified-Locking-And-Hooks.md §13.5, property
## `committed_lock_self_pin_not_ancestor`).
##
## WHY. The self entry (`self = "true"`) records the commit the lock was
## refreshed on. A refresh followed by a rebase or amend leaves it naming a
## commit the push never delivers. Nothing refused that push, and every later
## pusher's gate refused instead, over a revision none of them could restore.
## The check asks `git merge-base --is-ancestor <self> <pushed>` locally, so
## the push that introduces such a lock is the one refused.
##
## Cases:
##   1. Rebase shape: the lock pins A, is committed in B, and B is rebased
##      onto a new upstream commit. A is still in the checkout but is not an
##      ancestor of the rebased B' → refused, `relation=not-ancestor`, remedy
##      naming `repro lock refresh` and the fetched `origin/main`.
##   2. Never published: the self entry names a commit id no repository has
##      → refused, `relation=absent`.
##   3. Equality: the revision IS the pushed commit → an ancestor. A commit
##      cannot carry its own id in its tree, so this is asked of the
##      primitive the gate uses (`judgeCommittedLockSelfPin`), not end to end.
##   4. The normal case: the self entry pins the parent of the commit that
##      carries the lock → the gate passes.
##   5. A malformed revision (`--output=…`, then 40 non-hex characters) →
##      refused, `relation=malformed`. A logging `git` first on PATH shows
##      that the value never reached git at all.
##   6. No `repro.lock` at all, a lock with no entries (the gate passes),
##      and a lock whose only entry pins another repository at a path not
##      checked out (refused only as `pre_push_needs_workspace`) → the check
##      is inert.
##   7. A stream of several records: the good `main`, the deletion of a
##      published branch (zero local object) and a `topic` whose lock pins a
##      commit no repository has. Without `topic` the gate passes; with it,
##      it refuses naming the `topic` commit and not the `main` one.
##   8. No refs stream (`repro check` run by hand): HEAD is judged, refused
##      for an absent self pin, and passes once the lock is re-pinned at the
##      commit that was being pushed, which is the remedy's shape.
##   9. Already published: the case 1 commit, once `refs/remotes/origin/main`
##      reaches it, pushed again as a NEW branch and as a new tag through the
##      managed hook's entry point with the remote NAME `origin` → passes,
##      and the notice names it `relation=already-published` with that
##      tracking ref. The same push with the remote given as a URL (Git hands
##      the hook the URL as its name) is judged and refused. Negative
##      control: a child commit carrying the same lock that no origin
##      tracking ref reaches is refused under the remote name. A clean push
##      under the remote name never asks git about the remote at all.
##
## Each refused case publishes its commit first with plain git, so the lock
## is the only thing the gate run is about (`repro check` run by hand is
## given no remote, and refuses an unpublished HEAD on that account).
##
## Falsifiability: with the check disabled, case 1 exits 0, case 2 is
## refused only by the integrity stage (`locked-integrity-mismatch`), and
## case 5 likewise, after the value has reached git. Cases 7 and 8 lose the
## property from their refusals. With only the already-published skip
## disabled, case 9's published pushes are refused and cases 1-8 still pass.
## With the push remote looked up before any commit would be refused, case 9's
## clean push records that lookup.
## Cases 1-8 run `repro check` by hand, which is given no remote name, so
## every commit they publish first is still judged there.
##
## NO MOCKS: a real bare origin and clones over `file://`, and the built
## `repro`. The logging `git` of case 5 runs the real git.

import std/[os, strutils, tempfiles, unittest]
import repro_test_support
import repro_test_support/reasoned_skip
import repro_cli_support/committed_lock_self_pin
import ./committed_lock_siblings_fixture

const zeroSha = "0000000000000000000000000000000000000000"
const property = "committed_lock_self_pin_not_ancestor"

type SelfPinFixture = object
  gitBin, repro, scratch, origin, work: string

proc g(fx: SelfPinFixture; repo, args: string): string =
  requireCmd(q(fx.gitBin) & " -C " & q(repo) & " " & args).strip()

proc configure(fx: SelfPinFixture; repo: string) =
  discard fx.g(repo, "config user.email tester@example.invalid")
  discard fx.g(repo, "config user.name \"Lock Tester\"")
  discard fx.g(repo, "config commit.gpgsign false")

proc commitFile(fx: SelfPinFixture; repo, name, body: string): string =
  writeFile(repo / name, body)
  discard fx.g(repo, "add -- " & q(name))
  discard fx.g(repo, "commit -q -m " & q("add " & name))
  fx.g(repo, "rev-parse HEAD")

proc setup(label: string): SelfPinFixture =
  ## A bare origin and a working clone with one published seed commit. No
  ## `repro.nim`: the repo declares no dependency, so the only lock question
  ## the gate asks of it is the self entry.
  result.gitBin = findExe("git")
  result.repro = reproBinary()
  result.scratch = createTempDir("repro-" & label & "-", "")
  result.origin = result.scratch / "origin.git"
  result.work = result.scratch / "app"
  discard requireCmd(q(result.gitBin) & " init -q --bare -b main " &
    q(result.origin))
  discard requireCmd(q(result.gitBin) & " clone -q " &
    q(fileUrl(result.origin)) & " " & q(result.work))
  result.configure(result.work)
  discard result.commitFile(result.work, "README.md", "self-pin fixture\n")
  # The gate's own work/report tree must not make the next run see a dirty
  # checkout.
  discard result.commitFile(result.work, ".gitignore", "/.repro/\n")
  discard result.g(result.work, "push -q origin main")

proc lockBody(fx: SelfPinFixture; entries: openArray[string]): string =
  "schema = \"reprobuild.solved-graph-lock.v3\"\n\n[lock]\n" &
    "platform = \"amd64-linux\"\noptimal = true\n" &
    "inputs_digest = \"self-pin-fixture\"\nvariants = []\npackages = []\n" &
    "deps = [\n  " & entries.join(",\n  ") & "\n]\n"

proc selfEntry(fx: SelfPinFixture; rev: string): string =
  "{ name = \"app\", self = \"true\", coord_kind = \"vcs\", url = \"" &
    fileUrl(fx.origin) & "\", revision = \"" & rev &
    "\", integrity = \"git-sha1:" & rev & "\", version = \"\", " &
    "visibility = \"public\", participation = \"\", depends = \"\", " &
    "tags = \"\" }"

proc commitLock(fx: SelfPinFixture; body: string): string =
  ## Commit ``body`` as the repo's `repro.lock`; the new HEAD.
  fx.commitFile(fx.work, "repro.lock", body)

proc publish(fx: SelfPinFixture) =
  ## Push HEAD to origin with plain git (the clone has no managed hooks).
  ## `repro check` run by hand is given no remote, so it cannot accept an
  ## unpublished HEAD as the push being gated; publishing first leaves the
  ## lock as the only thing a case's gate run is about.
  discard fx.g(fx.work, "push -q origin main")

proc gateWith(fx: SelfPinFixture; records: openArray[string];
    pathPrefix = "", withStream = true): CmdResult =
  ## The pre-push gate as the managed hook runs it, handed ``records`` as
  ## its refs stream; with ``withStream = false``, as run by hand, with none.
  var args = @[fx.repro, "check", "--mode=pre-push",
    "--workspace-root=" & fx.work, "--current-repo=" & fx.work]
  if withStream:
    let refs = fx.scratch / "pushed-refs.txt"
    writeFile(refs, records.join("\n") & "\n")
    args.add("--pushed-refs=" & refs)
  var env: seq[tuple[name, value: string]]
  if pathPrefix.len > 0:
    env.add(("PATH", pathPrefix & $PathSep & getEnv("PATH")))
  runShell(shellCommand(args, env), fx.work)

proc mainRecord(fx: SelfPinFixture): string =
  ## The pre-push record of a push of HEAD to `main` over the remote's tip.
  "refs/heads/main " & fx.g(fx.work, "rev-parse HEAD") & " refs/heads/main " &
    fx.g(fx.work, "rev-parse origin/main")

proc gate(fx: SelfPinFixture; pathPrefix = ""): CmdResult =
  ## The pre-push gate for a push of HEAD to `main`.
  fx.gateWith([fx.mainRecord()], pathPrefix)

proc dispatch(fx: SelfPinFixture; records: openArray[string];
    remoteName, remoteLocation: string; pathPrefix = ""): CmdResult =
  ## The pre-push gate through the managed hook's entry point, which hands
  ## it Git's two hook arguments: the remote's name and its location. For a
  ## push by URL Git passes the URL as both.
  let refs = fx.scratch / "dispatched-refs.txt"
  writeFile(refs, records.join("\n") & "\n")
  var env: seq[tuple[name, value: string]]
  if pathPrefix.len > 0:
    env.add(("PATH", pathPrefix & $PathSep & getEnv("PATH")))
  runShell(shellCommand([fx.repro, "hooks", "dispatch", "pre-push",
    "--protocol=2", "--repo-root=" & fx.work, "--refs-file=" & refs, "--",
    remoteName, remoteLocation], env), fx.work)

proc rebasedSelfPin(fx: SelfPinFixture; label: string):
    tuple[a, pushed: string] =
  ## Case 1's shape: a lock pinning A, committed in B, B rebased onto a commit
  ## someone else published. ``pushed`` is the rebased B (HEAD), not published.
  result.a = fx.commitFile(fx.work, "a.txt", "a\n")
  discard fx.commitLock(fx.lockBody([fx.selfEntry(result.a)]))
  let other = fx.scratch / ("other-" & label)
  discard requireCmd(q(fx.gitBin) & " clone -q " & q(fileUrl(fx.origin)) &
    " " & q(other))
  fx.configure(other)
  discard fx.commitFile(other, "u.txt", "u\n")
  discard fx.g(other, "push -q origin main")
  discard fx.g(fx.work, "fetch -q origin")
  discard fx.g(fx.work, "rebase -q origin/main")
  result.pushed = fx.g(fx.work, "rev-parse HEAD")

proc toolsMissing(): bool = findExe("git").len == 0

suite "pre-push refuses a committed lock whose self pin this push does not publish":

  test "1. a self pin a rebase replaced is refused":
    if toolsMissing():
      skip("git is not on PATH; every fixture here is a real repository")
    else:
      var fx = setup("selfpin-rebase")
      defer: removeDir(fx.scratch)
      # Someone else publishes U; this clone fetches it and rebases.
      let (a, pushed) = fx.rebasedSelfPin("rebase")
      fx.publish()
      check runCmd(q(fx.gitBin) & " -C " & q(fx.work) &
        " merge-base --is-ancestor " & a & " " & pushed).code == 1
      let r = fx.gate()
      checkpoint(r.output)
      check r.code == 2
      check property in r.output
      check ("self=" & a & " pushed=" & pushed & " relation=not-ancestor") in
        r.output
      check "repro lock refresh" in r.output
      check "origin/main" in r.output
      check "WITHOUT rebasing" in r.output
      # Before the integrity stage, which no longer gets to say "GONE".
      check "locked-integrity-mismatch" notin r.output

  test "2. a self pin no repository has is refused":
    if toolsMissing():
      skip("git is not on PATH; every fixture here is a real repository")
    else:
      var fx = setup("selfpin-absent")
      defer: removeDir(fx.scratch)
      let stranger = "1111111111111111111111111111111111111111"
      discard fx.commitLock(fx.lockBody([fx.selfEntry(stranger)]))
      fx.publish()
      let r = fx.gate()
      checkpoint(r.output)
      check r.code == 2
      check property in r.output
      check ("self=" & stranger) in r.output
      check "relation=absent" in r.output
      check "locked-integrity-mismatch" notin r.output

  test "3. the pushed commit itself counts as an ancestor":
    if toolsMissing():
      skip("git is not on PATH; every fixture here is a real repository")
    else:
      var fx = setup("selfpin-equal")
      defer: removeDir(fx.scratch)
      let head = fx.g(fx.work, "rev-parse HEAD")
      check judgeCommittedLockSelfPin(fx.gitBin, fx.work, head, head).verdict ==
        spAncestor
      let child = fx.commitFile(fx.work, "c.txt", "c\n")
      check judgeCommittedLockSelfPin(fx.gitBin, fx.work, head, child).verdict ==
        spAncestor
      check judgeCommittedLockSelfPin(fx.gitBin, fx.work, child, head).verdict ==
        spNotAncestor

  test "4. a self pin at the parent of the lock commit passes":
    if toolsMissing():
      skip("git is not on PATH; every fixture here is a real repository")
    else:
      var fx = setup("selfpin-parent")
      defer: removeDir(fx.scratch)
      let parent = fx.g(fx.work, "rev-parse HEAD")
      discard fx.commitLock(fx.lockBody([fx.selfEntry(parent)]))
      fx.publish()
      let r = fx.gate()
      checkpoint(r.output)
      check r.code == 0
      check property notin r.output

  test "5. a malformed self revision is refused before it reaches git":
    if toolsMissing():
      skip("git is not on PATH; every fixture here is a real repository")
    else:
      var fx = setup("selfpin-malformed")
      defer: removeDir(fx.scratch)
      # A logging `git` first on PATH: every argv the gate hands git.
      let shim = fx.scratch / "shim"
      createDir(shim)
      let log = fx.scratch / "git-argv.log"
      writeFile(shim / "git", "#!/bin/sh\nprintf '%s\\n' \"$*\" >> " &
        q(log) & "\nexec " & q(fx.gitBin) & " \"$@\"\n")
      setFilePermissions(shim / "git", {fpUserRead, fpUserWrite, fpUserExec})
      let probe = fx.scratch / "selfpin-probe"
      for bad in ["--output=" & probe, "zz" & repeat('z', 38)]:
        discard fx.commitLock(fx.lockBody([fx.selfEntry(bad)]))
        fx.publish()
        if fileExists(log): removeFile(log)
        let r = fx.gate(pathPrefix = shim)
        checkpoint(r.output)
        check r.code == 2
        check property in r.output
        check "relation=malformed" in r.output
        check "not a full 40- or 64-hex commit id" in r.output
        check "locked-integrity-mismatch" notin r.output
        # The shim did run (so the log proves something), and never saw it.
        check fileExists(log)
        if fileExists(log):
          check bad notin readFile(log)
        check not fileExists(probe)

  test "6. no self entry, or no repro.lock: the check is inert":
    if toolsMissing():
      skip("git is not on PATH; every fixture here is a real repository")
    else:
      var fx = setup("selfpin-inert")
      defer: removeDir(fx.scratch)
      # No repro.lock at all.
      let r0 = fx.gate()
      checkpoint(r0.output)
      check r0.code == 0
      check property notin r0.output
      # A lock with no entries at all: the whole gate passes.
      discard fx.commitLock(fx.lockBody([]))
      fx.publish()
      let rEmpty = fx.gate()
      checkpoint(rEmpty.output)
      check rEmpty.code == 0
      check property notin rEmpty.output
      # A lock whose only entry is a sibling. The gate refuses it on another
      # account (that sibling is not checked out beside this clone, which is
      # in no workspace), a refusal that does not stop the later stages; this
      # one stays silent.
      let entry = "{ name = \"elsewhere\", coord_kind = \"vcs\", url = " &
        "\"https://example.invalid/elsewhere\", revision = \"" &
        repeat('2', 40) & "\", integrity = \"git-sha1:" & repeat('2', 40) &
        "\", version = \"\", visibility = \"public\", participation = \"\", " &
        "depends = \"\", tags = \"\" }"
      discard fx.commitLock(fx.lockBody([entry]))
      fx.publish()
      let r1 = fx.gate()
      checkpoint(r1.output)
      check r1.code == 2
      check "pre_push_needs_workspace" in r1.output
      check property notin r1.output

  test "7. every pushed ref is judged; a deletion record is skipped":
    if toolsMissing():
      skip("git is not on PATH; every fixture here is a real repository")
    else:
      var fx = setup("selfpin-multi")
      defer: removeDir(fx.scratch)
      let seed = fx.g(fx.work, "rev-parse HEAD")
      # `gone`: a published branch the push deletes.
      discard fx.g(fx.work, "push -q origin HEAD:refs/heads/gone")
      # `topic`: a lock whose self entry no repository has.
      discard fx.g(fx.work, "switch -q -c topic")
      let stranger = "3333333333333333333333333333333333333333"
      let topic = fx.commitLock(fx.lockBody([fx.selfEntry(stranger)]))
      discard fx.g(fx.work, "push -q origin topic")
      # `main`: a lock pinning its parent, the normal case.
      discard fx.g(fx.work, "switch -q main")
      let good = fx.commitLock(fx.lockBody([fx.selfEntry(seed)]))
      fx.publish()
      let deletion = "(delete) " & zeroSha & " refs/heads/gone " & seed
      let mainRec = "refs/heads/main " & good & " refs/heads/main " & seed
      let topicRec = "refs/heads/topic " & topic & " refs/heads/topic " &
        zeroSha
      # The good ref with a deletion: nothing to refuse.
      let ok = fx.gateWith([mainRec, deletion])
      checkpoint(ok.output)
      check ok.code == 0
      check property notin ok.output
      # The bad ref second, after the good one and the deletion: refused,
      # naming the bad commit and only it.
      let r = fx.gateWith([mainRec, deletion, topicRec])
      checkpoint(r.output)
      check r.code == 2
      check property in r.output
      check ("self=" & stranger & " pushed=" & topic & " relation=absent") in
        r.output
      check ("pushed=" & good) notin r.output

  test "8. without a refs stream the gate judges HEAD":
    if toolsMissing():
      skip("git is not on PATH; every fixture here is a real repository")
    else:
      var fx = setup("selfpin-nostream")
      defer: removeDir(fx.scratch)
      let stranger = "4444444444444444444444444444444444444444"
      let bad = fx.commitLock(fx.lockBody([fx.selfEntry(stranger)]))
      fx.publish()
      let r = fx.gateWith([], withStream = false)
      checkpoint(r.output)
      check r.code == 2
      check property in r.output
      check ("self=" & stranger & " pushed=" & bad & " relation=absent") in
        r.output
      # Re-pinned at the commit being pushed, as the remedy says: passes.
      discard fx.commitLock(fx.lockBody([fx.selfEntry(bad)]))
      fx.publish()
      let fixed = fx.gateWith([], withStream = false)
      checkpoint(fixed.output)
      check fixed.code == 0
      check property notin fixed.output

  test "9. an already-published commit is not judged under a remote name":
    if toolsMissing():
      skip("git is not on PATH; every fixture here is a real repository")
    else:
      var fx = setup("selfpin-published")
      defer: removeDir(fx.scratch)
      let url = fileUrl(fx.origin)
      let (a, published) = fx.rebasedSelfPin("published")
      fx.publish()
      check runCmd(q(fx.gitBin) & " -C " & q(fx.work) &
        " merge-base --is-ancestor " & a & " " & published).code == 1
      check fx.g(fx.work, "for-each-ref " & q("--format=%(refname)") &
        " --contains=" & published & " refs/remotes/origin/main") ==
        "refs/remotes/origin/main"
      let skippedRow = "pushed=" & published &
        " relation=already-published tracking-ref=refs/remotes/origin/main"
      # A NEW branch, then a new tag, at the published commit, to `origin`.
      discard fx.g(fx.work, "branch release " & published)
      discard fx.g(fx.work, "tag v1 " & published)
      for rec in ["refs/heads/release " & published & " refs/heads/release " &
          zeroSha, "refs/tags/v1 " & published & " refs/tags/v1 " & zeroSha]:
        let r = fx.dispatch([rec], "origin", url)
        checkpoint(rec & "\n" & r.output)
        check r.code == 0
        check skippedRow in r.output
        check ("self=" & a) in r.output
        check (property & " —") notin r.output
      # The same push by URL: no tracking namespace to trust, so it is judged.
      let byUrl = fx.dispatch(["refs/heads/release " & published &
        " refs/heads/release " & zeroSha], url, url)
      checkpoint(byUrl.output)
      check byUrl.code == 2
      check property in byUrl.output
      check ("self=" & a & " pushed=" & published & " relation=not-ancestor") in
        byUrl.output
      check "already-published" notin byUrl.output
      # Negative control: a child carrying the same lock, reachable from no
      # origin tracking ref, is refused under the remote name.
      discard fx.g(fx.work, "switch -q -c topic")
      let unpublished = fx.commitFile(fx.work, "t.txt", "t\n")
      check fx.g(fx.work, "for-each-ref " & q("--format=%(refname)") &
        " --contains=" & unpublished & " refs/remotes/origin/") == ""
      let r = fx.dispatch(["refs/heads/topic " & unpublished &
        " refs/heads/topic " & zeroSha], "origin", url)
      checkpoint(r.output)
      check r.code == 2
      check property in r.output
      check ("self=" & a & " pushed=" & unpublished &
        " relation=not-ancestor") in r.output
      check "already-published" notin r.output
      # A clean push under the remote name: the self pin is the parent, so
      # nothing would be refused and this check asks git nothing about the
      # remote. A logging `git` records each argv with the check's local-only
      # marker (GIT_NO_LAZY_FETCH), which no other stage sets.
      let clean = fx.commitLock(fx.lockBody([fx.selfEntry(unpublished)]))
      let shim = fx.scratch / "shim"
      createDir(shim)
      let log = fx.scratch / "git-argv.log"
      writeFile(shim / "git", "#!/bin/sh\nprintf 'nolazy=%s %s\\n' " &
        "\"${GIT_NO_LAZY_FETCH:-}\" \"$*\" >> " & q(log) & "\nexec " &
        q(fx.gitBin) & " \"$@\"\n")
      setFilePermissions(shim / "git", {fpUserRead, fpUserWrite, fpUserExec})
      let rc = fx.dispatch(["refs/heads/topic " & clean &
        " refs/heads/topic " & zeroSha], "origin", url, pathPrefix = shim)
      checkpoint(rc.output)
      check rc.code == 0
      check property notin rc.output
      # The shim ran this check's own local-only calls (so the log proves
      # something), and none of them was about the remote.
      check fileExists(log)
      if fileExists(log):
        let calls = readFile(log)
        checkpoint(calls)
        check ("nolazy=1 -C " & fx.work & " cat-file blob") in calls
        check ("nolazy=1 -C " & fx.work & " config") notin calls
        # This check's calls carry its marker; none of them lists refs. Other
        # stages run their own git calls (without the marker): the
        # publication probe asks whether the checkout has any
        # remote-tracking ref at all (`for-each-ref --count=1`, since
        # 7ebf29a6a), which is not this check asking about the remote. The
        # remote lookup this check would make is a `for-each-ref` with
        # `--contains=<pushed>`, and no stage asks that on a clean push.
        for line in calls.splitLines:
          if line.startsWith("nolazy=1 "):
            check "for-each-ref" notin line
        check "--contains" notin calls
