## A sweep never destroys what a record it KEPT depends on.
##
## `reapOnce` destroys dependents before their dependencies. When it does
## not destroy a record after all, that record still exists, so everything
## it depends on must survive the same sweep. `t_l3_reaper.nim` covers the
## record that FAILED to reap; this file covers the two other ways a
## selected record stays:
##
##   * it is IN USE: a consume holds it, so even a `force` sweep cannot
##     destroy it, reports it, and must hold its dependencies (reported as
##     blocked by it) instead of destroying them from under it;
##   * it was RENEWED between the scan and its own reap: the re-read under
##     the record lock keeps it, and its dependencies with it.

import std/[options, os, tables, tempfiles, times, unittest]

import repro_resources

var destroyed {.threadvar.}: seq[string]
var renewOnReap {.threadvar.}: tuple[store: StateStore; address: string]

proc expired(address: string; typeId = "test.thing";
             dependsOn: seq[string] = @[]): ResourceStateRecord =
  let lapsed = getTime() - initDuration(hours = 1)
  result = ResourceStateRecord(address: address, typeId: typeId,
    dependsOn: dependsOn, present: true, keepHoldersKnown: true,
    effectiveDeadline: some(lapsed), lastRenewed: lapsed)
  result.holders["consumer:" & address] = lapsed

proc destroy(rec: ResourceStateRecord): ReapHandlerOutcome =
  destroyed.add(rec.address)
  ReapHandlerOutcome(destroyed: true, wasPresent: true)

proc renewThenDestroy(rec: ResourceStateRecord): ReapHandlerOutcome =
  ## Reaping this record renews another one, as a consume that started
  ## while the sweep was running would.
  var other = readStateRecord(renewOnReap.store, renewOnReap.address)
  let later = getTime() + initDuration(hours = 1)
  other.holders["consumer:late"] = later
  other.effectiveDeadline = some(later)
  other.lastRenewed = getTime()
  writeStateRecord(renewOnReap.store, other)
  destroy(rec)

suite "a record the sweep keeps keeps its dependencies":
  setup:
    destroyed = @[]
    registerReapHandler("test.thing", destroy)
    registerReapHandler("test.renewer", renewThenDestroy)

  test "a force sweep holds what an in-use record depends on":
    let root = createTempDir("reap-keeps-deps-", "")
    defer: removeDir(root)
    let store = openStateStore(root)
    writeStateRecord(store, expired("s.dep"))
    writeStateRecord(store, expired("m.top", dependsOn = @["s.dep"]))

    var hold = holdStateInUse(store, "m.top")
    defer: releaseStateLock(hold)
    let report = reapOnce(store, now = getTime(), force = true)

    check destroyed.len == 0
    check hasStateRecord(store, "m.top")
    check hasStateRecord(store, "s.dep")
    var kinds = initTable[string, ReapFailureKind]()
    for failure in report.failed:
      kinds[failure.address] = failure.kind
    check kinds.getOrDefault("m.top") == rfkInUse
    check "s.dep" in kinds
    check kinds.getOrDefault("s.dep") == rfkBlocked

  test "a record renewed during the sweep keeps what it depends on":
    let root = createTempDir("reap-keeps-deps-", "")
    defer: removeDir(root)
    let store = openStateStore(root)
    # Sweep order is dependents first: z.renewer, m.renewed, s.dep.
    writeStateRecord(store, expired("s.dep"))
    writeStateRecord(store, expired("m.renewed", dependsOn = @["s.dep"]))
    writeStateRecord(store, expired("z.renewer", typeId = "test.renewer"))
    renewOnReap = (store: store, address: "m.renewed")

    let report = reapOnce(store, now = getTime())

    check destroyed == @["z.renewer"]
    check "m.renewed" in report.skipped
    check "s.dep" in report.skipped
    check hasStateRecord(store, "m.renewed")
    check hasStateRecord(store, "s.dep")
    check not hasStateRecord(store, "z.renewer")
