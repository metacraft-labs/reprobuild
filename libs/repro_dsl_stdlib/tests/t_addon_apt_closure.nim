## Add-On Mode ``package(apt, ...)`` closures — hermetic cases.
##
## Governing spec: ``reprobuild-pm/spec/ReproOS-Add-On-Mode.md`` §8.3, "How a
## closure is pinned, stored and bound", items 1-7. The real-archive half
## (a pinned Debian trixie armhf closure unpacked from real ``.deb``s) is
## ``t_addon_apt_closure_trixie_armhf.nim``; this file holds the cases that
## need exact control over the input: lock codec, resolution rules, unit
## rendering refusals, the unpacker's policy on hostile archive entries, mode
## normalisation, the union's conflict and symlink rules, the bounded
## downloader, and the host-architecture check.
##
## MOCK JUSTIFICATION. Two substitutions, both of the transport only:
##
## * The realiser takes its transport as an injected ``AptDebFetcher``. Most
##   cases inject a fetcher that copies ``.deb`` files this test builds on
##   disk. The code under test (verification against the lock, ``ar``
##   parsing, the in-process tar unpacker and its policy, the union) runs
##   unmodified against real archive bytes on the real filesystem.
## * ``downloadBounded`` is exercised against a one-thread HTTP/1.0 server in
##   this process that serves canned responses (an oversized body, a wrong
##   Content-Length, a redirect). A real archive cannot be made to misbehave
##   on demand; a local socket can, and the client code is the production
##   one.
##
## Real HTTP against a real archive is exercised by the trixie armhf test.
##
## Fixture ``.deb``s are built here byte for byte: a ustar stream written by
## ``tarEntry`` (so hostile entries — absolute names, ``..``, device nodes,
## hard links out of the tree, setuid modes — can be expressed, which no
## well-behaved ``tar`` would write) inside an ``ar`` container written by
## ``writeDeb``. The payloads are authored in this file.

import std/[algorithm, net, os, sequtils, strutils, tables, unittest]
when defined(posix):
  import std/posix

import repro_dsl_stdlib/packages/apt_index
import repro_dsl_stdlib/packages/apt_jammy
import repro_dsl_stdlib/packages/apt_closure {.all.}
import repro_core/file_lock
import repro_local_store
from repro_test_support/process_fixtures import releaseDirAtProcessExit
import repro_test_support/legacy_store_prefixes

const ShaA = "a".repeat(64)
const ShaB = "b".repeat(64)

proc sampleLock(): AptClosureLock =
  AptClosureLock(
    archive: "http://raspbian.raspberrypi.com/raspbian",
    suite: "trixie", components: @["main"], architecture: "armhf",
    snapshot: "", inReleaseSha256: "c".repeat(64),
    indexes: @[AptIndexDigest(path: "main/binary-armhf/Packages.xz",
                              sha256: "d".repeat(64))],
    roots: @["svc"],
    debs: @[
      AptLockedDeb(name: "libc6", version: "2.41-12", architecture: "armhf",
        filename: "pool/main/g/glibc/libc6_2.41-12_armhf.deb", size: 10,
        sha256: ShaA),
      AptLockedDeb(name: "svc", version: "1:2.0-1", architecture: "armhf",
        filename: "pool/main/s/svc/svc_2.0-1_armhf.deb", size: 20,
        sha256: ShaB)])

proc scratch(tag: string): string =
  result = getTempDir() / ("t-addon-apt-closure-" & tag & "-" &
    $getCurrentProcessId())
  releaseDirAtProcessExit(result)
  if dirExists(result): removeDir(result)
  createDir(result)

# ---------------------------------------------------------------------------
# Fixture builders: a ustar writer and an ar writer
# ---------------------------------------------------------------------------

type
  TarFixtureEntry = object
    name: string
    typeflag: char      ## '0' file, '5' dir, '2' symlink, '1' hard link,
                        ## '3' char device, '6' FIFO
    mode: int
    content: string     ## file payload
    linkName: string    ## symlink target or hard-link target

proc tarEntry(name: string; typeflag = '0'; mode = 0o644; content = "";
              linkName = ""): TarFixtureEntry =
  TarFixtureEntry(name: name, typeflag: typeflag, mode: mode,
    content: content, linkName: linkName)

proc octal(v: int64; width: int): string =
  ## ``width-1`` octal digits and a NUL, as ustar writes numbers.
  result = toOct(v, width - 1) & "\0"

proc tarHeader(name: string; typeflag: char; mode: int; size: int;
               linkName: string): string =
  ## One 512-byte ustar header, owners 0:0 like a real Debian build.
  doAssert name.len <= 100 and linkName.len <= 100
  result = newString(512)
  for i in 0 ..< 512: result[i] = '\0'
  result[0 ..< name.len] = name
  result[100 ..< 108] = octal(mode, 8)
  result[108 ..< 116] = octal(0, 8)
  result[116 ..< 124] = octal(0, 8)
  result[124 ..< 136] = octal(size, 12)
  result[136 ..< 148] = octal(0, 12)
  result[156] = typeflag
  if linkName.len > 0: result[157 ..< 157 + linkName.len] = linkName
  result[257 ..< 263] = "ustar\0"
  result[263 ..< 265] = "00"
  for i in 148 ..< 156: result[i] = ' '
  var sum = 0
  for c in result: sum += ord(c)
  result[148 ..< 155] = toOct(sum, 6) & "\0"
  result[155] = ' '

proc tarPayload(content: string): string =
  result = content
  result.add("\0".repeat((512 - content.len mod 512) mod 512))

proc tarBytes(entries: seq[TarFixtureEntry]): string =
  ## A ustar stream (magic ``ustar\0``, version ``00``), two zero blocks at
  ## the end. A name or link target over the 100-byte ustar field is carried
  ## in a preceding GNU ``L`` / ``K`` long-name entry, as GNU tar writes it,
  ## so a fixture whose absolute target sits under a long scratch root
  ## (``$TMPDIR``) is the same archive whatever that root's length.
  for e in entries:
    if e.name.len > 100:
      result.add(tarHeader("././@LongLink", 'L', 0o644, e.name.len + 1, ""))
      result.add(tarPayload(e.name & "\0"))
    if e.linkName.len > 100:
      result.add(tarHeader("././@LongLink", 'K', 0o644,
        e.linkName.len + 1, ""))
      result.add(tarPayload(e.linkName & "\0"))
    let size = if e.typeflag in {'0', 'x'}: e.content.len else: 0
    result.add(tarHeader(e.name[0 ..< min(e.name.len, 100)], e.typeflag,
      e.mode, size, e.linkName[0 ..< min(e.linkName.len, 100)]))
    if size > 0:
      result.add(tarPayload(e.content))
  result.add("\0".repeat(1024))

proc arMember(name, payload: string): string =
  var header = name & "/"
  header.add(" ".repeat(16 - header.len))
  header.add("0".alignLeft(12) & "0".alignLeft(6) & "0".alignLeft(6) &
    "100644".alignLeft(8) & ($payload.len).alignLeft(10) & "`\n")
  doAssert header.len == 60
  result = header & payload
  if (payload.len and 1) == 1: result.add('\n')

proc writeDeb(debPath: string; entries: seq[TarFixtureEntry];
              postinst = "") =
  ## A ``.deb`` with the given data entries and, when ``postinst`` is not
  ## empty, a ``control.tar`` member holding a control file and that
  ## maintainer script, in the order ``dpkg-deb`` writes the members.
  var deb = "!<arch>\n" & arMember("debian-binary", "2.0\n")
  if postinst.len > 0:
    deb.add(arMember("control.tar", tarBytes(@[
      tarEntry("./", '5', 0o755),
      tarEntry("./control", '0', 0o644, "Package: fixture\n"),
      tarEntry("./postinst", '0', 0o755, postinst)])))
  deb.add(arMember("data.tar", tarBytes(entries)))
  writeFile(debPath, deb)

type FixtureDeb = object
  name: string
  entries: seq[TarFixtureEntry]
  postinst: string

proc fileDeb(name: string; files: seq[(string, string)];
             links: seq[(string, string)] = @[]): FixtureDeb =
  ## The common shape: regular files (with their parent directories) and
  ## symlinks, like ``dpkg-deb`` writes them.
  result.name = name
  var dirs: seq[string] = @["./"]
  proc addParents(rel: string) =
    var p = ""
    for c in rel.split('/')[0 .. ^2]:
      p = if p.len == 0: c else: p & "/" & c
      if ("./" & p & "/") notin dirs: dirs.add("./" & p & "/")
  for (rel, _) in files: addParents(rel)
  for (rel, _) in links: addParents(rel)
  for d in dirs: result.entries.add(tarEntry(d, '5', 0o755))
  for (rel, content) in files:
    result.entries.add(tarEntry("./" & rel, '0',
      (if rel.contains("/bin/"): 0o755 else: 0o644), content))
  for (rel, target) in links:
    result.entries.add(tarEntry("./" & rel, '2', 0o777, linkName = target))

proc buildDebs(root: string; specs: seq[FixtureDeb]):
    (AptClosureLock, Table[string, string]) =
  ## Build each fixture .deb under ``root/pool`` and a lock naming them.
  ## Returns the lock and a url -> local path map for the fetcher.
  var urls = initTable[string, string]()
  var lock = sampleLock()
  lock.debs = @[]
  lock.roots = @[specs[0].name]
  for s in specs:
    let rel = "pool/main/" & s.name & "_1.0_armhf.deb"
    let debPath = root / rel
    createDir(parentDir(debPath))
    writeDeb(debPath, s.entries, s.postinst)
    lock.debs.add(AptLockedDeb(name: s.name, version: "1.0",
      architecture: "armhf", filename: rel, size: getFileSize(debPath),
      sha256: sha256OfFile(debPath)))
    urls[lock.archive & "/" & rel] = debPath
  lock.debs.sort(proc (a, b: AptLockedDeb): int = cmp(a.name, b.name))
  (lock, urls)

proc localFetcher(urls: Table[string, string]; count: ref int):
    AptDebFetcher =
  result = proc (url: string; dest: string; expectedSize: int64) =
    inc count[]
    if url notin urls: raise newException(IOError, "404 " & url)
    copyFile(urls[url], dest)

proc realiseLocal(root: string; specs: seq[FixtureDeb];
                  hostMachine = "armv7l"): (string, AptClosureLock) =
  ## Build and realise a closure of ``specs`` into ``root/store``.
  let (lock, urls) = buildDebs(root, specs)
  var count = new int
  let prefix = realiseAptClosure(lock, root / "store", root / "cache",
    localFetcher(urls, count), hostMachine = hostMachine)
  (prefix, lock)

proc modeOf(path: string): int =
  when defined(posix):
    var st: Stat
    doAssert lstat(path.cstring, st) == 0, path
    int(st.st_mode.cint and 0o7777)
  else:
    0

proc storeIsClean(store: string) =
  ## Nothing but complete prefixes under the store.
  if not dirExists(store / "prefixes"): return
  for kind, p in walkDir(store / "prefixes"):
    check not p.extractFilename.startsWith(".tmp-")
    for kind2, q in walkDir(p):
      check fileExists(q / ".repro-apt-deb") or
        fileExists(q / ".repro-apt-closure")

suite "Add-On apt closure: lock codec (spec §8.3 item 1)":
  test "render then parse is the identity, and rendering is canonical":
    let lock = sampleLock()
    let text = renderAptClosureLock(lock)
    check text.startsWith(AptClosureLockHeader & "\n")
    check '"' notin text and '#' notin text
    let back = parseAptClosureLock(text)
    check back == lock
    check renderAptClosureLock(back) == text

  test "malformed locks are refused":
    let good = renderAptClosureLock(sampleLock())
    for bad in [
        good.replace("repro-apt-closure-lock v1", "repro-apt-closure-lock v2"),
        good & "mystery value\n",
        good & "suite bookworm\n",
        good.replace("root svc", "root absent"),
        good.replace(ShaA, "A".repeat(64)),
        good.replace("pool/main/g/glibc", "../etc"),
        good & "# comment\n",
        good.replace("architecture armhf\n", "architecture all\n")]:
      expect EAptClosureLock:
        discard parseAptClosureLock(bad)

  test "members must be sorted and unique":
    var lock = sampleLock()
    lock.debs = @[lock.debs[1], lock.debs[0]]
    expect EAptClosureLock: validateAptClosureLock(lock)
    lock = sampleLock()
    lock.debs.add(lock.debs[0])
    expect EAptClosureLock: validateAptClosureLock(lock)

suite "Add-On apt closure: identity and store paths (spec §8.3 item 4)":
  test "the prefix is a pure function of the members' bytes":
    let lock = sampleLock()
    var mirror = lock
    mirror.archive = "http://mirror.example/raspbian"
    check aptClosureIdentity(mirror) == aptClosureIdentity(lock)
    var changed = lock
    changed.debs[0].sha256 = "e".repeat(64)
    check aptClosureIdentity(changed) != aptClosureIdentity(lock)

  test "the prefix names the first root and writes an epoch's ':' as '_'":
    let p = aptClosurePrefixPath("/repro/store", sampleLock())
    # The store's own path for the closure's realization hash (G38: the
    # store's recovery, index and collector must recognise it).
    # Realiser 4: the store's 160-bit name (40 hex) for an id no older
    # build ever named, so the planner's path is the only one it can have.
    check AptClosureRealiserVersion == "4"
    check p == "/repro/store/prefixes/apt-closure-svc/1_2.0-1-" &
      prefixIdHex(aptClosurePrefixId(sampleLock()))[0 ..< 40]
    check p == "/repro/store/" & prefixRelativePath("apt-closure-svc",
      "1:2.0-1", aptClosurePrefixId(sampleLock()))
    check ':' notin p
    check aptDebPrefixPath("/repro/store", sampleLock().debs[1]).startsWith(
      "/repro/store/prefixes/apt-deb-svc/1_2.0-1-")
    # Realiser 3's paths for the same lock: other ids, at the store's old
    # 64-bit (16 hex) name, which is where its prefixes stay.
    check aptClosurePrefixId(sampleLock()) !=
      storeNamedAptClosurePrefixId(sampleLock())
    check storeNamedAptClosurePrefixPath("/repro/store", sampleLock()) ==
      "/repro/store/prefixes/apt-closure-svc/1_2.0-1-" &
      prefixIdHex(storeNamedAptClosurePrefixId(sampleLock()))[0 ..< 16]
    check storeNamedAptDebPrefixPath("/repro/store", sampleLock().debs[1]) ==
      "/repro/store/prefixes/apt-deb-svc/1_2.0-1-" &
      prefixIdHex(storeNamedAptDebPrefixId(sampleLock().debs[1]))[0 ..< 16]
    # A unit realiser 3 bound is recognised as relocatable.
    check legacyAptClosurePrefixPaths("/repro/store", sampleLock())[^1] ==
      storeNamedAptClosurePrefixPath("/repro/store", sampleLock())

suite "Add-On apt closure: resolution (spec §8.3 item 3)":
  const Index = """
Package: svc
Version: 1
Architecture: armhf
Depends: libfoo | libbar, awk
Filename: pool/svc.deb
Size: 1
SHA256: 0000000000000000000000000000000000000000000000000000000000000001

Package: libbar
Version: 1
Architecture: armhf
Filename: pool/libbar.deb
Size: 1
SHA256: 0000000000000000000000000000000000000000000000000000000000000002

Package: original-awk
Version: 1
Architecture: armhf
Priority: optional
Provides: awk
Filename: pool/original-awk.deb
Size: 1
SHA256: 0000000000000000000000000000000000000000000000000000000000000003

Package: mawk
Version: 1
Architecture: armhf
Priority: required
Provides: awk
Filename: pool/mawk.deb
Size: 1
SHA256: 0000000000000000000000000000000000000000000000000000000000000004

Package: dash
Version: 1
Architecture: armhf
Essential: yes
Pre-Depends: libbar
Filename: pool/dash.deb
Size: 1
SHA256: 0000000000000000000000000000000000000000000000000000000000000005

Package: unrelated
Version: 1
Architecture: armhf
Filename: pool/unrelated.deb
Size: 1
SHA256: 0000000000000000000000000000000000000000000000000000000000000006
"""
  test "roots, essential set, alternatives and virtuals":
    let index = buildAptIndex(parsePackagesIndex(Index))
    let names = resolveAptClosureRecords(index, @["svc"]).mapIt(it.name)
    # libfoo does not exist -> libbar; awk -> mawk (Priority: required);
    # dash is Essential and pulled in although nothing depends on it.
    check names == @["dash", "libbar", "mawk", "svc"]
    check "unrelated" notin names

  test "--no-essential leaves the essential set out":
    let index = buildAptIndex(parsePackagesIndex(Index))
    check resolveAptClosureRecords(index, @["svc"],
      includeEssential = false).mapIt(it.name) == @["libbar", "mawk", "svc"]

  test "an unsatisfiable dependency is a refusal":
    let index = buildAptIndex(parsePackagesIndex(
      Index.replace("Depends: libfoo | libbar, awk", "Depends: libnope")))
    expect AptClosureError:
      discard resolveAptClosureRecords(index, @["svc"])

suite "Add-On apt closure: unit binding (spec §8.3 item 5)":
  const Unit = """[Unit]
Description=blackbox exporter

[Service]
ExecStart=/usr/bin/prometheus-blackbox-exporter --config.file=/etc/bb.yml
DynamicUser=yes
AmbientCapabilities=CAP_NET_RAW
LoadCredential=token:/run/repro/secrets/bb-token
DeviceAllow=char-usb_device rw
ProtectSystem=strict

[Install]
WantedBy=multi-user.target
"""
  test "the binding is added to [Service] and nothing else changes":
    let prefix = aptClosurePrefixPath(AddOnSystemStoreRoot, sampleLock())
    let rendered = renderUnitWithAptClosure(Unit, prefix)
    let lines = rendered.splitLines()
    let svc = lines.find("[Service]")
    check lines[svc + 1] == "BindReadOnlyPaths=" & prefix & "/usr:/usr"
    check lines[svc + 2] == "InaccessiblePaths=-/etc/ld.so.preload"
    # Removing the two added lines gives back the input byte for byte:
    # ExecStart, AmbientCapabilities, DynamicUser, LoadCredential and
    # DeviceAllow are untouched and no wrapper is introduced.
    check (lines[0 .. svc] & lines[svc + 3 .. ^1]).join("\n") == Unit
    check "sandbox-launcher" notin rendered
    check renderUnitForAptClosureLock(Unit,
      renderAptClosureLock(sampleLock())) == rendered
    # The rendered unit passes the broker's check; the input does not.
    checkUnitForAptClosure(rendered, prefix, rendered = true)
    expect EAptClosureUnit:
      checkUnitForAptClosure(Unit, prefix, rendered = true)

  test "a wrapper, a missing [Service], a /usr bind or a new root is refused":
    let prefix = aptClosurePrefixPath(AddOnSystemStoreRoot, sampleLock())
    for bad in [
        Unit.replace("ExecStart=/usr/bin/",
          "ExecStart=/usr/local/bin/reprobuild-sandbox-launcher --exec=/usr/bin/"),
        Unit.replace("[Service]", "[Socket]"),
        Unit.replace("ProtectSystem=strict",
          "BindReadOnlyPaths=-/opt/x:/usr/"),
        Unit.replace("ProtectSystem=strict", "BindPaths=/usr"),
        Unit.replace("ProtectSystem=strict", "BindPaths=/opt/y:/usr/lib/z"),
        Unit.replace("ProtectSystem=strict", "RootDirectory=/srv/root"),
        Unit.replace("ProtectSystem=strict", "RootImage=/srv/root.img")]:
      expect EAptClosureUnit:
        discard renderUnitWithAptClosure(bad, prefix)
    expect EAptClosureUnit:
      discard renderUnitWithAptClosure(Unit, "/repro/store/a:b")

  test "a list reset, a tmpfs over /usr or a hidden /usr is refused":
    # ``BindReadOnlyPaths=`` with no value resets the list systemd built so
    # far, which would silently drop the closure's own line placed before
    # it; ``TemporaryFileSystem=/usr`` and ``InaccessiblePaths=/usr`` would
    # mask the closure.
    let prefix = aptClosurePrefixPath(AddOnSystemStoreRoot, sampleLock())
    for bad in [
        Unit.replace("ProtectSystem=strict", "BindReadOnlyPaths="),
        Unit.replace("ProtectSystem=strict", "BindPaths="),
        Unit.replace("ProtectSystem=strict", "InaccessiblePaths="),
        Unit.replace("ProtectSystem=strict", "TemporaryFileSystem=/usr"),
        Unit.replace("ProtectSystem=strict",
          "TemporaryFileSystem=/var:ro /usr/lib:ro"),
        Unit.replace("ProtectSystem=strict", "InaccessiblePaths=-/usr/bin"),
        # systemd joins a trailing backslash with the next line, so each of
        # these is the directive above it in disguise: an empty reset, a
        # bind shadowing the closure, a tmpfs over /usr.
        Unit.replace("ProtectSystem=strict", "BindReadOnlyPaths=\\\n"),
        Unit.replace("ProtectSystem=strict",
          "BindReadOnlyPaths=\\\n/opt/other:/usr"),
        Unit.replace("ProtectSystem=strict",
          "TemporaryFileSystem=\\\n# a comment inside the continuation\n/usr")]:
      expect EAptClosureUnit:
        discard renderUnitWithAptClosure(bad, prefix)
    check joinUnitContinuations("A=1 \\\n# c\n2\nB=\\\n") == @["A=1  2", "B= "]
    # The same resets after the rendered lines are what the broker refuses.
    let rendered = renderUnitWithAptClosure(Unit, prefix)
    for bad in [
        rendered & "BindReadOnlyPaths=\n",
        rendered & "TemporaryFileSystem=/usr\n",
        rendered.replace("InaccessiblePaths=-/etc/ld.so.preload\n", ""),
        rendered & "BindReadOnlyPaths=" & prefix & "/usr:/usr\n",
        rendered & "BindReadOnlyPaths=\\\n\n"]:
      expect EAptClosureUnit:
        checkUnitForAptClosure(bad, prefix, rendered = true)
    # Unrelated binds and tmpfs mounts are fine, before and after rendering.
    let fine = Unit.replace("ProtectSystem=strict",
      "ProtectSystem=strict\nBindReadOnlyPaths=/etc/ssl\n" &
      "TemporaryFileSystem=/var/lib/private/x\nInaccessiblePaths=/proc/kmsg")
    checkUnitForAptClosure(renderUnitWithAptClosure(fine, prefix), prefix,
      rendered = true)

  test "comment lines are not read":
    let prefix = aptClosurePrefixPath(AddOnSystemStoreRoot, sampleLock())
    let commented = Unit.replace("ProtectSystem=strict",
      "ProtectSystem=strict\n# RootDirectory=/srv/root\n; BindPaths=/usr\n" &
      "#ExecStart=/x/reprobuild-sandbox-launcher")
    check "RootDirectory" in renderUnitWithAptClosure(commented, prefix)

suite "Add-On apt closure: realisation (spec §8.3 items 2 and 4)":
  test "members are verified, unpacked, folded and unioned":
    let root = scratch("union")
    let (lock, urls) = buildDebs(root, @[
      fileDeb("svc", @[("usr/bin/svc", "svc-binary"),
        ("etc/svc/svc.conf", "conf"), ("usr/share/doc/common", "same")]),
      fileDeb("libold", @[("lib/libold.so.1", "old-lib"),
        ("usr/share/doc/common", "same")],
        links = @[("bin", "usr/bin")])])
    let store = root / "store"
    var count = new int
    let prefix = realiseAptClosure(lock, store, root / "cache",
      localFetcher(urls, count), hostMachine = "armv7l")
    check prefix == aptClosurePrefixPath(store, lock)
    check aptClosureRealised(store, lock)
    check readFile(prefix / "usr/bin/svc") == "svc-binary"
    check readFile(prefix / "etc/svc/svc.conf") == "conf"
    # Pre-merged-/usr ``lib`` is folded; the top-level ``bin`` link dropped.
    check readFile(prefix / "usr/lib/libold.so.1") == "old-lib"
    check not symlinkExists(prefix / "bin") and not dirExists(prefix / "bin")
    # Hard links into the per-.deb prefix, not copies.
    for d in lock.debs:
      if d.name == "svc":
        check sameFile(prefix / "usr/bin/svc",
          aptDebPrefixPath(store, d) / "usr/bin/svc")
    storeIsClean(store)
    # The cached archives were consumed (spec §8.3 item 7)...
    check toSeq(walkDir(root / "cache")).len == 0
    # ...and the realisation is idempotent and offline once done.
    let before = count[]
    check realiseAptClosure(lock, store, root / "cache",
      localFetcher(urls, count), hostMachine = "armv7l") == prefix
    check count[] == before

  test "a member is fetched when served; an older realiser's prefix only when it is not":
    # rpi2 (2026-11-01): the archive no longer serves libnss3 +deb13u4, the
    # download cache is empty, and realiser 2's prefix of exactly that
    # archive is on disk. At 0e84765db0 the realiser could only fetch. The
    # operator's decision of 2026-11-01 ("strict, reuse as fallback"): the
    # archive whenever it is served; the older prefix only on a 404/410;
    # anything inconclusive refuses (threat model C20).
    let root = scratch("reuse")
    let (lock, urls) = buildDebs(root, @[
      fileDeb("svc", @[("usr/bin/svc", "svc-binary")])])
    var count = new int
    discard realiseAptClosure(lock, root / "first", root / "cache",
      localFetcher(urls, count), hostMachine = "armv7l")
    let d = lock.debs[0]
    proc withLegacy(store: string): string =
      ## Realiser 2's member of the same archive: the same tree, its marker,
      ## no receipt, at that realiser's path.
      result = legacyAptDebPrefixPath(store, d)
      createDir(parentDir(result))
      copyDirWithPermissions(aptDebPrefixPath(root / "first", d), result)
      removeFile(result / ReceiptFileName)
    proc answering(kind: string; count: ref int): AptDebFetcher =
      result = proc (url: string; dest: string; expectedSize: int64) =
        inc count[]
        case kind
        of "unserved": raise newException(EAptDebUnserved, "HTTP 404 for " & url)
        of "down": raise newException(IOError, "connection refused")
        else: copyFile(urls[url], dest)
    # Served: fetched and unpacked, the older prefix not used.
    let served = root / "served"
    let servedLegacy = withLegacy(served)
    count[] = 0
    discard realiseAptClosure(lock, served, root / "c1",
      answering("served", count), hostMachine = "armv7l")
    check count[] == 1
    check not sameFile(aptDebPrefixPath(served, d) / "usr/bin/svc",
                       servedLegacy / "usr/bin/svc")
    check readReceiptFile(aptDebPrefixPath(served, d) / ReceiptFileName).
      provenanceChecksum == "sha256:" & d.sha256
    # Not served (404/410): published from the older prefix, sharing its
    # files, and its receipt says so instead of claiming the archive.
    let store = root / "store"
    let legacy = withLegacy(store)
    check reusableLegacyMember(store, d) == legacy
    count[] = 0
    let prefix = realiseAptClosure(lock, store, root / "c2",
      answering("unserved", count), hostMachine = "armv7l")
    check count[] == 1
    check readFile(prefix / "usr/bin/svc") == "svc-binary"
    check sameFile(aptDebPrefixPath(store, d) / "usr/bin/svc",
                   legacy / "usr/bin/svc")
    let rec = readReceiptFile(aptDebPrefixPath(store, d) / ReceiptFileName)
    check rec.provenanceUrl.startsWith(ReusedLegacyProvenance & legacy &
      "#marker-sha256=" & d.sha256 & "#unserved=")
    check rec.provenanceUrl.endsWith("#contents-not-reverified-against-the-deb")
    check rec.provenanceChecksum == ""
    check rec.materializationMechanism == "reused-realiser-2-prefix"
    # Inconclusive (the network is down): refused, even with the prefix.
    let down = root / "down"
    discard withLegacy(down)
    expect IOError:
      discard realiseAptClosure(lock, down, root / "c3",
        answering("down", count), hostMachine = "armv7l")
    check not dirExists(aptDebPrefixPath(down, d))
    # Not served and no prefix that verifies (its marker names other
    # bytes): refused.
    let other = root / "other"
    let otherLegacy = withLegacy(other)
    writeFile(otherLegacy / ".repro-apt-deb", repeat('f', 64) & "\n")
    check reusableLegacyMember(other, d) == ""
    expect EAptDebUnserved:
      discard realiseAptClosure(lock, other, root / "c4",
        answering("unserved", count), hostMachine = "armv7l")

  test "retainDebCache keeps the verified archives":
    let root = scratch("retain")
    let (lock, urls) = buildDebs(root, @[
      fileDeb("svc", @[("usr/bin/svc", "x")])])
    var count = new int
    discard realiseAptClosure(lock, root / "store", root / "cache",
      localFetcher(urls, count), hostMachine = "armv7l",
      retainDebCache = true)
    check fileExists(root / "cache" / (lock.debs[0].sha256 & ".deb"))
    check modeOf(root / "cache") == 0o700

  test "a download that does not match the lock is refused":
    let root = scratch("verify")
    var (lock, urls) = buildDebs(root, @[
      fileDeb("svc", @[("usr/bin/svc", "x")])])
    let path = urls[lock.archive & "/" & lock.debs[0].filename]
    var bytes = readFile(path)
    bytes[^3] = char(ord(bytes[^3]) xor 1)
    writeFile(path, bytes)
    let store = root / "store"
    var count = new int
    expect EAptClosureVerify:
      discard realiseAptClosure(lock, store, root / "cache",
        localFetcher(urls, count), hostMachine = "armv7l")
    check not aptClosureRealised(store, lock)
    check not dirExists(aptDebPrefixPath(store, lock.debs[0]))
    check toSeq(walkDir(root / "cache")).len == 0

  test "two members with different bytes at one path are a refusal":
    let root = scratch("conflict")
    let (lock, urls) = buildDebs(root, @[
      fileDeb("aaa", @[("usr/bin/tool", "one")]),
      fileDeb("bbb", @[("usr/bin/tool", "two")])])
    var count = new int
    expect EAptClosureConflict:
      discard realiseAptClosure(lock, root / "store", root / "cache",
        localFetcher(urls, count), hostMachine = "armv7l")
    check not aptClosureRealised(root / "store", lock)
    storeIsClean(root / "store")

  test "a member cannot place content under another member's symlink":
    # ``aaa`` ships usr/lib/x -> <outside>; ``bbb`` ships usr/lib/x/payload.
    # Following the link would hard-link ``payload`` into <outside> — onto
    # the host for an absolute target. ``bbb``'s tree necessarily holds the
    # DIRECTORY usr/lib/x, so the refusal comes from the symlink-vs-directory
    # rule; the ancestor check in ``buildUnion`` is a second, independent
    # guard that a mutation run showed this input cannot reach on its own.
    let root = scratch("escape")
    let outside = root / "outside"
    createDir(outside)
    let (lock, urls) = buildDebs(root, @[
      fileDeb("aaa", @[], links = @[("usr/lib/x", outside)]),
      fileDeb("bbb", @[("usr/lib/x/payload", "p")])])
    var count = new int
    expect EAptClosureConflict:
      discard realiseAptClosure(lock, root / "store", root / "cache",
        localFetcher(urls, count), hostMachine = "armv7l")
    check toSeq(walkDir(outside)).len == 0

  test "a lock for another architecture is refused on this host":
    let root = scratch("arch")
    let (lock, urls) = buildDebs(root, @[
      fileDeb("svc", @[("usr/bin/svc", "x")])])
    var count = new int
    expect EAptClosureHost:
      discard realiseAptClosure(lock, root / "store", root / "cache",
        localFetcher(urls, count), hostMachine = "x86_64")
    check count[] == 0
    check debianArchitectureRunsOn("armhf", "aarch64")
    check debianArchitectureRunsOn("amd64", "x86_64")
    check not debianArchitectureRunsOn("arm64", "armv7l")
    check not debianArchitectureRunsOn("armhf", "")
    check hostMachineName().len > 0

suite "Add-On apt closure: alternatives links (spec §8.3 item 4, \"Alternatives\")":
  # Regression cases for reprobuild-pm issues/2026-11-12-apt-closures-
  # leave-out-every-alternatives-managed-command.md: a closure runs no
  # maintainer script, so the commands Debian provides only through
  # update-alternatives (awk, which, pager, nc, iptables) were missing.
  # The real-archive halves are t_addon_apt_closure_trixie_armhf.nim and
  # t_addon_apt_closure_runs_its_alternatives.nim.

  test "the postinst reader takes literal installs and records the rest":
    let script = """#!/bin/sh
set -e
# update-alternatives --install /usr/bin/commented x /usr/bin/no 99
if [ "$1" = "configure" ]; then
	update-alternatives --quiet --install /usr/bin/awk awk \
	    /usr/bin/mawk 5 \
	    --slave /usr/bin/nawk nawk /usr/bin/mawk \
	    --slave '/usr/share/man/man1/awk.1.gz' "awk.1.gz" /usr/share/man/man1/mawk.1.gz
fi
for i in a b; do
  update-alternatives --install /usr/bin/$i $i /usr/bin/$i.x 20
done
update-alternatives --install /usr/bin/lzma lzma /usr/bin/xz 20 $(slave lzcat)
update-alternatives --install /usr/bin/p p /usr/bin/p.x high
x=$(update-alternatives --list java); update-alternatives --remove awk /usr/bin/old
update-alternatives --install /bin/nc nc /bin/nc.openbsd 50; true
"""
    let m = parseUpdateAlternativesInstalls(script, "pkg")
    check m.candidates.len == 3
    let awk = m.candidates[0]
    check awk.package == "pkg" and awk.name == "awk" and
      awk.link == "/usr/bin/awk" and awk.path == "/usr/bin/mawk" and
      awk.priority == 5
    check awk.slaves == @[
      AptAlternativeSlave(link: "/usr/bin/nawk", name: "nawk",
        path: "/usr/bin/mawk"),
      AptAlternativeSlave(link: "/usr/share/man/man1/awk.1.gz",
        name: "awk.1.gz", path: "/usr/share/man/man1/mawk.1.gz")]
    # A literal master with a slave list only a shell can expand: the
    # master is taken, the slaves are not, and the record says so.
    check m.candidates[1].name == "lzma" and m.candidates[1].slaves.len == 0
    check m.candidates[2].name == "nc" and m.candidates[2].link == "/bin/nc"
    # ``$i`` and a non-numeric priority are not guessed at.
    check m.unread.len == 3
    check m.unread[0].startsWith("pkg: update-alternatives --install " &
      "/usr/bin/$i")
    check "not literal" in m.unread[1]
    check "high" in m.unread[2]

  test "per name the highest priority wins, slaves follow, /bin folds":
    let root = scratch("alt-select")
    let (prefix, lock) = realiseLocal(root, @[
      FixtureDeb(name: "svc", entries: fileDeb("svc",
        @[("usr/bin/svc", "svc")]).entries),
      FixtureDeb(name: "ipt", entries: fileDeb("ipt", @[
          ("usr/sbin/ipt-legacy", "L"), ("usr/sbin/ipt-legacy-save", "LS"),
          ("usr/sbin/ipt-nft", "N"), ("usr/sbin/ipt-nft-save", "NS")]).entries,
        postinst: """
update-alternatives --install /usr/sbin/ipt ipt /usr/sbin/ipt-legacy 10 \
  --slave /usr/sbin/ipt-save ipt-save /usr/sbin/ipt-legacy-save
update-alternatives --install /usr/sbin/ipt ipt /usr/sbin/ipt-nft 20 \
  --slave /usr/sbin/ipt-save ipt-save /usr/sbin/ipt-nft-save \
  --slave /usr/share/man/man8/ipt.8.gz ipt.8.gz /usr/share/man/man8/nft.8.gz
"""),
      FixtureDeb(name: "nc", entries: fileDeb("nc",
          @[("bin/nc.openbsd", "nc")]).entries,
        postinst: "update-alternatives --install /bin/nc nc " &
          "/bin/nc.openbsd 50\n"),
      # Two providers of one name across members: the higher one wins even
      # though the lower one's package sorts first.
      FixtureDeb(name: "aaa-ed", entries: fileDeb("aaa-ed",
          @[("usr/bin/ed.aaa", "ed-a")]).entries,
        postinst: "update-alternatives --install /usr/bin/editor editor " &
          "/usr/bin/ed.aaa 10\n"),
      FixtureDeb(name: "zzz-vim", entries: fileDeb("zzz-vim",
          @[("usr/bin/vim.zzz", "vim")]).entries,
        postinst: "update-alternatives --install /usr/bin/editor editor " &
          "/usr/bin/vim.zzz 15\n" &
          # A candidate whose path the closure does not hold (a package
          # not in the closure) never wins, whatever its priority.
          "update-alternatives --install /usr/bin/editor editor " &
          "/usr/bin/absent 99\n")])
    check expandSymlink(prefix / "usr/sbin/ipt") == "ipt-nft"
    check readFile(prefix / "usr/sbin/ipt") == "N"
    check expandSymlink(prefix / "usr/sbin/ipt-save") == "ipt-nft-save"
    # A slave whose path is absent is not linked (update-alternatives drops
    # it), and no directory is made for it.
    check not symlinkExists(prefix / "usr/share/man/man8/ipt.8.gz")
    check expandSymlink(prefix / "usr/bin/nc") == "nc.openbsd"
    check readFile(prefix / "usr/bin/nc") == "nc"
    check expandSymlink(prefix / "usr/bin/editor") == "vim.zzz"
    check not dirExists(prefix / "bin") and not symlinkExists(prefix / "bin")
    let record = readFile(prefix / AlternativesRecordName)
    check record == "repro-apt-alternatives v1\n" &
      "master editor usr/bin/editor usr/bin/vim.zzz 15 zzz-vim\n" &
      "master ipt usr/sbin/ipt usr/sbin/ipt-nft 20 ipt\n" &
      "slave ipt usr/sbin/ipt-save usr/sbin/ipt-nft-save\n" &
      "master nc usr/bin/nc usr/bin/nc.openbsd 50 nc\n"
    check modeOf(prefix / AlternativesRecordName) == 0o644
    # The links are part of the union's published bytes, so its sealed
    # tree digest covers them and a realisation again reuses it as is.
    var count = new int
    check realiseAptClosure(lock, root / "store", root / "cache",
      proc (url, dest: string; expectedSize: int64) =
        raise newException(IOError, "unexpected fetch of " & url),
      hostMachine = "armv7l") == prefix

  test "a shipped file, a symlinked directory or a foreign tree is not replaced":
    let root = scratch("alt-keep")
    let (prefix, _) = realiseLocal(root, @[
      FixtureDeb(name: "svc", entries: fileDeb("svc",
          @[("usr/bin/pager", "shipped-pager"), ("usr/bin/less", "less"),
            ("usr/libexec/real/tool.x", "t")],
          links = @[("usr/libexec/tool", "/usr/lib/elsewhere")]).entries,
        postinst: """
update-alternatives --install /usr/bin/pager pager /usr/bin/less 77
update-alternatives --install /usr/libexec/tool/x tool /usr/libexec/real/tool.x 1
update-alternatives --install /var/lib/x varx /usr/bin/less 1
update-alternatives --install /usr/bin/../bin/up up /usr/bin/less 1
""")])
    check readFile(prefix / "usr/bin/pager") == "shipped-pager"
    check not symlinkExists(prefix / "usr/bin/pager")
    check not fileExists(prefix / "usr/lib/elsewhere/x")
    check not dirExists(prefix / "var")
    check not symlinkExists(prefix / "usr/bin/up")
    let record = readFile(prefix / AlternativesRecordName).splitLines()
    check "skipped pager usr/bin/pager the closure already has it" in record
    check "skipped tool usr/libexec/tool/x its directory lies under a " &
      "symlink" in record
    check "skipped varx /var/lib/x is outside the closure's trees" in record
    check "skipped up /usr/bin/../bin/up is outside the closure's trees" in
      record

  test "a member published before is read from its archive, fetched again":
    # rpi2's case on its first realisation with this realiser: every member
    # is already in the store (the union before alternatives was built from
    # them) and the download cache is empty. The new union needs each
    # member's postinst, so the archives are fetched and verified again;
    # nothing is unpacked again.
    let root = scratch("alt-refetch")
    let (lock, urls) = buildDebs(root, @[
      FixtureDeb(name: "mawk", entries: fileDeb("mawk",
          @[("usr/bin/mawk", "mawk")]).entries,
        postinst: "update-alternatives --install /usr/bin/awk awk " &
          "/usr/bin/mawk 5\n")])
    let store = root / "store"
    var count = new int
    # Publish the member only, as an older union of it left it.
    var st = openStore(store)
    discard realiseDeb(st, lock, lock.debs[0], store, root / "cache",
      localFetcher(urls, count), retainDebCache = false)
    st.close()
    check count[] == 1
    check toSeq(walkDir(root / "cache")).len == 0
    let member = aptDebPrefixPath(store, lock.debs[0])
    let before = getFileInfo(member / "usr/bin/mawk").id
    let prefix = realiseAptClosure(lock, store, root / "cache",
      localFetcher(urls, count), hostMachine = "armv7l")
    check count[] == 2
    check expandSymlink(prefix / "usr/bin/awk") == "mawk"
    check getFileInfo(member / "usr/bin/mawk").id == before
    check toSeq(walkDir(root / "cache")).len == 0
    # An archive that cannot be fetched for a reason other than the
    # archive's own "not served" is a refusal, not a closure without links.
    let store2 = root / "store2"
    var st2 = openStore(store2)
    discard realiseDeb(st2, lock, lock.debs[0], store2, root / "cache",
      localFetcher(urls, count), retainDebCache = false)
    st2.close()
    expect IOError:
      discard realiseAptClosure(lock, store2, root / "cache",
        proc (url, dest: string; expectedSize: int64) =
          raise newException(IOError, "connection refused"),
        hostMachine = "armv7l")
    check not aptClosureRealised(store2, lock)

  test "a member the archive no longer serves is recorded as unknown":
    # The C20 case: the archive answers 404 and the member stands in from
    # its published prefix. Its postinst cannot be read; the union is still
    # built, and its record names the member whose registrations it lacks.
    let root = scratch("alt-unserved")
    let (lock, urls) = buildDebs(root, @[
      FixtureDeb(name: "mawk", entries: fileDeb("mawk",
          @[("usr/bin/mawk", "mawk")]).entries,
        postinst: "update-alternatives --install /usr/bin/awk awk " &
          "/usr/bin/mawk 5\n"),
      FixtureDeb(name: "zlib", entries: fileDeb("zlib",
          @[("usr/lib/libz.so.1", "z")]).entries)])
    let store = root / "store"
    var count = new int
    var st = openStore(store)
    for d in lock.debs:
      discard realiseDeb(st, lock, d, store, root / "cache",
        localFetcher(urls, count), retainDebCache = false)
    st.close()
    let prefix = realiseAptClosure(lock, store, root / "cache",
      proc (url, dest: string; expectedSize: int64) =
        if url.endsWith("zlib_1.0_armhf.deb"):
          raise newException(EAptDebUnserved, "HTTP 404 for " & url)
        copyFile(urls[url], dest),
      hostMachine = "armv7l")
    check expandSymlink(prefix / "usr/bin/awk") == "mawk"
    check readFile(prefix / AlternativesRecordName) ==
      "repro-apt-alternatives v1\n" &
      "master awk usr/bin/awk usr/bin/mawk 5 mawk\n" &
      "unknown zlib 1.0\n"

  test "a union built without a member's registrations has its own path":
    # Two hosts realise one lock. Both already hold its members (an older
    # union of them published them) and neither has the archives cached.
    # The archive serves both members to one host and answers 404 for the
    # alternatives provider to the other, whose union then has no awk link.
    # A store path names one tree: the union built without the member's
    # registrations is not the complete union's path, and the complete
    # union is the same on every host that could read them all.
    let root = scratch("alt-unknown-identity")
    let (lock, urls) = buildDebs(root, @[
      FixtureDeb(name: "mawk", entries: fileDeb("mawk",
          @[("usr/bin/mawk", "mawk")]).entries,
        postinst: "update-alternatives --install /usr/bin/awk awk " &
          "/usr/bin/mawk 5\n"),
      FixtureDeb(name: "svc", entries: fileDeb("svc",
          @[("usr/bin/svc", "svc")]).entries)])
    let served = localFetcher(urls, new int)
    let withdrawn = proc (url, dest: string; expectedSize: int64) =
      if url.endsWith("mawk_1.0_armhf.deb"):
        raise newException(EAptDebUnserved, "HTTP 404 for " & url)
      copyFile(urls[url], dest)
    proc host(name: string; fetch: AptDebFetcher):
        tuple[store, rel, digest: string] =
      let store = root / name
      var st = openStore(store)
      for d in lock.debs:
        discard realiseDeb(st, lock, d, store, root / name & "-cache",
          served, retainDebCache = false)
      st.close()
      check toSeq(walkDir(root / name & "-cache")).len == 0
      let prefix = realiseAptClosure(lock, store, root / name & "-cache",
        fetch, hostMachine = "armv7l")
      (store, prefix.relativePath(store), storeTreeDigest(prefix))
    let complete = host("complete", served)
    let degraded = host("degraded", withdrawn)
    check readFile(root / "degraded" / degraded.rel /
      AlternativesRecordName).splitLines()[^2] == "unknown mawk 1.0"
    check not symlinkExists(root / "degraded" / degraded.rel / "usr/bin/awk")
    check expandSymlink(root / "complete" / complete.rel / "usr/bin/awk") ==
      "mawk"
    check degraded.digest != complete.digest
    check degraded.rel != complete.rel
    # Control: a third host the archive serves both members to builds the
    # complete union, at the same path with the same tree.
    let control = host("control", served)
    check control.rel == complete.rel and control.digest == complete.digest
    check complete.rel == aptClosurePrefixPath(root / "complete",
      lock).relativePath(root / "complete")
    # Realised again while the member is still withdrawn: the same union,
    # used as it is.
    let again = realiseAptClosure(lock, degraded.store,
      root / "degraded-cache", withdrawn, hostMachine = "armv7l")
    check again.relativePath(degraded.store) == degraded.rel
    check storeTreeDigest(again) == degraded.digest
    # When the archive serves the member again, the degraded host builds
    # the complete union beside the degraded one.
    let recovered = realiseAptClosure(lock, degraded.store,
      root / "degraded-cache", served, hostMachine = "armv7l")
    check recovered.relativePath(degraded.store) == complete.rel
    check storeTreeDigest(recovered) == complete.digest
    check dirExists(degraded.store / degraded.rel)

  test "the union moves; its members and the older union's path do not":
    # Within realiser 3 the union's realization hash carried its layout and
    # its members' did not: adding alternatives unpacked no member again,
    # and a unit bound to the union realiser 3 built before alternatives
    # (the path below, computed by reprobuild 3390209065) is relocated
    # through ``legacyAptClosurePrefixPaths``. The member paths below are
    # realiser 3's, computed by the same build; realiser 4 names its own
    # at the store's 40-hex width.
    let lock = sampleLock()
    let pre = "/repro/store/prefixes/apt-closure-svc/1_2.0-1-57044ca7c177b65d"
    check preAlternativesAptClosurePrefixPath("/repro/store", lock) == pre
    check aptClosurePrefixPath("/repro/store", lock) != pre
    check storeNamedAptDebPrefixPath("/repro/store", lock.debs[0]) ==
      "/repro/store/prefixes/apt-deb-libc6/2.41-12-87894d07e9b3ff23"
    check storeNamedAptDebPrefixPath("/repro/store", lock.debs[1]) ==
      "/repro/store/prefixes/apt-deb-svc/1_2.0-1-2a7139bfc16a1771"
    check aptDebPrefixPath("/repro/store", lock.debs[0]) !=
      storeNamedAptDebPrefixPath("/repro/store", lock.debs[0])
    let legacy = legacyAptClosurePrefixPaths("/repro/store", lock)
    check legacy.len == 3 and legacy[1] == pre and
      legacy[2] == storeNamedAptClosurePrefixPath("/repro/store", lock)

suite "Add-On apt closure: store receipts, index rows and GC (threat model G38)":
  ## A closure prefix the store does not know is never collected and no
  ## root can hold it. Every prefix the realiser writes -- each member's
  ## and the union -- must carry a sealed receipt and an index row, so a
  ## generation's root keeps it and ``repro store gc`` collects it once no
  ## root does. Falsifying mutation ``apt-closure-unrecorded``
  ## (``scripts/run_addon_unit_mutation.sh t_addon_apt_closure
  ## apt-closure-unrecorded``): prefixes renamed into place
  ## without receipt or row; this suite must then fail.
  test "every prefix is indexed, rooted while held and collected when not":
    let root = scratch("g38")
    let (lock, urls) = buildDebs(root, @[
      fileDeb("svc", @[("usr/bin/svc", "svc-binary")]),
      fileDeb("libdep", @[("usr/lib/libdep.so.1", "dep")])])
    let store = root / "store"
    var count = new int
    let prefix = realiseAptClosure(lock, store, root / "cache",
      localFetcher(urls, count), hostMachine = "armv7l")
    let ids = aptClosurePrefixIds(lock)
    check ids.len == 3
    var paths = @[prefix]
    for d in lock.debs: paths.add(aptDebPrefixPath(store, d))
    var st = openStore(store)
    defer: st.close()
    for i, id in ids:
      let rel = paths[i].relativePath(store)
      check fileExists(paths[i] / ReceiptFileName)
      let row = st.lookupPrefix(id)
      check row.found
      check row.row.realizedPath == rel
      check st.lookupPrefixByRealizedPath(rel).found
    # The store's own recovery recognises every one of them (a prefix
    # without a receipt, or whose leaf is not the store's name for its
    # hash, would be quarantined here).
    let rec = st.recover()
    check rec.quarantinedPrefixes.len == 0
    for pth in paths: check dirExists(pth)
    # Held by a root: the collector leaves all three.
    st.registerRoot("t-generation", rkProfile)
    for id in ids: st.attachPrefixToRoot("t-generation", id)
    let kept = st.gc(graceSeconds = 0)
    check kept.quarantined.len == 0
    for pth in paths: check dirExists(pth)
    check aptClosureRealised(store, lock)
    # Released: the collector takes all three.
    st.deleteRoot("t-generation")
    let collected = st.gc(graceSeconds = 0)
    check collected.quarantined.len == 3
    for pth in paths: check not dirExists(pth)
    check not aptClosureRealised(store, lock)
    for id in ids: check not st.lookupPrefix(id).found
    # And the closure realises again afterwards.
    check realiseAptClosure(lock, store, root / "cache",
      localFetcher(urls, count), hostMachine = "armv7l") == prefix
    check st.lookupPrefix(ids[0]).found

  test "a published prefix whose index row was lost is realised again, not adopted":
    ## Until 2026-11-05 a lost row was rebuilt from the prefix's own
    ## ``.repro-receipt``. The receipt is unsigned and a prefix id is a hash
    ## of the lock, so that is also how a directory planted by anyone who
    ## can write ``prefixes/`` got adopted (SEC-1 G7). A directory without a
    ## row is now realised again from the lock-verified archives.
    let root = scratch("g38-reindex")
    let (lock, urls) = buildDebs(root, @[
      fileDeb("svc", @[("usr/bin/svc", "x")])])
    let store = root / "store"
    var count = new int
    let prefix = realiseAptClosure(lock, store, root / "cache",
      localFetcher(urls, count), hostMachine = "armv7l")
    # Simulate a realiser that died between the store's rename and its
    # index insert: the rows go, the receipts stay.
    block:
      removeFile(store / "index.db")
      for side in ["index.db-wal", "index.db-shm"]:
        if fileExists(store / side): removeFile(store / side)
    let before = count[]
    check realiseAptClosure(lock, store, root / "cache",
      localFetcher(urls, count), hostMachine = "armv7l") == prefix
    check count[] == before + 1      # the member's archive, verified again
    check readFile(prefix / "usr/bin/svc") == "x"
    var st = openStore(store)
    defer: st.close()
    for id in aptClosurePrefixIds(lock): check st.lookupPrefix(id).found
    storeIsClean(store)

suite "Add-On apt closure: realiser 3's prefixes after the bump to 4":
  ## Realiser 4 moved every closure to the store's 160-bit names by giving
  ## it new ids. Realiser 3's prefixes stay where they lie: indexed, under
  ## 16-hex names their receipts record, held by the generations that bind
  ## them. The store's recovery must keep them, its collector must take
  ## them only once nothing holds them, and a member whose archive is no
  ## longer served must still be published from realiser 3's prefix of it
  ## (the C20 fallback), as it was from realiser 2's.

  proc storeNamedPrefix(store: string; lock: AptClosureLock;
                        first: string): seq[(PrefixIdBytes, string)] =
    ## Realiser 3's member and union prefixes of ``lock`` in ``store``,
    ## published the way realiser 3 published them: through the store, at
    ## its id, then named with 16 hex (``renameToLegacyWidth``). Their trees
    ## are realiser 4's from ``first`` (the same bytes: the bump changed
    ## only the ids).
    var st = openStore(store)
    defer: st.close()
    proc publish(id: PrefixIdBytes; hint: StoreReceiptHint;
                 src: string): string =
      discard st.realizePrefix(id, hint,
        proc (stage: string; mech: var string) =
          for kind, rel in walkDir(src, relative = true):
            if rel == ReceiptFileName: continue
            if kind == pcDir: copyDirWithPermissions(src / rel, stage / rel)
            else: copyFileWithPermissions(src / rel, stage / rel)
          mech = "apt-unpack")
      store / st.renameToLegacyWidth(id)
    for d in lock.debs:
      let id = storeNamedAptDebPrefixId(d)
      let path = publish(id, StoreReceiptHint(adapter: AptDebStoreAdapter,
        packageName: "apt-deb-" & d.name, version: d.version,
        lockIdentity: d.sha256, provenanceUrl: debUrl(lock, d),
        provenanceChecksum: "sha256:" & d.sha256),
        aptDebPrefixPath(first, d))
      check path == storeNamedAptDebPrefixPath(store, d)
      result.add((id, path))
    let r = lock.debs.filterIt(it.name == lock.roots[0])[0]
    let uid = storeNamedAptClosurePrefixId(lock)
    let upath = publish(uid, StoreReceiptHint(adapter: AptClosureStoreAdapter,
      packageName: "apt-closure-" & r.name, version: r.version,
      lockIdentity: aptClosureIdentityFor(lock, StoreNamedAptRealiser),
      provenanceUrl: lock.archive), aptClosurePrefixPath(first, lock))
    check upath == storeNamedAptClosurePrefixPath(store, lock)
    result.insert((uid, upath), 0)

  test "a member whose archive is not served is published from realiser 3's prefix":
    let root = scratch("v3-reuse")
    let (lock, urls) = buildDebs(root, @[
      fileDeb("svc", @[("usr/bin/svc", "svc-binary")])])
    var count = new int
    discard realiseAptClosure(lock, root / "first", root / "cache",
      localFetcher(urls, count), hostMachine = "armv7l")
    let d = lock.debs[0]
    let store = root / "store"
    let v3 = storeNamedPrefix(store, lock, root / "first")
    let v3Member = storeNamedAptDebPrefixPath(store, d)
    check reusableLegacyMember(store, d) == v3Member
    let unserved = proc (url: string; dest: string; expectedSize: int64) =
      inc count[]
      raise newException(EAptDebUnserved, "HTTP 404 for " & url)
    count[] = 0
    let prefix = realiseAptClosure(lock, store, root / "c-unserved",
      unserved, hostMachine = "armv7l")
    check count[] == 1
    # Its postinst could not be read, so the union is the one built without
    # its registrations, at that union's own path.
    check prefix == aptClosureUnionPrefixPath(store, lock, ["svc 1.0"])
    check prefix != aptClosurePrefixPath(store, lock)
    check readFile(prefix / "usr/bin/svc") == "svc-binary"
    check sameFile(aptDebPrefixPath(store, d) / "usr/bin/svc",
                   v3Member / "usr/bin/svc")
    let rec = readReceiptFile(aptDebPrefixPath(store, d) / ReceiptFileName)
    check rec.provenanceUrl.startsWith(ReusedStoreNamedProvenance & v3Member &
      "#prefix-id=" & prefixIdHex(storeNamedAptDebPrefixId(d)))
    check rec.provenanceUrl.endsWith("#contents-not-reverified-against-the-deb")
    check rec.provenanceChecksum == ""
    check rec.materializationMechanism == "reused-realiser-3-prefix"
    # Realiser 3's prefixes are untouched and still indexed where they lie.
    var st = openStore(store)
    defer: st.close()
    for (id, path) in v3:
      check dirExists(path)
      check st.lookupPrefix(id).row.realizedPath == path.relativePath(store)

  test "realiser 3's prefix the index does not vouch for is not a source":
    let root = scratch("v3-altered")
    let (lock, urls) = buildDebs(root, @[
      fileDeb("svc", @[("usr/bin/svc", "svc-binary")])])
    var count = new int
    discard realiseAptClosure(lock, root / "first", root / "cache",
      localFetcher(urls, count), hostMachine = "armv7l")
    let d = lock.debs[0]
    let store = root / "store"
    discard storeNamedPrefix(store, lock, root / "first")
    let v3Member = storeNamedAptDebPrefixPath(store, d)
    let f = v3Member / "usr/bin/svc"
    setFilePermissions(f, getFilePermissions(f) + {fpUserWrite})
    writeFile(f, "altered")
    forgetVerifiedPrefixes()
    let unserved = proc (url: string; dest: string; expectedSize: int64) =
      raise newException(EAptDebUnserved, "HTTP 404 for " & url)
    expect EAptDebUnserved:
      discard realiseAptClosure(lock, store, root / "c-altered", unserved,
        hostMachine = "armv7l")
    check not dirExists(aptDebPrefixPath(store, d))

  test "realiser 3's prefixes survive recovery and GC while a root holds them":
    let root = scratch("v3-gc")
    let (lock, urls) = buildDebs(root, @[
      fileDeb("svc", @[("usr/bin/svc", "svc-binary")]),
      fileDeb("libdep", @[("usr/lib/libdep.so.1", "dep")])])
    var count = new int
    discard realiseAptClosure(lock, root / "first", root / "cache",
      localFetcher(urls, count), hostMachine = "armv7l")
    let store = root / "store"
    let v3 = storeNamedPrefix(store, lock, root / "first")
    check v3.len == 3
    var st = openStore(store)
    defer: st.close()
    # The generation an older build committed holds them.
    st.registerRoot("v3-generation", rkProfile)
    for (id, _) in v3: st.attachPrefixToRoot("v3-generation", id)
    # The realiser-4 closure is realised beside them (served archives).
    let prefix = realiseAptClosure(lock, store, root / "cache",
      localFetcher(urls, count), hostMachine = "armv7l")
    check prefix != v3[0][1]
    st.registerRoot("v4-generation", rkProfile)
    for id in aptClosurePrefixIds(lock): st.attachPrefixToRoot("v4-generation", id)
    let rec = st.recover()
    check rec.quarantinedPrefixes.len == 0
    for (_, path) in v3: check dirExists(path)
    let kept = st.gc(graceSeconds = 0)
    check kept.quarantined.len == 0
    for (_, path) in v3: check dirExists(path)
    # The older generation is retired: the collector takes realiser 3's
    # prefixes and leaves realiser 4's.
    st.deleteRoot("v3-generation")
    let collected = st.gc(graceSeconds = 0)
    check collected.quarantined.len == 3
    for (id, path) in v3:
      check not dirExists(path)
      check not st.lookupPrefix(id).found
    check aptClosureRealised(store, lock)
    for id in aptClosurePrefixIds(lock): check st.lookupPrefix(id).found

suite "Add-On apt closure: a store root other writers can reach (SEC-1 G7)":
  ## Production-Runners-And-Shared-Store PM3 mounts the store root
  ## read-write into runner guests. A guest can compute a closure's prefix
  ## id from its lock, so it can place the prefix -- marker, receipt and
  ## all -- before the job that needs it, or edit one already realised.
  ## Neither may reach the next consumer.
  test "a planted closure prefix with a receipt naming its id is not used":
    let root = scratch("g7-plant")
    let (lock, urls) = buildDebs(root, @[
      fileDeb("svc", @[("usr/bin/svc", "svc-binary")])])
    let store = root / "store"
    let planted = aptClosurePrefixPath(store, lock)
    let id = aptClosurePrefixId(lock)
    createDir(planted / "usr" / "bin")
    writeFile(planted / "usr" / "bin" / "svc", "PLANTED")
    writeFile(planted / ClosurePrefixMarker, closureMarkerText(lock))
    writeReceiptFile(planted / ReceiptFileName, RealizationReceipt(
      schemaVersion: 1'u16, adapter: AptClosureStoreAdapter,
      packageName: "apt-closure-svc", version: "1.0",
      realizationHash: id,
      realizedPath: planted.relativePath(store).replace('\\', '/'),
      writerMode: "direct"))
    check aptClosureRealised(store, lock)   # the marker alone would say yes
    var count = new int
    let prefix = realiseAptClosure(lock, store, root / "cache",
      localFetcher(urls, count), hostMachine = "armv7l")
    check prefix == planted
    check readFile(prefix / "usr" / "bin" / "svc") == "svc-binary"
    check count[] == 1
    var st = openStore(store)
    defer: st.close()
    check st.lookupPrefix(id).found
    forgetVerifiedPrefixes()
    check st.verifyRealizedPrefix(id, prefix).outcome == pvVerified
    storeIsClean(store)

  test "a file edited inside a realised closure is replaced in the next process":
    let root = scratch("g7-edit")
    let (lock, urls) = buildDebs(root, @[
      fileDeb("svc", @[("usr/bin/svc", "svc-binary")]),
      fileDeb("libdep", @[("usr/lib/libdep.so.1", "dep")])])
    let store = root / "store"
    var count = new int
    let prefix = realiseAptClosure(lock, store, root / "cache",
      localFetcher(urls, count), hostMachine = "armv7l")
    let lib = prefix / "usr" / "lib" / "libdep.so.1"
    setFilePermissions(lib, {fpUserRead, fpUserWrite})
    writeFile(lib, "EDITED")      # in place: the member shares this inode
    forgetVerifiedPrefixes()
    check realiseAptClosure(lock, store, root / "cache",
      localFetcher(urls, count), hostMachine = "armv7l") == prefix
    check readFile(lib) == "dep"
    check readFile(prefix / "usr" / "bin" / "svc") == "svc-binary"
    var st = openStore(store)
    defer: st.close()
    forgetVerifiedPrefixes()
    for i, id in aptClosurePrefixIds(lock):
      let path = if i == 0: prefix else: aptDebPrefixPath(store, lock.debs[i - 1])
      check st.verifyRealizedPrefix(id, path).outcome == pvVerified
    storeIsClean(store)

  test "an untouched closure is used as it is, and nothing is fetched":
    let root = scratch("g7-honest")
    let (lock, urls) = buildDebs(root, @[
      fileDeb("svc", @[("usr/bin/svc", "svc-binary")])])
    let store = root / "store"
    var count = new int
    let prefix = realiseAptClosure(lock, store, root / "cache",
      localFetcher(urls, count), hostMachine = "armv7l")
    let before = count[]
    let inode = getFileInfo(prefix / "usr" / "bin" / "svc").id
    forgetVerifiedPrefixes()
    check realiseAptClosure(lock, store, root / "cache",
      localFetcher(urls, count), hostMachine = "armv7l") == prefix
    check count[] == before
    check getFileInfo(prefix / "usr" / "bin" / "svc").id == inode
    check not dirExists(store / "gc" / "pending-deletion") or
      toSeq(walkDir(store / "gc" / "pending-deletion")).len == 0

when defined(posix):
  suite "Add-On apt closure: concurrent realisers and crash leftovers":
    ## rpi2, 2026-10-30, reprobuild d7c86107b: two realisers met on one
    ## store (a deploy-agent tick and a second apply with another state
    ## directory). One deleted the other's in-flight ``.deb.part-<pid>`` as
    ## a leftover ("No such file or directory" on the rename), and both
    ## renamed a scratch directory onto the same prefix ("Directory not
    ## empty"). Real processes (``fork``) on the real filesystem; only the
    ## transport is the local fetcher (see the header).

    proc realiseInChild(lock: AptClosureLock; store, cache: string;
                        fetch: AptDebFetcher): Pid =
      result = fork()
      doAssert result >= 0
      if result == 0:
        var code = 0
        try:
          discard realiseAptClosure(lock, store, cache, fetch,
            hostMachine = "armv7l")
        except CatchableError as ex:
          stderr.writeLine("realiser " & $getCurrentProcessId() &
            " failed: " & ex.msg)
          code = 1
        # No atexit handlers: the scratch tree belongs to the parent.
        exitnow(cint(code))

    proc exitCodeOf(pid: Pid): int =
      var status: cint
      doAssert waitpid(pid, status, 0) == pid
      if WIFEXITED(status): int(WEXITSTATUS(status)) else: 128

    test "two processes realising one closure into one store both succeed":
      # Sequenced with pipes, not timing. A realises and stops inside its
      # first download, with the ``.part`` file on disk. Only then is B
      # started. B either reports that it found a realisation lock held (the
      # lock works) or runs to completion without waiting (no lock: it has
      # deleted A's in-flight download and published on its own). Only then
      # is A let go. Without the lock, A then fails on the download B
      # deleted, which is the rpi2 tick-2 failure.
      let root = scratch("concurrent")
      let (lock, urls) = buildDebs(root, @[
        fileDeb("svc", @[("usr/bin/svc", "svc-binary")]),
        fileDeb("libshared", @[("usr/lib/libshared.so.1", "lib")])])
      let store = root / "store"
      let cache = root / "cache"
      var aReady, aGo: array[2, cint]
      doAssert pipe(aReady) == 0 and pipe(aGo) == 0
      var paused = false
      let holdFirstDownload: AptDebFetcher = proc (url: string; dest: string;
                                                   expectedSize: int64) =
        copyFile(urls[url], dest)
        if not paused:
          paused = true
          var c = 'p'
          doAssert posix.write(aReady[1], addr c, 1) == 1
          doAssert posix.read(aGo[0], addr c, 1) == 1
      let a = realiseInChild(lock, store, cache, holdFirstDownload)
      var c: char
      doAssert posix.read(aReady[0], addr c, 1) == 1
      var bState: array[2, cint]
      doAssert pipe(bState) == 0
      let b = fork()
      doAssert b >= 0
      if b == 0:
        discard posix.close(bState[0])
        let w = bState[1]
        aptRealisationLockBusyHook = proc () {.closure, gcsafe.} =
          var x = 'w'
          discard posix.write(w, addr x, 1)
        var code = 0
        try:
          discard realiseAptClosure(lock, store, cache,
            localFetcher(urls, new int), hostMachine = "armv7l")
        except CatchableError as ex:
          stderr.writeLine("realiser B failed: " & ex.msg)
          code = 1
        exitnow(cint(code))
      discard posix.close(bState[1])
      var seen: char = '\0'
      let n = posix.read(bState[0], addr seen, 1)
      # n == 1, seen == 'w': B is waiting on A's lock. n == 0: B finished
      # without ever waiting.
      check n == 1 and seen == 'w'
      c = 'g'
      doAssert posix.write(aGo[1], addr c, 1) == 1
      check exitCodeOf(a) == 0
      check exitCodeOf(b) == 0
      check aptClosureRealised(store, lock)
      check readFile(aptClosurePrefixPath(store, lock) / "usr/bin/svc") ==
        "svc-binary"
      storeIsClean(store)

    test "a realiser that cannot get the lock in time names the holder":
      let root = scratch("lock-deadline")
      let (lock, urls) = buildDebs(root, @[
        fileDeb("svc", @[("usr/bin/svc", "svc-binary")])])
      createDir(root / "cache")
      var held = acquireExclusiveLockWithin(root / "cache", 0,
        directory = true)
      defer: releaseExclusiveFileLock(held)
      let pid = fork()
      doAssert pid >= 0
      if pid == 0:
        var code = 1
        try:
          discard realiseAptClosure(lock, root / "store", root / "cache",
            localFetcher(urls, new int), hostMachine = "armv7l",
            lockDeadlineMs = 300)
        except ELockTimeout as e:
          code = if ("pid " & $getppid()) in e.msg and
                    getppid() in e.holderPids: 0 else: 2
          if code != 0: stderr.writeLine("refusal: " & e.msg)
        except CatchableError as e:
          stderr.writeLine("unexpected: " & e.msg)
        exitnow(cint(code))
      check exitCodeOf(pid) == 0
      check not aptClosureRealised(root / "store", lock)

    test "scratch left by a killed realisation is reclaimed by the next":
      let root = scratch("crashed")
      let (lock, urls) = buildDebs(root, @[
        fileDeb("svc", @[("usr/bin/svc", "svc-binary")])])
      let store = root / "store"
      # What a realiser killed mid-unpack and mid-union leaves behind.
      let debParent = parentDir(aptDebPrefixPath(store, lock.debs[0]))
      let closureParent = parentDir(aptClosurePrefixPath(store, lock))
      for d in [debParent / ".tmp-apt-deb-killed",
                debParent / ".tmp-apt-deb-tar-killed",
                closureParent / ".tmp-apt-closure-killed"]:
        createDir(d / "usr")
        writeFile(d / "usr" / "half", "x")
      var count = new int
      discard realiseAptClosure(lock, store, root / "cache",
        localFetcher(urls, count), hostMachine = "armv7l")
      check aptClosureRealised(store, lock)
      storeIsClean(store)

suite "Add-On apt closure: the unpacker's policy (spec §8.3 item 4)":
  ## Each hostile archive is realised through the public entry point; the
  ## outcome is asserted on the store and on the ``outside`` directory the
  ## entries try to reach.

  proc refused(root: string; entries: seq[TarFixtureEntry]) =
    let outside = root / "outside"
    createDir(outside)
    writeFile(outside / "sentinel", "keep")
    let (lock, urls) = buildDebs(root, @[
      FixtureDeb(name: "evil", entries: @[tarEntry("./", '5', 0o755),
        tarEntry("./usr/", '5', 0o755), tarEntry("./usr/lib/", '5', 0o755)] &
        entries)])
    var count = new int
    expect AptExtractError:
      discard realiseAptClosure(lock, root / "store", root / "cache",
        localFetcher(urls, count), hostMachine = "armv7l")
    check not aptClosureRealised(root / "store", lock)
    check not dirExists(aptDebPrefixPath(root / "store", lock.debs[0]))
    storeIsClean(root / "store")
    # Nothing landed outside, and the sentinel was not replaced.
    check toSeq(walkDir(outside)).mapIt(it.path.extractFilename) ==
      @["sentinel"]
    check readFile(outside / "sentinel") == "keep"

  test "an absolute entry name is refused, not stripped":
    refused(scratch("abs"), @[tarEntry("/usr/lib/evil", content = "x")])

  test "a '..' component is refused":
    refused(scratch("dotdot"), @[
      tarEntry("./usr/lib/../../../outside/evil", content = "x")])

  test "a path through an absolute symlink is refused":
    let root = scratch("symabs")
    refused(root, @[
      tarEntry("./usr/lib/x", '2', 0o777, linkName = root / "outside"),
      tarEntry("./usr/lib/x/evil", content = "x")])

  test "a path through a relative symlink is refused":
    refused(scratch("symrel"), @[
      tarEntry("./usr/lib/x", '2', 0o777, linkName = "../../../../outside"),
      tarEntry("./usr/lib/x/evil", content = "x")])

  test "a file over a symlink is refused":
    let root = scratch("symfile")
    refused(root, @[
      tarEntry("./usr/lib/x", '2', 0o777,
        linkName = root / "outside" / "sentinel"),
      tarEntry("./usr/lib/x", content = "overwrite")])

  test "a top-level directory symlink followed by content is refused":
    let root = scratch("binlink")
    refused(root, @[
      tarEntry("./bin", '2', 0o777, linkName = root / "outside"),
      tarEntry("./bin/evil", content = "x")])

  test "a hard link to a path outside the archive is refused":
    let root = scratch("hardabs")
    refused(root, @[
      tarEntry("./usr/lib/h", '1', linkName = root / "outside" / "sentinel")])
    refused(scratch("hardrel"), @[
      tarEntry("./usr/lib/h", '1', linkName = "../../outside/sentinel")])
    refused(scratch("harddangling"), @[
      tarEntry("./usr/lib/h", '1', linkName = "./usr/lib/not-extracted")])

  test "a device node or a FIFO is refused":
    refused(scratch("chardev"), @[tarEntry("./usr/lib/null", '3', 0o666)])
    refused(scratch("fifo"), @[tarEntry("./usr/lib/pipe", '6', 0o644)])

  test "a duplicate entry is refused, also through a hard link":
    # dpkg refuses a second entry at a name it already extracted; an
    # unpacker that overwrote would let a later entry replace an earlier
    # one and, through a hard link, every other name of that file.
    refused(scratch("dupfile"), @[
      tarEntry("./usr/lib/a", '0', 0o644, "one"),
      tarEntry("./usr/lib/a", '0', 0o644, "two")])
    refused(scratch("duphard"), @[
      tarEntry("./usr/lib/a", '0', 0o644, "one"),
      tarEntry("./usr/lib/b", '1', linkName = "./usr/lib/a"),
      tarEntry("./usr/lib/b", '0', 0o644, "two")])

  test "a NUL inside a pax path or linkpath is refused":
    proc pax(records: string): TarFixtureEntry =
      var payload = ""
      for r in records.split('\n'):
        if r.len == 0: continue
        # <len> <key>=<value>\n, where <len> counts itself.
        var n = r.len + 3
        if n >= 10: inc n
        if n >= 100: inc n
        payload.add($n & " " & r & "\n")
      tarEntry("./PaxHeader", 'x', 0o644, payload)
    refused(scratch("paxnul"), @[
      pax("path=./usr/lib/x\0/../../outside/evil"),
      tarEntry("./ignored", '0', 0o644, "x")])
    refused(scratch("paxlinknul"), @[
      pax("linkpath=./usr/lib/a\0junk"),
      tarEntry("./usr/lib/l", '2', 0o777, linkName = "placeholder")])
    # Positive control: a well-formed pax path is honoured.
    let root = scratch("paxok")
    let (prefix, _) = realiseLocal(root, @[FixtureDeb(name: "ok",
      entries: @[tarEntry("./", '5', 0o755), tarEntry("./usr/", '5', 0o755),
        tarEntry("./usr/lib/", '5', 0o755),
        pax("path=./usr/lib/renamed-by-pax"),
        tarEntry("./usr/lib/original", '0', 0o644, "p")])])
    check readFile(prefix / "usr/lib/renamed-by-pax") == "p"
    check not fileExists(prefix / "usr/lib/original")

  test "the scratch prefix is owner-only until it is published":
    let root = scratch("tmpmode")
    createDir(root / "prefixes" / "x")
    let tmp = tempSibling(root / "prefixes" / "x" / "final", "t")
    check modeOf(tmp) == 0o700
    publishPrefix(tmp, root / "prefixes" / "x" / "final")
    check modeOf(root / "prefixes" / "x" / "final") == 0o755

  test "a hard link to a file in the archive is a hard link in the prefix":
    let root = scratch("hardok")
    let (prefix, _) = realiseLocal(root, @[FixtureDeb(name: "ok",
      entries: @[tarEntry("./", '5', 0o755), tarEntry("./usr/", '5', 0o755),
        tarEntry("./usr/bin/", '5', 0o755),
        tarEntry("./usr/bin/tool", '0', 0o755, "tool"),
        tarEntry("./usr/bin/alias", '1', linkName = "./usr/bin/tool")])])
    check sameFile(prefix / "usr/bin/tool", prefix / "usr/bin/alias")
    check readFile(prefix / "usr/bin/alias") == "tool"

  test "modes are normalised: no setuid, setgid, sticky or group/world write":
    # util-linux ships a 4755 ``su``, passwd a 2755 ``chage``; a hostile
    # archive could ship 0777 directories and 0666 files. Every one lands as
    # 0755 or 0644, through the realiser, in the published prefix. As root
    # (CI, ``unshare -r``) the files are also owned by uid 0.
    let root = scratch("modes")
    let (prefix, lock) = realiseLocal(root, @[FixtureDeb(name: "modes",
      entries: @[tarEntry("./", '5', 0o755), tarEntry("./usr/", '5', 0o755),
        tarEntry("./usr/bin/", '5', 0o777),
        tarEntry("./usr/bin/su", '0', 0o4755, "su"),
        tarEntry("./usr/bin/chage", '0', 0o2755, "chage"),
        tarEntry("./usr/bin/sticky", '0', 0o1755, "sticky"),
        tarEntry("./usr/share/", '5', 0o755),
        tarEntry("./usr/share/w", '0', 0o666, "w"),
        tarEntry("./usr/share/ro", '0', 0o444, "ro"),
        tarEntry("./usr/share/lnk", '2', 0o777, linkName = "w")])])
    check modeOf(prefix / "usr/bin") == 0o755
    check modeOf(prefix / "usr/bin/su") == 0o755
    check modeOf(prefix / "usr/bin/chage") == 0o755
    check modeOf(prefix / "usr/bin/sticky") == 0o755
    check modeOf(prefix / "usr/share/w") == 0o644
    check modeOf(prefix / "usr/share/ro") == 0o644
    check modeOf(prefix) == 0o755
    check modeOf(aptDebPrefixPath(root / "store", lock.debs[0])) == 0o755
    check symlinkExists(prefix / "usr/share/lnk")
    when defined(posix):
      var setid: seq[string] = @[]
      for p in walkDirRec(root / "store", yieldFilter = {pcFile, pcDir}):
        var st: Stat
        doAssert lstat(p.cstring, st) == 0
        if (st.st_mode.cint and (S_ISUID or S_ISGID or S_ISVTX or S_IWGRP or
                                 S_IWOTH)) != 0:
          setid.add(p)
        if geteuid() == 0:
          check st.st_uid == 0 and st.st_gid == 0
      check setid.len == 0
      # verifyHardenedTree is the invariant check: a tree with a setuid file
      # fails it (positive control for the check itself).
      let bad = root / "bad"
      createDir(bad / "usr")
      writeFile(bad / "usr/su", "x")
      check chmod((bad / "usr/su").cstring, Mode(0o4755)) == 0
      expect AptExtractError:
        verifyHardenedTree(bad, "bad")

# ---------------------------------------------------------------------------
# A one-thread canned HTTP server for the bounded downloader
# ---------------------------------------------------------------------------

type CannedServer = object
  port: int

proc serveCanned(port: int) {.thread.} =
  ## HTTP/1.0 responder: ``/big`` is 4096 bytes with a true Content-Length,
  ## ``/short`` claims 4096 bytes and sends 10, ``/redir`` is a 302 to
  ## ``/ok``, ``/ok`` is ``hello``, ``/quit`` stops the server.
  let listener = newSocket()
  listener.setSockOpt(OptReuseAddr, true)
  listener.bindAddr(Port(port), "127.0.0.1")
  listener.listen()
  var running = true
  while running:
    var client: Socket
    listener.accept(client)
    var line = ""
    client.readLine(line, timeout = 5000)
    var path = ""
    let parts = line.splitWhitespace()
    if parts.len >= 2: path = parts[1]
    while true:
      var h = ""
      client.readLine(h, timeout = 5000)
      if h.len == 0 or h == "\r\n": break
    var body = ""
    var status = "200 OK"
    var extra = ""
    var declared = -1
    case path
    of "/big": body = "B".repeat(4096)
    of "/short":
      body = "S".repeat(10)
      declared = 4096
    of "/redir":
      status = "302 Found"
      extra = "Location: /ok\r\n"
    of "/ok": body = "hello"
    of "/gone": status = "410 Gone"
    of "/redir-other":
      # Another origin (another host spelling of this loopback server).
      status = "302 Found"
      extra = "Location: http://localhost:" & $port & "/missing\r\n"
    of "/err":
      status = "404 Not Found"
      body = "E".repeat(200_000)
    of "/quit": running = false
    else: status = "404 Not Found"
    let length = if declared >= 0: declared else: body.len
    client.send("HTTP/1.0 " & status & "\r\nContent-Length: " & $length &
      "\r\n" & extra & "Connection: close\r\n\r\n" & body)
    client.close()
  listener.close()

proc freePort(): int =
  let s = newSocket()
  s.bindAddr(Port(0), "127.0.0.1")
  result = int(s.getLocalAddr()[1])
  s.close()

suite "Add-On apt closure: bounded download (spec §8.3 item 2)":
  test "a body over the cap, a wrong length and a redirect":
    let port = freePort()
    var th: Thread[int]
    createThread(th, serveCanned, port)
    let base = "http://127.0.0.1:" & $port
    let root = scratch("download")
    # Wait for the listener.
    for _ in 0 ..< 100:
      try:
        let probe = newSocket()
        probe.connect("127.0.0.1", Port(port), timeout = 200)
        probe.send("GET /ok HTTP/1.0\r\n\r\n")
        probe.close()
        break
      except CatchableError:
        sleep(50)
    # Content-Length above the cap: refused before the body is read.
    expect IOError:
      discard downloadBounded(base & "/big", root / "a", maxBytes = 1000)
    check not fileExists(root / "a")
    # Content-Length differing from the expected size: refused.
    expect IOError:
      discard downloadBounded(base & "/big", root / "b", maxBytes = 1 shl 20,
        expectedSize = 1000)
    check not fileExists(root / "b")
    # A short body under a larger declared length: refused by the transport.
    expect IOError:
      discard downloadBounded(base & "/short", root / "c", maxBytes = 1 shl 20)
    # Exact size: accepted.
    check downloadBounded(base & "/big", root / "d", maxBytes = 1 shl 20,
      expectedSize = 4096) == 4096
    check getFileSize(root / "d") == 4096
    # The configured archive's own 404/410 says "not served"; a 404 from
    # another origin a redirect led to does not (review of 0a0cb3f4a3).
    expect EAptDebUnserved:
      discard downloadBounded(base & "/gone", root / "g", maxBytes = 100)
    expect EAptDebUnserved:
      discard downloadBounded(base & "/missing", root / "h", maxBytes = 100)
    try:
      discard downloadBounded(base & "/redir-other", root / "i", maxBytes = 100)
      check false
    except EAptDebUnserved:
      check false
    except IOError:
      # Refused as a failed fetch (another origin's 404, or no answer from
      # it), never as the archive's "not served".
      discard
    check originOf("https://Example.org/x") == "https://example.org:443"
    check originOf("http://a:8080/x") == "http://a:8080"
    # A redirect is followed, and the production fetcher caps at the size.
    check downloadBounded(base & "/redir", root / "e", maxBytes = 100) == 5
    check readFile(root / "e") == "hello"
    # An error response with a large body is not drained past 64 KiB: the
    # refusal names the cap, not the 404 that reading it all would give.
    var errMsg = ""
    try:
      discard downloadBounded(base & "/err", root / "err", maxBytes = 1 shl 20)
    except IOError as ex:
      errMsg = ex.msg
    check "exceeds 65536" in errMsg
    httpDebFetcher()(base & "/ok", root / "f", 5)
    check readFile(root / "f") == "hello"
    expect IOError:
      httpDebFetcher()(base & "/big", root / "g", 5)
    discard downloadBounded(base & "/quit", root / "h", maxBytes = 10)
    joinThread(th)
