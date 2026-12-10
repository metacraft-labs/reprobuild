## An attribute payload this process has no codec for survives verbatim.
##
## `repro` routes an out-of-tree provider's resources to that provider's
## session without linking the provider's attribute codec.
## `unmarshalAttrsOrRaw` boxes such a payload opaquely, and `marshalAttrs`
## writes the opaque box back out byte for byte, with no registry lookup
## (marshal.nim). A byte lost or changed on that hop would reach the provider
## or the state store as a different resource.

import std/unittest

import repro_resources
import repro_project_dsl

const Unregistered = "oot.never-registered-here.v1"

suite "an unregistered attribute payload passes through verbatim":
  test "the opaque box carries the payload and re-marshals to it":
    check not isAttrsMarshallerRegistered(Unregistered)
    let payload = "\x00\x01SSZ\xffpayload\x00bytes"
    let box = unmarshalAttrsOrRaw(Unregistered, payload)
    check box.typeId == Unregistered
    check box of RawExtensionBox
    check RawExtensionBox(box).raw == payload
    check marshalAttrs(box) == payload

  test "an empty payload stays empty, and a non-empty one is never emptied":
    check marshalAttrs(unmarshalAttrsOrRaw(Unregistered, "")) == ""
    check marshalAttrs(unmarshalAttrsOrRaw(Unregistered, "x")) == "x"

  test "the strict decoder still refuses the same type id":
    expect KeyError:
      discard unmarshalAttrs(Unregistered, "x")
