## The generic reconciler's documented decisions, pinned directly.
##
## `t_resource_provider_lane.nim` drives a whole reconcile through a mock
## provider that never drifts, and `t_l2_lease_edge.nim` drives the lease
## lane through full runs. Neither reaches these promises of
## `reconcile.nim`:
##
##   * `decide`: a resource whose live state differs from BOTH the desired
##     state and what reprobuild last wrote is operator drift. It is
##     `rakDriftBlocked` by default and converged (`rakUpdate`) only when
##     `reconcileDrift` asks for it.
##   * `topoOrder`: a duplicate address is refused, never "last wins".
##   * `applyHolderRenewal`: `keepHolders` is canonical, ascending.
##   * `holdConsumedStates`: the consumed addresses are held once each, in
##     ascending order (a fixed lock order is what keeps two consumers from
##     deadlocking on each other's states).
##   * `renewConsumedStatesAtEnd`: a consumed state whose record is gone is
##     skipped, not an error, and no record is invented for it.

import std/[options, os, tables, tempfiles, times, unittest]

import repro_resources

proc observedWith(s: string): ObservedState =
  ObservedState(present: true, digest: digestString(s))

proc wrote(s: string): Option[ResourceBinding] =
  some(ResourceBinding(address: "a", typeId: "test.thing", resourceId: "a",
                       postWriteDigest: digestString(s), present: true))

proc consumer(address: string; consumes: seq[LeasedDep]): ResourceInstance =
  ResourceInstance(typeId: "test.consumer", address: address,
                   consumes: consumes)

suite "decide: drift is blocked unless reconcileDrift asks to converge it":
  let desired = digestString("desired")

  test "live state equal to the desired state is a no-op":
    check decide(desired, observedWith("desired"), wrote("old"),
                 ReconcileOptions()) == rakNoOp

  test "an absent resource is created":
    check decide(desired, ObservedState(present: false), wrote("old"),
                 ReconcileOptions()) == rakCreate

  test "live state that is what reprobuild last wrote is a safe update":
    check decide(desired, observedWith("old"), wrote("old"),
                 ReconcileOptions()) == rakUpdate

  test "live state reprobuild never wrote is drift, and is blocked by default":
    check decide(desired, observedWith("edited-by-hand"), wrote("old"),
                 ReconcileOptions()) == rakDriftBlocked

  test "reconcileDrift converges the same drift with an update":
    check decide(desired, observedWith("edited-by-hand"), wrote("old"),
                 ReconcileOptions(reconcileDrift: true)) == rakUpdate

  test "with nothing recorded, a difference is the first convergence":
    check decide(desired, observedWith("found"), none(ResourceBinding),
                 ReconcileOptions()) == rakUpdate

suite "topoOrder refuses a graph that names one address twice":
  test "a duplicate address raises instead of silently dropping one":
    let a1 = ResourceInstance(typeId: "test.thing", address: "a")
    let a2 = ResourceInstance(typeId: "test.thing", address: "a",
                              dependsOn: @["b"])
    let b = ResourceInstance(typeId: "test.thing", address: "b")
    expect ValueError:
      discard topoOrder(@[a1, b, a2])

suite "lease bookkeeping stays canonical":
  test "keep holders are recorded ascending, whatever order they renew in":
    var rec = ResourceStateRecord(address: "state.db", present: true,
                                  keepHoldersKnown: true)
    let now = fromUnix(1_900_000_000)
    applyHolderRenewal(rec, "zeta", keep(), now)
    applyHolderRenewal(rec, "alpha", keep(), now)
    applyHolderRenewal(rec, "mid", keep(), now)
    check rec.keepHolders == @["alpha", "mid", "zeta"]
    check rec.effectiveDeadline.isNone

  test "the consumed states are held once each, in ascending order":
    let root = createTempDir("reconcile-hold-", "")
    defer: removeDir(root)
    let store = openStateStore(root)
    let desired = @[
      consumer("run.second", @[leased("state.zulu", "run.second", keep()),
                               leased("state.alpha", "run.second", keep())]),
      consumer("run.first", @[leased("state.mike", "run.first", keep()),
                              leased("state.zulu", "run.first", keep())])]
    var hold = holdConsumedStates(store, desired)
    defer: releaseConsumeHold(hold)
    check hold.addresses == @["state.alpha", "state.mike", "state.zulu"]
    check isHeld(hold)

  test "the end-of-consume renewal skips a state whose record is gone":
    let root = createTempDir("reconcile-renew-", "")
    defer: removeDir(root)
    let store = openStateStore(root)
    let desired = @[consumer("run.t", @[leased("state.gone", "run.t",
                                               delayed(minutes = 5))])]
    var hold = holdConsumedStates(store, desired)
    defer: releaseConsumeHold(hold)
    check not hasStateRecord(store, "state.gone")
    renewConsumedStatesAtEnd(hold, fromUnix(1_900_000_000))
    check not hasStateRecord(store, "state.gone")
