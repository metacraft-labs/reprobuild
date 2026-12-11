## The resource lane's DSL vocabulary, pinned on what it promises a caller.
##
##   * `leased(address, policy)`: with no consumer id, the holder id is the
##     state's own address (lease.nim).
##   * `toRunEdgeLease` / `toLeasedDep`: a lease survives the projection to
##     the DSL's run-edge record and back, kind AND ttl. That projection is
##     how a `run(..., consumes = ...)` edge reaches the engine, so a lease
##     that came back as another policy would reap a state at the wrong time.
##   * `stateGroup`: its members are exactly the resources declared inside
##     its block, not the ones declared before it.
##   * the provider registry: a later registration of a type id replaces the
##     earlier one, and every registered id is listed.
##   * `resource(...)` carries the provider's declared determinism onto the
##     collected instance.

import std/[algorithm, times, unittest]

import repro_resources
import repro_project_dsl # registeredStateGroups

type ThingAttrs = object
    value: string

proc noIdentity(inst: ResourceInstance): string = "first"
proc otherIdentity(inst: ResourceInstance): string = "second"

proc provider(typeId: string; determinism: ResourceDeterminism;
              identity: proc(inst: ResourceInstance): string {.nimcall.}):
    ResourceProviderDef =
    ResourceProviderDef(typeId: typeId, determinism: determinism,
                        driver: ResourceProviderDriver(identity: identity))

suite "a lease's holder id and policy survive every hop":
    test "a lease with no consumer id is held under the state's own address":
        let dep = leased("state.db", delayed(minutes = 5))
        check dep.address == "state.db"
        check dep.consumerId == "state.db"
        check dep.policy.kind == lkDelayed
        check dep.policy.ttl == initDuration(minutes = 5)

    test "each policy round-trips through the run-edge record unchanged":
        for policy in [keep(), immediate(), delayed(minutes = 30),
                       delayed(hours = 2, seconds = 7)]:
            let dep = leased("state.db", "test.consumer", policy)
            let back = toLeasedDep(toRunEdgeLease(dep))
            check back.address == "state.db"
            check back.consumerId == "test.consumer"
            check back.policy.kind == policy.kind
            check back.policy.ttl == policy.ttl

    test "the run-edge record carries a delayed lease's ttl in seconds":
        let lease = toRunEdgeLease(leased("state.db", "c", delayed(minutes = 30)))
        check lease.ttlSeconds == 30 * 60

suite "the provider registry and the collected graph":
    test "a later registration of a type id replaces the earlier one":
        registerResourceProvider(provider("test.replaced", rdStrong, noIdentity))
        registerResourceProvider(provider("test.replaced", rdVolatile,
                                          otherIdentity))
        let def = lookupResourceProvider("test.replaced")
        check def.determinism == rdVolatile
        check def.driver.identity(ResourceInstance()) == "second"

    test "every registered type id is listed":
        registerResourceProvider(provider("test.listed.a", rdStrong, noIdentity))
        registerResourceProvider(provider("test.listed.b", rdStrong, noIdentity))
        let ids = registeredResourceProviderIds().sorted()
        check "test.listed.a" in ids
        check "test.listed.b" in ids

    test "a collected resource carries its provider's determinism":
        resetDesiredResources()
        registerResourceProvider(provider("test.volatile", rdVolatile, noIdentity))
        discard resource("test.volatile", "volatile.one", ThingAttrs(value: "v"))
        let got = collectedResources()
        check got.len == 1
        check got[0].determinism == rdVolatile
        resetDesiredResources()

    test "a state group's members are only the resources declared inside it":
        resetDesiredResources()
        registerResourceProvider(provider("test.grouped", rdStrong, noIdentity))
        discard resource("test.grouped", "outside.before", ThingAttrs(value: "a"))
        stateGroup "test-group":
            discard resource("test.grouped", "inside.one", ThingAttrs(value: "b"))
            discard resource("test.grouped", "inside.two", ThingAttrs(value: "c"))
        discard resource("test.grouped", "outside.after", ThingAttrs(value: "d"))
        var found = false
        for group in registeredStateGroups():
            if group.name == "test-group":
                found = true
                check group.members == @["inside.one", "inside.two"]
        check found
        resetDesiredResources()
