## A service's interface snapshot carries its declared identity, its
## sibling services but never itself, and the fingerprint of the whole
## package interface.
##
## These are the members a consumer compiles against and the values the
## attach decision compares. The attach tests compare two snapshots and
## so only see that a member CHANGED; this file pins what each member
## SAYS. It uses the real DSL macro and the real `toProjectInterface`
## lift; nothing is constructed by hand.

import std/[strutils, unittest]

import blake3
import repro_project_dsl
import repro_interface_artifacts
import repro_resources/service_attach

package snapshotMembersFixture:
  devEnv:
    activity sso(pg: string):
      config:
        port: int = 8080

      service zitadel:
        args "start-from-init"
        identity stable "com.example.snapshot.sso"
        scope workspace
        compatibility 2

      service bootstrap:
        args "--bootstrap"
        identity derived
        scope project
        compatibility 2

proc fixtureInterface(): ProjectInterface =
  for pkg in registeredPackages():
    if pkg.packageName == "snapshotMembersFixture":
      return toProjectInterface(pkg)
  raise newException(ValueError,
    "fixture drift: snapshotMembersFixture is not registered")

proc memberNamed(members: seq[ServiceInterfaceMember];
                 kind: ServiceMemberKind; name: string):
    seq[ServiceInterfaceMember] =
  for member in members:
    if member.kind == kind and member.name == name:
      result.add(member)

suite "a service's interface snapshot":
  let lifted = fixtureInterface()

  test "a stable identity is spelled with its id":
    let identity = memberNamed(serviceInterfaceMembers(lifted, "zitadel"),
      smkSignature, "identity")
    check identity.len == 1
    check identity[0].signature == "stable \"com.example.snapshot.sso\""

  test "a derived identity is the bare word, with no id":
    let identity = memberNamed(serviceInterfaceMembers(lifted, "bootstrap"),
      smkSignature, "identity")
    check identity.len == 1
    check identity[0].signature == "derived"

  test "a service lists its sibling, and never itself":
    let zitadel = serviceInterfaceMembers(lifted, "zitadel")
    check memberNamed(zitadel, smkSiblingService, "bootstrap").len == 1
    check memberNamed(zitadel, smkSiblingService, "zitadel").len == 0
    let bootstrap = serviceInterfaceMembers(lifted, "bootstrap")
    check memberNamed(bootstrap, smkSiblingService, "zitadel").len == 1
    check memberNamed(bootstrap, smkSiblingService, "bootstrap").len == 0

  test "the snapshot records the package interface's fingerprint":
    let expected = toHex(interfaceFingerprint(lifted).bytes).toLowerAscii()
    check expected.len > 0
    check serviceInterfaceSnapshot(lifted, "zitadel").projectFingerprint ==
      expected
    check serviceInterfaceSnapshot(lifted, "bootstrap").projectFingerprint ==
      expected
