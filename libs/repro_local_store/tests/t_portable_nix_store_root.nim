## Reads under a Nix store path in a portable record: one input per store
## path, named by its basename and identified by its NAR hash, and how the
## lookup on another host checks it against its own store.
##
## What is pinned, each against the falsifier named in its case:
##
##   * COLLAPSE: every read, probe and listing inside one store path is the
##     one input `nix-store:<basename>`, identified by `nixStoreRootIdentity`.
##   * WHERE IT RESOLVES: a symbolic link inside a store path that points
##     into another store path binds both; one that points into the checkout
##     binds the store path and the checkout file by content; one that points
##     anywhere else makes the record non-portable, naming where it landed.
##   * REFUSALS: no resolver (the rule before the binding existed), a path the
##     store has not registered, a read or listing of the store directory
##     itself and `.links` make the record non-portable, and the reason names
##     which. A probe of the store directory is implied by a bound store
##     path, and refused without one.
##   * LOOKUP: a consumer whose store registers the same NAR hash computes the
##     same strong fingerprint from another checkout; another hash, an
##     unregistered path or no resolver is a miss, and the miss names the
##     store path and the answer.
##
## MOCK POLICY: the store directory is a temporary directory passed through
## the classifier's `nixStoreDir` parameter, and the resolver is a table. The
## classifier's job is to name and collapse what a resolver binds; querying a
## real store is the resolver's, and is tested with it. Every file and link
## is real.

import std/[options, os, strutils, tables, tempfiles, unittest]

import repro_core/paths
import repro_local_store

const
  GlibcName = "0123456789abcdfghijklmnpqrsvwxyz-glibc-2.40"
  GccName = "zyxwvsrqpnmlkjihgfdcba9876543210-gcc-lib-14"
  UnknownName = "11111111111111111111111111111111-unknown"

type Fixture = object
  base, store, project, outside: string

proc glibc(f: Fixture): string = f.store / GlibcName
proc gcc(f: Fixture): string = f.store / GccName

proc fixture(name: string): Fixture =
  result.base = createTempDir("nix-store-root-" & name & "-", "")
  result.store = result.base / "nix" / "store"
  result.project = result.base / "checkout-" & name / "project"
  result.outside = result.base / "elsewhere"
  createDir(result.store / GlibcName / "lib")
  createDir(result.store / GccName / "lib")
  createDir(result.store / ".links")
  createDir(result.project / "src")
  createDir(result.outside)
  writeFile(result.store / GlibcName / "lib" / "libc.so.6", "libc-bytes")
  writeFile(result.store / GlibcName / "lib" / "ld.so", "ld-bytes")
  writeFile(result.store / GccName / "lib" / "libgcc_s.so.1", "gcc-bytes")
  writeFile(result.store / ".links" / "abc", "dedup")
  writeFile(result.project / "src" / "a.c", "int a;\n")
  writeFile(result.outside / "host.conf", "host-config")
  createSymlink("../../" & GccName & "/lib/libgcc_s.so.1",
    result.store / GlibcName / "lib" / "libgcc_s.so.1")
  createSymlink(result.outside / "host.conf",
    result.store / GlibcName / "etc-link")
  createSymlink(result.project / "src" / "a.c",
    result.store / GlibcName / "proj-link")

proc cleanup(f: Fixture) = removeDir(extendedPath(f.base))

proc roots(f: Fixture): seq[LogicalRoot] =
  @[LogicalRoot(label: "project", path: f.project, kind: lrkTracked)]

proc tableResolver(hashes: Table[string, string]): NixStoreResolver =
  let table = hashes
  result = proc(basename: string): NixStoreBinding {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      if basename in table:
        try:
          NixStoreBinding(kind: nsbBound, basename: basename,
            narHash: table[basename])
        except KeyError:
          NixStoreBinding(kind: nsbStoreUnqueryable, basename: basename)
      else:
        NixStoreBinding(kind: nsbUnregistered, basename: basename,
          detail: "no valid path")

proc producerStore(): Table[string, string] =
  {GlibcName: "sha256-glibcAAAA", GccName: "sha256-gccBBBB"}.toTable

proc fingerprint(f: Fixture; reads: seq[string]; probes: seq[string] = @[];
                 enumerations: seq[string] = @[];
                 resolver: NixStoreResolver): PortableFingerprint =
  computePortableFingerprint(roots(f), @["cc", "a.c"], f.project, @[],
    @[f.project / "src" / "a.c"], reads, probes, enumerations,
    nixStore = resolver, nixStoreDir = f.store)

proc storeInputs(fp: PortableFingerprint): seq[PortableInput] =
  for input in fp.inputs:
    if input.path.startsWith(NixStoreLabel & ":"):
      result.add(input)

suite "Nix store paths in portable records":

  test "every access inside one store path is one input bound by its NAR hash":
    let f = fixture("collapse")
    defer: f.cleanup()
    let fp = f.fingerprint(
      reads = @[f.project / "src" / "a.c", f.glibc / "lib" / "libc.so.6",
        f.glibc / "lib" / "ld.so"],
      probes = @[f.glibc / "lib" / "missing.so"],
      enumerations = @[f.glibc / "lib"],
      resolver = tableResolver(producerStore()))
    check fp.portable
    check fp.reason == ""
    let store = fp.storeInputs()
    check store.len == 1
    check store[0].path == "nix-store:" & GlibcName
    check store[0].kind == pikRead
    check store[0].digest == nixStoreRootIdentity("sha256-glibcAAAA")
    # The checkout file is still its own input, by content.
    var sawSource = false
    for input in fp.inputs:
      if input.path == "project:src/a.c": sawSource = true
    check sawSource

  test "a link into another store path binds both store paths":
    let f = fixture("link-store")
    defer: f.cleanup()
    let fp = f.fingerprint(reads = @[f.glibc / "lib" / "libgcc_s.so.1"],
      resolver = tableResolver(producerStore()))
    check fp.portable
    var paths: seq[string] = @[]
    for input in fp.storeInputs(): paths.add(input.path)
    check ("nix-store:" & GlibcName) in paths
    check ("nix-store:" & GccName) in paths
    check paths.len == 2

  test "a link into the checkout is not portable: its target is this host's path":
    # The NAR hash pins the link's target STRING, an absolute path on this
    # host. Another host holding the same store path has the same string,
    # which names this host's checkout, not its own: logicalizing the
    # landing would verify a record whose tool reads elsewhere there.
    let f = fixture("link-project")
    defer: f.cleanup()
    let fp = f.fingerprint(reads = @[f.glibc / "proj-link"],
      resolver = tableResolver(producerStore()))
    check not fp.portable
    check (f.project / "src" / "a.c") in fp.reason
    check "outside the Nix store" in fp.reason
    # A relative link that climbs out of the store is the same case.
    createSymlink("../../../checkout-link-project/project/src/a.c",
      f.glibc / "climb")
    let climb = f.fingerprint(reads = @[f.glibc / "climb"],
      resolver = tableResolver(producerStore()))
    check not climb.portable

  test "a pattern-scoped listing of the store directory is the store directory":
    let f = fixture("pattern")
    defer: f.cleanup()
    let fp = f.fingerprint(reads = @[],
      enumerations = @[patternScopedEnumerationPath(f.store, "*.nimble")],
      resolver = tableResolver(producerStore()))
    check not fp.portable
    check "store directory" in fp.reason

  test "a record naming a malformed store basename is refused on the consumer":
    let f = fixture("malformed")
    defer: f.cleanup()
    for bad in ["", ".links", "a/../" & GlibcName, "." & GlibcName]:
      let entry = PathSetEntry(kind: pikRead, path: "nix-store:" & bad,
        role: irObserved)
      # A resolver that would bind anything: only the shape check refuses.
      let anything = proc(basename: string): NixStoreBinding {.gcsafe,
          raises: [].} =
        NixStoreBinding(kind: nsbBound, basename: basename,
          narHash: "sha256-x")
      check currentIdentity(roots(f), entry, nixStore = anything).isNone

  test "a link out of the store to anywhere else is not portable, naming where it landed":
    let f = fixture("link-out")
    defer: f.cleanup()
    let fp = f.fingerprint(reads = @[f.glibc / "etc-link"],
      resolver = tableResolver(producerStore()))
    check not fp.portable
    check (f.outside / "host.conf") in fp.reason

  test "a link crossed on the way binds its own store path, even when the access lands back":
    # glibc/lib/via -> gcc/lib/hop -> glibc/lib/libc.so.6: the access lands
    # in glibc, but gcc's link decided where; a different gcc build could
    # send it elsewhere.
    let f = fixture("crossed")
    defer: f.cleanup()
    createSymlink("../../" & GlibcName & "/lib/libc.so.6",
      f.gcc / "lib" / "hop")
    createSymlink("../../" & GccName & "/lib/hop", f.glibc / "lib" / "via")
    let fp = f.fingerprint(reads = @[f.glibc / "lib" / "via"],
      resolver = tableResolver(producerStore()))
    check fp.portable
    var paths: seq[string] = @[]
    for input in fp.storeInputs(): paths.add(input.path)
    check ("nix-store:" & GlibcName) in paths
    check ("nix-store:" & GccName) in paths

  test "a link crossed outside the store is not portable, wherever the access lands":
    let f = fixture("crossed-out")
    defer: f.cleanup()
    createSymlink(f.glibc / "lib" / "libc.so.6", f.outside / "profile-link")
    createSymlink(f.outside / "profile-link", f.glibc / "lib" / "out")
    let fp = f.fingerprint(reads = @[f.glibc / "lib" / "out"],
      resolver = tableResolver(producerStore()))
    check not fp.portable
    check (f.outside / "profile-link") in fp.reason

  test "a store directory reached through a symbolic link still binds":
    # On macOS the temporary directory is under /var, a link to
    # /private/var; a host can also reach /nix itself through a link. Links
    # crossed while resolving the store directory are where the host keeps
    # the store, not links inside any store path, and an access that lands
    # in the resolved store directory is in the store.
    let f = fixture("linked-store")
    defer: f.cleanup()
    let real = f.base / "real-nix"
    moveDir(f.base / "nix", real)
    createSymlink(real, f.base / "nix")
    let fp = f.fingerprint(
      reads = @[f.glibc / "lib" / "libc.so.6",
        f.glibc / "lib" / "libgcc_s.so.1"],
      resolver = tableResolver(producerStore()))
    checkpoint(fp.reason)
    check fp.portable
    var paths: seq[string] = @[]
    for input in fp.storeInputs(): paths.add(input.path)
    check ("nix-store:" & GlibcName) in paths
    check ("nix-store:" & GccName) in paths
    # A link INSIDE a store path pointing out is still refused.
    let outward = f.fingerprint(reads = @[f.glibc / "etc-link"],
      resolver = tableResolver(producerStore()))
    check not outward.portable
    # A store link aimed at where THIS host really keeps the store names a
    # path another host does not have: refused, not read as the store.
    createSymlink(real / "store" / GccName / "lib" / "libgcc_s.so.1",
      f.glibc / "real-spelled")
    let realTarget = f.fingerprint(reads = @[f.glibc / "real-spelled"],
      resolver = tableResolver(producerStore()))
    check not realTarget.portable
    # So is an access spelled at the real location in the first place.
    let realSpelled = f.fingerprint(
      reads = @[real / "store" / GlibcName / "lib" / "libc.so.6"],
      resolver = tableResolver(producerStore()))
    check not realSpelled.portable
    # `..` out of a link on the store directory's own path: the walk keeps
    # the link as written, but the system climbs from where it points, so
    # where such an access lands is not known from its spelling. Refused.
    createSymlink("../../../nix/store/" & GccName & "/lib/libgcc_s.so.1",
      f.glibc / "climb-out")
    let climbOut = f.fingerprint(reads = @[f.glibc / "climb-out"],
      resolver = tableResolver(producerStore()))
    check not climbOut.portable

  test "a store directory behind two levels of links still binds":
    # `nix` is a link whose target holds `store` as a link again: both lie
    # on the store directory's own path, spelled canonically.
    let f = fixture("linked-twice")
    defer: f.cleanup()
    let realStore = f.base / "disk" / "store"
    createDir(f.base / "disk")
    moveDir(f.base / "nix" / "store", realStore)
    createDir(f.base / "mid")
    createSymlink(realStore, f.base / "mid" / "store")
    removeDir(f.base / "nix")
    createSymlink(f.base / "mid", f.base / "nix")
    let fp = f.fingerprint(reads = @[f.glibc / "lib" / "libc.so.6"],
      resolver = tableResolver(producerStore()))
    checkpoint(fp.reason)
    check fp.portable
    check fp.storeInputs().len == 1

  test "without a resolver every store path is non-portable, as before":
    let f = fixture("nil")
    defer: f.cleanup()
    let fp = f.fingerprint(reads = @[f.glibc / "lib" / "libc.so.6"],
      resolver = nil)
    check not fp.portable
    check (f.glibc / "lib" / "libc.so.6") in fp.reason

  test "a probe of the store directory is implied by a bound store path, and only then":
    # Every compiler that canonicalizes a store path stats and reads the
    # link of each component, the store directory among them. Item 5
    # refuses a READ or a LISTING of the store directory; a probe of it is
    # implied by any store path the record binds, since a consumer that
    # verifies that path has the directory. Falsifiers: refusing every probe
    # of the store directory makes `withPath` non-portable; implying it
    # without a bound store path makes `alone` portable, though the probe
    # may have been a tool asking whether the host has a Nix store at all.
    let f = fixture("dirprobe")
    defer: f.cleanup()
    let withPath = f.fingerprint(reads = @[f.glibc / "lib" / "libc.so.6"],
      probes = @[f.store], resolver = tableResolver(producerStore()))
    check withPath.portable
    check withPath.reason == ""
    check withPath.storeInputs().len == 1
    let without = f.fingerprint(reads = @[f.glibc / "lib" / "libc.so.6"],
      resolver = tableResolver(producerStore()))
    check withPath.strongHex == without.strongHex
    let alone = f.fingerprint(reads = @[], probes = @[f.store],
      resolver = tableResolver(producerStore()))
    check not alone.portable
    check "binds no store path" in alone.reason

  test "an unregistered path, the store itself and .links are refused, naming why":
    let f = fixture("refuse")
    defer: f.cleanup()
    createDir(f.store / UnknownName)
    writeFile(f.store / UnknownName / "x", "x")
    let unknown = f.fingerprint(reads = @[f.store / UnknownName / "x"],
      resolver = tableResolver(producerStore()))
    check not unknown.portable
    check "unregistered" in unknown.reason
    check UnknownName in unknown.reason
    let listing = f.fingerprint(reads = @[], enumerations = @[f.store],
      resolver = tableResolver(producerStore()))
    check not listing.portable
    check "store directory" in listing.reason
    let links = f.fingerprint(reads = @[f.store / ".links" / "abc"],
      resolver = tableResolver(producerStore()))
    check not links.portable
    check ".links" in links.reason

  test "lookup: the same NAR hash verifies from another checkout; another does not":
    let producer = fixture("producer")
    defer: producer.cleanup()
    let consumer = fixture("consumer")
    defer: consumer.cleanup()
    let reads = proc(f: Fixture): seq[string] =
      @[f.project / "src" / "a.c", f.glibc / "lib" / "libc.so.6"]
    let fp = producer.fingerprint(reads = reads(producer),
      resolver = tableResolver(producerStore()))
    check fp.portable
    let record = newPortableMemoRecord(fp.weakHex, fp.inputs, fp.strongHex,
      newSeq[PortableOutput](), ffpChecksum, elComplete, MonitoredEvidence)
    let same = strongForPathSet(roots(consumer), fp.weakHex, record.pathSet,
      nixStore = tableResolver(producerStore()))
    check same == some(fp.strongHex)
    check differingInput(roots(consumer), record,
      nixStore = tableResolver(producerStore())) == ""
    # Another NAR hash on the consumer's store: a different strong
    # fingerprint, and the miss names the store path.
    var other = producerStore()
    other[GlibcName] = "sha256-glibcCCCC"
    let moved = strongForPathSet(roots(consumer), fp.weakHex, record.pathSet,
      nixStore = tableResolver(other))
    check moved.isSome and moved.get() != fp.strongHex
    check ("nix-store:" & GlibcName) in differingInput(roots(consumer),
      record, nixStore = tableResolver(other))
    # Not registered on the consumer, or no resolver: cannot be identified.
    var missing = producerStore()
    missing.del(GlibcName)
    check strongForPathSet(roots(consumer), fp.weakHex, record.pathSet,
      nixStore = tableResolver(missing)).isNone
    check "unregistered" in differingInput(roots(consumer), record,
      nixStore = tableResolver(missing))
    check strongForPathSet(roots(consumer), fp.weakHex, record.pathSet,
      nixStore = nil).isNone
