## macOS system reads are bound by the OS build identity, not by content.
##
## A read on the sealed system volume or in the OS cryptex is left out of a
## portable record. In its place the record's portable weak fingerprint
## carries the host system identity: the build of the sealed volume, the
## build of the OS cryptex, `kern.osversion`, the native architecture, and
## the facts that the root is the sealed snapshot and that SIP protects the
## filesystem. These cases check that binding end to end through
## `computePortableFingerprint`, with the real reader and the real
## classifier.
##
## The identity comes from `readMacosSystemIdentity` over a probe that
## WRAPS this host's real system calls and replaces one answer at a time.
## That is the only way to reach an RSR-moved cryptex, an Intel kernel, a
## failed seal or compatibility mode on a host that has none of them. Every
## answer not replaced is the host's own, and every expected value comes
## from the host through programs the reader may not start (`plutil`,
## `sysctl`, `sw_vers`, `csrutil`, `diskutil`, `mount`), never from the
## identity code. A host with SIP's filesystem protection off reports
## `sip-fs` missing, as it must; the cases that need a complete identity
## replace that one answer (`csr_check(0x2)` failing with EPERM) and say so.
##
## The Rosetta case compiles this file again for x86_64 and runs it
## translated; the no-spawn case re-runs this binary as a child that reads
## the identity and then counts its own children.

import std/[exitprocs, os, osproc, sequtils, strutils, unittest]
import repro_local_store/host_system_identity
import repro_local_store/host_system_identity_macos
import repro_test_support/reasoned_skip

const IdentityChildOnly = defined(reproTIdentityChildOnly)
  ## The Rosetta case builds this file for x86_64 with this define: only the
  ## child modes, without the fingerprint (whose C libraries the dev shell
  ## has for the native architecture only).

when not IdentityChildOnly:
  import repro_local_store/portable_fingerprint

const
  ChildModeVar = "REPRO_T_MACOS_BINDING_CHILD"
    ## Set to `identity` to print the identity and exit, or to `spawns` to
    ## read the identity and report whether any process was started.

when defined(macosx):
  import std/posix

  type
    RUsage {.importc: "struct rusage", header: "<sys/resource.h>".} = object
      ru_maxrss: clong
  proc c_getrusage(who: cint; usage: ptr RUsage): cint
    {.importc: "getrusage", header: "<sys/resource.h>".}
  proc c_proc_listchildpids(pid: cint; buffer: pointer; size: cint): cint
    {.importc: "proc_listchildpids", header: "<libproc.h>".}
  const RusageChildren = -1.cint

  proc childrenStarted(): (int, int) =
    ## (`ru_maxrss` over every child this process has waited for, the
    ## number of children it has now). A process that started none has
    ## (0, 0): any child that ran and was reaped has a resident set.
    var usage: RUsage
    doAssert c_getrusage(RusageChildren, addr usage) == 0
    var pids: array[64, cint]
    let n = c_proc_listchildpids(getCurrentProcessId().cint, addr pids[0],
      cint(sizeof(pids)))
    (int(usage.ru_maxrss), max(0, int(n)))

  let childMode = getEnv(ChildModeVar)
  if childMode == "identity":
    let identity = readMacosSystemIdentity()
    stdout.write(canonicalText(identity))
    stdout.write("diagnostic=" & identity.diagnostic() & "\n")
    quit(0)
  elif childMode == "spawns":
    let before = childrenStarted()
    let identity = readMacosSystemIdentity()
    let after = childrenStarted()
    # The positive control: a process started here is seen.
    discard execCmdEx("/usr/bin/true")
    let control = childrenStarted()
    echo "fields=", identity.fields.len, " before=", before, " after=",
      after, " control=", control
    quit(0)

when defined(macosx) and not IdentityChildOnly:
  import std/posix

  proc run(cmd: string): string =
    let (output, code) = execCmdEx(cmd)
    doAssert code == 0, cmd & " failed: " & output
    output.strip()

  type CStatfs {.importc: "struct statfs", header: "<sys/mount.h>".} = object
    f_mntonname: array[1024, char]
    f_flags: uint32
  proc c_statfs(path: cstring; buf: ptr CStatfs): cint
    {.importc: "statfs", header: "<sys/mount.h>".}
  var MntSnapshot {.importc: "MNT_SNAPSHOT", header: "<sys/mount.h>".}: cint

  proc mountOf(path: string): (string, uint32) =
    ## `statfs(path)`'s mount point and flags. `df` reports a firmlinked
    ## directory as on `/`, so it cannot answer this.
    var s: CStatfs
    doAssert c_statfs(path.cstring, addr s) == 0, "statfs " & path
    for c in s.f_mntonname:
      if c == '\0': break
      result[0].add(c)
    result[1] = s.f_flags

  # --- the seam: the host's own probe, one answer replaced -------------------

  proc withFile(probe: MacosSystemProbe; path: string;
                change: proc(read: MacosFileRead): MacosFileRead {.gcsafe,
                  raises: [].}): MacosSystemProbe =
    let inner = probe.readFile
    result = probe
    result.readFile = proc(p: string): MacosFileRead {.gcsafe, raises: [].} =
      if p == path: change(inner(p)) else: inner(p)

  proc withSysctlInt(probe: MacosSystemProbe; name: string;
                     answer: MacosSysctl): MacosSystemProbe =
    let inner = probe.sysctlInt
    result = probe
    result.sysctlInt = proc(n: string): MacosSysctl {.gcsafe, raises: [].} =
      if n == name: answer else: inner(n)

  proc withSysctlText(probe: MacosSystemProbe; name, value: string):
      MacosSystemProbe =
    let inner = probe.sysctlText
    result = probe
    result.sysctlText = proc(n: string): MacosSysctl {.gcsafe, raises: [].} =
      if n == name: MacosSysctl(ok: true, textValue: value) else: inner(n)

  proc withCsr(probe: MacosSystemProbe; mask: uint32;
               answer: MacosCsrCheck): MacosSystemProbe =
    let inner = probe.csrCheck
    result = probe
    result.csrCheck = proc(m: uint32): MacosCsrCheck {.gcsafe, raises: [].} =
      if m == mask: answer else: inner(m)

  proc withMount(probe: MacosSystemProbe; answer: MacosRootMount):
      MacosSystemProbe =
    result = probe
    result.rootMount = proc(): MacosRootMount {.gcsafe, raises: [].} = answer

  proc withCapability(probe: MacosSystemProbe;
                      answer: MacosSealedCapability): MacosSystemProbe =
    result = probe
    result.rootSealedCapability =
      proc(): MacosSealedCapability {.gcsafe, raises: [].} = answer

  proc sealedAnswers(probe: MacosSystemProbe): MacosSystemProbe =
    ## The three seal answers of a sealed root, whatever this host's.
    probe.withCsr(CsrAllowUnauthenticatedRoot,
      MacosCsrCheck(rc: -1, error: EPERM)).withMount(MacosRootMount(ok: true,
        fsType: "apfs", readOnly: true, snapshot: true)).withCapability(
          MacosSealedCapability(ok: true, valid: true, sealed: true))

  proc sipFsOn(probe: MacosSystemProbe): MacosSystemProbe =
    ## SIP's filesystem protection reported on (`csr_check(0x2)` refused
    ## with EPERM), whatever this host's setting.
    probe.withCsr(CsrAllowUnrestrictedFs, MacosCsrCheck(rc: -1, error: EPERM))

  proc withBuild(probe: MacosSystemProbe; path, build, moved: string):
      MacosSystemProbe =
    ## `path`'s plist with its `ProductBuildVersion` value `moved`.
    probe.withFile(path, proc(read: MacosFileRead): MacosFileRead {.gcsafe,
        raises: [].} =
      result = read
      result.content = read.content.replace("<string>" & build & "</string>",
        "<string>" & moved & "</string>"))

  const
    RosettaRuntime = "/Library/Apple/usr/libexec/oah/libRosettaRuntime"
      ## Present exactly when Rosetta 2 is installed.
    CpuTypeX86_64 = 0x01000007'u32
      ## `CPU_TYPE_X86_64` (<mach/machine.h>).

  proc machOCpuType(path: string): uint32 =
    ## The `cputype` of a thin 64-bit Mach-O file (`struct mach_header_64`:
    ## magic, then cputype, little-endian), 0 for anything else.
    let bytes = readFile(path)
    if bytes.len < 8 or bytes[0 .. 3] != "\xcf\xfa\xed\xfe":
      return 0
    for i in countdown(7, 4):
      result = (result shl 8) or uint32(ord(bytes[i]))

  proc field(identity: HostSystemIdentity; name: string): string =
    for (n, v) in identity.fields:
      if n == name: return v
    "<absent>"

  # --- the record --------------------------------------------------------------

  let project = getTempDir() / ("t-macos-binding-" & $getCurrentProcessId())
  createDir(project)
  writeFile(project / "main.c", "int main(void) { return 0; }\n")
  addExitProc(proc() = removeDir(project))
  let roots = @[LogicalRoot(label: "project", path: project,
    kind: lrkTracked)]
  const argv = ["/usr/bin/cc", "-c", "main.c"]

  const
    Dyld = "/usr/lib/dyld"
    SystemLibraryRead = SealedSystemVersionPlist
    SealedReads = [Dyld, SystemLibraryRead, "/bin/sh",
      "/System/Library/Frameworks/Foundation.framework/Foundation",
      OsCryptexAlias & "/System/Library/CoreServices/SystemVersion.plist",
      OsCryptexSystemVersionPlist]

  proc record(identity: HostSystemIdentity; reads: openArray[string];
              probes: openArray[string] = [];
              enumerations: openArray[string] = []): PortableFingerprint =
    var all = @[project / "main.c"]
    all.add(reads)
    computePortableFingerprint(roots, argv, project, [], [], all, probes,
      enumerations, hostIdentity = identity,
      hostClassifier = macosSystemPathCovered)

  proc weakOf(identity: HostSystemIdentity): string =
    record(identity, SealedReads).weakHex

  # --- what the host says, independently of the reader -------------------------

  let hostBuild = run("/usr/bin/plutil -extract ProductBuildVersion raw " &
    SealedSystemVersionPlist)
  let hostMajor = run("/usr/bin/plutil -extract ProductVersion raw " &
    SealedSystemVersionPlist).split('.')[0].parseInt()
  let hasCryptex = hostMajor >= 13
    ## macOS 11 and 12 have no OS cryptex: its build is `none` there.
  let hostCryptexBuild =
    if hasCryptex: run("/usr/bin/plutil -extract ProductBuildVersion raw " &
      OsCryptexSystemVersionPlist)
    else: MacNoCryptex
  let hostKern = run("/usr/sbin/sysctl -n kern.osversion")
  let armAnswer = execCmdEx("/usr/sbin/sysctl -n hw.optional.arm64")
  let hostArch = if armAnswer.exitCode == 0 and
      armAnswer.output.strip() == "1": MacArchArm64 else: MacArchX86_64
  let csrStatus = run("/usr/bin/csrutil status")
  let hostSipFsOn =
    # A custom configuration lists each protection on its own line.
    if "Custom Configuration" in csrStatus:
      "Filesystem Protections: enabled" in csrStatus
    else: "status: enabled" in csrStatus
  let hostAuthenticatedRoot = "enabled" in run(
    "/usr/bin/csrutil authenticated-root status")
  let rootDevice = run("/sbin/mount").splitLines().filterIt(
    " on / (" in it)[0].splitWhitespace()[0].replace("/dev/", "")
  var hostSnapshotSealed = false
  block:
    var inRoot = false
    for line in run("/usr/sbin/diskutil apfs list").splitLines():
      if "Snapshot Disk:" in line or "APFS Volume Disk" in line:
        inRoot = line.strip().endsWith(rootDevice)
      if inRoot and "Snapshot Sealed:" in line:
        hostSnapshotSealed = "Yes" in line
  let hostSealed = hostAuthenticatedRoot and hostSnapshotSealed

  let hostProbe = realMacosSystemProbe()
  let completeProbe =
    # The cases that need a complete identity replace the answers this host
    # cannot give: sip-fs where SIP's filesystem protection is off, and the
    # seal where the root is not the sealed snapshot. Every other answer is
    # the host's.
    if hostSealed: hostProbe.sipFsOn() else: hostProbe.sipFsOn().sealedAnswers()
  if not hostSealed:
    echo "  this host's root is not sealed: its seal answers are replaced"
  let complete = readMacosSystemIdentity(completeProbe)

  suite "macOS system reads, bound by the OS build identity":

    test "(1) sealed and OS-cryptex reads leave the record, the tuple enters":
      check complete.isComplete()
      checkpoint complete.diagnostic()
      let fp = record(complete, SealedReads)
      checkpoint fp.reason
      check fp.portable
      check fp.strongHex.len > 0
      # The only observed input is the project's own file.
      check fp.inputs.mapIt(it.path) == @["project:main.c"]
      # The weak fingerprint is the description's, and the description
      # carries the tuple, field by field, with the host's values.
      let description = portableKeyDescription(roots, argv, project, [], [],
        [], hostIdentity = complete)
      check portableWeakFingerprint(description) == fp.weakHex
      let bound = description.staticFields.filterIt(
        it.startsWith(IdentityDomain))
      check bound.len == 1
      if bound.len == 1:
        let lines = bound[0].splitLines()
        for expected in ["platform=macos",
                         MacProductBuildVersion & "=" & hostBuild,
                         MacOsCryptexProductBuildVersion & "=" &
                           hostCryptexBuild,
                         MacKernOsVersion & "=" & hostKern,
                         MacArchitecture & "=" & hostArch,
                         MacSealed & "=1", MacSipFs & "=1"]:
          checkpoint expected
          check expected in lines
      # Without an identity the same reads are outside every root.
      let bare = computePortableFingerprint(roots, argv, project, [], [],
        @[project / "main.c", Dyld], [], [])
      check not bare.portable
      check Dyld in bare.reason
      check bare.weakHex != fp.weakHex

    test "(1) this host's own identity, unmodified":
      let identity = readMacosSystemIdentity()
      let fp = record(identity, SealedReads)
      checkpoint identity.diagnostic()
      if not hostSealed:
        check identity.missingField == MacSealed
        check not fp.portable
        check MacSealed in fp.reason
      elif hostSipFsOn:
        check identity.isComplete()
        check fp.portable
        check fp.weakHex == weakOf(complete)
      else:
        # SIP's filesystem protection is off here: the identity is not
        # complete, and a covered read makes the record non-portable,
        # naming the field, instead of being left out.
        check identity.missingField == MacSipFs
        check not fp.portable
        check MacSipFs in fp.reason
        # A record with no covered read is unaffected.
        check record(identity, []).portable

    test "(2) each field moves the weak fingerprint":
      let baseline = weakOf(complete)
      var moved: seq[(string, HostSystemIdentity)] = @[]
      moved.add(("ProductBuildVersion", readMacosSystemIdentity(
        completeProbe.withBuild(SealedSystemVersionPlist, hostBuild,
          hostBuild & "a"))))
      # The RSR case: only the OS cryptex's build moves.
      if hasCryptex:
        moved.add(("os-cryptex-ProductBuildVersion alone",
          readMacosSystemIdentity(completeProbe.withBuild(
            OsCryptexSystemVersionPlist, hostCryptexBuild,
            hostCryptexBuild & "a"))))
      moved.add(("kern.osversion alone", readMacosSystemIdentity(
        completeProbe.withSysctlText("kern.osversion",
          hostKern & "a"))))
      let otherArch =
        if hostArch == MacArchArm64:
          completeProbe.withSysctlInt("hw.optional.arm64",
            MacosSysctl(error: ENOENT))
        else:
          completeProbe.withSysctlInt("hw.optional.arm64",
            MacosSysctl(ok: true, intValue: 1))
      moved.add(("the architecture", readMacosSystemIdentity(otherArch)))
      var seen = @[baseline]
      for (what, identity) in moved:
        checkpoint what & ": " & identity.diagnostic()
        check identity.isComplete()
        check identity.canonicalText() != complete.canonicalText()
        let weak = weakOf(identity)
        check weak notin seen
        seen.add(weak)
        check record(identity, SealedReads).portable
      for (what, identity) in moved:
        if what == "os-cryptex-ProductBuildVersion alone":
          check identity.field(MacProductBuildVersion) == hostBuild
          check identity.field(MacOsCryptexProductBuildVersion) ==
            hostCryptexBuild & "a"
        if what == "the architecture":
          check identity.field(MacArchitecture) != hostArch
      check moved.len == (if hasCryptex: 4 else: 3)

    test "(3) a failed field makes the record non-portable, naming it":
      let base = completeProbe
      var cases = @[
        ("a missing field", MacProductBuildVersion,
          base.withFile(SealedSystemVersionPlist, proc(read: MacosFileRead):
            MacosFileRead {.gcsafe, raises: [].} =
              MacosFileRead(reason: "open failed (errno 2)"))),
        ("a failed kern.osversion", MacKernOsVersion,
          base.withSysctlText("kern.osversion", "")),
        ("a plist read redirected by compatibility mode",
          MacProductBuildVersion,
          base.withFile(SealedSystemVersionPlist, proc(read: MacosFileRead):
            MacosFileRead {.gcsafe, raises: [].} =
              result = read
              result.openedPath =
                "/System/Library/CoreServices/SystemVersionCompat.plist")),
        ("csr_check(0x800) returning 0", MacSealed,
          base.withCsr(CsrAllowUnauthenticatedRoot, MacosCsrCheck(rc: 0))),
        ("csr_check(0x800) failing with EINVAL", MacSealed,
          base.withCsr(CsrAllowUnauthenticatedRoot,
            MacosCsrCheck(rc: -1, error: EINVAL))),
        ("a writable root", MacSealed,
          base.withMount(MacosRootMount(ok: true, fsType: "apfs",
            readOnly: false, snapshot: true))),
        ("a root that is not a snapshot", MacSealed,
          base.withMount(MacosRootMount(ok: true, fsType: "apfs",
            readOnly: true, snapshot: false))),
        ("getattrlist not reporting VOL_CAP_FMT_SEALED", MacSealed,
          base.withCapability(MacosSealedCapability(ok: true, valid: true,
            sealed: false))),
        ("a failed sip-fs", MacSipFs,
          base.withCsr(CsrAllowUnrestrictedFs, MacosCsrCheck(rc: 0))),
        ("hw.optional.arm64 failing with EPERM", MacArchitecture,
          base.withSysctlInt("hw.optional.arm64", MacosSysctl(error: EPERM))),
      ]
      if hasCryptex:
        cases.add(("a missing OS cryptex build", MacOsCryptexProductBuildVersion,
          base.withFile(OsCryptexSystemVersionPlist, proc(read: MacosFileRead):
            MacosFileRead {.gcsafe, raises: [].} =
              MacosFileRead(reason: "open failed (errno 2)"))))
      for (what, name, probe) in cases:
        checkpoint what
        let identity = readMacosSystemIdentity(probe)
        check not identity.isComplete()
        check identity.missingField == name
        for read in [Dyld, SystemLibraryRead]:
          let fp = record(identity, [read])
          check not fp.portable
          check name in fp.reason
        # A failed identity binds nothing, so it cannot share a key with
        # the complete one.
        check weakOf(identity) != weakOf(complete)

    test "(3) the real compatibility shim cannot bind another build":
      # macOS 26 does not redirect; older releases do. Either the child reads
      # this host's real build, or its record names the redirect.
      let (output, code) = execCmdEx("SYSTEM_VERSION_COMPAT=1 " &
        ChildModeVar & "=identity " & quoteShell(getAppFilename()))
      checkpoint output
      check code == 0
      let lines = output.splitLines()
      let readReal = (MacProductBuildVersion & "=" & hostBuild) in lines
      let caught = lines.anyIt(it.startsWith(MacProductBuildVersion & "=")) ==
        false and lines.anyIt(it.startsWith("diagnostic=") and
          MacProductBuildVersion in it and "SystemVersionCompat" in it)
      check readReal or caught
      check not lines.anyIt(it.startsWith(MacProductBuildVersion & "=") and
        it != MacProductBuildVersion & "=" & hostBuild)
      echo "  SYSTEM_VERSION_COMPAT=1 here: ",
        (if readReal: "not redirected" else: "redirected, refused")

    test "(4) data-volume reads make the record non-portable, naming the path":
      for path in ["/usr/local/include/x.h", "/Library/Preferences/x.plist",
                   "/etc/hosts", "/private/etc/hosts",
                   "/System/Library/Caches/x",
                   "/System/Cryptexes/App/System/Library/x"]:
        checkpoint path
        let asRead = record(complete, [path])
        check not asRead.portable
        check path in asRead.reason

    test "(4) a sealed spelling whose link leads off the volume is not covered":
      # AirTrafficHost.framework on the sealed volume is a link into
      # /Library/Apple on the data volume.
      let link = "/System/Library/PrivateFrameworks/AirTrafficHost.framework"
      check symlinkExists(link)
      check not expandSymlink(link).startsWith("/System/")
      let read = link & "/AirTrafficHost"
      let fp = record(complete, [read])
      check not fp.portable
      check read in fp.reason

    test "(4) a listing of a firmlinked directory is not covered":
      let fp = record(complete, [], [], ["/System/Library/Caches"])
      check not fp.portable
      check "/System/Library/Caches" in fp.reason

    test "(3) F_GETPATH reports the file the kernel opened":
      # Through a link, the descriptor names the plist, not the link: so the
      # redirect check compares the kernel's answer, not the name asked for.
      let link = project / "SystemVersion-link.plist"
      createSymlink(SealedSystemVersionPlist, link)
      let read = hostProbe.readFile(link)
      check read.ok
      check read.openedPath == SealedSystemVersionPlist

    test "(4) the firmlinks are read from the file, never assumed":
      # A firmlink the file gains is excluded; a control without it is not.
      let font = "/System/Library/Fonts/Helvetica.ttc"
      check record(complete, [font]).portable
      let more = readMacosSystemIdentity(completeProbe.withFile(
        FirmlinksFile, proc(read: MacosFileRead): MacosFileRead {.gcsafe,
            raises: [].} =
          result = read
          result.content.add("/System/Library/Fonts\tSystem/Library/Fonts\n")))
      check more.isComplete()
      let fp = record(more, [font])
      check not fp.portable
      check font in fp.reason

    test "(5) the sealed prefixes and the seal, against the host":
      for prefix in complete.coveredPrefixes:
        if prefix in [OsCryptexRoot, OsCryptexAlias]: continue
        checkpoint prefix
        check mountOf(prefix)[0] == "/"
      let links = firmlinkPaths(readFile(FirmlinksFile))
      check links.ok
      for link in links.paths:
        if dirExists(link) or fileExists(link):
          checkpoint link
          check mountOf(link)[0] != "/"
      if hostSealed:
        check (mountOf("/")[1] and uint32(MntSnapshot)) != 0
      let seal = hostProbe.macosSealCheck()
      checkpoint seal.reason
      check seal.ok == hostSealed
      check (readMacosSystemIdentity(hostProbe.sipFsOn()).missingField !=
        MacSealed) == hostSealed
      # sw_vers reports the OS cryptex's build, the one an RSR moves.
      if hasCryptex:
        check complete.field(MacOsCryptexProductBuildVersion) ==
          run("/usr/bin/sw_vers -buildVersion")
      echo "  kern.osversion equals the OS cryptex build here: ",
        hostKern == hostCryptexBuild
      let app = "/System/Cryptexes/App/System/Library/CoreServices/x"
      check not record(complete, [app]).portable

    test "(6) a process translated by Rosetta 2 binds the native arm64":
      if hostArch != MacArchArm64:
        echo "[platform N/A] an Intel Mac has no Rosetta 2 translation"
        skip("platform N/A: an Intel Mac has no Rosetta 2 translation")
      elif not fileExists(RosettaRuntime):
        checkpoint("Rosetta 2 is not installed; " &
          "`softwareupdate --install-rosetta` installs it")
        fail()
      else:
        let nim = findExe("nim")
        if nim.len == 0:
          checkpoint("nim is not on PATH; run inside the reprobuild dev shell")
          fail()
        else:
          let scratch = getTempDir() / ("t-macos-binding-x86-" &
            $getCurrentProcessId())
          createDir(scratch)
          defer: removeDir(scratch)
          let exe = scratch / "child"
          let (built, buildCode) = execCmdEx(quoteShellCommand([nim, "c",
            "--hints:off", "--warnings:off", "--cpu:amd64",
            "--passC:-arch x86_64", "--passL:-arch x86_64",
            "--define:reproTIdentityChildOnly",
            "--nimcache:" & scratch / "nimcache", "--out:" & exe,
            currentSourcePath()]),
            workingDir = currentSourcePath().parentDir().parentDir().
              parentDir().parentDir())
          checkpoint built
          check buildCode == 0
          check machOCpuType(exe) == CpuTypeX86_64
          let (output, code) = execCmdEx(ChildModeVar & "=identity " &
            quoteShell(exe))
          checkpoint output
          check code == 0
          let lines = output.splitLines()
          check (MacArchitecture & "=" & MacArchArm64) in lines
          check (MacProductBuildVersion & "=" & hostBuild) in lines

    test "(7) reading the identity starts no process":
      let (output, code) = execCmdEx(ChildModeVar & "=spawns " &
        quoteShell(getAppFilename()))
      checkpoint output
      check code == 0
      let line = output.strip()
      check line.startsWith("fields=")
      check "before=(0, 0)" in line
      check "after=(0, 0)" in line
      # The control saw the one process it started.
      check "control=(0, 0)" notin line
      check "fields=0 " notin line

elif not defined(macosx):
  suite "macOS system reads, bound by the OS build identity":
    test "the sealed system volume exists only on macOS":
      echo "[platform N/A] no sealed system volume off macOS"
      skip("platform N/A: no sealed system volume off macOS")
