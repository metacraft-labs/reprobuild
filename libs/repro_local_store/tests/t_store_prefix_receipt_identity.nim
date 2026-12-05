## A file under a receipted prefix of the store root is identified by the
## prefix's receipt, not by its bytes, so two hosts whose store roots are at
## different paths agree on a tool that realization relocated into each.
##
## Realization writes the store root's physical path into what it realizes:
## the store-root C toolchain's `bin/gcc` carries the store root's loader as
## its `PT_INTERP`. Identified by its bytes, it differed between every two
## store roots, and no edge that ran it was portable. The default identity is
## the receipt's realization hash and the path in the prefix; the opt-in
## hardening `checksum` identifies every store-root file by its bytes with the
## store root's physical path replaced by the root's label.
##
## What is pinned, each against the falsifier named in its case:
##
##   * RECEIPT, PORTABLE: one realization in two store roots at paths of
##     different lengths gives one read identity and one strong fingerprint,
##     with the file read directly, through a link, and as the executed tool;
##     the lookup's `currentIdentity` on the other host agrees. Falsifier: a
##     store root that is not marked (`sicNotStore`) identifies by bytes and
##     the two differ.
##   * RECEIPT, BINDING: another realization hash or another path in the
##     prefix is another identity; a receipt that is missing, unreadable or
##     names another directory binds nothing, and the file is identified by
##     its bytes exactly as before.
##   * RESIDUAL: a tool modified in place keeps its receipt identity.
##   * PROVISIONING RECEIPT: a tarball provisioning receipt under the store
##     root is identified by what it says was realized, not by how this host
##     obtained the archive (`selectedUrl`, `cacheHit`); another schema or a
##     file that is not JSON is read by bytes.
##   * WHERE IT LANDS (found by the independent review): a read is bound by a
##     receipt only where its whole path, links resolved, lands in that
##     prefix. A directory or file link out of the prefix, a spelling that
##     climbs out of the root, and a root declared inside the store root
##     (under either spelling) are identified by bytes; a legacy prefix name
##     binds only at the path its receipt records; the recorder's captured
##     digest does not override a receipt; a store root declared through a
##     link binds the same receipt.
##   * CHECKSUM: copies under two store roots of equal path length agree; a
##     tool modified in place is a different identity; under roots of
##     different lengths a relocated string's padding differs, so they do not
##     agree (the measured limit). Receipt and checksum identities never
##     equal each other or a plain content identity. Only a spelling that
##     ends at a path boundary is substituted, and a file that holds the
##     substitution's token verbatim is not taken for one that holds the
##     root's path.
##
## MOCK POLICY: none. Every store root, prefix, receipt, file and link is
## real, written with the store's own receipt codec and prefix naming. The
## "relocation" is the realizer's effect reproduced on a small file: the
## store root's physical path written into its bytes, padded to a fixed slot
## as `patchelf` pads `PT_INTERP`.

import std/[options, os, strutils, tables, tempfiles, unittest]

import repro_core/paths
import repro_local_store

const
  Package = "gcc"
  Version = "15.3.0"
  Slot = 160
    ## The fixed size of the relocated string, as a relocated ELF's
    ## interpreter section is.

proc realizationOf(lock: string): PrefixIdBytes =
  computeRealizationHash(Package, Version, "tarball", lock, "bin/gcc",
    "https://example.invalid/toolchain.tar.xz", "abc123")

proc relocated(storeRoot, body: string): string =
  ## A tool's bytes after realization into `storeRoot`: its loader's
  ## physical path in a NUL-padded fixed slot, then the body.
  var interp = storeRoot & "/tool-store/prefixes/gcc/sysroot/lib/ld.so"
  doAssert interp.len < Slot
  interp.add(repeat('\0', Slot - interp.len))
  "ELF" & interp & body

type Host = object
  base, root, prefix: string

proc prefixLeaf(hash: PrefixIdBytes): string =
  realizationDirName(Version, hash)

proc host(name: string; rootName = "store"; hash = realizationOf("lock-1");
          body = "driver-code"; receipt = true): Host =
  ## A store root at `<tmp>/<rootName>` holding one realized `gcc` prefix:
  ## an executable `bin/gcc` relocated into this root, a header, a link to
  ## the driver, and (unless `receipt` is false) its sealed receipt.
  result.base = createTempDir("store-receipt-" & name & "-", "")
  result.root = result.base / rootName
  let rel = "prefixes/" & Package & "/" & prefixLeaf(hash)
  result.prefix = result.root / "tool-store" / rel
  createDir(result.prefix / "bin")
  createDir(result.prefix / "include")
  writeFile(result.prefix / "bin" / "gcc", relocated(result.root, body))
  setFilePermissions(result.prefix / "bin" / "gcc",
    {fpUserRead, fpUserWrite, fpUserExec})
  writeFile(result.prefix / "include" / "stdio.h", "int printf();\n")
  createSymlink("gcc", result.prefix / "bin" / "cc")
  if receipt:
    writeReceiptFile(result.prefix / ReceiptFileName, RealizationReceipt(
      schemaVersion: 1, adapter: "tarball", packageName: Package,
      version: Version, realizationHash: hash, realizedPath: rel,
      declaredExecutablePath: "bin/gcc", lockIdentity: "lock-1"))

proc cleanup(h: Host) = removeDir(extendedPath(h.base))

proc roots(h: Host; check = sicReceipt): seq[LogicalRoot] =
  @[LogicalRoot(label: "store", path: h.root, kind: lrkTracked,
                storeInputCheck: check)]

proc gcc(h: Host): string = h.prefix / "bin" / "gcc"

proc strongOf(h: Host; check = sicReceipt): string =
  ## The strong fingerprint of a compile that reads the driver, a header
  ## and the driver through its link, and runs the driver.
  let fp = computePortableFingerprint(h.roots(check), ["gcc", "-c", "a.c"],
    "/work", [], [],
    reads = [h.gcc(), h.prefix / "include" / "stdio.h",
             h.prefix / "bin" / "cc"],
    probes = [], enumerations = [], executedTool = h.gcc())
  check fp.portable
  fp.strongHex

suite "a store-root file is identified by its prefix's receipt":
  test "one realization under two store roots is one identity":
    # Different directory NAMES, so the roots' paths differ in length and
    # in every byte of the relocated string.
    let a = host("a", rootName = "store")
    let b = host("b", rootName = "consumer-store-root")
    defer: a.cleanup()
    defer: b.cleanup()
    check readFile(a.gcc()) != readFile(b.gcc())
    check readIdentity(a.roots(), a.gcc()) == readIdentity(b.roots(), b.gcc())
    check readIdentity(a.roots(), a.gcc()).startsWith("exec:")
    check readIdentity(a.roots(), a.prefix / "include" / "stdio.h").startsWith(
      "file:")
    check a.strongOf() == b.strongOf()
    # The lookup on the other host computes the recorded identity from its
    # own receipt.
    let entry = PathSetEntry(kind: pikRead,
      path: "store:tool-store/prefixes/gcc/" & prefixLeaf(
        realizationOf("lock-1")) & "/bin/gcc")
    check currentIdentity(b.roots(), entry) ==
      some(readIdentity(a.roots(), a.gcc()))

  test "falsifier: an unmarked store root identifies by bytes":
    let a = host("a2", rootName = "store")
    let b = host("b2", rootName = "consumer-store-root")
    defer: a.cleanup()
    defer: b.cleanup()
    check readIdentity(a.roots(sicNotStore), a.gcc()) ==
      readIdentity(a.gcc())
    check readIdentity(a.roots(sicNotStore), a.gcc()) !=
      readIdentity(b.roots(sicNotStore), b.gcc())
    check a.strongOf(sicNotStore) != b.strongOf(sicNotStore)

  test "another realization or another path is another identity":
    let a = host("a3")
    let other = host("o3", hash = realizationOf("lock-2"))
    defer: a.cleanup()
    defer: other.cleanup()
    check readIdentity(a.roots(), a.gcc()) !=
      readIdentity(other.roots(), other.gcc())
    # Same bytes at two paths of one prefix: two identities.
    copyFile(a.gcc(), a.prefix / "bin" / "gcc2")
    setFilePermissions(a.prefix / "bin" / "gcc2",
      {fpUserRead, fpUserWrite, fpUserExec})
    check readIdentity(a.roots(), a.prefix / "bin" / "gcc2") !=
      readIdentity(a.roots(), a.gcc())

  test "a missing, unreadable or foreign receipt binds nothing":
    let none1 = host("n4", receipt = false)
    defer: none1.cleanup()
    check readIdentity(none1.roots(), none1.gcc()) ==
      readIdentity(none1.gcc())
    let bad = host("u4")
    defer: bad.cleanup()
    writeFile(bad.prefix / ReceiptFileName, "not a receipt")
    check readIdentity(bad.roots(), bad.gcc()) == readIdentity(bad.gcc())
    # A receipt sealed for another realization, copied into this prefix:
    # the directory name does not match it.
    let foreign = host("f4")
    let donor = host("d4", hash = realizationOf("lock-2"))
    defer: foreign.cleanup()
    defer: donor.cleanup()
    copyFile(donor.prefix / ReceiptFileName,
      foreign.prefix / ReceiptFileName)
    check readIdentity(foreign.roots(), foreign.gcc()) ==
      readIdentity(foreign.gcc())

  test "a file under the store root but under no prefix is read by bytes":
    let a = host("a5")
    defer: a.cleanup()
    let loose = a.root / "tool-store" / "provisioning" / "receipt.json"
    createDir(loose.parentDir)
    writeFile(loose, "{\"prefix\": \"" & a.prefix & "\"}")
    check readIdentity(a.roots(), loose) == readIdentity(loose)

  test "the residual: a tool modified in place keeps its receipt identity":
    let a = host("a6")
    let tampered = host("t6", body = "trojan-code")
    defer: a.cleanup()
    defer: tampered.cleanup()
    check readIdentity(a.roots(), a.gcc()) ==
      readIdentity(tampered.roots(), tampered.gcc())

suite "a read is bound by a receipt only where it lands in that prefix":
  # Found by the independent review: only the LAST component of a path was
  # resolved, so a directory link inside a prefix led a read to a host file
  # that the receipt then identified, the same on every host.
  test "a directory link out of the prefix is read by bytes, per host":
    let a = host("a11")
    let b = host("b11")
    defer: a.cleanup()
    defer: b.cleanup()
    for (h, bundle) in [(a, "host-a-certificates"), (b, "host-b-certs")]:
      createDir(h.base / "outside" / "ssl")
      writeFile(h.base / "outside" / "ssl" / "ca.crt", bundle)
      createDir(h.prefix / "etc")
      createSymlink(h.base / "outside" / "ssl", h.prefix / "etc" / "ssl")
    let readA = a.prefix / "etc" / "ssl" / "ca.crt"
    let readB = b.prefix / "etc" / "ssl" / "ca.crt"
    check readIdentity(a.roots(), readA) ==
      readIdentity(a.roots(sicNotStore), readA)
    check readIdentity(a.roots(), readA) != readIdentity(b.roots(), readB)
    check readIdentity(a.roots(sicChecksum), readA) ==
      readIdentity(a.roots(sicNotStore), readA)

  test "a file link out of the prefix is read by bytes":
    let a = host("a12")
    defer: a.cleanup()
    createDir(a.base / "outside")
    writeFile(a.base / "outside" / "host.conf", "host-config")
    createDir(a.prefix / "etc")
    createSymlink(a.base / "outside" / "host.conf",
      a.prefix / "etc" / "host.conf")
    let link = a.prefix / "etc" / "host.conf"
    check readIdentity(a.roots(), link) ==
      readIdentity(a.roots(sicNotStore), link)

  test "a path that climbs out of the root is not bound by a receipt there":
    let a = host("a13")
    defer: a.cleanup()
    # A receipted prefix OUTSIDE the store root, reached by a spelling that
    # starts under the root.
    let hash = realizationOf("lock-1")
    let rel = "prefixes/" & Package & "/" & prefixLeaf(hash)
    let elsewhere = a.base / "elsewhere" / rel
    createDir(elsewhere / "bin")
    writeFile(elsewhere / "bin" / "gcc", "planted")
    writeReceiptFile(elsewhere / ReceiptFileName, RealizationReceipt(
      schemaVersion: 1, adapter: "tarball", packageName: Package,
      version: Version, realizationHash: hash, realizedPath: rel,
      declaredExecutablePath: "bin/gcc", lockIdentity: "lock-1"))
    let climbing = a.root & "/../elsewhere/" & rel & "/bin/gcc"
    check readIdentity(a.roots(), climbing) ==
      readIdentity(a.roots(sicNotStore), climbing)
    check readIdentity(a.roots(), climbing) != readIdentity(a.roots(), a.gcc())

  test "a legacy prefix name is bound only at the path its receipt records":
    let hash = realizationOf("lock-1")
    let modern = host("m14")
    defer: modern.cleanup()
    let base = createTempDir("store-receipt-legacy-", "")
    defer: removeDir(extendedPath(base))
    let root = base / "store"
    let rel = "prefixes/" & Package & "/" & legacyRealizationDirName(Version,
      hash)
    let prefix = root / "tool-store" / rel
    createDir(prefix / "bin")
    writeFile(prefix / "bin" / "gcc", relocated(root, "driver-code"))
    setFilePermissions(prefix / "bin" / "gcc",
      {fpUserRead, fpUserWrite, fpUserExec})
    let legacyRoots = @[LogicalRoot(label: "store", path: root,
      kind: lrkTracked, storeInputCheck: sicReceipt)]
    proc seal(recorded: string) =
      writeReceiptFile(prefix / ReceiptFileName, RealizationReceipt(
        schemaVersion: 1, adapter: "tarball", packageName: Package,
        version: Version, realizationHash: hash, realizedPath: recorded,
        declaredExecutablePath: "bin/gcc", lockIdentity: "lock-1"))
    seal(rel)
    check readIdentity(legacyRoots, prefix / "bin" / "gcc") ==
      readIdentity(modern.roots(), modern.gcc())
    seal("prefixes/" & Package & "/elsewhere")
    check readIdentity(legacyRoots, prefix / "bin" / "gcc") ==
      readIdentity(prefix / "bin" / "gcc")

  test "the recorder's captured digest does not override a receipt":
    let a = host("a15")
    defer: a.cleanup()
    let outsideFile = a.base / "plain.txt"
    writeFile(outsideFile, "plain")
    let plainRoots = a.roots() & @[LogicalRoot(label: "work", path: a.base,
      kind: lrkTracked)]
    var known = initTable[string, string]()
    known[a.gcc()] = "captured-gcc"
    known[outsideFile] = "captured-plain"
    check readIdentity(plainRoots, a.gcc(), known) ==
      readIdentity(a.roots(), a.gcc())
    check readIdentity(plainRoots, outsideFile, known) == "file:captured-plain"

  test "a store root declared through a link binds the same receipt":
    let a = host("a16")
    defer: a.cleanup()
    let alias = a.base / "store-link"
    createSymlink(a.root, alias)
    let viaLink = @[LogicalRoot(label: "store", path: alias, kind: lrkTracked,
      storeInputCheck: sicReceipt)]
    let spelledViaLink = alias / "tool-store" / "prefixes" / Package /
      prefixLeaf(realizationOf("lock-1")) / "bin" / "gcc"
    check readIdentity(viaLink, spelledViaLink) ==
      readIdentity(a.roots(), a.gcc())

  test "a root nested inside the store root keeps its own rule":
    let a = host("a17")
    defer: a.cleanup()
    let cache = a.root / "action-cache"
    let hash = realizationOf("lock-1")
    let rel = "prefixes/" & Package & "/" & prefixLeaf(hash)
    createDir(cache / rel / "bin")
    writeFile(cache / rel / "bin" / "gcc", "cached")
    writeReceiptFile(cache / rel / ReceiptFileName, RealizationReceipt(
      schemaVersion: 1, adapter: "tarball", packageName: Package,
      version: Version, realizationHash: hash, realizedPath: rel,
      declaredExecutablePath: "bin/gcc", lockIdentity: "lock-1"))
    for check0 in [sicReceipt, sicChecksum]:
      let nested = a.roots(check0) & @[LogicalRoot(label: "action-cache",
        path: cache, kind: lrkTracked)]
      check readIdentity(nested, cache / rel / "bin" / "gcc") ==
        readIdentity(cache / rel / "bin" / "gcc")

  test "a nested root declared by the store's real path keeps its rule":
    # Found by the second review: the store root declared through a link,
    # the nested root by its real path. Either spelling naming another root
    # takes the file back to its bytes.
    let a = host("a19")
    defer: a.cleanup()
    let alias = a.base / "store-alias"
    createSymlink(a.root, alias)
    let cache = a.root / "action-cache"
    let hash = realizationOf("lock-1")
    let rel = "prefixes/" & Package & "/" & prefixLeaf(hash)
    createDir(cache / rel / "bin")
    writeFile(cache / rel / "bin" / "gcc", "cached")
    writeReceiptFile(cache / rel / ReceiptFileName, RealizationReceipt(
      schemaVersion: 1, adapter: "tarball", packageName: Package,
      version: Version, realizationHash: hash, realizedPath: rel,
      declaredExecutablePath: "bin/gcc", lockIdentity: "lock-1"))
    let mixed = @[LogicalRoot(label: "store", path: alias, kind: lrkTracked,
        storeInputCheck: sicReceipt),
      LogicalRoot(label: "action-cache", path: expandFilename(cache),
        kind: lrkTracked)]
    let spelled = alias / "action-cache" / rel / "bin" / "gcc"
    check readIdentity(mixed, spelled) == readIdentity(spelled)

suite "a tarball provisioning receipt is identified by what it realized":
  # Measured on a producer and a consumer with separate stores (2026-12-04):
  # a compile declares its toolchain's provisioning receipt, and the
  # receipt's `selectedUrl` and `cacheHit` differed between a producer that
  # downloaded the archive and a consumer that did not.
  proc receiptText(selectedUrl: string; cacheHit: bool;
                   prefix = "prefixes/gcc/15.3.0-aaaa";
                   schema = "reprobuild.tarball-provision.v2"): string =
    "{\"schema\":\"" & schema & "\",\"digestAlgorithm\":\"sha256\"," &
      "\"digestValue\":\"cde8\",\"packageSelector\":\"gcc\"," &
      "\"planIndex\":0,\"prefix\":\"" & prefix & "\",\"executable\":\"" &
      prefix & "/bin/gcc\",\"selectedUrl\":\"" & selectedUrl &
      "\",\"cacheHit\":" & $cacheHit & "}\n"

  proc writeReceipt(h: Host; name, text: string): string =
    result = h.root / "tool-store" / "provisioning" / "receipts" / name
    createDir(result.parentDir)
    writeFile(result, text)

  test "how the archive was obtained does not change the identity":
    let a = host("a21")
    let b = host("b21", rootName = "consumer-store-root")
    defer: a.cleanup()
    defer: b.cleanup()
    let ra = a.writeReceipt("tarball-provision.gcc.ab29.receipt",
      receiptText("https://mirror.example/gcc.tar.xz", false))
    let rb = b.writeReceipt("tarball-provision.gcc.ab29.receipt",
      receiptText("cache", true))
    for check0 in [sicReceipt, sicChecksum]:
      check readIdentity(a.roots(check0), ra) ==
        readIdentity(b.roots(check0), rb)
    # Falsifier: unmarked, the bytes differ.
    check readIdentity(a.roots(sicNotStore), ra) !=
      readIdentity(b.roots(sicNotStore), rb)

  test "what was realized does change it":
    let a = host("a22")
    defer: a.cleanup()
    let one = a.writeReceipt("tarball-provision.gcc.1.receipt",
      receiptText("cache", true))
    let other = a.writeReceipt("tarball-provision.gcc.2.receipt",
      receiptText("cache", true, prefix = "prefixes/gcc/15.3.0-bbbb"))
    check readIdentity(a.roots(), one) != readIdentity(a.roots(), other)

  test "every other field is bound, an added one included":
    let a = host("a24")
    defer: a.cleanup()
    let base = receiptText("cache", true)
    let one = a.writeReceipt("tarball-provision.gcc.4.receipt", base)
    let digest = a.writeReceipt("tarball-provision.gcc.5.receipt",
      base.replace("\"cde8\"", "\"cde9\""))
    let plan = a.writeReceipt("tarball-provision.gcc.6.receipt",
      base.replace("\"planIndex\":0", "\"planIndex\":1"))
    let added = a.writeReceipt("tarball-provision.gcc.7.receipt",
      base.replace("{", "{\"layout\":\"v2\","))
    for other in [digest, plan, added]:
      check readIdentity(a.roots(), one) != readIdentity(a.roots(), other)

  test "a receipt that lacks an identity field is read by bytes":
    let a = host("a25")
    defer: a.cleanup()
    let lacking = a.writeReceipt("tarball-provision.gcc.8.receipt",
      receiptText("cache", true).replace("\"planIndex\":0,", ""))
    check readIdentity(a.roots(), lacking) ==
      readIdentity(a.roots(sicNotStore), lacking)

  test "another schema or a file that is not JSON is read by bytes":
    let a = host("a23")
    defer: a.cleanup()
    let foreign = a.writeReceipt("nix-tool-provision.gcc.1.receipt",
      receiptText("cache", true, schema = "reprobuild.other.v1"))
    let garbage = a.writeReceipt("tarball-provision.gcc.3.receipt", "{nope")
    check readIdentity(a.roots(), foreign) ==
      readIdentity(a.roots(sicNotStore), foreign)
    check readIdentity(a.roots(), garbage) ==
      readIdentity(a.roots(sicNotStore), garbage)

suite "REPRO_STORE_INPUT_CHECK=checksum identifies by relocated bytes":
  test "equal-length store roots agree":
    let a = host("a7", rootName = "store-aa")
    let b = host("b7", rootName = "store-bb")
    defer: a.cleanup()
    defer: b.cleanup()
    check (a.root.len == b.root.len)
    check readFile(a.gcc()) != readFile(b.gcc())
    check readIdentity(a.roots(sicChecksum), a.gcc()) ==
      readIdentity(b.roots(sicChecksum), b.gcc())
    check a.strongOf(sicChecksum) == b.strongOf(sicChecksum)

  test "a tool modified in place is another identity":
    let a = host("a8", rootName = "store-aa")
    let tampered = host("t8", rootName = "store-bb", body = "trojan-code")
    defer: a.cleanup()
    defer: tampered.cleanup()
    check readIdentity(a.roots(sicChecksum), a.gcc()) !=
      readIdentity(tampered.roots(sicChecksum), tampered.gcc())
    check a.strongOf(sicChecksum) != tampered.strongOf(sicChecksum)

  test "the measured limit: store roots of different lengths differ":
    let a = host("a9", rootName = "store")
    let b = host("b9", rootName = "consumer-store-root")
    defer: a.cleanup()
    defer: b.cleanup()
    check readIdentity(a.roots(sicChecksum), a.gcc()) !=
      readIdentity(b.roots(sicChecksum), b.gcc())

  test "checksum, receipt and content identities are distinct":
    let a = host("a10")
    defer: a.cleanup()
    let receipt = readIdentity(a.roots(sicReceipt), a.gcc())
    let checksum = readIdentity(a.roots(sicChecksum), a.gcc())
    let content = readIdentity(a.gcc())
    check receipt != checksum
    check receipt != content
    check checksum != content
    # A file with no store root path in it: the checksum digest still
    # differs from the content digest, by its purpose.
    let header = a.prefix / "include" / "stdio.h"
    check readIdentity(a.roots(sicChecksum), header) != readIdentity(header)

  test "only a spelling that ends at a path boundary is substituted":
    # Equal-length roots, so a substitution of `<root>2` would make the two
    # files equal although they name other directories.
    let a = host("a18", rootName = "store-aa")
    let b = host("b18", rootName = "store-bb")
    defer: a.cleanup()
    defer: b.cleanup()
    for h in [a, b]:
      writeFile(h.prefix / "include" / "paths.h", h.root & "2/include\n")
    check readIdentity(a.roots(sicChecksum), a.prefix / "include" / "paths.h") !=
      readIdentity(b.roots(sicChecksum), b.prefix / "include" / "paths.h")

  test "a file holding the token verbatim is not one holding the root":
    # Found by the second review: before the file's own NULs were doubled,
    # bytes that spelled the substitution's token equalled the root's path.
    let a = host("a20", rootName = "store-aa")
    defer: a.cleanup()
    let planted = a.prefix / "include" / "planted.h"
    let honest = a.prefix / "include" / "honest.h"
    writeFile(planted, "\0repro-store-root:store/include\n")
    writeFile(honest, a.root & "/include\n")
    check readIdentity(a.roots(sicChecksum), planted) !=
      readIdentity(a.roots(sicChecksum), honest)

  test "the setting parses its two values and refuses any other":
    check parseStoreInputCheck("") == sicReceipt
    check parseStoreInputCheck("receipt") == sicReceipt
    check parseStoreInputCheck("checksum") == sicChecksum
    expect ValueError:
      discard parseStoreInputCheck("bytes")
