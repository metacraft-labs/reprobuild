## A recipe's `vcsHookAdmission` clauses reach its interface
## artifact, survive the round trip, and never move the fingerprint.
##
## `repro hooks ensure` reads the figures from the interface projection a
## build writes, so they must be carried by the v40 codec.
## They describe how a repository's hooks are admitted, not what its package
## builds or exports, so editing them must re-key nothing: they are never
## part of the fingerprint.

import std/[strutils, unittest]
import repro_interface_artifacts
import repro_project_dsl

resetPackageRegistry()

package `hookAdmissionFirst`:
  library hookAdmissionFirst
  vcsHookAdmission "pre-commit", width = 1..4, expectMem = "8GiB"

package `hookAdmissionSecond`:
  library hookAdmissionSecond
  vcsHookAdmission "pre-commit", width = 2..2, expectMem = "512MiB"
  vcsHookAdmission "pre-push", width = 1..1, expectMem = "256MiB",
    lane = "gates"

let sample = @[VcsHookAdmissionDef(stage: "pre-commit", minSlots: 1,
  preferredSlots: 4, expectMemMiB: 8192)]

suite "a recipe's hook admission reaches its interface artifact":

  test "the DSL clause lands on the package with its figures":
    var found = false
    for pkg in registeredPackages():
      if pkg.packageName != "hookAdmissionSecond": continue
      found = true
      check pkg.vcsHookAdmissions.len == 2
      check pkg.vcsHookAdmissions[0] == VcsHookAdmissionDef(
        stage: "pre-commit", minSlots: 2, preferredSlots: 2,
        expectMemMiB: 512)
      check pkg.vcsHookAdmissions[1].lane == "gates"
      check pkg.vcsHookAdmissions[1].expectMemMiB == 256
    check found

  test "the v40 artifact round trip keeps every clause":
    let artifact = artifactFor(toProjectInterface(PackageDef(
      packageName: "consumer", vcsHookAdmissions: sample)))
    let decoded = decodeProjectInterfaceArtifact(
      encodeProjectInterfaceArtifact(artifact))
    check decoded.projectInterface.vcsHookAdmissions == sample

  test "a lane outside the DSL's character set is refused on read":
    for lane in ["a\nb", "a\rb", "a b", "a;b", "$(a)", "`a`", "a\"b", "a\0b"]:
      var clauses = sample
      clauses[0].lane = lane
      let bytes = encodeProjectInterfaceArtifact(artifactFor(
        toProjectInterface(PackageDef(packageName: "consumer",
          vcsHookAdmissions: clauses))))
      checkpoint("lane " & lane.escape)
      expect HookAdmissionLaneError:
        discard decodeProjectInterfaceArtifact(bytes)
    var accepted = sample
    accepted[0].lane = "Gates-2_a.b"
    let decoded = decodeProjectInterfaceArtifact(
      encodeProjectInterfaceArtifact(artifactFor(toProjectInterface(
        PackageDef(packageName: "consumer", vcsHookAdmissions: accepted)))))
    check decoded.projectInterface.vcsHookAdmissions == accepted

  test "a v39 payload carries none and decodes empty":
    let iface = toProjectInterface(PackageDef(packageName: "consumer",
      vcsHookAdmissions: sample))
    let back = decodeInterfacePayload(
      encodeInterfacePayload(iface, version = 39'u16), version = 39'u16)
    check back.vcsHookAdmissions.len == 0

  test "declaring or editing admission never moves the fingerprint":
    let none = toProjectInterface(PackageDef(packageName: "consumer"))
    let some = toProjectInterface(PackageDef(packageName: "consumer",
      vcsHookAdmissions: sample))
    var edited = sample
    edited[0].expectMemMiB = 16384
    let other = toProjectInterface(PackageDef(packageName: "consumer",
      vcsHookAdmissions: edited))
    check interfaceFingerprint(none) == interfaceFingerprint(some)
    check interfaceFingerprint(some) == interfaceFingerprint(other)

  test "a file of two packages keeps the first declaration of each stage":
    let artifact = artifactFromRegisteredDsl(currentSourcePath())
    let got = artifact.projectInterface.vcsHookAdmissions
    check got.len == 2
    check got[0].stage == "pre-commit"
    check got[0].expectMemMiB == 8192
    check got[1].stage == "pre-push"
