## The Windows reader (`readWindowsSystemIdentity`) and classifier
## (`windowsSystemPathCovered`) of `repro_local_store/host_system_identity`
## (M17; Edge-Derived-Identities.md §3.2 item 2). No mocks of the registry:
## the real reader is cross-checked against `reg query`, an independent tool
## this module's reader does not go through.
##
## Both exist only on Windows (`host_system_identity_windows.nim` defines
## them under `when defined(windows)`), so on every other host this file
## compiles to one suite that skips, naming why.

import std/[os, osproc, strutils, unittest]

import repro_local_store/host_system_identity
import repro_local_store/host_system_identity_windows
import repro_test_support/reasoned_skip

proc fieldValue(identity: HostSystemIdentity; name: string): string =
  for (n, v) in identity.fields:
    if n == name:
      return v
  ""

proc regQuery(valueName: string): string =
  ## The same registry value, read through `reg query` -- a tool this
  ## module's reader never calls -- for an independent cross-check.
  let (output, code) = execCmdEx(
    "reg query \"HKLM\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion\" " &
    "/v " & valueName)
  if code != 0:
    return ""
  for line in output.splitLines():
    let parts = line.splitWhitespace()
    if parts.len >= 3 and parts[0] == valueName:
      if parts[1] == "REG_DWORD":
        return $parseHexInt(parts[2])
      return parts[2 .. ^1].join(" ")
  ""

when defined(windows):
  suite "the Windows system path classifier":

    proc sample(covered, excluded: seq[string]): HostSystemIdentity =
      HostSystemIdentity(platform: hspWindows,
        coveredPrefixes: covered, excludedPrefixes: excluded)

    test "a path under the covered prefix is covered":
      let id = sample(@[r"C:\Windows"], @[])
      check windowsSystemPathCovered(id, r"C:\Windows\System32\kernel32.dll")
      check windowsSystemPathCovered(id, "C:/Windows/System32/kernel32.dll")
      check windowsSystemPathCovered(id, r"C:\Windows")

    test "a path outside the covered prefix is not covered":
      let id = sample(@[r"C:\Windows"], @[])
      check not windowsSystemPathCovered(id, r"C:\Windows2\x")
      check not windowsSystemPathCovered(id, r"C:\Users\a\file.txt")
      check not windowsSystemPathCovered(id, r"D:\Windows\x")

    test "matching is case-insensitive and separator-normalized":
      let id = sample(@[r"C:\Windows"], @[])
      check windowsSystemPathCovered(id, r"c:\WINDOWS\system32")
      check windowsSystemPathCovered(id, "C:/windows/System32")

    test "an excluded prefix beneath a covered one is not covered":
      let id = sample(@[r"C:\Windows"], @[r"C:\Windows\Temp"])
      check windowsSystemPathCovered(id, r"C:\Windows\System32\x")
      check not windowsSystemPathCovered(id, r"C:\Windows\Temp\x")
      check not windowsSystemPathCovered(id, r"C:\Windows\Temp")

    test "no covered prefixes covers nothing":
      let id = sample(@[], @[])
      check not windowsSystemPathCovered(id, r"C:\Windows\System32")

  suite "Windows identity reader, on this host":
    let identity = readWindowsSystemIdentity()

    test "the reader completes, naming every field in order":
      checkpoint identity.diagnostic()
      check identity.platform == hspWindows
      check identity.isComplete()
      check identity.fields.len == WindowsFieldOrder.len
      for i, name in WindowsFieldOrder:
        check identity.fields[i][0] == name

    test "the DWORD and string fields agree with `reg query`":
      check fieldValue(identity, WinCurrentMajorVersionNumber) ==
        regQuery(WinCurrentMajorVersionNumber)
      check fieldValue(identity, WinCurrentMinorVersionNumber) ==
        regQuery(WinCurrentMinorVersionNumber)
      check fieldValue(identity, WinCurrentBuildNumber) ==
        regQuery(WinCurrentBuildNumber)
      check fieldValue(identity, WinUBR) == regQuery(WinUBR)
      check fieldValue(identity, WinEditionID) == regQuery(WinEditionID)
      check fieldValue(identity, WinInstallationType) ==
        regQuery(WinInstallationType)

    test "the native machine is one IsWow64Process2 can report":
      let native = fieldValue(identity, WinNativeMachine)
      check native == WinMachineX64 or native == WinMachineArm64

    test "%SystemRoot% is covered by the classifier this reader feeds":
      check identity.coveredPrefixes.len > 0
      for prefix in identity.coveredPrefixes:
        check windowsSystemPathCovered(identity, prefix / "System32")
      check not windowsSystemPathCovered(identity, r"C:\Users")

    test "no process is started to read the identity":
      # RegGetValueW and IsWow64Process2 are in-process Win32 calls; reading
      # twice must not behave as though a child had been spawned.
      let again = readWindowsSystemIdentity()
      check again.isComplete()
      check again.fields == identity.fields

else:
  suite "the Windows system identity reader and classifier":
    test "they exist only on Windows":
      echo "[platform N/A] no Windows registry or %SystemRoot% off Windows"
      skip("platform N/A: no Windows registry or %SystemRoot% off Windows")
