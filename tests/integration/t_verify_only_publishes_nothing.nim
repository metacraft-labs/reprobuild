## Verify-only pre-push (Unified-Locking-And-Hooks.md §18.2, §18.6):
##
## * ``t_verify_only_publishes_nothing``: a passing verify-only run pushes no
##   record, no certificate note and nothing else; its records are in the
##   handoff, which is mode 0640 and decodes under the §18.3 rules.
## * ``t_verify_only_writes_nothing_in_the_workspace``: no file under the
##   workspace (checkouts, every ``.git`` in full, ``.repro/``) is created,
##   changed or removed. There is no exception: verify-only fetches nothing.
## * ``t_verify_only_records_every_first_parent_commit``: one record per
##   first-parent commit of ``old..new``, the tip included, and none for a
##   commit reached only through a second parent.
## * ``t_verify_only_without_a_push``: a synthesized ref line, with no push in
##   progress, gives the same records.
## * ``t_verify_only_with_publish_locks_off``: with ``publish_locks`` off the
##   handoff holds the same records as with it on (§18.2), apart from their
##   ``created_at`` stamp; and with it off the ordinary pre-push publishes
##   nothing, so the setting was really read. No code on the verify-only path
##   reads the setting today; this pins the rule against one that would.
##
## Mutants: publish in verify-only; write the lock
## file in verify-only; record the tip only; walk all parents.

import std/[os, sets, strutils, unittest]
import verify_only_harness

proc unstampedRecords(path: string): seq[(string, string)] =
  ## The handoff's records as (path, body), each body without its
  ## ``created_at`` line: the one field that differs between two runs.
  for r in readHandoff(path).records:
    var body: seq[string]
    for line in r.content.splitLines():
      if not line.strip().startsWith("created_at"): body.add(line)
    result.add((r.path, body.join("\n")))

suite "verify-only publishes nothing":
  test "t_verify_only_publishes_nothing":
    let fx = setupVerifyFixture("publishes-nothing")
    let tip = fx.commitIn(fx.app, "a.txt", "a\n")
    let storeBefore = fx.storeCommitCount()
    let originBefore = fx.originTip()
    let notesBefore = run(q(fx.git) & " -C " & q(fx.appOrigin) &
      " for-each-ref refs/notes").output
    let path = fx.handoffPath()
    let res = fx.verifyOnly(path, fx.writeRefs(refsLine(tip, fx.base)))
    checkpoint(res.output)
    check res.code == 0
    check ("repro check: OK (verify-only: records handed off to " & path &
      ")") in res.output
    # Anti-vacuity: the run produced records, so "nothing published" is not
    # an artefact of a gate that did nothing.
    check exists(path)
    check fileMode(path) == 0o640
    let h = readHandoff(path)
    check h.records.len == 1
    check h.records[0].path == recordRel(tip)
    check h.pushed.len == 1 and h.pushed[0].newSha == tip and
      h.pushed[0].oldSha == fx.base
    check h.producer.mode == "verify-only"
    # Nothing published, nothing pushed.
    check fx.storeCommitCount() == storeBefore
    check fx.originTip() == originBefore
    check run(q(fx.git) & " -C " & q(fx.appOrigin) &
      " for-each-ref refs/notes").output == notesBefore
    check run(q(fx.git) & " -C " & q(fx.storeCheckout) &
      " status --porcelain --untracked-files=all").output.strip() == ""

  test "negative control: the ordinary pre-push publishes the record":
    # The same fixture and call without --verify-only does publish: the
    # store observation above can see a publication.
    let fx = setupVerifyFixture("ordinary-publishes")
    let tip = fx.commitIn(fx.app, "a.txt", "a\n")
    let storeBefore = fx.storeCommitCount()
    let res = fx.dispatch(DispatchCall(
      refsFile: fx.writeRefs(refsLine(tip, fx.base))))
    checkpoint(res.output)
    check res.code == 0
    check fx.storeCommitCount() == storeBefore + 1

  test "t_verify_only_writes_nothing_in_the_workspace":
    let fx = setupVerifyFixture("writes-nothing")
    let tip = fx.commitIn(fx.app, "a.txt", "a\n")
    let before = snapshot(fx.ws)
    let path = fx.handoffPath()
    let res = fx.verifyOnly(path, fx.writeRefs(refsLine(tip, fx.base)))
    checkpoint(res.output)
    check res.code == 0
    check exists(path)
    let after = snapshot(fx.ws)
    let b = before.toHashSet
    let a = after.toHashSet
    for line in after:
      if line notin b: checkpoint("new or changed: " & line)
    for line in before:
      if line notin a: checkpoint("removed or changed: " & line)
    check before == after

  test "t_verify_only_records_every_first_parent_commit":
    let fx = setupVerifyFixture("first-parent")
    let c1 = fx.commitIn(fx.app, "one.txt", "1\n", "one")
    # A side branch merged with --no-ff: its commit is a second parent only.
    discard fx.g(fx.app, "checkout -q -b side")
    let side = fx.commitIn(fx.app, "side.txt", "s\n", "side")
    discard fx.g(fx.app, "checkout -q main")
    discard fx.g(fx.app, "merge -q --no-ff -m merge side")
    let merge = fx.headOf(fx.app)
    let tip = fx.commitIn(fx.app, "two.txt", "2\n", "two")
    let path = fx.handoffPath()
    let res = fx.verifyOnly(path, fx.writeRefs(refsLine(tip, fx.base)))
    checkpoint(res.output)
    check res.code == 0
    let h = readHandoff(path)
    var paths: seq[string]
    for r in h.records: paths.add(r.path)
    checkpoint($paths)
    check recordRel(c1) in paths
    check recordRel(merge) in paths
    check recordRel(tip) in paths
    check recordRel(side) notin paths
    check paths.len == 3
    # Each record names its own commit for app (bindRecord checks the path
    # against the body).
    for r in h.records:
      let bound = bindRecord(r)
      check bound.revision & ".toml" == r.path.split('/')[^1]

  test "t_verify_only_without_a_push":
    # The runner's recovery form: a synthesized ref line for a tip that is
    # already on the remote, with no push in progress.
    let fx = setupVerifyFixture("without-a-push")
    let c1 = fx.commitIn(fx.app, "one.txt", "1\n", "one")
    let tip = fx.commitIn(fx.app, "two.txt", "2\n", "two")
    discard fx.g(fx.app, "push -q --no-verify origin main")
    let path = fx.handoffPath()
    let res = fx.verifyOnly(path, fx.writeRefs(refsLine(tip, fx.base)))
    checkpoint(res.output)
    check res.code == 0
    let h = readHandoff(path)
    var paths: seq[string]
    for r in h.records: paths.add(r.path)
    check paths.len == 2
    check recordRel(c1) in paths and recordRel(tip) in paths

  test "t_verify_only_with_publish_locks_off":
    let fx = setupVerifyFixture("publish-locks-off")
    let c1 = fx.commitIn(fx.app, "one.txt", "1\n", "one")
    let tip = fx.commitIn(fx.app, "two.txt", "2\n", "two")
    let refs = fx.writeRefs(refsLine(tip, fx.base))
    let onPath = fx.handoffPath("on")
    let on = fx.verifyOnly(onPath, refs)
    checkpoint(on.output)
    check on.code == 0
    check exists(onPath)

    let settings = fx.ws / "repro-workspace.toml"
    let text = readFile(settings)
    doAssert "publish_locks = true\n" in text,
      "the fixture no longer turns publication on"
    writeFile(settings, text.replace("publish_locks = true\n",
      "publish_locks = false\n"))
    let offPath = fx.handoffPath("off")
    let off = fx.verifyOnly(offPath, refs)
    checkpoint(off.output)
    check off.code == 0
    check exists(offPath)

    let onRecords = unstampedRecords(onPath)
    let offRecords = unstampedRecords(offPath)
    var paths: seq[string]
    for (p, _) in offRecords: paths.add(p)
    checkpoint($paths)
    check paths.len == 2
    check recordRel(c1) in paths and recordRel(tip) in paths
    check offRecords == onRecords

    # The setting was read: with it off, the ordinary pre-push publishes
    # nothing (with it on, the negative control above publishes a record).
    let storeBefore = fx.storeCommitCount()
    let ordinary = fx.dispatch(DispatchCall(refsFile: refs))
    checkpoint(ordinary.output)
    check ordinary.code == 0
    check fx.storeCommitCount() == storeBefore
