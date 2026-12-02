## The macOS host system identity reader and the sealed-path classifier.
##
## A read on the sealed system volume or in the OS cryptex is left out of a
## portable record because the record binds the OS build instead. These
## cases check the two halves that make that sound: the reader binds every
## field that changes those bytes and refuses whenever a field or the seal
## cannot be established, and the classifier covers exactly the sealed
## volume and the OS cryptex, judged where a path resolves.
##
## Two kinds of case:
## * SEAM cases drive `readMacosSystemIdentity` through a `MacosSystemProbe`
##   whose answers the case sets, starting from a sealed macOS 26 host and
##   moving one answer at a time. This is the only way to reach a failed
##   seal, an RSR-moved cryptex build, an Intel kernel or compatibility mode
##   on a host that has none of them. The probe stands in for the system
##   calls and nothing else: the parsing, the field order, the seal rule and
##   the classification are the production code.
## * HOST cases run the real reader and classifier on this Mac. Their
##   expected values come from the host, by programs the reader itself is
##   forbidden to start (`plutil`, `sysctl`, `sw_vers`, `csrutil`,
##   `diskutil`, `df`), never from the identity code.
##
## The weak-fingerprint binding and the record-level cases are in
## `t_macos_system_reads_bound_by_os_build_identity`.

import std/[os, osproc, sequtils, strutils, unittest]
import repro_local_store/host_system_identity
import repro_local_store/host_system_identity_macos

const
  goodBuild = "25F80"
  goodVersion = "26.5.1"
  goodFirmlinks = "/Applications\tApplications\n/Library\tLibrary\n" &
    "/System/Library/Caches\tSystem/Library/Caches\n/Users\tUsers\n" &
    "/private\tprivate\n/usr/local\tusr/local\n" &
    "/usr/libexec/cups\tusr/libexec/cups\n"

proc plist(build, version: string): string =
  "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\">\n" &
    "<dict>\n\t<key>ProductBuildVersion</key>\n\t<string>" & build &
    "</string>\n\t<key>ProductVersion</key>\n\t<string>" & version &
    "</string>\n</dict>\n</plist>\n"

type
  HostAnswers = ref object
    ## What the seam host answers. Each case changes one of these.
    files: seq[(string, MacosFileRead)]
    sysctls: seq[(string, MacosSysctl)]
    csr: seq[(uint32, MacosCsrCheck)]
    mount: MacosRootMount
    capability: MacosSealedCapability

proc fileOk(path, content: string): MacosFileRead =
  MacosFileRead(ok: true, content: content, openedPath: path)

proc sealedHost(): HostAnswers =
  ## A sealed Apple-silicon macOS 26 host with SIP on.
  HostAnswers(
    files: @[
      (SealedSystemVersionPlist, fileOk(SealedSystemVersionPlist,
        plist(goodBuild, goodVersion))),
      (OsCryptexSystemVersionPlist, fileOk(OsCryptexSystemVersionPlist,
        plist(goodBuild, goodVersion))),
      (FirmlinksFile, fileOk(FirmlinksFile, goodFirmlinks))],
    sysctls: @[
      ("kern.osversion", MacosSysctl(ok: true, textValue: goodBuild)),
      ("hw.optional.arm64", MacosSysctl(ok: true, intValue: 1)),
      ("sysctl.proc_translated", MacosSysctl(ok: true, intValue: 0))],
    csr: @[(CsrAllowUnauthenticatedRoot, MacosCsrCheck(rc: -1, error: 1)),
           (CsrAllowUnrestrictedFs, MacosCsrCheck(rc: -1, error: 1))],
    mount: MacosRootMount(ok: true, fsType: "apfs", readOnly: true,
      snapshot: true),
    capability: MacosSealedCapability(ok: true, valid: true, sealed: true))

proc setFile(h: HostAnswers; path: string; read: MacosFileRead) =
  for entry in h.files.mitems:
    if entry[0] == path:
      entry[1] = read
      return
  h.files.add((path, read))

proc setSysctl(h: HostAnswers; name: string; value: MacosSysctl) =
  for entry in h.sysctls.mitems:
    if entry[0] == name:
      entry[1] = value
      return
  h.sysctls.add((name, value))

proc setCsr(h: HostAnswers; mask: uint32; value: MacosCsrCheck) =
  for entry in h.csr.mitems:
    if entry[0] == mask:
      entry[1] = value

proc probe(h: HostAnswers): MacosSystemProbe =
  MacosSystemProbe(
    readFile: proc(path: string): MacosFileRead {.gcsafe, raises: [].} =
      for (p, r) in h.files:
        if p == path: return r
      MacosFileRead(reason: "open failed (errno 2)"),
    sysctlInt: proc(name: string): MacosSysctl {.gcsafe, raises: [].} =
      for (n, v) in h.sysctls:
        if n == name: return v
      MacosSysctl(error: 2),
    sysctlText: proc(name: string): MacosSysctl {.gcsafe, raises: [].} =
      for (n, v) in h.sysctls:
        if n == name: return v
      MacosSysctl(error: 2),
    csrCheck: proc(mask: uint32): MacosCsrCheck {.gcsafe, raises: [].} =
      for (m, v) in h.csr:
        if m == mask: return v
      MacosCsrCheck(rc: -1, error: 22),
    rootMount: proc(): MacosRootMount {.gcsafe, raises: [].} = h.mount,
    rootSealedCapability: proc(): MacosSealedCapability
        {.gcsafe, raises: [].} = h.capability)

proc read(h: HostAnswers): HostSystemIdentity =
  readMacosSystemIdentity(h.probe())

proc field(identity: HostSystemIdentity; name: string): string =
  for (n, v) in identity.fields:
    if n == name: return v
  "<absent>"

const CompatChildVar = "REPRO_T_COMPAT_CHILD_EXPECTS"

when defined(macosx):
  # Started by the compatibility case with SYSTEM_VERSION_COMPAT=1: read the
  # identity in this fresh process, say what happened, and exit.
  if existsEnv(CompatChildVar):
    let identity = readMacosSystemIdentity()
    let build = identity.field(MacProductBuildVersion)
    if identity.missingField == MacProductBuildVersion and
        "SystemVersionCompat" in identity.missingReason:
      echo "compat-redirected"
    elif build == getEnv(CompatChildVar):
      echo "compat-not-redirected"
    else:
      echo "compat-BAD: ", build, " / ", identity.diagnostic()
    quit(0)

proc identityResolver(path: string): MacosResolution {.gcsafe, raises: [].} =
  ## Resolves nothing: the seam paths name no symbolic link.
  MacosResolution(ok: true, resolved: path)

proc covered(identity: HostSystemIdentity; path: string): bool =
  macosSystemPathCoveredWith(identity, path, identityResolver)

proc expectMissing(h: HostAnswers; field: string; reasonPart = "") =
  let identity = h.read()
  check not identity.isComplete()
  check identity.missingField == field
  if reasonPart.len > 0:
    check reasonPart in identity.missingReason
  check field in identity.diagnostic()

suite "macOS identity reader, through the probe seam":
  test "a sealed macOS 26 host yields every field, in order":
    let identity = sealedHost().read()
    check identity.isComplete()
    check identity.diagnostic() == ""
    check identity.fields.mapIt(it[0]) == @MacosFieldOrder
    check identity.field(MacProductBuildVersion) == goodBuild
    check identity.field(MacOsCryptexProductBuildVersion) == goodBuild
    check identity.field(MacKernOsVersion) == goodBuild
    check identity.field(MacArchitecture) == MacArchArm64
    check identity.field(MacSealed) == "1"
    check identity.field(MacSipFs) == "1"

  test "each field moves the canonical binding on its own":
    let base = sealedHost().read().canonicalText()
    var seen = @[base]
    proc moved(h: HostAnswers) =
      let identity = h.read()
      check identity.isComplete()
      let text = identity.canonicalText()
      check text notin seen
      seen.add(text)
    block: # a different sealed build
      let h = sealedHost()
      h.setFile(SealedSystemVersionPlist, fileOk(SealedSystemVersionPlist,
        plist("25F84", goodVersion)))
      moved(h)
    block: # a Rapid Security Response: only the OS cryptex's build moves
      let h = sealedHost()
      h.setFile(OsCryptexSystemVersionPlist, fileOk(
        OsCryptexSystemVersionPlist, plist("25F80a", goodVersion)))
      moved(h)
    block: # kern.osversion alone
      let h = sealedHost()
      h.setSysctl("kern.osversion", MacosSysctl(ok: true, textValue: "25F81"))
      moved(h)
    block: # the architecture: an Intel kernel has no hw.optional.arm64
      let h = sealedHost()
      h.setSysctl("hw.optional.arm64", MacosSysctl(error: 2))
      let identity = h.read()
      check identity.field(MacArchitecture) == MacArchX86_64
      moved(h)

  test "macOS 11 and 12 have no OS cryptex, decided by the version":
    for version in ["11.7.10", "12.7.6"]:
      let h = sealedHost()
      h.setFile(SealedSystemVersionPlist, fileOk(SealedSystemVersionPlist,
        plist("21H1320", version)))
      # The cryptex plist is answered, and must not be consulted.
      let identity = h.read()
      check identity.isComplete()
      check identity.field(MacOsCryptexProductBuildVersion) == MacNoCryptex
      check not identity.covered(OsCryptexRoot & "/usr/lib/libobjc.A.dylib")
      check identity.covered("/usr/lib/dyld")

  test "before macOS 11 there is no seal to bind":
    let h = sealedHost()
    h.setFile(SealedSystemVersionPlist, fileOk(SealedSystemVersionPlist,
      plist("19H2026", "10.15.7")))
    h.expectMissing(MacSealed, "before 11")

  test "a missing field makes the identity incomplete, naming it":
    block:
      let h = sealedHost()
      h.setFile(SealedSystemVersionPlist, MacosFileRead(
        reason: "open failed (errno 2)"))
      h.expectMissing(MacProductBuildVersion)
    block: # macOS 13+: an absent cryptex plist is missing, never `none`
      let h = sealedHost()
      h.setFile(OsCryptexSystemVersionPlist, MacosFileRead(
        reason: "open failed (errno 2)"))
      h.expectMissing(MacOsCryptexProductBuildVersion)
    block:
      let h = sealedHost()
      h.setSysctl("kern.osversion", MacosSysctl(error: 1))
      h.expectMissing(MacKernOsVersion)
    block:
      let h = sealedHost()
      h.setSysctl("kern.osversion", MacosSysctl(ok: true, textValue: ""))
      h.expectMissing(MacKernOsVersion)
    block: # a plist that is not the flat XML dictionary expected
      let h = sealedHost()
      h.setFile(SealedSystemVersionPlist, fileOk(SealedSystemVersionPlist,
        "bplist00..."))
      h.expectMissing(MacProductBuildVersion, "not an XML")
    block:
      let h = sealedHost()
      h.setFile(SealedSystemVersionPlist, fileOk(SealedSystemVersionPlist,
        plist(goodBuild, goodVersion) & "<key>ProductBuildVersion</key>"))
      h.expectMissing(MacProductBuildVersion, "more than once")

  test "a plist read redirected by compatibility mode is a missing field":
    # libsystem's `open` substitutes SystemVersionCompat.plist under
    # SYSTEM_VERSION_COMPAT=1 or for a binary built against an old SDK.
    let compat = "/System/Library/CoreServices/SystemVersionCompat.plist"
    let h = sealedHost()
    h.setFile(SealedSystemVersionPlist, MacosFileRead(ok: true,
      content: plist(goodBuild, "10.16"), openedPath: compat))
    h.expectMissing(MacProductBuildVersion, compat)
    let c = sealedHost()
    c.setFile(OsCryptexSystemVersionPlist, MacosFileRead(ok: true,
      content: plist(goodBuild, "10.16"),
      openedPath: OsCryptexRoot &
        "/System/Library/CoreServices/SystemVersionCompat.plist"))
    c.expectMissing(MacOsCryptexProductBuildVersion, "SystemVersionCompat")

  test "a failed seal check makes the identity incomplete, naming sealed":
    block: # authenticated root allowed to be off
      let h = sealedHost()
      h.setCsr(CsrAllowUnauthenticatedRoot, MacosCsrCheck(rc: 0))
      h.expectMissing(MacSealed, "returned 0")
    block: # an error other than EPERM is not "enforced"
      for e in [cint 22, cint 78, cint 0]:
        let h = sealedHost()
        h.setCsr(CsrAllowUnauthenticatedRoot, MacosCsrCheck(rc: -1, error: e))
        h.expectMissing(MacSealed, "not EPERM")
    block:
      let h = sealedHost()
      h.mount.readOnly = false
      h.expectMissing(MacSealed, "writable")
    block:
      let h = sealedHost()
      h.mount.snapshot = false
      h.expectMissing(MacSealed, "not a snapshot")
    block:
      let h = sealedHost()
      h.mount.fsType = "hfs"
      h.expectMissing(MacSealed, "not apfs")
    block:
      let h = sealedHost()
      h.mount = MacosRootMount(error: 5)
      h.expectMissing(MacSealed, "statfs")
    block:
      let h = sealedHost()
      h.capability.valid = false
      h.expectMissing(MacSealed, "valid")
    block:
      let h = sealedHost()
      h.capability.sealed = false
      h.expectMissing(MacSealed, "not sealed")
    block:
      let h = sealedHost()
      h.capability = MacosSealedCapability(error: 22)
      h.expectMissing(MacSealed, "getattrlist")

  test "SIP filesystem protection off, or unknown, is a failed sip-fs":
    let h = sealedHost()
    h.setCsr(CsrAllowUnrestrictedFs, MacosCsrCheck(rc: 0))
    h.expectMissing(MacSipFs, "csr_check(0x2) returned 0")
    let e = sealedHost()
    e.setCsr(CsrAllowUnrestrictedFs, MacosCsrCheck(rc: -1, error: 22))
    e.expectMissing(MacSipFs, "not EPERM")

  test "the architecture is missing on any failure but ENOENT":
    block:
      let h = sealedHost()
      h.setSysctl("hw.optional.arm64", MacosSysctl(error: 1))
      h.expectMissing(MacArchitecture)
    block:
      let h = sealedHost()
      h.setSysctl("hw.optional.arm64", MacosSysctl(ok: true, intValue: 0))
      h.expectMissing(MacArchitecture)
    block: # translated, yet no arm64: contradictory
      let h = sealedHost()
      h.setSysctl("hw.optional.arm64", MacosSysctl(error: 2))
      h.setSysctl("sysctl.proc_translated", MacosSysctl(ok: true, intValue: 1))
      h.expectMissing(MacArchitecture, "proc_translated")
    block: # translated by Rosetta 2 on Apple silicon: still arm64
      let h = sealedHost()
      h.setSysctl("sysctl.proc_translated", MacosSysctl(ok: true, intValue: 1))
      let identity = h.read()
      check identity.isComplete()
      check identity.field(MacArchitecture) == MacArchArm64

  test "without the firmlinks file nothing is covered":
    let h = sealedHost()
    h.setFile(FirmlinksFile, MacosFileRead(reason: "open failed (errno 2)"))
    let identity = h.read()
    check identity.missingField == MacFirmlinksCheck
    check not identity.covered("/usr/lib/dyld")
    let bad = sealedHost()
    bad.setFile(FirmlinksFile, fileOk(FirmlinksFile, "/usr/local usr/local\n"))
    check bad.read().missingField == MacFirmlinksCheck

suite "the sealed-path classifier, through the seam":
  let identity = sealedHost().read()

  test "the sealed volume and the OS cryptex are covered":
    for path in ["/usr/lib/dyld", "/usr/lib/libSystem.B.dylib", "/bin/sh",
                 "/sbin/mount", "/System/Library/CoreServices/SystemVersion.plist",
                 "/System/Library/Frameworks/Foundation.framework/Foundation",
                 OsCryptexRoot & "/System/Library/dyld/dyld_shared_cache_arm64e",
                 OsCryptexAlias & "/System/Library/dyld/dyld_shared_cache_arm64e",
                 "/usr//lib/./dyld", "/System"]:
      check identity.covered(path)

  test "firmlinks, other volumes, other cryptexes and the rest are not":
    for path in ["/usr/local/bin/tool", "/usr/local", "/Library/Preferences/x",
                 "/System/Library/Caches/com.apple.x", "/usr/libexec/cups/x",
                 "/private/etc/hosts", "/etc/hosts", "/tmp/x", "/var/db/oah/x",
                 "/Users/someone/.zshrc", "/Applications/X.app/x",
                 "/System/Volumes/Data/x", "/System/Volumes/Preboot/x",
                 "/System/Volumes/Preboot/Cryptexes/App/System/x",
                 "/System/Cryptexes/App/System/x",
                 "/System/Cryptexes/ExclaveOS/x", "/System/Cryptexes",
                 "/opt/x", "/nix/store/x", "relative/usr/lib", ""]:
      check not identity.covered(path)

  test "a path is matched case-insensitively and refused when ambiguous":
    # The system volume is case-insensitive: /usr/LOCAL is /usr/local.
    check not identity.covered("/usr/LOCAL/bin/tool")
    check not identity.covered("/SYSTEM/Library/Caches/x")
    check identity.covered("/USR/lib/dyld")
    # Non-ASCII could fold onto a firmlink's spelling; `..` could leave it.
    check not identity.covered("/System/Library/Cache\xC5\xBF/x")
    check not identity.covered("/usr/lib/../local/x")

  test "a firmlink the file adds is excluded, not a hard-coded list":
    let h = sealedHost()
    h.setFile(FirmlinksFile, fileOk(FirmlinksFile,
      goodFirmlinks & "/usr/share/newlink\tusr/share/newlink\n"))
    let added = h.read()
    check added.isComplete()
    check not added.covered("/usr/share/newlink/x")
    check identity.covered("/usr/share/newlink/x")
    # And a firmlink the file drops is covered again.
    let fewer = sealedHost()
    fewer.setFile(FirmlinksFile, fileOk(FirmlinksFile, "/Users\tUsers\n"))
    check fewer.read().covered("/usr/local/x")

  test "a path is classified as spelled, where it resolves, and by its links":
    proc links(path: string): MacosResolution {.gcsafe, raises: [].} =
      # Links as the real system has them, each case's resolution spelled
      # out: where it lands, and where each link crossed sits.
      const x = "/System/Library/PrivateFrameworks/X.framework"
      if path.startsWith(x):
        # A sealed-volume link into the data volume (AirTrafficHost).
        MacosResolution(ok: true, resolved: "/Library/Apple" & path,
          links: @[x])
      elif path.startsWith("/System/Cryptexes/OS"):
        MacosResolution(ok: true, links: @["/System/Cryptexes/OS"],
          resolved: OsCryptexRoot & path["/System/Cryptexes/OS".len .. ^1])
      elif path == "/usr/bin/via-data":
        # Sealed link -> a data-volume link -> back onto the sealed volume.
        MacosResolution(ok: true, resolved: "/usr/bin/real",
          links: @["/usr/bin/via-data", "/Library/hop"])
      else: MacosResolution(ok: true, resolved: path)
    check not macosSystemPathCoveredWith(identity,
      "/System/Library/PrivateFrameworks/X.framework/X", links)
    check macosSystemPathCoveredWith(identity,
      "/System/Cryptexes/OS/System/Library/x", links)
    # The data-volume link in the middle can change, so it is not covered.
    check not macosSystemPathCoveredWith(identity, "/usr/bin/via-data", links)
    proc toSealed(path: string): MacosResolution {.gcsafe, raises: [].} =
      # A data-volume link onto the sealed volume (/var/select/sh).
      MacosResolution(ok: true, resolved: "/bin/bash",
        links: @["/private/var/select/sh"])
    check not macosSystemPathCoveredWith(identity, "/var/select/sh", toSealed)
    proc claimsSealed(path: string): MacosResolution {.gcsafe, raises: [].} =
      # A resolver that reports a sealed target and no links: the spelling
      # alone must still keep a data-volume path uncovered.
      MacosResolution(ok: true, resolved: "/usr/lib/dyld")
    for spelled in ["/Library/x", "/usr/local/lib/dyld", "/private/var/x"]:
      check not macosSystemPathCoveredWith(identity, spelled, claimsSealed)
    proc unresolvable(path: string): MacosResolution {.gcsafe, raises: [].} =
      MacosResolution()
    check not macosSystemPathCoveredWith(identity, "/usr/lib/dyld",
      unresolvable)

  test "a firmlinks line the classifier could not match is refused":
    for line in ["/usr/../usr/local\tusr/local\n",
                 "/usr/loc\xC3\xA0l\tx\n", "/usr/lo\x01cal\tx\n"]:
      let h = sealedHost()
      h.setFile(FirmlinksFile, fileOk(FirmlinksFile, goodFirmlinks & line))
      checkpoint line
      check h.read().missingField == MacFirmlinksCheck

  test "an identity of another platform, or with no prefixes, covers nothing":
    var windows = identity
    windows.platform = hspWindows
    check not windows.covered("/usr/lib/dyld")
    check not HostSystemIdentity(platform: hspMacos).covered("/usr/lib/dyld")

when defined(macosx):
  proc run(cmd: string): string =
    let (output, code) = execCmdEx(cmd)
    doAssert code == 0, cmd & " failed: " & output
    output.strip()

  type CStatfs {.importc: "struct statfs", header: "<sys/mount.h>".} = object
    f_mntonname: array[1024, char]
  proc c_statfs(path: cstring; buf: ptr CStatfs): cint
    {.importc: "statfs", header: "<sys/mount.h>".}

  proc mountPoint(path: string): string =
    ## `statfs(path).f_mntonname`. `df` is no use here: it reports a
    ## firmlinked directory as on `/`.
    var s: CStatfs
    doAssert c_statfs(path.cstring, addr s) == 0, "statfs " & path
    for c in s.f_mntonname:
      if c == '\0': break
      result.add(c)

  suite "macOS identity reader and classifier, on this host":
    let identity = readMacosSystemIdentity()
    let probe = realMacosSystemProbe()
    let sipOn = "enabled" in run("/usr/bin/csrutil status")

    test "the fields agree with plutil, sysctl and sw_vers":
      checkpoint identity.diagnostic()
      check identity.field(MacProductBuildVersion) == run(
        "/usr/bin/plutil -extract ProductBuildVersion raw " &
        SealedSystemVersionPlist)
      # sw_vers reports the OS cryptex's build, which an RSR moves.
      check identity.field(MacOsCryptexProductBuildVersion) ==
        run("/usr/bin/sw_vers -buildVersion")
      check identity.field(MacKernOsVersion) ==
        run("/usr/sbin/sysctl -n kern.osversion")
      let arm = execCmdEx("/usr/sbin/sysctl -n hw.optional.arm64")
      let expectedArch = if arm.exitCode == 0 and arm.output.strip() == "1":
        MacArchArm64 else: MacArchX86_64
      check identity.field(MacArchitecture) == expectedArch
      echo "  kern.osversion equals the cryptex build: ",
        identity.field(MacKernOsVersion) ==
          identity.field(MacOsCryptexProductBuildVersion)

    test "the seal check agrees with csrutil and diskutil":
      let authRoot = "enabled" in run(
        "/usr/bin/csrutil authenticated-root status")
      # The booted snapshot's own container entry carries the line.
      let apfs = run("/usr/sbin/diskutil apfs list")
      let root = run("/sbin/mount").splitLines().filterIt(
        " on / (" in it)[0].splitWhitespace()[0].replace("/dev/", "")
      var snapshotSealed = false
      var inRoot = false
      for line in apfs.splitLines():
        if "Snapshot Disk:" in line or "APFS Volume Disk" in line:
          inRoot = line.strip().endsWith(" " & root) or
            line.strip().endsWith(root)
        if inRoot and "Snapshot Sealed:" in line:
          snapshotSealed = "Yes" in line
      let seal = probe.macosSealCheck()
      checkpoint seal.reason
      check seal.ok == (authRoot and snapshotSealed)
      check probe.rootMount().snapshot
      check seal.ok
      if sipOn:
        check identity.isComplete()
      else:
        check identity.missingField == MacSipFs

    test "every sealed prefix is on the root snapshot, every firmlink is not":
      for prefix in identity.coveredPrefixes:
        if prefix in [OsCryptexRoot, OsCryptexAlias]: continue
        check mountPoint(prefix) == "/"
      let links = firmlinkPaths(readFile(FirmlinksFile))
      check links.ok
      for link in links.paths:
        if dirExists(link) or fileExists(link):
          checkpoint link
          check mountPoint(link) != "/"
          check not identity.macosSystemPathCovered(link & "/x")
      check mountPoint(OsCryptexRoot) == "/System/Volumes/Preboot"

    test "real paths are classified where they resolve":
      check identity.macosSystemPathCovered("/usr/lib/dyld")
      check identity.macosSystemPathCovered(
        "/System/Library/Frameworks/Foundation.framework/Foundation")
      check identity.macosSystemPathCovered(OsCryptexAlias &
        "/System/Library/CoreServices/SystemVersion.plist")
      for path in ["/usr/local/x", "/Library/Preferences",
                   "/etc/hosts", "/private/etc/hosts",
                   "/System/Library/Caches",
                   "/System/Cryptexes/App/System/Library",
                   "/System/Volumes/Preboot/Cryptexes/App/System/Library"]:
        checkpoint path
        check not identity.macosSystemPathCovered(path)
      # Sealed-volume links that leave the sealed volume, where present.
      # MobileStoreDemoKit's target is usually not installed: a dangling
      # link must not be read as the directory it sits in.
      for link in ["/System/Library/PrivateFrameworks/AirTrafficHost.framework",
                   "/System/Library/PrivateFrameworks/MobileStoreDemoKit.framework"]:
        if symlinkExists(link):
          checkpoint link
          check not expandSymlink(link).startsWith("/System/Library")
          check not identity.macosSystemPathCovered(link & "/Versions/A/x")

    test "the resolver follows links, dangling ones too, and fails closed":
      let dir = getTempDir() / "t_macos_resolver_" & $getCurrentProcessId()
      createDir(dir / "real")
      defer: removeDir(dir)
      let top = realResolvePath(dir)
      check top.ok
      let base = top.resolved
      proc to(path: string): string =
        let r = realResolvePath(path)
        if r.ok: r.resolved else: "<unresolved>"
      createSymlink(dir / "real", dir / "toreal")
      createSymlink("/Library/NotInstalledHere/x", dir / "dangling-abs")
      createSymlink("real/absent", dir / "dangling-rel")
      createSymlink("../real", dir / "real" / "up")
      createSymlink(dir / "loop-b", dir / "loop-a")
      createSymlink(dir / "loop-a", dir / "loop-b")
      createSymlink("/usr/lib", dir / "tolib")
      check to(dir / "toreal/f") == base / "real/f"
      check base / "toreal" in realResolvePath(dir / "toreal/f").links  # with /var, itself a link
      check to(dir / "dangling-abs/y") == "/Library/NotInstalledHere/x/y"
      check to(dir / "dangling-rel") == base / "real/absent"
      check to(dir / "real/up/f") == base / "real/f"
      # `..` after a link steps up from its target, as the kernel's does.
      check to(dir & "/toreal/../toreal/f") == base / "real/f"
      check to(dir & "/real/up/../f") == base / "f"
      check to(dir / "missing/a/b") == base / "missing/a/b"
      check to(dir & "/missing/../x") == "<unresolved>"
      check to(dir / "loop-a/x") == "<unresolved>"
      check to("relative") == "<unresolved>"
      # A data-volume link onto the sealed volume is not covered.
      check to(dir / "tolib/dyld") == "/usr/lib/dyld"
      check not identity.macosSystemPathCovered(dir / "tolib/dyld")
      if symlinkExists("/var/select/sh"):
        check not identity.macosSystemPathCovered("/var/select/sh")
        check not identity.macosSystemPathCovered("/private/var/select/sh")

    test "F_GETPATH names the file read, not the name it was opened by":
      # The control for the compatibility check: opened through a link, the
      # descriptor still names the sealed plist, so a substituted file shows.
      let link = getTempDir() / "t_macos_getpath_" & $getCurrentProcessId()
      createSymlink(SealedSystemVersionPlist, link)
      defer: removeFile(link)
      let r = probe.readFile(link)
      check r.ok
      check r.openedPath == SealedSystemVersionPlist
      check r.openedPath != link

    test "the compatibility shim, if it redirects here, is caught":
      # macOS 26 no longer redirects (it ships no SystemVersionCompat.plist);
      # older releases do. Either way the reader must not bind 10.16: the
      # child either reads the real build or reports the redirect.
      let expected = run("/usr/bin/plutil -extract ProductBuildVersion raw " &
        SealedSystemVersionPlist)
      let (output, code) = execCmdEx("SYSTEM_VERSION_COMPAT=1 " &
        CompatChildVar & "=" & quoteShell(expected) & " " &
        quoteShell(getAppFilename()))
      checkpoint output
      check code == 0
      check output.strip() in ["compat-redirected", "compat-not-redirected"]
      echo "  SYSTEM_VERSION_COMPAT=1 here: ", output.strip()
