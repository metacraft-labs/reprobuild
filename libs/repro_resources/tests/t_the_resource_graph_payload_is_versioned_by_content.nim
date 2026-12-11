## The resource-graph metadata payload and the run-edge consumer provider.
##
## `resource_graph.nim` carries a recipe's resources and state groups from
## the evaluating provider to `repro run`. It promises:
##
##   * with no out-of-tree provider artifact registered, the payload is the
##     v1 layout, byte-identical to what a reader that predates artifacts
##     expects; registering one moves it to v2 and appends the artifacts;
##   * `registeredResourceProviderArtifacts` is sorted by type id, so the
##     payload is deterministic whatever order the recipe registered in;
##   * the built-in run-edge consumer provider reports a destroyed consumer
##     as absent, so its bookkeeping record goes away with it.

import std/[options, unittest]

import repro_resources
import repro_project_dsl

proc versionOf(payload: seq[byte]): int =
  ## The envelope is `RGPH`, then a little-endian u16 version.
  int(payload[4]) or (int(payload[5]) shl 8)

proc artifact(id: string): ResourceProviderArtifactRef =
  ResourceProviderArtifactRef(binaryPath: "/bin/" & id,
                              providerArtifactId: id, workingDir: "/w")

suite "the resource-graph payload is versioned by what it carries":
  setup:
    clearResourceProviderArtifacts()

  test "no provider artifact: the v1 layout":
    let group = StateGroupDef(name: "g", members: @["a"],
                              sourceFile: "f.nim", sourceLine: 3)
    let payload = encodeResourceGraphPayload(@[], @[group])
    check versionOf(payload) == 1
    let back = decodeResourceGraphPayload(payload)
    check back.groups.len == 1
    check back.groups[0].members == @["a"]
    check back.providerArtifacts.len == 0

  test "a provider artifact: the v2 layout, and it round-trips":
    let payload = encodeResourceGraphPayload(@[], @[],
      @[(typeId: "oot.vm", artifact: artifact("vm-provider"))])
    check versionOf(payload) == 2
    let back = decodeResourceGraphPayload(payload)
    check back.providerArtifacts.len == 1
    check back.providerArtifacts[0].typeId == "oot.vm"
    check back.providerArtifacts[0].artifact.providerArtifactId == "vm-provider"

  test "registered artifacts are listed in ascending type-id order":
    registerResourceProviderArtifact("oot.zeta", artifact("z"))
    registerResourceProviderArtifact("oot.alpha", artifact("a"))
    registerResourceProviderArtifact("oot.mid", artifact("m"))
    let listed = registeredResourceProviderArtifacts()
    check listed.len == 3
    check listed[0].typeId == "oot.alpha"
    check listed[1].typeId == "oot.mid"
    check listed[2].typeId == "oot.zeta"
    clearResourceProviderArtifacts()

suite "the run-edge consumer provider":
  test "a destroyed consumer is reported absent, a created one present":
    let def = lookupResourceProvider(RunEdgeConsumerTypeId)
    let inst = ResourceInstance(typeId: RunEdgeConsumerTypeId,
                                address: "run.consumer")
    let absent = ObservedState(present: false)
    check def.driver.apply(inst, rakCreate, absent).present
    check not def.driver.apply(inst, rakDestroy, absent).present
