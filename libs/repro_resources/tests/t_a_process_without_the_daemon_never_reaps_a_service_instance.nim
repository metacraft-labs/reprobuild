## A shared service instance is reaped only by the instance registry.
##
## `service_registry.nim` installs, at module init, a reap handler for the
## service-instance record type that DECLINES: only the daemon's instance
## registry knows how to stop the instance's process, so any other process
## that sweeps the store must keep the record (removing it would leave a
## running instance that nothing names, and the next `repro up` would start
## a second one). `t_l7_instance_registry_converges_in_any_order.nim`
## covers the daemon's handler; this pins the default one.
##
## It also pins the outcome vocabulary a caller branches on:
## `convergeRefused` is true for every refusal, including a `--replace`
## refused because other consumers still hold the instance, and false for
## the two outcomes that proceeded.

import std/[options, os, strutils, tables, tempfiles, times, unittest]

import repro_resources
import repro_resources/service_registry

suite "a sweep outside the daemon keeps a service instance's record":
  test "an expired instance record is reported unreapable and kept":
    let root = createTempDir("instance-decline-", "")
    defer: removeDir(root)
    let store = openStateStore(root)
    let lapsed = getTime() - initDuration(hours = 1)
    var rec = ResourceStateRecord(
      address: "service:workspace:0123456789abcdef:no-environment:" &
        "stable:com.example.sso",
      typeId: ServiceInstanceTypeId, determinism: rdVolatile,
      attrsTypeId: "reprobuild.service-instance.v1", attrsJson: "{}",
      identity: "x", present: true, keepHoldersKnown: true,
      effectiveDeadline: some(lapsed), lastRenewed: lapsed)
    rec.holders["holder:lapsed"] = lapsed
    writeStateRecord(store, rec)
    check isReapable(readStateRecord(store, rec.address), getTime())

    let report = reapOnce(store, now = getTime())
    check report.reaped.len == 0
    check report.failed.len == 1
    if report.failed.len == 1:
      check report.failed[0].address == rec.address
      check report.failed[0].reason.contains("NOT stopped")
    check hasStateRecord(store, rec.address)

  test "the default handler says it destroyed nothing":
    let outcome = serviceInstanceReapDecline(ResourceStateRecord(
      address: "service:x", typeId: ServiceInstanceTypeId,
      attrsJson: "{}", present: true))
    check not outcome.destroyed
    check outcome.detail.len > 0

suite "convergeRefused names every refusal and nothing else":
  test "a --replace refused over other holders is a refusal":
    check convergeRefused(scoRefuseOtherHolders)

  test "every refusal outcome is a refusal":
    for outcome in [scoRefuseMajor, scoRefuseStaleLift,
                    scoRefuseUnknownProvenance, scoRefuseOtherHolders,
                    scoRefuseUnknownHolders]:
      check convergeRefused(outcome)

  test "the outcomes that proceeded are not refusals":
    check not convergeRefused(scoMaterialise)
    check not convergeRefused(scoForcedOverOtherHolders)
