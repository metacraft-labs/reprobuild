## The canonical text of a host's system build identity: the one spelling
## every platform's reader is bound through, so two readers of the same
## identity give the same fingerprint input and any change of field, order or
## value gives a different one. No mocks: the identities are plain values.

import std/[strutils, unittest]

import repro_local_store/host_system_identity

proc windowsSample(): HostSystemIdentity =
  HostSystemIdentity(platform: hspWindows, fields: @[
    (WinCurrentMajorVersionNumber, "10"),
    (WinCurrentMinorVersionNumber, "0"),
    (WinCurrentBuildNumber, "26200"),
    (WinUBR, "7171"),
    (WinEditionID, "Professional"),
    (WinInstallationType, "Client"),
    (WinNativeMachine, WinMachineX64)])

suite "host system identity":

  test "the canonical text names the platform and every field in order":
    check canonicalText(windowsSample()) ==
      "reprobuild.host-system-identity.v1\n" &
      "platform=windows\n" &
      "CurrentMajorVersionNumber=10\n" &
      "CurrentMinorVersionNumber=0\n" &
      "CurrentBuildNumber=26200\n" &
      "UBR=7171\n" &
      "EditionID=Professional\n" &
      "InstallationType=Client\n" &
      "NativeMachine=x64\n"

  test "changing one value, or the order, changes the text":
    let base = canonicalText(windowsSample())
    var ubr = windowsSample()
    ubr.fields[3] = (WinUBR, "7172")
    check canonicalText(ubr) != base
    var swapped = windowsSample()
    swap(swapped.fields[0], swapped.fields[1])
    check canonicalText(swapped) != base
    var mac = windowsSample()
    mac.platform = hspMacos
    check canonicalText(mac) != base

  test "a separator inside a name or value cannot forge another field":
    # Without escaping, a value "Client\nUBR=1" would read as two fields.
    var forged = windowsSample()
    forged.fields[5] = (WinInstallationType, "Client\nUBR=1")
    var split = windowsSample()
    split.fields[5] = (WinInstallationType, "Client")
    split.fields.add((WinUBR, "1"))
    check canonicalText(forged) != canonicalText(split)
    var eq = windowsSample()
    eq.fields[4] = (WinEditionID & "=x", "y")
    var eq2 = windowsSample()
    eq2.fields[4] = (WinEditionID, "x=y")
    check canonicalText(eq) != canonicalText(eq2)

  test "complete only when every field was read and none is missing":
    check windowsSample().isComplete()
    var missing = windowsSample()
    missing.missingField = WinUBR
    missing.missingReason = "RegGetValueW failed (2)"
    check not missing.isComplete()
    check not HostSystemIdentity(platform: hspWindows).isComplete()
    check missing.diagnostic() ==
      "host system identity field UBR could not be read: " &
      "RegGetValueW failed (2)"
    var noReason = windowsSample()
    noReason.missingField = WinUBR
    check noReason.diagnostic() ==
      "host system identity field UBR could not be read"

  test "a reader's fields must be its platform's fields, in its order":
    var swapped = windowsSample()
    swap(swapped.fields[0], swapped.fields[1])
    check not swapped.isComplete()
    check "order" in swapped.diagnostic()
    var short = windowsSample()
    short.fields.setLen(6)
    check not short.isComplete()
    var macNames = windowsSample()
    macNames.platform = hspMacos
    check not macNames.isComplete()

  test "a macOS identity keeps 'none' as a present value":
    let mac = HostSystemIdentity(platform: hspMacos, fields: @[
      (MacProductBuildVersion, "21G72"),
      (MacOsCryptexProductBuildVersion, MacNoCryptex),
      (MacKernOsVersion, "21G72"),
      (MacArchitecture, MacArchArm64),
      (MacSealed, "1"),
      (MacSipFs, "1")])
    check mac.isComplete()
    check "os-cryptex-ProductBuildVersion=none\n" in canonicalText(mac)
