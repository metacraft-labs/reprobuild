## A verify-only record below the pushed tip is "computed at that commit"
## (Unified-Locking-And-Hooks.md §18.2): its siblings are read at the pins of
## that commit's own committed lock (`repro.lock` at that commit), never at
## the sibling checkout's current HEAD. The pins are read from the objects
## already present; verify-only never fetches, so a pin whose objects are
## absent refuses, naming the commit, the sibling, the pin and the remedy. A
## sibling the commit's lock does not pin, and every sibling of a commit with
## no committed lock, is recorded as not pinned (`[extensions]
## unpinned_repos`), never at a HEAD.
##
## The cases:
## * ``t_below_tip_record_reads_a_moved_sibling_at_its_pin``: lib-b moves
##   (and is published) after the commit below the tip; that commit's record
##   must still name the revision its lock pins.
## * ``t_below_tip_record_is_the_same_on_every_run``: two runs over the same
##   range, lib-b moved between them, give the same repository coordinates
##   for the commit below the tip.
## * ``t_below_tip_record_refuses_a_pin_whose_objects_are_absent``: the lock
##   below the tip pins a lib-b commit lib-b's checkout does not have; the run
##   refuses (exit 2), leaves no handoff, and names the sibling, the pin and
##   the remedy.
## * ``t_below_tip_record_names_an_unpinned_sibling_as_not_pinned``: a commit
##   with no committed lock, and a commit whose lock does not pin lib-b: lib-b
##   is named under `unpinned_repos`, with no revision, and the reason
##   tells the two apart.
## * ``t_below_tip_record_refuses_a_pin_that_is_not_a_sha``: the lock below
##   the tip pins lib-b at ``HEAD``; the run refuses (exit 2) and says the
##   pin is not a full sha. A candidate's pin never reaches git as a name.
## * ``t_below_tip_record_refuses_a_pin_that_names_a_tag``: the lock below
##   the tip pins lib-b at an annotated tag's object id, present in lib-b's
##   checkout; a pin is a commit, so the run refuses (exit 2).
##
## The record at the pushed tip is not asserted here: it is the ordinary
## record of this run.
##
## The committed lock is written by hand (no recipe in this fixture): a
## minimal v3 lock whose self entry names the published base and whose deps
## pin lib-b. Only the commit BELOW the tip pins lib-b: the tip's lock pins
## no sibling, because the ordinary stages check the tip's lock against
## app's recipe (none here: no dependency) and against lib-b's checkout.
## Each case first checks that the run passes (exit 0, the record present),
## so a lock the gate does not accept shows as that check failing, not as
## the red this test is for.

import std/[os, strutils, unittest]
import verify_only_harness

proc depEntry(name, url, revision: string; self = false;
              depends = ""): string =
  "{ name = \"" & name & "\"" & (if self: ", self = \"true\"" else: "") &
    ", coord_kind = \"vcs\", url = \"" & url & "\", revision = \"" &
    revision & "\", integrity = \"git-sha1:" & revision &
    "\", version = \"\", visibility = \"public\", participation = \"\"" &
    ", depends = \"" & depends & "\", tags = \"\" }"

proc committedLock(fx: VerifyFixture; libBPin: string): string =
  ## A minimal committed `repro.lock`: the self entry names the published
  ## base (an ancestor of every pushed commit, §13.5); lib-b is pinned at
  ## ``libBPin``, or not pinned at all when it is empty.
  var deps = depEntry("app", fileUrl(fx.appOrigin), fx.base, self = true,
    depends = (if libBPin.len > 0: "lib-b" else: ""))
  if libBPin.len > 0:
    deps.add(", " & depEntry("lib-b", fileUrl(fx.libBOrigin), libBPin))
  "schema = \"reprobuild.solved-graph-lock.v3\"\n\n[lock]\n" &
    "platform = \"amd64-linux\"\noptimal = false\n" &
    "inputs_digest = \"fnv1a64:0000000000000000\"\nvariants = []\n" &
    "packages = []\ndeps = [" & deps & "]\n"

proc commitLock(fx: VerifyFixture; libBPin, file, msg: string): string =
  ## A commit on app carrying a lock that pins lib-b at ``libBPin``.
  writeFile(fx.app / "repro.lock", committedLock(fx, libBPin))
  discard fx.g(fx.app, "add repro.lock")
  fx.commitIn(fx.app, file, msg & "\n", msg)

proc moveLibB(fx: VerifyFixture; file: string): string =
  ## lib-b moves on, and the move is published.
  result = fx.commitIn(fx.libB, file, file & "\n", "lib-b moves")
  discard fx.g(fx.libB, "push -q origin main")

proc recordAt(path, commit: string): string =
  ## The handoff's record for ``commit`` of app; "" when there is none.
  if not exists(path): return ""
  for r in readHandoff(path).records:
    if r.path == recordRel(commit): return r.content
  ""

proc repoRevision(body, repo: string): string =
  ## The revision a record's `[[repo]]` entry gives ``repo``; "" when no
  ## entry names it. Read as text, so a record this build cannot parse yet
  ## still answers.
  var inRepo = false
  var name = ""
  for raw in body.splitLines():
    let line = raw.strip()
    if line.startsWith("["):
      inRepo = line == "[[repo]]"
      name = ""
    elif inRepo and line.startsWith("name ="):
      name = line.split('"')[1]
    elif inRepo and name == repo and line.startsWith("revision ="):
      return line.split('"')[1]
  ""

proc coordinates(body: string): seq[string] =
  ## The record's `[[repo]]` entries as `name path revision` lines, in order:
  ## what two runs over one commit must agree on (`created_at` excluded).
  var cur: seq[string]
  var inRepo = false
  for raw in body.splitLines():
    let line = raw.strip()
    if line.startsWith("["):
      if cur.len > 0: result.add(cur.join(" "))
      cur = @[]
      inRepo = line == "[[repo]]"
    elif inRepo and (line.startsWith("name =") or line.startsWith("path =") or
        line.startsWith("revision =")):
      cur.add(line.split('"')[1])
  if cur.len > 0: result.add(cur.join(" "))

suite "§18.2 a record below the tip reads its siblings at that commit's pins":
  test "t_below_tip_record_reads_a_moved_sibling_at_its_pin":
    let fx = setupVerifyFixture("pins-moved")
    let pin = fx.headOf(fx.libB)
    let below = fx.commitLock(pin, "below.txt", "below")
    let moved = fx.moveLibB("moved.txt")
    let tip = fx.commitLock("", "tip.txt", "tip")
    check moved != pin
    let path = fx.handoffPath()
    let res = fx.verifyOnly(path, fx.writeRefs(refsLine(tip, fx.base)))
    checkpoint(res.output)
    check res.code == 0                       # vacuity: the lock is accepted
    let rec = recordAt(path, below)
    checkpoint(rec)
    check rec.len > 0
    check repoRevision(rec, "app") == below
    check repoRevision(rec, "lib-b") == pin

  test "t_below_tip_record_is_the_same_on_every_run":
    let fx = setupVerifyFixture("pins-twice")
    let pin = fx.headOf(fx.libB)
    let below = fx.commitLock(pin, "below.txt", "below")
    let tip = fx.commitLock("", "tip.txt", "tip")
    let refs = fx.writeRefs(refsLine(tip, fx.base))
    let first = fx.handoffPath("first")
    let r1 = fx.verifyOnly(first, refs)
    checkpoint(r1.output)
    check r1.code == 0
    discard fx.moveLibB("between.txt")
    let second = fx.handoffPath("second")
    let r2 = fx.verifyOnly(second, refs)
    checkpoint(r2.output)
    check r2.code == 0
    let c1 = coordinates(recordAt(first, below))
    let c2 = coordinates(recordAt(second, below))
    checkpoint($c1 & " / " & $c2)
    check c1.len == 2                         # app and lib-b
    check c1 == c2
    check repoRevision(recordAt(second, below), "lib-b") == pin

  test "t_below_tip_record_refuses_a_pin_whose_objects_are_absent":
    let fx = setupVerifyFixture("pins-absent")
    # A commit lib-b's checkout has never had: made in an unrelated
    # repository, so its object exists nowhere the gate reads.
    let elsewhere = fx.scratch / "elsewhere"
    discard must(q(fx.git) & " init -q -b main " & q(elsewhere))
    discard fx.g(elsewhere, "config user.email tester@example.invalid")
    discard fx.g(elsewhere, "config user.name Tester")
    discard fx.g(elsewhere, "config commit.gpgsign false")
    let absent = fx.commitIn(elsewhere, "x.txt", "x\n", "elsewhere")
    check run(q(fx.git) & " -C " & q(fx.libB) & " cat-file -e " &
      q(absent & "^{commit}")).code != 0      # it really is absent
    let below = fx.commitLock(absent, "below.txt", "below")
    # The tip pins no sibling, so only the commit below the tip names the
    # absent one.
    let tip = fx.commitLock("", "tip.txt", "tip")
    let store = fx.storeCommitCount()
    let path = fx.handoffPath()
    let res = fx.verifyOnly(path, fx.writeRefs(refsLine(tip, fx.base)))
    checkpoint(res.output)
    check res.code == 2
    check not exists(path)
    check fx.storeCommitCount() == store
    check below in res.output
    check "lib-b" in res.output
    check absent in res.output
    check "fetch" in res.output               # the remedy: the queue fetches

  test "t_below_tip_record_names_an_unpinned_sibling_as_not_pinned":
    let fx = setupVerifyFixture("pins-none")
    # (i) a commit with no committed lock at all;
    let noLock = fx.commitIn(fx.app, "nolock.txt", "n\n", "no lock")
    # (ii) a commit whose lock pins no lib-b.
    let unpinned = fx.commitLock("", "unpinned.txt", "unpinned")
    let tip = fx.commitIn(fx.app, "tip.txt", "tip\n", "tip")
    let path = fx.handoffPath()
    let res = fx.verifyOnly(path, fx.writeRefs(refsLine(tip, fx.base)))
    checkpoint(res.output)
    check res.code == 0
    for (commit, reason) in [(noLock, "this commit carries no committed lock"),
        (unpinned, "the committed lock at this commit does not pin it")]:
      let rec = recordAt(path, commit)
      checkpoint(rec)
      check rec.len > 0
      check repoRevision(rec, "app") == commit
      check repoRevision(rec, "lib-b") == ""
      check "unpinned_repos" in rec
      check reason in rec

  test "t_below_tip_record_refuses_a_pin_that_is_not_a_sha":
    let fx = setupVerifyFixture("pins-not-sha")
    discard fx.commitLock("HEAD", "below.txt", "below")
    let tip = fx.commitLock("", "tip.txt", "tip")
    let path = fx.handoffPath()
    let res = fx.verifyOnly(path, fx.writeRefs(refsLine(tip, fx.base)))
    checkpoint(res.output)
    check res.code == 2
    check not exists(path)
    check "lib-b" in res.output
    check "not a full sha" in res.output

  test "t_below_tip_record_refuses_a_pin_that_names_a_tag":
    let fx = setupVerifyFixture("pins-tag")
    discard fx.g(fx.libB, "-c tag.gpgsign=false tag -a -m pinned pinned HEAD")
    let tagObject = fx.g(fx.libB, "rev-parse pinned").strip()
    check tagObject != fx.headOf(fx.libB)     # an annotated tag's own id
    discard fx.commitLock(tagObject, "below.txt", "below")
    let tip = fx.commitLock("", "tip.txt", "tip")
    let path = fx.handoffPath()
    let res = fx.verifyOnly(path, fx.writeRefs(refsLine(tip, fx.base)))
    checkpoint(res.output)
    check res.code == 2
    check not exists(path)
    check tagObject in res.output
