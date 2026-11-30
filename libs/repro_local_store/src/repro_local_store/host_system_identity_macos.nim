## The macOS host system identity: the build of the sealed system volume and
## of the OS cryptex, the native architecture, and whether the seal and
## System Integrity Protection's filesystem protection are in force.
##
## A read on the sealed system volume (`/System`, `/usr`, `/bin`, `/sbin`,
## except what is firmlinked into the data volume) or in the OS cryptex is
## left out of a portable record, and the record binds this identity instead
## (see `host_system_identity`). That is sound only while the volume really
## is the sealed snapshot the build names, so the identity carries the seal
## check, and a record made on a host where any part of it cannot be read or
## does not hold is not portable.
##
## Everything here is read with plain system calls, never by starting a
## process (`sw_vers`, `csrutil` and `diskutil` would each be a program run
## outside the build graph), and nothing here raises.
##
## Background, all of it public:
## * the signed system volume and how the kernel verifies it:
##   https://support.apple.com/guide/security/signed-system-volume-security-secd698747c9/web
## * `SYSTEM_VERSION_COMPAT`, which makes libsystem's `open` silently
##   substitute `SystemVersionCompat.plist`: XNU
##   `libsyscall/wrappers/system-version-compat.c`
##   (https://github.com/apple-oss-distributions/xnu);
## * `csr_check` and the CSR mask bits: XNU `bsd/sys/csr.h`,
##   `bsd/kern/kern_csr.c`, `libsyscall/wrappers/csr.c`;
## * `hw.optional.arm64`: XNU `bsd/kern/kern_mib.c`;
## * `VOL_CAP_FMT_SEALED`: the SDK's `sys/attr.h`, and how `mount` prints
##   it: `diskdev_cmds` `mount.c`
##   (https://github.com/apple-oss-distributions/diskdev_cmds).
##
## The reader is split in two so that a test can move one input at a time:
## `MacosSystemProbe` is the raw result of each system call, and
## `readMacosSystemIdentity` is the logic that turns those results into an
## identity. `realMacosSystemProbe` performs the real calls.

import std/strutils
import ./host_system_identity

when defined(macosx):
  import std/posix

type
  MacosFileRead* = object
    ## The result of opening, naming and reading one file.
    ok*: bool
    content*: string
    openedPath*: string
      ## What `fcntl(F_GETPATH)` says the descriptor that was read refers to.
    reason*: string
      ## Why the file could not be read, when `ok` is false.

  MacosSysctl* = object
    ## The result of one `sysctlbyname` call. `errno` is 0 on success.
    ok*: bool
    intValue*: int64
    textValue*: string
    error*: cint

  MacosCsrCheck* = object
    ## The result of one `csr_check(mask)` call: its return value, and
    ## `errno` when it returned non-zero.
    rc*: cint
    error*: cint

  MacosRootMount* = object
    ## What `statfs("/")` reports.
    ok*: bool
    fsType*: string
    readOnly*: bool
    snapshot*: bool
    error*: cint

  MacosSealedCapability* = object
    ## What `getattrlist("/", ATTR_VOL_CAPABILITIES)` reports about
    ## `VOL_CAP_FMT_SEALED`.
    ok*: bool
    valid*: bool
    sealed*: bool
    error*: cint

  MacosSystemProbe* = object
    ## One procedure per system call the reader makes. A test replaces any
    ## of them to move a single input.
    readFile*: proc(path: string): MacosFileRead {.gcsafe, raises: [].}
    sysctlInt*: proc(name: string): MacosSysctl {.gcsafe, raises: [].}
    sysctlText*: proc(name: string): MacosSysctl {.gcsafe, raises: [].}
    csrCheck*: proc(mask: uint32): MacosCsrCheck {.gcsafe, raises: [].}
    rootMount*: proc(): MacosRootMount {.gcsafe, raises: [].}
    rootSealedCapability*: proc(): MacosSealedCapability {.gcsafe, raises: [].}

  MacosResolution* = object
    ## Where a path resolves, and the symbolic links crossed on the way.
    ok*: bool
      ## False when the path cannot be resolved: it is relative, has a `..`
      ## component as spelled, crosses more than 32 links, or a component
      ## exists but cannot be examined.
    resolved*: string
      ## Every link followed, `.` and `..` from link targets applied, and
      ## the components that do not exist appended as spelled.
    links*: seq[string]
      ## The location of each link crossed, itself resolved: the link's
      ## resolved parent directory and its name.

  MacosPathResolver* = proc(path: string): MacosResolution {.gcsafe, raises: [].}

const
  SealedSystemVersionPlist* = "/System/Library/CoreServices/SystemVersion.plist"
  OsCryptexRoot* = "/System/Volumes/Preboot/Cryptexes/OS"
  OsCryptexAlias* = "/System/Cryptexes/OS"
    ## A symbolic link on the sealed volume to `OsCryptexRoot`.
  OsCryptexSystemVersionPlist* = OsCryptexRoot &
    "/System/Library/CoreServices/SystemVersion.plist"
  FirmlinksFile* = "/usr/share/firmlinks"
  SealedVolumeRoots* = ["/System", "/usr", "/bin", "/sbin"]
  SystemVolumesMount* = "/System/Volumes"
    ## The Data, Preboot, VM and Update volumes are mounted beneath it.
  SystemCryptexesDir* = "/System/Cryptexes"
    ## Symbolic links into the Preboot volume's cryptexes (`OS`, `App`,
    ## `ExclaveOS`). Only the OS cryptex is bound, so the directory is
    ## excluded and `OsCryptexAlias` is covered again.

  CsrAllowUnrestrictedFs* = 0x2'u32
  CsrAllowUnauthenticatedRoot* = 0x800'u32

  MaxSystemFileBytes = 1 shl 20
    ## Far above any `SystemVersion.plist` or `firmlinks`; a larger file is
    ## refused rather than read.


# ---------------------------------------------------------------------------
# The real system calls
# ---------------------------------------------------------------------------

when defined(macosx):
  const
    F_GETPATH = cint(50)      # sys/fcntl.h
    MAXPATHLEN = 1024         # sys/param.h

  proc csr_check(mask: uint32): cint {.importc: "csr_check", cdecl.}
    ## Private API: exported by libsystem_kernel, declared by XNU only under
    ## `__APPLE_API_PRIVATE`, so the prototype is declared here.

  proc sysctlbyname(name: cstring; oldp: pointer; oldlenp: ptr csize_t;
                    newp: pointer; newlen: csize_t): cint
    {.importc, header: "<sys/sysctl.h>".}

  type
    CStatfs {.importc: "struct statfs", header: "<sys/mount.h>".} = object
      f_flags: uint32
      f_fstypename: array[16, char]

    CAttrList {.importc: "struct attrlist", header: "<sys/attr.h>".} = object
      bitmapcount: uint16
      reserved: uint16
      commonattr: uint32
      volattr: uint32
      dirattr: uint32
      fileattr: uint32
      forkattr: uint32

    VolCapabilitiesBuf {.packed.} = object
      length: uint32
      capabilities: array[4, uint32]
      valid: array[4, uint32]

  var
    MNT_RDONLY {.importc, header: "<sys/mount.h>".}: uint32
    MNT_SNAPSHOT {.importc, header: "<sys/mount.h>".}: uint32
    ATTR_BIT_MAP_COUNT {.importc, header: "<sys/attr.h>".}: uint16
    ATTR_VOL_INFO {.importc, header: "<sys/attr.h>".}: uint32
    ATTR_VOL_CAPABILITIES {.importc, header: "<sys/attr.h>".}: uint32
    VOL_CAPABILITIES_FORMAT {.importc, header: "<sys/attr.h>".}: cint
    VOL_CAP_FMT_SEALED {.importc, header: "<sys/attr.h>".}: uint32

  proc c_statfs(path: cstring; buf: ptr CStatfs): cint
    {.importc: "statfs", header: "<sys/mount.h>".}
  proc c_getattrlist(path: cstring; attrList: ptr CAttrList; buf: pointer;
                     bufSize: csize_t; options: cuint): cint
    {.importc: "getattrlist", header: "<unistd.h>".}

  proc cString(chars: openArray[char]): string =
    for c in chars:
      if c == '\0': break
      result.add(c)

  proc realReadFile(path: string): MacosFileRead {.gcsafe, raises: [].} =
    ## Opens `path`, asks the kernel which file the descriptor names, and
    ## reads it. The name is checked by the caller, which knows what it
    ## asked for.
    let fd = posix.open(path.cstring, O_RDONLY or O_CLOEXEC)
    if fd < 0:
      return MacosFileRead(reason: "open failed (errno " & $errno & ")")
    defer: discard posix.close(fd)
    var name: array[MAXPATHLEN, char]
    if fcntl(fd, F_GETPATH, addr name[0]) != 0:
      return MacosFileRead(reason: "fcntl(F_GETPATH) failed (errno " &
        $errno & ")")
    result.openedPath = cString(name)
    var buf: array[16384, char]
    while true:
      let n = posix.read(fd, addr buf[0], buf.len)
      if n < 0:
        if errno == EINTR: continue
        return MacosFileRead(openedPath: result.openedPath,
          reason: "read failed (errno " & $errno & ")")
      if n == 0: break
      if result.content.len + n > MaxSystemFileBytes:
        return MacosFileRead(openedPath: result.openedPath,
          reason: "larger than " & $MaxSystemFileBytes & " bytes")
      let start = result.content.len
      result.content.setLen(start + n)
      copyMem(addr result.content[start], addr buf[0], n)
    result.ok = true

  proc realSysctlInt(name: string): MacosSysctl {.gcsafe, raises: [].} =
    ## Integer sysctls are `int` (4 bytes) or `int64`; `oldlen` says which.
    var value: int64 = 0
    var size = csize_t(sizeof(value))
    if sysctlbyname(name.cstring, addr value, addr size, nil, 0) != 0:
      return MacosSysctl(error: errno)
    case size
    of 4: result.intValue = int64(cast[ptr int32](addr value)[])
    of 8: result.intValue = value
    else: return MacosSysctl(error: EINVAL)
    result.ok = true

  proc realSysctlText(name: string): MacosSysctl {.gcsafe, raises: [].} =
    var buf: array[256, char]
    var size = csize_t(buf.len)
    if sysctlbyname(name.cstring, addr buf[0], addr size, nil, 0) != 0:
      return MacosSysctl(error: errno)
    result.textValue = cString(buf.toOpenArray(0, int(size) - 1))
    result.ok = true

  proc realCsrCheck(mask: uint32): MacosCsrCheck {.gcsafe, raises: [].} =
    errno = 0
    result.rc = csr_check(mask)
    if result.rc != 0: result.error = errno

  proc realRootMount(): MacosRootMount {.gcsafe, raises: [].} =
    var s: CStatfs
    if c_statfs("/", addr s) != 0:
      return MacosRootMount(error: errno)
    MacosRootMount(ok: true, fsType: cString(s.f_fstypename),
      readOnly: (s.f_flags and MNT_RDONLY) != 0,
      snapshot: (s.f_flags and MNT_SNAPSHOT) != 0)

  proc realRootSealedCapability(): MacosSealedCapability
      {.gcsafe, raises: [].} =
    var request = CAttrList(bitmapcount: ATTR_BIT_MAP_COUNT,
      volattr: ATTR_VOL_INFO or ATTR_VOL_CAPABILITIES)
    var buf: VolCapabilitiesBuf
    if c_getattrlist("/", addr request, addr buf, csize_t(sizeof(buf)), 0) != 0:
      return MacosSealedCapability(error: errno)
    if int(buf.length) != sizeof(buf):
      return MacosSealedCapability(error: EINVAL)
    let i = int(VOL_CAPABILITIES_FORMAT)
    MacosSealedCapability(ok: true,
      valid: (buf.valid[i] and VOL_CAP_FMT_SEALED) != 0,
      sealed: (buf.capabilities[i] and VOL_CAP_FMT_SEALED) != 0)

  proc c_readlink(path: cstring; buf: cstring; size: csize_t): int
    {.importc: "readlink", header: "<unistd.h>".}

  const MaxLinkHops = 32  # the kernel's MAXSYMLINKS

  proc realResolvePath*(path: string): MacosResolution {.gcsafe, raises: [].} =
    ## Resolves `path` one component at a time with `lstat` and `readlink`,
    ## as the kernel's lookup does, recording every link crossed: `..`
    ## steps up from where the walk has got to, so after a link it is the
    ## target's parent. Not `realpath`: that hides the links in between, and
    ## collapses `..` lexically across a directory that does not exist,
    ## where `open` fails; here `..` after a missing component is refused.
    ## A dangling link is followed to its target (the sealed volume is full
    ## of them: a framework's binary exists only in the dyld shared cache).
    ## Once a component does not exist, the rest is appended as spelled.
    if path.len == 0 or path[0] != '/': return
    var pending = path.split('/')
    var cur = ""                     # resolved so far; "" is `/`
    var hops = 0
    var i = 0
    while i < pending.len:
      let c = pending[i]
      inc i
      if c.len == 0 or c == ".": continue
      if c == "..":                  # only from a link target
        let cut = cur.rfind('/')
        cur = if cut <= 0: "" else: cur[0 ..< cut]
        continue
      let candidate = cur & "/" & c
      var st: Stat
      if lstat(candidate.cstring, st) != 0:
        if errno notin [ENOENT, ENOTDIR]: return
        # Absent: nothing further exists to resolve.
        cur = candidate
        for rest in pending[i .. ^1]:
          if rest.len == 0 or rest == ".": continue
          if rest == "..": return
          cur.add('/')
          cur.add(rest)
        break
      if not S_ISLNK(st.st_mode):
        cur = candidate
        continue
      inc hops
      if hops > MaxLinkHops: return
      result.links.add(candidate)
      var target: array[MAXPATHLEN, char]
      let n = c_readlink(candidate.cstring, cast[cstring](addr target[0]),
        csize_t(target.len))
      if n <= 0 or n >= target.len: return
      let text = cString(target.toOpenArray(0, n - 1))
      if text[0] == '/': cur = ""
      pending = text.split('/') & pending[i .. ^1]
      i = 0
    result.resolved = if cur.len == 0: "/" else: cur
    result.ok = true

proc unavailable(path: string): MacosFileRead {.gcsafe, raises: [].} =
  MacosFileRead(reason: "not macOS")

proc realMacosSystemProbe*(): MacosSystemProbe =
  ## The probe that performs the real system calls. On another platform
  ## every call fails, so the identity is never complete there.
  when defined(macosx):
    MacosSystemProbe(readFile: realReadFile, sysctlInt: realSysctlInt,
      sysctlText: realSysctlText, csrCheck: realCsrCheck,
      rootMount: realRootMount,
      rootSealedCapability: realRootSealedCapability)
  else:
    MacosSystemProbe(readFile: unavailable,
      sysctlInt: proc(name: string): MacosSysctl {.gcsafe, raises: [].} =
        MacosSysctl(error: 78),
      sysctlText: proc(name: string): MacosSysctl {.gcsafe, raises: [].} =
        MacosSysctl(error: 78),
      csrCheck: proc(mask: uint32): MacosCsrCheck {.gcsafe, raises: [].} =
        MacosCsrCheck(rc: -1, error: 78),
      rootMount: proc(): MacosRootMount {.gcsafe, raises: [].} =
        MacosRootMount(error: 78),
      rootSealedCapability: proc(): MacosSealedCapability
          {.gcsafe, raises: [].} = MacosSealedCapability(error: 78))

# ---------------------------------------------------------------------------
# Parsing
# ---------------------------------------------------------------------------

const EPERMValue = cint(1)  # sys/errno.h, the same on every Apple platform
const ENOENTValue = cint(2)

proc plistString*(content, key: string): tuple[ok: bool; value, reason: string] =
  ## The `<string>` value of a top-level `key` in an XML property list.
  ## Deliberately narrow: `SystemVersion.plist` is a flat dictionary of
  ## strings, so anything else (a binary plist, a repeated key, a value with
  ## markup or an entity in it) is refused rather than interpreted.
  ## Format: https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/PropertyLists/AboutPropertyLists/AboutPropertyLists.html
  if not content.startsWith("<?xml"):
    return (false, "", "not an XML property list")
  let marker = "<key>" & key & "</key>"
  let at = content.find(marker)
  if at < 0:
    return (false, "", "no " & key & " key")
  if content.find(marker, at + marker.len) >= 0:
    return (false, "", key & " appears more than once")
  var i = at + marker.len
  while i < content.len and content[i] in Whitespace: inc i
  const open = "<string>"
  const close = "</string>"
  if not content.continuesWith(open, i):
    return (false, "", key & " is not a string")
  let start = i + open.len
  let stop = content.find(close, start)
  if stop < 0:
    return (false, "", key & " has no closing </string>")
  let value = content[start ..< stop]
  if value.len == 0 or value.contains({'<', '>', '&'}) or
      value.contains(Whitespace):
    return (false, "", key & " has an unexpected value")
  (true, value, "")

proc foldedComponents(path: string): tuple[ok: bool; parts: seq[string]] =
  ## The components of an absolute path, ASCII-lowercased, because the
  ## system volume is case-insensitive by default. A path with a byte outside
  ## printable ASCII is refused: APFS folds and normalises Unicode, so such a
  ## path could name a firmlinked directory without matching its spelling.
  if path.len == 0 or path[0] != '/': return (false, @[])
  for c in path:
    if c < ' ' or c > '~': return (false, @[])
  for part in path.split('/'):
    if part.len == 0 or part == ".": continue
    if part == "..": return (false, @[])
    result.parts.add(part.toLowerAscii())
  result.ok = true

proc firmlinkPaths*(content: string): tuple[ok: bool; paths: seq[string];
                                           reason: string] =
  ## The firmlinked paths in `/usr/share/firmlinks`: one per line, an
  ## absolute path, a tab, and its location on the data volume. A line of
  ## any other shape is refused rather than skipped, so a format change can
  ## never silently cover a path the file meant to exclude.
  for raw in content.splitLines():
    if raw.len == 0: continue
    let tab = raw.find('\t')
    if tab <= 1 or raw[0] != '/':
      return (false, @[], "unexpected line: " & raw)
    let path = raw[0 ..< tab]
    if not foldedComponents(path).ok:
      return (false, @[], "unexpected path: " & path)
    result.paths.add(path)
  if result.paths.len == 0:
    return (false, @[], "no firmlinks listed")
  result.ok = true

# ---------------------------------------------------------------------------
# The identity
# ---------------------------------------------------------------------------

proc errnoText(e: cint): string =
  "errno " & $e

proc readPlistBuild(probe: MacosSystemProbe; path: string;
                    key: string): tuple[ok: bool; value, reason: string]
                    {.gcsafe, raises: [].} =
  ## `key` from the plist at `path`, provided the descriptor read is the
  ## file named: in compatibility mode libsystem's `open` substitutes
  ## `SystemVersionCompat.plist` without failing.
  let read = probe.readFile(path)
  if not read.ok:
    return (false, "", path & ": " & read.reason)
  if read.openedPath != path:
    return (false, "", path & " was opened as " & read.openedPath)
  let parsed = plistString(read.content, key)
  if not parsed.ok:
    return (false, "", path & ": " & parsed.reason)
  (true, parsed.value, "")

proc csrEnforced(probe: MacosSystemProbe; mask: uint32): tuple[ok: bool;
                 reason: string] {.gcsafe, raises: [].} =
  ## Only a refusal with `EPERM` means the configuration forbids `mask`;
  ## 0 means it allows it, and any other error says nothing either way.
  let r = probe.csrCheck(mask)
  var hex = toHex(mask).toLowerAscii()
  hex.removePrefix('0')
  let call = "csr_check(0x" & hex & ")"
  if r.rc == 0:
    return (false, call & " returned 0: the configuration allows it")
  if r.error != EPERMValue:
    return (false, call & " failed with " & errnoText(r.error) &
      ", not EPERM")
  (true, "")

proc macosSealCheck*(probe: MacosSystemProbe): tuple[ok: bool; reason: string]
                    {.gcsafe, raises: [].} =
  ## The intact-seal check: authenticated root enforced, the root a
  ## read-only APFS snapshot, and the root volume reporting itself sealed.
  ## One system call each; no root privileges needed.
  let csr = probe.csrEnforced(CsrAllowUnauthenticatedRoot)
  if not csr.ok: return csr
  let m = probe.rootMount()
  if not m.ok:
    return (false, "statfs(\"/\") failed with " & errnoText(m.error))
  if m.fsType != "apfs":
    return (false, "statfs(\"/\") reports " & m.fsType & ", not apfs")
  if not m.readOnly:
    return (false, "statfs(\"/\") reports a writable root")
  if not m.snapshot:
    return (false, "statfs(\"/\") reports a root that is not a snapshot")
  let c = probe.rootSealedCapability()
  if not c.ok:
    return (false, "getattrlist(\"/\") failed with " & errnoText(c.error))
  if not c.valid:
    return (false, "getattrlist(\"/\") does not report VOL_CAP_FMT_SEALED " &
      "as valid")
  if not c.sealed:
    return (false, "getattrlist(\"/\") reports the root as not sealed")
  (true, "")

proc nativeArchitecture(probe: MacosSystemProbe): tuple[ok: bool;
                        value, reason: string] {.gcsafe, raises: [].} =
  ## `hw.optional.arm64` exists only on an arm64 kernel and reads 1 there,
  ## also in a process Rosetta 2 translates; `uname -m`, `hw.machine` and
  ## `HOSTTYPE` all read `x86_64` in such a process, so none is used.
  let arm = probe.sysctlInt("hw.optional.arm64")
  var arch: string
  if arm.ok and arm.intValue == 1:
    arch = MacArchArm64
  elif arm.ok:
    return (false, "", "hw.optional.arm64 reads " & $arm.intValue)
  elif arm.error == ENOENTValue:
    arch = MacArchX86_64
  else:
    return (false, "", "hw.optional.arm64 failed with " & errnoText(arm.error))
  # A translated process runs on Apple silicon, so it must have seen arm64.
  let translated = probe.sysctlInt("sysctl.proc_translated")
  if translated.ok:
    if translated.intValue == 1 and arch != MacArchArm64:
      return (false, "", "sysctl.proc_translated is 1 but hw.optional.arm64 " &
        "does not exist")
  elif translated.error != ENOENTValue:
    return (false, "", "sysctl.proc_translated failed with " &
      errnoText(translated.error))
  (true, arch, "")

proc majorVersion(productVersion: string): int =
  try: parseInt(productVersion.split('.')[0])
  except ValueError: -1

proc readMacosSystemIdentity*(probe: MacosSystemProbe): HostSystemIdentity
                             {.gcsafe, raises: [].} =
  ## The identity from `probe`'s answers. The covered and excluded prefixes
  ## come first, from `/usr/share/firmlinks`, so that a sealed read is
  ## classified even when a field is missing and the record's diagnostic
  ## names the field, not the path. Then the fields, in `MacosFieldOrder`;
  ## the first that cannot be read is `missingField`, and none after it is
  ## read.
  result = HostSystemIdentity(platform: hspMacos)

  let links = probe.readFile(FirmlinksFile)
  if not links.ok or links.openedPath != FirmlinksFile:
    result.missingField = MacFirmlinksCheck
    result.missingReason = if links.ok: FirmlinksFile & " was opened as " &
      links.openedPath else: FirmlinksFile & ": " & links.reason
    return
  let parsed = firmlinkPaths(links.content)
  if not parsed.ok:
    result.missingField = MacFirmlinksCheck
    result.missingReason = FirmlinksFile & ": " & parsed.reason
    return

  template missing(field, why: string) =
    result.missingField = field
    result.missingReason = why
    return

  let build = probe.readPlistBuild(SealedSystemVersionPlist,
    "ProductBuildVersion")
  # The prefixes are set before any field can be found missing.
  result.coveredPrefixes = @SealedVolumeRoots
  result.excludedPrefixes = parsed.paths & @[SystemVolumesMount,
    SystemCryptexesDir]
  if not build.ok: missing(MacProductBuildVersion, build.reason)
  result.fields.add((MacProductBuildVersion, build.value))

  let version = probe.readPlistBuild(SealedSystemVersionPlist, "ProductVersion")
  if not version.ok:
    # ProductVersion decides whether there is an OS cryptex to read.
    missing(MacOsCryptexProductBuildVersion, "ProductVersion, which decides " &
      "it, cannot be read: " & version.reason)
  let major = majorVersion(version.value)
  if major < 11:
    # Before the signed system volume there is nothing to bind.
    missing(MacSealed, "ProductVersion " & version.value & " is before 11")
  if major < 13:
    result.fields.add((MacOsCryptexProductBuildVersion, MacNoCryptex))
  else:
    result.coveredPrefixes.add(OsCryptexRoot)
    result.coveredPrefixes.add(OsCryptexAlias)
    let cryptex = probe.readPlistBuild(OsCryptexSystemVersionPlist,
      "ProductBuildVersion")
    if not cryptex.ok: missing(MacOsCryptexProductBuildVersion, cryptex.reason)
    result.fields.add((MacOsCryptexProductBuildVersion, cryptex.value))

  let osversion = probe.sysctlText("kern.osversion")
  if not osversion.ok:
    missing(MacKernOsVersion, "kern.osversion failed with " &
      errnoText(osversion.error))
  if osversion.textValue.len == 0:
    missing(MacKernOsVersion, "kern.osversion is empty")
  result.fields.add((MacKernOsVersion, osversion.textValue))

  let arch = probe.nativeArchitecture()
  if not arch.ok: missing(MacArchitecture, arch.reason)
  result.fields.add((MacArchitecture, arch.value))

  let seal = probe.macosSealCheck()
  if not seal.ok: missing(MacSealed, seal.reason)
  result.fields.add((MacSealed, "1"))

  let sip = probe.csrEnforced(CsrAllowUnrestrictedFs)
  if not sip.ok: missing(MacSipFs, sip.reason)
  result.fields.add((MacSipFs, "1"))

proc readMacosSystemIdentity*(): HostSystemIdentity {.gcsafe, raises: [].} =
  ## The identity of this host.
  readMacosSystemIdentity(realMacosSystemProbe())

# ---------------------------------------------------------------------------
# The classifier
# ---------------------------------------------------------------------------

proc isPrefixOf(prefix, path: seq[string]): bool =
  if prefix.len > path.len: return false
  for i, part in prefix:
    if path[i] != part: return false
  true

proc coveredByPrefixes*(identity: HostSystemIdentity; resolved: string): bool
                       {.gcsafe, raises: [].} =
  ## Whether the already-resolved `resolved` lies under a covered prefix of
  ## `identity`, by the longest matching prefix: an excluded prefix that is
  ## at least as long as the longest covered one wins. So a firmlink beneath
  ## `/usr` is excluded, and the OS cryptex beneath the excluded
  ## `/System/Volumes` is covered.
  let path = foldedComponents(resolved)
  if not path.ok: return false
  var covered = -1
  var excluded = -1
  for p in identity.coveredPrefixes:
    let c = foldedComponents(p)
    if c.ok and c.parts.isPrefixOf(path.parts): covered = max(covered, c.parts.len)
  for p in identity.excludedPrefixes:
    let c = foldedComponents(p)
    if c.ok and c.parts.isPrefixOf(path.parts): excluded = max(excluded, c.parts.len)
  covered >= 0 and covered > excluded

proc macosSystemPathCoveredWith*(identity: HostSystemIdentity; path: string;
                                 resolve: MacosPathResolver): bool
                                {.gcsafe, raises: [].} =
  ## Whether a read of `path` is covered by `identity`. All three must be
  ## covered: the path as spelled, where it resolves, and the location of
  ## every symbolic link crossed. Where it resolves, because the sealed
  ## volume holds links that leave it (into the App cryptex, `/Library/Apple`,
  ## `/private/var`); as spelled and every link, because a link on the data
  ## volume (`/var/select/sh` -> `/bin/bash`) can change, and the record
  ## would then hold no evidence of it. Fails closed: a path that cannot be
  ## resolved is not covered.
  ##
  ## This answers for an identity that is not complete too, so that a
  ## record's diagnostic names the missing field rather than the path. A
  ## covered read may be left out of a record only when the identity
  ## `isComplete`; the caller checks that.
  if identity.platform != hspMacos or identity.coveredPrefixes.len == 0:
    return false
  if not identity.coveredByPrefixes(path): return false
  let r = resolve(path)
  if not r.ok: return false
  for link in r.links:
    if not identity.coveredByPrefixes(link): return false
  identity.coveredByPrefixes(r.resolved)

when defined(macosx):
  proc macosSystemPathCovered*(identity: HostSystemIdentity; path: string): bool
                              {.gcsafe, raises: [].} =
    ## The `HostSystemPathClassifier` for macOS, passed beside
    ## `readMacosSystemIdentity` by the caller that binds the identity.
    macosSystemPathCoveredWith(identity, path, realResolvePath)
else:
  proc macosSystemPathCovered*(identity: HostSystemIdentity; path: string): bool
                              {.gcsafe, raises: [].} =
    ## Covers nothing off macOS: no path there is on a sealed volume.
    false
