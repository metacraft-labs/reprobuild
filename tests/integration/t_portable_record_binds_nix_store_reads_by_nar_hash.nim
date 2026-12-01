## A portable record names each Nix store path it reads by the path's NAR
## hash, as this host's store registered it, and a consumer whose store
## registered another hash, or none, does not match it.
##
## Edge-Derived-Identities.md §3.2, the amendment "the Nix store root". The
## record writer (`computePortableFingerprint`'s
## `nixStore`) asks the configured resolver about each store path; this test
## gives it the resolver a build is configured with
## (`repro_local_store/nix_store_resolver.hostNixStoreResolution`, what
## `wirePortableCache` installs) over this host's real store, and checks:
##
##   * reads under two store paths are two `nix-store:<hash>-<name>` inputs,
##     each `nar:<SRI>` with the hash `nix-store --query --hash` gives, and
##     no other input names those reads;
##   * a second checkout with the same store is served;
##   * a consumer whose store holds the same path under another NAR hash
##     misses, and so does one whose store lacks the path;
##   * a read under `/nix/store/.links` keeps the record on this host, and
##     the reason names the path;
##   * an installed-images directory inside a store path declares no
##     `reprobuild-images` root, and a read of an image there is that store
##     path's `nix-store` input;
##   * `wirePortableCache` installs a resolver that binds this store.
##
## The falsifier that drops the NAR hash from the identity serves the
## consumer with the other hash; that consumer case is what catches it.
##
## Linux only: the binding is measured on a Linux store.
##
## MOCK POLICY. The producer and the second checkout use this host's real
## store through the real resolver. A consumer on ANOTHER host, whose store
## registered the same path under another NAR hash or not at all, cannot
## exist on this one: its store is played by a small `nix` wrapper that
## answers the resolver's one query (`nix path-info --json`) as that store
## would, by rewriting the real answer's `narHash` or by answering `null`.
## Everything else is real: the engine, the record, the memo store and the
## lookup.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[options, os, strutils, tempfiles, unittest]

import repro_build_engine
import repro_cli_support/portable_cache
import repro_core/nix_store_roots
import repro_core/host_nix_calls
import repro_hash
import repro_local_store
import repro_local_store/nix_store_binding
import repro_local_store/nix_store_resolver
import repro_test_support/reasoned_skip

const
  LinuxOnlyReason = "[platform N/A] the binding is measured on a Linux store"
  NoNixReason = "[host N/A] no nix-store on PATH; the resolver asks this " &
    "host's real store"
  OtherNarHash = "sha256-hM20uyap1a0M9d344I692r+ik4gTMyj60cQWO+hAYP8="
    ## A well-formed NAR hash that is not the hash of any path this test
    ## reads (it is the stdlib's nixpkgs source's).

proc run(cmd: string; args: openArray[string]): tuple[output: string;
    code: int] =
  # Not resolved through its link: `nix-store` is a link to the multi-call
  # `nix`, which decides what it is from the name it was run by. Bounded
  # (`host_nix_calls`): on a host below Nix's `min-free`, or while another
  # collection holds the GC lock, an unbounded call waited for that
  # collection with no report; past the GC-wait bound this fails the case
  # with the diagnostic naming the wait.
  let r = runHostNixOrRaise(findExe(cmd, followSymlinks = false), args)
  (r.output.strip(), r.exitCode)

proc oracleNarHash(storePath: string): string =
  ## The registered NAR hash in SRI form, by two Nix commands the resolver
  ## does not run.
  let b32 = run("nix-store", ["--query", "--hash", storePath])
  doAssert b32.code == 0, b32.output
  let sri = run("nix", ["--extra-experimental-features", "nix-command",
    "hash", "convert", "--hash-algo", "sha256", "--to", "sri", b32.output])
  doAssert sri.code == 0, sri.output
  sri.output

proc storeRootOf(path: string): string =
  ## The store path (`/nix/store/<hash>-<name>`) `path` lies in.
  result = expandFilename(path)
  while result.len > 0 and parentDir(result) != DefaultNixStoreDir:
    result = parentDir(result)

proc referencedFileOf(storePath: string): string =
  ## A regular file inside another store path `storePath` refers to, or "".
  let refs = run("nix-store", ["--query", "--references", storePath])
  if refs.code != 0:
    return ""
  for line in refs.output.splitLines():
    let other = line.strip()
    if other.len == 0 or other == storePath or not dirExists(other):
      continue
    for path in walkDirRec(other):
      if fileExists(path) and not symlinkExists(path):
        return path
  ""

proc fingerprintForPayload(payload: string): ContentDigest =
  casDigest(payload.toOpenArrayByte(0, payload.high),
            domain = hdActionFingerprint)

proc project(root, name: string): string =
  result = root / name / "proj"
  createDir(result / "src")
  createDir(result / "out")
  writeFile(result / "src" / "main.c", "int main;\n")

proc consumerNix(root, name, mode: string): string =
  ## A `nix` that answers `nix path-info` as another host's store would:
  ## `other-hash` rewrites every `narHash` in the real answer, `missing`
  ## answers `null` for every path asked. Anything else is the real Nix.
  let real = hostNixExecutable()
  result = root / (name & "-nix")
  let answer =
    if mode == "other-hash":
      "\"" & real & "\" \"$@\" | sed -e 's#\"narHash\":\"[^\"]*\"#" &
        "\"narHash\":\"" & OtherNarHash & "\"#g'"
    else:
      "printf '{'; sep=''; for a in \"$@\"; do case \"$a\" in " &
        "/nix/store/*) printf '%s\"%s\":null' \"$sep\" \"$a\"; sep=',';; " &
        "esac; done; printf '}\\n'"
  writeFile(result, "#!/bin/sh\n" &
    "case \" $* \" in *\" path-info \"*) " & answer & ";;\n" &
    "*) exec \"" & real & "\" \"$@\";; esac\n")
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

proc build(p, shared: string; reads: seq[string];
           resolution: HostNixStoreResolution; lookup = false;
           imagesDir = ""; storeDir = ""): BuildRunResult =
  ## One write-text action whose declared inputs are `reads`, recorded and
  ## looked up portably against `shared`, the memo store every checkout of
  ## this test shares.
  let action = BuildAction(
    governingLockIdentity: lockIdentityOutsideSolvedGraph(),
    kind: bakWriteText, id: "t-prbnsr-write", deps: @[],
    inputs: @[p / "src" / "main.c"] & reads,
    outputs: @[p / "out" / "result.txt"],
    cwd: p, cacheable: true, actionCachePolicy: ffpChecksum,
    weakFingerprint: fingerprintForPayload("t-prbnsr-write"),
    builtinText: "built\n")
  var config = defaultBuildEngineConfig(p.parentDir / "cache")
  config.maxParallelism = 1
  config.actionCacheRoot = shared
  config.portableRoots = @[
    LogicalRoot(label: "project", path: p, kind: lrkTracked)]
  config.portableLookup = lookup
  config.portableNixStore = resolution.resolver
  config.portableNixStorePrefetch = resolution.prefetch
  config.installedImagesDir = imagesDir
  config.portableNixStoreDir = storeDir
  runBuild(graph(@[action], newSeq[BuildPool]()), config)

proc traceText(run: BuildRunResult): string =
  for event in run.trace:
    result.add($event & "\n")

proc recordOf(r: ActionResult; p, shared: string;
              resolution: HostNixStoreResolution): PortableMemoRecord =
  let roots = @[LogicalRoot(label: "project", path: p, kind: lrkTracked)]
  let hit = lookupMemo(shared / "portable-memo", roots, r.portableWeakHex,
    nixStore = resolution.resolver)
  doAssert hit.isSome, "the record does not verify against its own host"
  hit.get()

suite "a portable record binds Nix store reads by NAR hash":
  var root: string
  setup:
    root = createTempDir("repro-prbnsr-", "")
  teardown:
    removeDir(root)

  test "two store paths, a second checkout, and consumers that miss":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix-store").len == 0:
        skip(NoNixReason)
      else:
        # Two store paths this host's store certainly holds: Nix's own, and
        # one Nix itself refers to (a library of it), with a file read in
        # each. Taken from Nix's references, so it holds on any Linux host
        # with Nix, not only where `/bin/sh` is in the store.
        let nixBin = expandFilename(hostNixExecutable())
        let a = storeRootOf(nixBin)
        let referenced = referencedFileOf(a)
        require referenced.len > 0
        let b = storeRootOf(referenced)
        require a != b and b.startsWith(DefaultNixStoreDir & "/")
        let reads = @[nixBin, referenced]
        let shared = root / "shared"
        let producerDir = project(root, "producer")
        let producer = build(producerDir, shared, reads,
          hostNixStoreResolution())
        require producer.results.len == 1
        let made = producer.results[0]
        checkpoint(made.portableReason)
        check made.portable
        # Two `nix-store:` inputs, each bound by the registered NAR hash,
        # and nothing else names those reads.
        let record = recordOf(made, producerDir, shared,
          hostNixStoreResolution())
        var stores: seq[string]
        for input in record.inputs:
          check not input.path.startsWith(DefaultNixStoreDir)
          if input.path.startsWith("nix-store:"):
            stores.add(input.path)
            let base = input.path["nix-store:".len .. ^1]
            check input.digest ==
              nixStoreRootIdentity(oracleNarHash(DefaultNixStoreDir / base))
        check stores.len == 2
        check ("nix-store:" & lastPathPart(a)) in stores
        check ("nix-store:" & lastPathPart(b)) in stores
        # A second checkout with the same store: served, not run.
        let same = build(project(root, "same/deeper"), shared, reads,
          hostNixStoreResolution(), lookup = true)
        checkpoint(same.traceText())
        check not same.results[0].launched
        check "portable-resolved" in same.traceText()
        # A store that registered another NAR hash for the same paths.
        let other = build(project(root, "other/deeper"), shared, reads,
          hostNixStoreResolution(
            nix = consumerNix(root, "other", "other-hash")), lookup = true)
        checkpoint(other.traceText())
        check other.results[0].launched
        check nixStoreRootIdentity(OtherNarHash) in other.traceText()
        # A store that does not hold them at all.
        let missing = build(project(root, "missing/deeper"), shared, reads,
          hostNixStoreResolution(
            nix = consumerNix(root, "missing", "missing")), lookup = true)
        checkpoint(missing.traceText())
        check missing.results[0].launched
        # Missed because that store lacks the path, not because it could not
        # be asked at all.
        check "unregistered" in missing.traceText()
        check "store-unqueryable" notin missing.traceText()

  test "a read of the store itself or of its .links keeps the record here":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix-store").len == 0:
        skip(NoNixReason)
      else:
        # Classification by path, so the store directory is a temporary one
        # through the engine's test seam (`portableNixStoreDir`): reading
        # the real `/nix/store` itself would list every path in it. The
        # resolver is the host's; the names it is asked are the store's own.
        let store = root / "store" / "nix" / "store"
        createDir(store / ".links")
        writeFile(store / ".links" / "0aaa", "linked bytes\n")
        let links = build(project(root, "links"), root / "shared-links",
          @[store / ".links" / "0aaa"], hostNixStoreResolution(),
          storeDir = store).results[0]
        check not links.portable
        check ".links" in links.portableReason
        let itself = build(project(root, "itself"), root / "shared-itself",
          @[store], hostNixStoreResolution(), storeDir = store).results[0]
        check not itself.portable
        check store in itself.portableReason

  test "an images directory inside a store path is that store path's input":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix-store").len == 0:
        skip(NoNixReason)
      else:
        # A store path holding only files named as reprobuild's images, as
        # a Nix-installed reprobuild's `bin` does: added by content, so it
        # is this test's alone, and deleted at the end.
        let staged = root / "images"
        createDir(staged / "bin")
        for name in ["repro", "reprobuild", "reprobuild-helper"]:
          writeFile(staged / "bin" / name, "image " & name & " " & root & "\n")
        let added = run("nix-store", ["--add", staged])
        require added.code == 0
        let storePath = added.output.splitLines()[^1]
        # Rooted for the test's length, so that a collection on a shared
        # host cannot remove it under the test; then unrooted and deleted.
        let gcRoot = root / "images-gcroot"
        require run("nix-store", ["--realise", storePath, "--add-root",
          gcRoot]).code == 0
        defer:
          if symlinkExists(gcRoot): removeFile(gcRoot)
          discard run("nix-store", ["--delete", storePath])
        let images = storePath / "bin"
        let project = LogicalRoot(label: "project", path: root / "p",
          kind: lrkTracked)
        # Unbound, the directory would be the images root; bound, it is not.
        check portableInputRoots(@[project], images).len == 2
        check portableInputRoots(@[project], images,
          DefaultNixStoreDir) == @[project]
        let p = project(root, "images")
        let r = build(p, root / "shared-images", @[images / "reprobuild"],
          hostNixStoreResolution(), imagesDir = images).results[0]
        checkpoint(r.portableReason)
        check r.portable
        let record = recordOf(r, p, root / "shared-images",
          hostNixStoreResolution())
        var named = false
        for input in record.inputs:
          check not input.path.startsWith(InstalledImagesRootLabel & ":")
          if input.path == "nix-store:" & lastPathPart(storePath):
            named = true
            check input.digest ==
              nixStoreRootIdentity(oracleNarHash(storePath))
        check named

  test "a build's portable configuration binds this host's store":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix-store").len == 0:
        skip(NoNixReason)
      else:
        var config: BuildEngineConfig
        let p = project(root, "wired")
        wirePortableCache(config, p, root / "wired" / "work")
        require config.portableNixStore != nil
        require config.portableNixStorePrefetch != nil
        check portableNixStoreBoundDir(config) == DefaultNixStoreDir
        let a = storeRootOf(expandFilename(hostNixExecutable()))
        let binding = config.portableNixStore(lastPathPart(a))
        check binding.kind == nsbBound
        check binding.narHash == oracleNarHash(a)
