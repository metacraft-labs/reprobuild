## `repro check --mode=pre-push --verify-only=<path>` (Unified-Locking-And-
## Hooks.md §18.2) runs under no push, so it has no destination for the
## handoff's remote_url. It refuses at once, before any check, and names the
## dispatcher form. Before, it ran every check and then refused on an empty
## remote_url, every time.
##
## * ``t_verify_only_by_repro_check_refuses_early``: exit 2, the message that
##   names the dispatcher form, no handoff, nothing published. Control: the
##   dispatcher form of the same push hands off.
##
## Mutant: the early refusal dropped; the run then ends on
## the empty remote_url, without the message.

import std/[strutils, unittest]
import verify_only_harness

suite "verify-only selected by repro check":
  test "t_verify_only_by_repro_check_refuses_early":
    let fx = setupVerifyFixture("check-form")
    let tip = fx.commitIn(fx.app, "a.txt", "a\n")
    let refs = fx.writeRefs(refsLine(tip, fx.base))
    let storeBefore = fx.storeCommitCount()

    let path = fx.handoffPath()
    let res = run(q(fx.repro) & " check --mode=pre-push --current-repo=" &
      q(fx.app) & " --pushed-refs=" & q(refs) & " --verify-only=" & q(path),
      fx.app)
    checkpoint(res.output)
    check res.code == 2
    check "has no push destination for the handoff" in res.output
    check "repro hooks dispatch pre-push" in res.output
    check not exists(path)
    check fx.storeCommitCount() == storeBefore

    # Control: the dispatcher form of the same push hands off, so the
    # refusal is the form's, not the push's.
    let viaHook = fx.handoffPath()
    let hooked = fx.verifyOnly(viaHook, refs)
    checkpoint(hooked.output)
    check hooked.code == 0
    check exists(viaHook)
