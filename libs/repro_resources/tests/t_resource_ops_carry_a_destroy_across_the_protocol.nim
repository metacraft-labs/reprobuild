## A DESTROY crosses the resource protocol as a destroy.
##
## `t_rp5b_resource_protocol_marshalling.nim` round-trips the three payloads
## for a resource that is present. Two promises of `protocol.nim` concern the
## other half of a resource's life, and nothing else pins them in-process:
##
##   * a `ResourceBinding` with `present = false` (what a destroy returns)
##     decodes as absent, so the engine does not record a destroyed resource
##     as still there;
##   * `dispatchResourceOp("<typeId>.apply", [inst, observed, action])` hands
##     the driver the action the engine planned. A destroy that reached the
##     driver as the default (`create`) would re-create the resource.

import std/[options, unittest]

import repro_resources
import repro_project_dsl

type
  DoorAttrs = object
    colour*: string

var appliedActions {.threadvar.}: seq[ResourceActionKind]

proc dIdentity(inst: ResourceInstance): string {.nimcall.} =
  "door:" & inst.address
proc dDigest(inst: ResourceInstance): Digest256 {.nimcall.} =
  digestString(inst.address)
proc dObserve(inst: ResourceInstance;
              recorded: Option[ResourceBinding]): ObservedState {.nimcall.} =
  ObservedState(present: true, digest: digestString(inst.address))
proc dApply(inst: ResourceInstance; action: ResourceActionKind;
            observed: ObservedState): ResourceBinding {.nimcall.} =
  appliedActions.add(action)
  ResourceBinding(address: inst.address, typeId: inst.typeId,
                  resourceId: dIdentity(inst),
                  postWriteDigest: dDigest(inst),
                  present: action != rakDestroy)

proc door(address: string): ResourceInstance =
  ResourceInstance(
    typeId: "rt.door", address: address,
    attrs: TypedExtensionBox[DoorAttrs](typeId: "rt.door",
                                        val: DoorAttrs(colour: "red")))

suite "a destroy crosses the resource protocol as a destroy":
  setup:
    appliedActions = @[]
    registerResourceProvider(ResourceProviderDef(
      typeId: "rt.door", determinism: rdStrong,
      driver: ResourceProviderDriver(
        identity: dIdentity, digest: dDigest,
        observe: dObserve, apply: dApply)))
    registerExtension[DoorAttrs]("rt.door")
    registerResourceProtocolCodecs()

  test "a binding left by a destroy decodes as absent":
    let gone = ResourceBinding(address: "front", typeId: "rt.door",
                               resourceId: "door:front",
                               postWriteDigest: digestString("front"),
                               present: false)
    check not decodeResourceBinding(encodeResourceBinding(gone)).present
    check not unboxResourceBinding(boxResourceBinding(gone)).present

  test "apply hands the driver the planned destroy":
    let res = dispatchResourceOp("rt.door.apply", @[
      boxResourceInstance(door("front")),
      boxObservedState(ObservedState(present: true,
                                     digest: digestString("front"))),
      boxResourceAction(rakDestroy)])
    check res.ok
    check appliedActions == @[rakDestroy]
    check not unboxResourceBinding(res.value).present

  test "apply hands the driver an update as an update":
    let res = dispatchResourceOp("rt.door.apply", @[
      boxResourceInstance(door("back")),
      boxObservedState(ObservedState(present: true,
                                     digest: digestString("stale"))),
      boxResourceAction(rakUpdate)])
    check res.ok
    check appliedActions == @[rakUpdate]
    check unboxResourceBinding(res.value).present

  test "apply with no action argument defaults to a create":
    let res = dispatchResourceOp("rt.door.apply", @[
      boxResourceInstance(door("side")),
      boxObservedState(ObservedState(present: false))])
    check res.ok
    check appliedActions == @[rakCreate]
