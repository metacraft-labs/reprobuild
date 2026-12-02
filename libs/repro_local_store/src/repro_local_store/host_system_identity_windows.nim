## The Windows reader of the host system build identity
## (`repro_local_store/host_system_identity`): `readWindowsSystemIdentity`
## and the classifier `windowsSystemPathCovered` (mirroring macOS's
## `readMacosSystemIdentity` / `macosSystemPathCovered`).
## `host_system_identity_here.hostSystemBindingHere` selects this pair on
## Windows, and the platform-neutral binding (`computePortableFingerprint`
## with a `HostSystemIdentity` and a `HostSystemPathClassifier`) uses it.
##
## Reads `HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion` with
## `RegGetValueW`, then the native machine with `IsWow64Process2`
## (`PROCESSOR_ARCHITECTURE` is what the OS emulates this process as, which
## an x64 process running under ARM64 emulation misreports; `NativeMachine`
## is the chip underneath). No process is started: both are in-process Win32
## calls.

import std/[os, strutils, widestrs]

import ./host_system_identity

when defined(windows):
  type
    HKEY = distinct pointer
    DWORD = uint32
    LSTATUS = clong
    LPCWSTR = ptr UncheckedArray[uint16]
    LPDWORD = ptr DWORD
    HANDLE = pointer

  const
    ERROR_SUCCESS: LSTATUS = 0
    RRF_RT_REG_DWORD: DWORD = 0x00000010
    RRF_RT_REG_SZ: DWORD = 0x00000002
    CurrentVersionKey = r"SOFTWARE\Microsoft\Windows NT\CurrentVersion"
    StringValueBufChars = 512
      ## Every value read as a string here (`CurrentBuildNumber`,
      ## `EditionID`, `InstallationType`) is a short Windows version label;
      ## this is many times the longest one Microsoft documents.

  proc hkeyLocalMachine(): HKEY =
    cast[HKEY](cast[pointer](0x80000002'u32))

  proc RegGetValueW(hkey: HKEY; lpSubKey, lpValue: LPCWSTR; dwFlags: DWORD;
                    pdwType: LPDWORD; pvData: pointer;
                    pcbData: LPDWORD): LSTATUS
    {.importc, stdcall, dynlib: "advapi32".}

  proc GetCurrentProcess(): HANDLE
    {.importc, stdcall, dynlib: "kernel32".}

  proc IsWow64Process2(hProcess: HANDLE;
                       processMachine, nativeMachine: ptr uint16): int32
    {.importc, stdcall, dynlib: "kernel32".}

  proc GetLastError(): DWORD
    {.importc, stdcall, dynlib: "kernel32".}

  proc wideZ(s: string): seq[uint16] =
    ## `s` is always one of this module's own ASCII literals (a subkey or
    ## value name), never host data, so a byte-for-byte widen is exact.
    result = newSeq[uint16](s.len + 1)
    for i, ch in s:
      result[i] = uint16(ord(ch))
    result[s.len] = 0'u16

  proc readDwordValue(name: string): tuple[status: LSTATUS; value: uint32] =
    var subkeyWide = wideZ(CurrentVersionKey)
    var nameWide = wideZ(name)
    var data: uint32 = 0
    var size: DWORD = DWORD(sizeof(uint32))
    let status = RegGetValueW(hkeyLocalMachine(),
      cast[LPCWSTR](addr subkeyWide[0]), cast[LPCWSTR](addr nameWide[0]),
      RRF_RT_REG_DWORD, nil, addr data, addr size)
    (status, data)

  proc readStringValue(name: string): tuple[status: LSTATUS; value: string] =
    var subkeyWide = wideZ(CurrentVersionKey)
    var nameWide = wideZ(name)
    var buf = newSeq[uint16](StringValueBufChars)
    var size: DWORD = DWORD(buf.len * 2)
    let status = RegGetValueW(hkeyLocalMachine(),
      cast[LPCWSTR](addr subkeyWide[0]), cast[LPCWSTR](addr nameWide[0]),
      RRF_RT_REG_SZ, nil, addr buf[0], addr size)
    (status, if status == ERROR_SUCCESS: $cast[WideCString](addr buf[0])
              else: "")

  proc regFailReason(status: LSTATUS): string =
    "RegGetValueW failed (" & $status & ")"

  proc readWindowsSystemIdentity*(): HostSystemIdentity
      {.gcsafe, raises: [].} =
    ## The real reader: `HostSystemIdentityReader`'s production implementation
    ## for Windows. Reads every field of `WindowsFieldOrder`, in order, and
    ## stops at the first it cannot read.
    result.platform = hspWindows
    # Set before any field read, and never cleared below: a caller that binds
    # an untracked system root to a classifier (rather than dropping it
    # outright) must be able to tell a read is UNDER %SystemRoot% even when
    # the identity that would name it is incomplete -- otherwise an empty
    # `coveredPrefixes` reads as "not a system path" instead of "a system
    # path this invocation could not identify", and the read is silently
    # treated as an ordinary one instead of making the record non-portable.
    result.coveredPrefixes = @[getEnv("SystemRoot", r"C:\Windows")]
    try:
      template dwordField(name: string) =
        let (status, value) = readDwordValue(name)
        if status != ERROR_SUCCESS:
          result.fields = @[]
          result.missingField = name
          result.missingReason = regFailReason(status)
          return result
        result.fields.add((name, $value))
      template stringField(name: string) =
        let (status, value) = readStringValue(name)
        if status != ERROR_SUCCESS:
          result.fields = @[]
          result.missingField = name
          result.missingReason = regFailReason(status)
          return result
        result.fields.add((name, value))

      dwordField(WinCurrentMajorVersionNumber)
      dwordField(WinCurrentMinorVersionNumber)
      stringField(WinCurrentBuildNumber)
      dwordField(WinUBR)
      stringField(WinEditionID)
      stringField(WinInstallationType)

      var processMachine, nativeMachine: uint16 = 0
      let ok = IsWow64Process2(GetCurrentProcess(),
        addr processMachine, addr nativeMachine) != 0
      if not ok:
        result.fields = @[]
        result.missingField = WinNativeMachine
        result.missingReason =
          "IsWow64Process2 failed (" & $GetLastError() & ")"
        return result
      case nativeMachine
      of 0x8664'u16: result.fields.add((WinNativeMachine, WinMachineX64))
      of 0xAA64'u16: result.fields.add((WinNativeMachine, WinMachineArm64))
      else:
        result.fields = @[]
        result.missingField = WinNativeMachine
        result.missingReason = "unrecognized native machine 0x" &
          nativeMachine.toHex()
        return result
    except Exception as err:
      result.fields = @[]
      result.missingField = "host-system-identity"
      result.missingReason = err.msg

  proc windowsSystemPathCovered*(identity: HostSystemIdentity;
                                 path: string): bool
      {.gcsafe, raises: [].} =
    ## Whether `path` is spelled under one of `identity.coveredPrefixes`
    ## (`%SystemRoot%`), separator- and case-normalized (Windows paths are
    ## case-insensitive). No link resolution: `%SystemRoot%` holds none a
    ## monitored read would cross that matter here, unlike macOS's firmlinks.
    try:
      if identity.coveredPrefixes.len == 0:
        return false
      let normalized = path.replace('\\', '/').toLowerAscii()
      for raw in identity.coveredPrefixes:
        let prefix = raw.replace('\\', '/').toLowerAscii()
        if prefix.len == 0:
          continue
        if normalized == prefix or
            (normalized.len > prefix.len and normalized.startsWith(prefix) and
             (prefix.endsWith("/") or normalized[prefix.len] == '/')):
          for excluded in identity.excludedPrefixes:
            let ex = excluded.replace('\\', '/').toLowerAscii()
            if ex.len > 0 and (normalized == ex or
                (normalized.len > ex.len and normalized.startsWith(ex) and
                 (ex.endsWith("/") or normalized[ex.len] == '/'))):
              return false
          return true
      false
    except Exception:
      false
