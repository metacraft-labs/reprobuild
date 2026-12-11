## A resource type's interface record says where the type is declared.
##
## The `resourceType` macro registers a `ResourceTypeInterfaceDef` carrying
## the type's own `sourceFile` and `sourceLine`, which is what go-to-definition
## on a resource type in a consuming project jumps to. `t_rp4_resource_type_macro.nim`
## checks the rest of the record; this pins the location, against the line
## of this file the declaration is actually on.

import std/[options, os, strutils, unittest]

import repro_resources
import repro_project_dsl

type
  LocatedAttrs = object
    label*: string

proc lIdentity(inst: ResourceInstance): string {.nimcall.} = inst.address
proc lDigest(inst: ResourceInstance): Digest256 {.nimcall.} =
  digestString(inst.address)
proc lObserve(inst: ResourceInstance;
              recorded: Option[ResourceBinding]): ObservedState {.nimcall.} =
  discard
proc lApply(inst: ResourceInstance; action: ResourceActionKind;
            observed: ObservedState): ResourceBinding {.nimcall.} =
  discard

let locatedDriver = ResourceProviderDriver(identity: lIdentity,
  digest: lDigest, observe: lObserve, apply: lApply)

resourceType "test.located":
  attrs: LocatedAttrs
  wrapper: located
  determinism: rdStrong
  driver: locatedDriver
  attr label: string

proc declarationLine(needle: string): int =
  ## The 1-based line of this file that holds `needle`.
  var n = 0
  for line in lines(currentSourcePath()):
    inc n
    if line.startsWith(needle):
      return n
  raise newException(ValueError, "not in this file: " & needle)

suite "a resource type's interface record points at its declaration":
  test "the type's record names this file and the line of its declaration":
    var found = false
    for def in registeredResourceTypeInterfaces():
      if def.typeId == "test.located":
        found = true
        check def.sourceFile.extractFilename ==
          currentSourcePath().extractFilename
        check def.sourceLine == declarationLine("resourceType \"test.located\":")
    check found
