## The add-on's system-scope store at ``/repro/store``.
##
## ``/repro/store`` is the same root a full ReproOS host uses, so a service
## closure built for one runs unchanged on the other. It is created by
## bootstrap and removed by uninstall:
##
## - on a btrfs root, ``/repro`` is its own subvolume, so a snapshot of
##   ``/`` neither carries the store nor rolls it back;
## - on any other root it is a plain directory.
##
## Each add-on generation is a ``profile`` root in the store's root registry
## (``repro_local_store`` ``roots`` / ``root_holds_prefix``) holding the
## prefixes that generation runs from, and the current and previous
## generation are always registered, so ``repro store gc`` can never collect
## what the next boot needs. (The retention policy beyond those two belongs
## to the add-on switch.)
##
## The store is mounted read-only over itself by generation 0's
## ``repro-store.mount``. A process that has to write it -- bootstrap
## realising a prefix, an apply registering a generation root -- first
## enters a private mount namespace in which that bind is writable
## (``enterWritableStoreView``); no other process on the host ever sees a
## writable store.

import std/[algorithm, os, posix, sequtils, strutils]

import repro_core
import repro_local_store/store

import repro_elevation/store_view

import ./fingerprint
import ./generation0
import ./linux_fs

export store_view.isMountPoint

type
  StoreRootError* = object of CatchableError

  RealisedPrefixes* = object
    binaryPrefixId*: PrefixIdBytes
    binaryPrefixPath*: string     ## absolute
    reproExe*: string             ## binaryPrefixPath / bin/repro
    filesPrefixId*: PrefixIdBytes
    filesPrefixPath*: string      ## absolute
    binaryDigest*: string         ## realisation digest (``storeTreeDigest``)
    filesDigest*: string          ## of each, computed from the bytes this
                                  ## process staged, never read back from
                                  ## the store (spec §10.2, "The digest at
                                  ## realisation")

const
  ReproRoot* = "/repro"
  BinaryPackage* = "repro-addon"
  FilesPackage* = "repro-addon-files"
  StaticTreePackageName* = "repro-addon-etc"
    ## The static tree's package (``static_tree.StaticTreePackage``).
  RootIdPrefix* = "addon-generation:"
  SandboxLauncherName* = "reprobuild-sandbox-launcher"
    ## The launcher a ``linux.addOnTool`` wrapper execs. The tool's driver
    ## resolves it beside the running engine
    ## (``posix_system_driver.addOnToolLauncherPath``, the same name), so the
    ## binary prefix carries it in ``bin/`` beside ``repro``.
  AddonLauncherSha256* {.strdefine: "reproAddonLauncherSha256".} = ""
    ## The SHA-256 of the static sandbox launcher built with this binary.
    ## ``scripts/build_addon_static.sh`` builds the launcher first and
    ## compiles its digest in here, so the digest the operator pins for
    ## ``repro`` pins the launcher too: bootstrap installs only a launcher
    ## with exactly these bytes. Empty in a build that did not go through
    ## that script; such a binary cannot realise its prefix.

# ---------------------------------------------------------------------------
# Prefix identities. Computed without writing, so the plan the preflight
# prints names the exact store paths generation 0 will use. A path is the
# store's own answer for the id on this host (``resolvePrefixAbsolutePath``):
# the 40-hex name, or the 16-hex name an older build realized this very id
# under, which the store's ``realizePrefix`` then reuses rather than
# realizing a second copy. Nothing is planned off-host here.
# ---------------------------------------------------------------------------

proc binaryPrefixId*(binarySha256: string): PrefixIdBytes =
  computeRealizationHash(BinaryPackage, ReprobuildVersion, "addon-bootstrap",
    "", "bin/repro", provenanceChecksum = "sha256:" & binarySha256)

proc binaryPrefixPath*(binarySha256: string): string =
  resolvePrefixAbsolutePath(StoreRoot, BinaryPackage, ReprobuildVersion,
                            binaryPrefixId(binarySha256))

proc reproExeFor*(binarySha256: string): string =
  binaryPrefixPath(binarySha256) / "bin" / "repro"

proc filesManifest(names: openArray[string]): string =
  var sorted = @names
  sorted.sort(system.cmp)
  sorted.join("\n")

proc filesPrefixId*(names: openArray[string];
                    version = ReprobuildVersion): PrefixIdBytes =
  ## The files prefix is content-addressed by the names of the files in it,
  ## which are their SHA-256 digests, and the version of the add-on that
  ## realised it.
  computeRealizationHash(FilesPackage, version, "addon-bootstrap",
    "", "", provenanceChecksum = "manifest:" & filesManifest(names))

proc filesPrefixPath*(names: openArray[string];
                      version = ReprobuildVersion;
                      storeRoot = StoreRoot): string =
  resolvePrefixAbsolutePath(storeRoot, FilesPackage, version,
                            filesPrefixId(names, version))

proc isFilesPrefixPath*(path: string; names: openArray[string];
                        version: string; storeRoot = StoreRoot): bool =
  ## Whether ``path`` is one of the names the files prefix of ``names`` at
  ## ``version`` can have under ``storeRoot``: its 40-hex path, or the
  ## 16-hex path an older add-on realized it under. A shape check that
  ## holds whether or not the prefix is on disk now (a recovery asks it
  ## about a prefix that was altered or moved aside).
  let base = storeRoot & "/"
  path.startsWith(base) and isPrefixPathOf(path[base.len .. ^1],
    FilesPackage, version, filesPrefixId(names, version))

proc prefixVersionOf*(path: string): string =
  ## The version a prefix path ``<store>/prefixes/<pkg>/<version>-<hash>``
  ## was realised under (the add-on's own prefixes use plain versions). The
  ## hash is 40 hex, or 16 in a prefix an older build named.
  let leaf = extractFilename(path)
  let dash = leaf.rfind('-')
  if dash > 0: leaf[0 ..< dash] else: ""

proc isStaticElf*(path: string): bool =
  ## Whether ``path`` is an ELF executable with no program interpreter
  ## (``PT_INTERP``): the statically linked add-on image, not the dynamic
  ## engine, which needs the host's loader and libc and so stops working
  ## when a release upgrade replaces them (§13 decision 174). Reads the
  ## ELF and program headers only (the System V gABI, "Program Header":
  ## https://refspecs.linuxfoundation.org/elf/gabi4+/ch5.pheader.html);
  ## anything unreadable or not ELF is false.
  var f: File
  if not open(f, path, fmRead): return false
  defer: f.close()
  var h: array[64, uint8]
  if readBytes(f, h, 0, 64) < 52: return false
  if h[0] != 0x7f or h[1] != uint8('E') or h[2] != uint8('L') or h[3] != uint8('F'):
    return false
  let is64 = h[4] == 2
  let le = h[5] == 1
  proc rd(b: openArray[uint8]; off, n: int): uint64 =
    for i in 0 ..< n:
      let byt = uint64(b[off + (if le: i else: n - 1 - i)])
      result = result or (byt shl (8 * i))
  let phoff = if is64: rd(h, 0x20, 8) else: rd(h, 0x1C, 4)
  let phentsize = int(if is64: rd(h, 0x36, 2) else: rd(h, 0x2A, 2))
  let phnum = int(if is64: rd(h, 0x38, 2) else: rd(h, 0x2C, 2))
  if phnum <= 0 or phentsize < 8 or phnum > 4096: return false
  var ph = newSeq[uint8](phentsize)
  for i in 0 ..< phnum:
    f.setFilePos(int64(phoff) + int64(i * phentsize))
    if readBytes(f, ph, 0, phentsize) != phentsize: return false
    if rd(ph, 0, 4) == 3'u64: return false      # PT_INTERP
  true

proc binaryPrefixesOf*(paths: openArray[string]): seq[string] =
  ## The add-on binary prefixes among ``paths`` (store prefix paths, in
  ## the order given), as the ``bin/repro`` each holds.
  for p in paths:
    if p.startsWith(StoreRoot / "prefixes" / BinaryPackage & "/"):
      result.add(p / "bin" / "repro")

# ---------------------------------------------------------------------------
# Roots.
# ---------------------------------------------------------------------------

proc createRootDir*(path: string; mode: int; asSubvolume = false): string =
  ## Create one root directory that must not exist yet, with exactly
  ## ``mode`` (the umask does not apply). Returns the ledger kind hint.
  ## With ``asSubvolume`` the directory is a btrfs subvolume (bootstrap asks
  ## for it when ``/repro``'s parent is btrfs); the parent must be btrfs.
  var st: Stat
  if lstat(path.cstring, st) == 0:
    raise newException(StoreRootError, path & " already exists")
  let parent = parentDir(path)
  if asSubvolume:
    if not isBtrfs(parent):
      raise newException(StoreRootError, parent & " is not btrfs; " & path &
        " cannot be a subvolume")
    createBtrfsSubvolume(parent, extractFilename(path))
    result = "btrfs-subvolume"
  else:
    if posix.mkdir(path.cstring, Mode(mode)) != 0:
      raiseOSError(osLastError(), "mkdir " & path)
    result = "dir"
  if posix.chmod(path.cstring, Mode(mode)) != 0:
    raiseOSError(osLastError(), "chmod " & path)
  if posix.chown(path.cstring, 0, 0) != 0:
    raiseOSError(osLastError(), "chown " & path)

proc rootKindHint*(path: string): string =
  ## The kind word the fingerprint's ``addon-roots`` component uses for an
  ## existing directory: ``dir``, ``btrfs-dir`` (a plain directory on a
  ## btrfs filesystem) or ``btrfs-subvolume``. A taken-over root's ledger
  ## entry must carry this word, not ``createRootDir``'s, for the ledger's
  ## expectation to equal what the fingerprint records.
  if isBtrfs(path):
    if isBtrfsSubvolume(path): "btrfs-subvolume" else: "btrfs-dir"
  else: "dir"

proc takeOverRootDir*(path: string; mode: int): string =
  ## Take over a directory that already exists as one of the add-on's
  ## pre-bootstrap inputs (spec §6.1): it must be a real directory, never
  ## a link; it becomes root's, and gets exactly ``mode`` (the modes of
  ## §5.3 -- every taken-over directory gets one, nothing keeps the mode it
  ## had). Returns the ledger kind hint. The preflight accepted the
  ## directory by shape, owner and mode; this is the write that the
  ## acknowledged plan authorises.
  var st: Stat
  if lstat(path.cstring, st) != 0:
    raise newException(StoreRootError, path & " does not exist; the " &
      "preflight saw it")
  if S_ISLNK(st.st_mode) or not S_ISDIR(st.st_mode):
    raise newException(StoreRootError, path & " is not a directory")
  if posix.chown(path.cstring, 0, 0) != 0:
    raiseOSError(osLastError(), "chown " & path)
  if posix.chmod(path.cstring, Mode(mode)) != 0:
    raiseOSError(osLastError(), "chmod " & path)
  rootKindHint(path)

proc selfcheckBtrfsSubvolume*(mountPoint: string): string =
  ## Exercise the subvolume leg of ``createRootDir`` on a btrfs filesystem
  ## mounted at ``mountPoint`` (a loop-backed one in a test guest): create
  ## ``<mountPoint>/repro-addon-selfcheck`` as a subvolume, verify the
  ## kernel calls it one, delete it through the subvolume ioctl, verify it
  ## is gone. Returns a one-line report; raises on any failure.
  if not isBtrfs(mountPoint):
    raise newException(StoreRootError, mountPoint & " is not btrfs")
  let name = "repro-addon-selfcheck"
  let path = mountPoint / name
  let hint = createRootDir(path, 0o755, asSubvolume = true)
  if hint != "btrfs-subvolume" or not isBtrfsSubvolume(path):
    raise newException(StoreRootError, path & " was created but is not a " &
      "btrfs subvolume (hint " & hint & ")")
  var st: Stat
  if lstat(path.cstring, st) != 0 or (int(st.st_mode) and 0o7777) != 0o755:
    raise newException(StoreRootError, path & " does not have mode 0755")
  deleteBtrfsSubvolume(mountPoint, name)
  if lstat(path.cstring, st) == 0:
    raise newException(StoreRootError, path & " still exists after the " &
      "subvolume delete")
  "btrfs subvolume " & path & ": created (inode " & $BtrfsFirstFreeObjectId &
    ", mode 0755), deleted"

proc removeReproRoot*() =
  ## Delete ``/repro`` and everything below it: a btrfs subvolume through
  ## the subvolume ioctl, a plain directory recursively.
  if not dirExists(ReproRoot):
    return
  if isBtrfsSubvolume(ReproRoot):
    deleteBtrfsSubvolume(parentDir(ReproRoot), extractFilename(ReproRoot))
  else:
    removeDir(ReproRoot)

# ---------------------------------------------------------------------------
# The private writable view (``repro_elevation/store_view``, shared with the
# privileged driver, which writes the store too).
# ---------------------------------------------------------------------------

proc enterWritableStoreView*() =
  ## Make ``/repro/store`` writable for this thread only (spec §10.2).
  enterWritableStoreView(StoreRoot)

# ---------------------------------------------------------------------------
# Realising the add-on's prefixes and registering generation roots.
# ---------------------------------------------------------------------------

proc realisationDigest*(staged, realised: string): string =
  ## The realisation digest of the store path ``realised``, materialised
  ## from the directory ``staged`` this process wrote: the canonical tree
  ## digest of the STAGED bytes, which the store path cannot change (spec
  ## §10.2, "The digest at realisation"; it is recorded outside the store,
  ## in the generation's ledger). A store path that already existed and
  ## holds other entries than were staged -- an altered path the store
  ## reused -- is refused here rather than recorded as owned.
  result = storeTreeDigest(staged)
  let now = storeTreeDigest(realised)
  if now != result:
    raise newException(StoreRootError, "the store path " & realised &
      " does not hold the bytes realised into it (" & now & ", staged " &
      result & "): it existed with other content; it is left in place " &
      "and not used")

proc realiseFilesInto(s: var Store; files: openArray[tuple[name, content: string]];
                      version = ReprobuildVersion):
    tuple[id: PrefixIdBytes; path, digest: string] =
  ## One files prefix holding ``files`` (named by their content digest), at
  ## the path its manifest names, with its realisation digest.
  let ftmp = StoreRoot / "tmp" / ("addon-files-" & $getCurrentProcessId())
  removeDir(ftmp)
  createDir(ftmp)
  defer: removeDir(ftmp)
  var names: seq[string]
  for f in files:
    if f.name notin names:
      writeFile(ftmp / f.name, f.content)
      names.add(f.name)
  let filesRes = s.realizeDirectoryAsPrefix(ftmp,
    StoreReceiptHint(adapter: "addon-bootstrap", packageName: FilesPackage,
      version: version,
      provenanceChecksum: "manifest:" & filesManifest(names)))
  (filesRes.prefixId, filesRes.absolutePath,
   realisationDigest(ftmp, filesRes.absolutePath))

proc realiseFilesPrefix*(files: openArray[tuple[name, content: string]];
                         version = ReprobuildVersion):
    tuple[id: PrefixIdBytes; path, digest: string] =
  ## A files prefix of generation-0 bodies on its own (an operator verb that
  ## adds objects to generation 0 after bootstrap: ``evidence-enrol``; the
  ## recovery of an altered one, under the version it was realised with).
  enterWritableStoreView()
  var s = openStore(StoreRoot)
  defer: s.close()
  realiseFilesInto(s, files, version)

proc launcherBeside*(binaryPath: string): string =
  ## Where the published set puts the sandbox launcher: beside the binary,
  ## under its installed name. ``/proc/self/exe`` is resolved first (its
  ## directory is not the binary's).
  var exe = try: expandSymlink(binaryPath) except OSError: binaryPath
  if not exe.isAbsolute and exe != binaryPath:
    exe = parentDir(binaryPath) / exe   # a relative link's target
  parentDir(exe) / SandboxLauncherName

proc stageBinaryPrefix*(staging, binaryPath, launcherPath,
                        launcherSha256: string) =
  ## Write the binary prefix's tree into the empty directory ``staging``:
  ## ``bin/repro`` from ``binaryPath`` and ``bin/reprobuild-sandbox-launcher``
  ## from ``launcherPath``, both executable. The launcher is verified
  ## against ``launcherSha256`` (the digest compiled into the binary) on
  ## the staged copy, the bytes that go into the store; a launcher that is
  ## missing or differs is refused, and so is a binary that pins none.
  if launcherSha256.len == 0:
    raise newException(StoreRootError, "this add-on binary pins no " &
      "sandbox launcher digest (it was not built by " &
      "scripts/build_addon_static.sh), so the " & SandboxLauncherName &
      " a linux.addOnTool wrapper execs cannot be installed beside it")
  if not fileExists(launcherPath):
    raise newException(StoreRootError, "no " & SandboxLauncherName &
      " at " & launcherPath & ": put the launcher published with this " &
      "binary beside it under that name (a linux.addOnTool wrapper execs " &
      "it from the add-on's store prefix)")
  let exeMode = {fpUserRead, fpUserExec, fpGroupRead, fpGroupExec,
                 fpOthersRead, fpOthersExec}
  createDir(staging / "bin")
  copyFile(binaryPath, staging / "bin" / "repro")
  setFilePermissions(staging / "bin" / "repro", exeMode)
  let launcher = staging / "bin" / SandboxLauncherName
  copyFile(launcherPath, launcher)
  setFilePermissions(launcher, exeMode)
  let got = sha256OfFile(launcher)
  if got != launcherSha256.toLowerAscii():
    raise newException(StoreRootError, "the sandbox launcher at " &
      launcherPath & " hashes to " & got & ", not the " & launcherSha256 &
      " this binary was built with; it is not installed")

proc sandboxLauncherCheck*(binaryPath: string;
                           pinned = AddonLauncherSha256):
    tuple[ok: bool; detail: string] =
  ## The preflight's ``addon-sandbox-launcher`` check: the launcher the
  ## binary pins is beside it, so bootstrap can install the set into the
  ## store prefix (``stageBinaryPrefix`` checks it again on the copy).
  let launcher = launcherBeside(binaryPath)
  if pinned.len == 0:
    return (false, "the add-on binary pins no sandbox launcher digest; " &
      "bootstrap with an add-on binary built by scripts/build_addon_static.sh")
  if not fileExists(launcher):
    return (false, "no " & SandboxLauncherName & " beside the add-on " &
      "binary (" & launcher & "); put the launcher published with it there")
  let got = try: sha256OfFile(launcher) except IOError, OSError: ""
  if got != pinned.toLowerAscii():
    return (false, "the " & SandboxLauncherName & " at " & launcher &
      " hashes to " & (if got.len > 0: got else: "(unreadable)") &
      ", not the " & pinned & " the add-on binary was built with")
  (true, "the sandbox launcher beside the add-on binary is the one it pins")

proc realiseBinaryInto(s: var Store; binaryPath, binarySha256: string):
    tuple[id: PrefixIdBytes; path, exe, digest: string] =
  ## The add-on binary at ``binaryPath``, with the sandbox launcher beside
  ## it, as the store prefix ``binaryPrefixPath(binarySha256)``, the
  ## binary's digest verified on the store copy (the launcher's is pinned
  ## by the binary's: ``stageBinaryPrefix``). Idempotent: a prefix already
  ## realised is returned as it is.
  let tmp = StoreRoot / "tmp" / ("addon-staging-" & $getCurrentProcessId())
  removeDir(tmp)
  createDir(tmp)
  defer: removeDir(tmp)
  stageBinaryPrefix(tmp, binaryPath, launcherBeside(binaryPath),
                    AddonLauncherSha256)
  let binRes = s.realizeDirectoryAsPrefix(tmp,
    StoreReceiptHint(adapter: "addon-bootstrap", packageName: BinaryPackage,
      version: ReprobuildVersion, declaredExecutablePath: "bin/repro",
      exportedExecutables: @["repro"],
      provenanceChecksum: "sha256:" & binarySha256))
  result.id = binRes.prefixId
  result.path = binRes.absolutePath
  result.exe = binRes.absolutePath / "bin" / "repro"
  result.digest = realisationDigest(tmp, binRes.absolutePath)
  if result.path != binaryPrefixPath(binarySha256):
    raise newException(StoreRootError, "store placed the add-on binary at " &
      result.path & ", not at the planned " & binaryPrefixPath(binarySha256))

proc realiseEnginePrefix*(binaryPath, binarySha256: string):
    tuple[id: PrefixIdBytes; path, exe, digest: string] =
  ## The running engine as an add-on binary prefix (§13 decision 164: the
  ## re-assert unit of a host an earlier engine bootstrapped is pointed at
  ## the engine that upgrades it).
  enterWritableStoreView()
  var s = openStore(StoreRoot)
  defer: s.close()
  realiseBinaryInto(s, binaryPath, binarySha256)

proc realiseAddonPrefixes*(binaryPath, binarySha256: string;
                           files: seq[tuple[name, content: string]]):
    RealisedPrefixes =
  ## Copy the running ``repro`` and generation 0's file bodies into the
  ## store as two prefixes, and verify the binary's digest on the store
  ## copy (not on the source): the digest the operator pinned is checked
  ## on the bytes that will run.
  enterWritableStoreView()
  var s = openStore(StoreRoot)
  defer: s.close()
  let b = realiseBinaryInto(s, binaryPath, binarySha256)
  result.binaryPrefixId = b.id
  result.binaryPrefixPath = b.path
  result.reproExe = b.exe
  result.binaryDigest = b.digest
  let f = realiseFilesInto(s, files)
  result.filesPrefixId = f.id
  result.filesPrefixPath = f.path
  result.filesDigest = f.digest

proc registerGenerationRoot*(generationId: string;
                             prefixIds: openArray[PrefixIdBytes]) =
  ## Register ``generationId`` as a ``profile`` root holding ``prefixIds``.
  ## Earlier generations' roots are left registered, so after any apply
  ## both the current and the previous generation are roots.
  enterWritableStoreView()
  var s = openStore(StoreRoot)
  defer: s.close()
  let rootId = RootIdPrefix & generationId
  s.registerRoot(rootId, rkProfile)
  for p in prefixIds:
    s.attachPrefixToRoot(rootId, p)

proc generationRoots*(): seq[string] =
  ## The add-on generation ids registered as store roots.
  if not dirExists(StoreRoot):
    return @[]
  enterWritableStoreView()   # opening the index writes its WAL
  var s = openStore(StoreRoot)
  defer: s.close()
  for r in s.listRoots():
    if r.rootId.startsWith(RootIdPrefix) and r.kind == $rkProfile:
      result.add(r.rootId[RootIdPrefix.len .. ^1])

# ---------------------------------------------------------------------------
# The store quarantine (spec §13 decision 46, DET-AO-5).
# ---------------------------------------------------------------------------

proc readStoreQuarantine*(path = StoreQuarantinePath): seq[string] =
  ## Store paths verification found altered; none is used by a switch again.
  try:
    for l in readFile(path).splitLines():
      let p = l.strip()
      if p.len > 0 and p notin result: result.add(p)
  except IOError, OSError:
    discard

proc releaseStoreQuarantine*(storePath: string; path = StoreQuarantinePath) =
  ## Take ``storePath`` out of the quarantine: the altered directory was
  ## moved into the evidence directory and the path re-realised from a
  ## trusted source (spec §13 decision 47). No-op when it is not there.
  var q = readStoreQuarantine(path)
  if storePath notin q: return
  q.keepItIf(it != storePath)
  createDir(parentDir(path))
  writeFile(path & ".tmp", (if q.len > 0: q.join("\n") & "\n" else: ""))
  setFilePermissions(path & ".tmp", {fpUserRead, fpUserWrite})
  moveFile(path & ".tmp", path)

proc quarantineStorePath*(storePath: string; path = StoreQuarantinePath) =
  ## Add ``storePath`` (no-op when it is there already); the file is
  ## rewritten whole, by rename.
  var q = readStoreQuarantine(path)
  if storePath in q: return
  q.add(storePath)
  createDir(parentDir(path))
  writeFile(path & ".tmp", q.join("\n") & "\n")
  setFilePermissions(path & ".tmp", {fpUserRead, fpUserWrite})
  moveFile(path & ".tmp", path)
