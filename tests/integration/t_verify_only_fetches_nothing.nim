## Verify-only fetches nothing (Unified-Locking-And-Hooks.md §18.2, §18.6):
##
## * ``t_verify_only_fetches_nothing``: when a sibling's publication cannot be
##   answered from the refs and objects present, verify-only refuses, and the
##   sibling's ``.git`` is byte-for-byte unchanged. The refusal is tied to its
##   cause: with lib-b's remote-tracking ref put back, and nothing else
##   changed, the same verify-only run passes. The control: the ordinary
##   pre-push, which may fetch, does fetch there and passes, so the question
##   is one the gate really asks.
## * ``t_verify_only_refuses_a_gitlink``: a first-parent commit with a gitlink
##   is refused and leaves no handoff (until submodule support lands), below
##   the tip and as the tip. Below the tip, the gitlink is dropped again
##   before the tip, so the tip's own check passes and the refusal must come
##   from the commit below, which it names.
##
## Mutants: drop ``gitQueriesNeverFetch``; drop
## the gitlink refusal; drop it for the tip only; drop it below the tip only.

import std/[os, strutils, unittest]
import repro_test_support/recipe_dependencies
import verify_only_harness

suite "verify-only fetches nothing":
  test "t_verify_only_fetches_nothing":
    var fx = setupVerifyFixture("fetches-nothing")
    # lib-b is in app's closure (app's committed lock pins it) and its HEAD
    # is on its origin, but lib-b has no remote-tracking ref: only asking the
    # remote could say it is published, and verify-only asks nothing.
    writeDependencyRecipe(fx.libB, @[], library = true)
    discard fx.g(fx.libB, "add -A")
    discard fx.g(fx.libB, "commit -q -m recipe")
    discard fx.g(fx.libB, "push -q --no-verify origin HEAD:main")
    writeDependencyRecipe(fx.app, @["lib-b"], library = false)
    let refreshed = refreshCommittedLock(fx.repro, fx.app)
    checkpoint(refreshed.output)
    doAssert refreshed.code == 0, "the fixture's lock refresh failed"
    discard fx.g(fx.app, "add -A")
    discard fx.g(fx.app, "commit -q -m uses-lib-b")
    let tip = fx.headOf(fx.app)
    let libBHead = fx.headOf(fx.libB)
    discard fx.g(fx.libB, "update-ref -d refs/remotes/origin/main")
    let refs = fx.writeRefs(refsLine(tip, fx.base))
    let before = snapshot(fx.libB / ".git")
    let path = fx.handoffPath()
    let res = fx.verifyOnly(path, refs)
    checkpoint(res.output)
    check res.code != 0
    check not exists(path)
    check snapshot(fx.libB / ".git") == before
    check fx.g(fx.libB, "for-each-ref refs/remotes").strip() == ""
    # The cause: put lib-b's remote-tracking ref back, at the HEAD its origin
    # has, and change nothing else. The same verify-only run now passes, so
    # the refusal above was lib-b's publication, which only the remote could
    # answer, and not anything else about this fixture.
    discard fx.g(fx.libB, "update-ref refs/remotes/origin/main " & libBHead)
    let answered = fx.handoffPath()
    let again = fx.verifyOnly(answered, refs)
    checkpoint(again.output)
    check again.code == 0
    check exists(answered)
    # Control: the ordinary pre-push may ask the remote; it finds lib-b's
    # HEAD published and passes, so the question is one the gate really asks.
    let ordinary = fx.dispatch(DispatchCall(refsFile: refs))
    checkpoint(ordinary.output)
    check ordinary.code == 0

  test "t_verify_only_refuses_a_gitlink":
    let fx = setupVerifyFixture("gitlink")
    let c1 = fx.commitIn(fx.app, "one.txt", "1\n", "one")
    # A gitlink entry (mode 160000) pointing at lib-b's commit. The empty
    # directory is an uninitialised submodule, which git counts as clean, so
    # the refusal is the gitlink's, not a dirty tree's.
    createDir(fx.app / "platform")
    discard fx.g(fx.app, "update-index --add --cacheinfo 160000," &
      fx.headOf(fx.libB) & ",platform")
    discard fx.g(fx.app, "commit -q -m gitlink")
    let linked = fx.headOf(fx.app)
    # The gitlink is dropped again before the tip: only the commit BELOW the
    # tip has it, so the tip's own check passes and the refusal must come
    # from that commit's record.
    discard fx.g(fx.app, "rm -q --cached platform")
    removeDir(fx.app / "platform")
    discard fx.g(fx.app, "commit -q -m drop-gitlink")
    let tip = fx.commitIn(fx.app, "two.txt", "2\n", "two")
    check fx.g(fx.app, "ls-tree " & linked & " platform").startsWith("160000")
    check fx.g(fx.app, "ls-tree " & tip & " platform").strip() == ""
    let path = fx.handoffPath()
    let res = fx.verifyOnly(path, fx.writeRefs(refsLine(tip, c1)))
    checkpoint(res.output)
    check res.code != 0
    check ("commit " & linked & " has submodules") in res.output
    check not exists(path)
    # The same refusal when the gitlink commit is the pushed tip itself: the
    # tip's record is a first-parent commit's record too.
    let fx2 = setupVerifyFixture("gitlink-tip")
    let d1 = fx2.commitIn(fx2.app, "one.txt", "1\n", "one")
    createDir(fx2.app / "platform")
    discard fx2.g(fx2.app, "update-index --add --cacheinfo 160000," &
      fx2.headOf(fx2.libB) & ",platform")
    discard fx2.g(fx2.app, "commit -q -m gitlink")
    let tip2 = fx2.headOf(fx2.app)
    let path2 = fx2.handoffPath()
    let res2 = fx2.verifyOnly(path2, fx2.writeRefs(refsLine(tip2, d1)))
    checkpoint(res2.output)
    check res2.code != 0
    check "submodules" in res2.output
    check not exists(path2)
