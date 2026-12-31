## The gate user's pre-push without ``--verify-only`` refuses
## (Unified-Locking-And-Hooks.md §18.2, §18.6
## ``t_gate_runner_file_is_root_owned``: "As ``gate_uid``, a dispatch or
## check without ``--verify-only`` refuses and publishes nothing").
##
## ``gateUserVerifyOnlyRefusalFor`` is that decision for a runner file
## already loaded and a given real uid. A unit test cannot run as another
## uid, so the uid is passed in: the runner's ``gate_uid`` for the gate
## user, another uid for everyone else.
##
## * no runner file (ENOENT): no gate user on this host, "" for any call;
## * the gate user, no ``--verify-only``: the refusal, word for word;
## * the gate user with ``--verify-only``: "" (the one call it may make);
## * another user, no ``--verify-only``: "" (an ordinary pre-push).
##
## The refusal case is the vacuity guard of the three "" cases: the same
## runner value does refuse, so each "" is the uid or the verify-only
## condition at work, not a decision that never refuses.
##
## Mutants: the uid comparison dropped (another user's ordinary pre-push
## then refuses); the verify-only condition dropped (the gate user's
## verify-only run then refuses).
##
## Not covered here: that the dispatcher and ``repro check`` call this
## decision at all. That needs a run as the gate uid under a root-owned
## runner file, which a test without root cannot set up.

import std/[posix, unittest]
import repro_cli_support/lock_handoff

const
  GateUid = 4242
  OtherUid = 4343
  Refusal = "this is the gate user (" & GateRunnerPath & ") and the call " &
    "has no --verify-only; refusing, and publishing nothing"
  Handoff = "/var/lib/reprobuild-gate/exchange/handoff/x.json"

let runner = GateRunner(present: true, gateUid: GateUid.Uid,
  exchangeRoot: "/var/lib/reprobuild-gate/exchange", ownerUid: 0.Uid)

suite "§18.2 the gate user refuses a pre-push without --verify-only":
  test "no runner file: nothing refuses, the gate uid included":
    let absent = GateRunner(present: false, gateUid: GateUid.Uid)
    check gateUserVerifyOnlyRefusalFor(absent, GateUid.Uid, "") == ""
    check gateUserVerifyOnlyRefusalFor(absent, OtherUid.Uid, "") == ""

  test "the gate user without --verify-only is refused":
    check gateUserVerifyOnlyRefusalFor(runner, GateUid.Uid, "") == Refusal

  test "the gate user with --verify-only goes on":
    # Vacuity guard: the same runner and uid without it refuse.
    check gateUserVerifyOnlyRefusalFor(runner, GateUid.Uid, "") == Refusal
    check gateUserVerifyOnlyRefusalFor(runner, GateUid.Uid, Handoff) == ""

  test "another user without --verify-only goes on":
    # Vacuity guard: the gate uid with the same arguments refuses.
    check gateUserVerifyOnlyRefusalFor(runner, GateUid.Uid, "") == Refusal
    check gateUserVerifyOnlyRefusalFor(runner, OtherUid.Uid, "") == ""
