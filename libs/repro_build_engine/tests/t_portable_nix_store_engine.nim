## The engine's use of a Nix store resolver for portable records: a record
## that reads under the store binds each store path through
## `BuildEngineConfig.portableNixStore`, after one batched
## `portableNixStorePrefetch`, and the engine's own portable lookup on another
## checkout asks the same resolver, so a different NAR hash there is a miss.
##
## MOCK POLICY: the store directory is a temporary directory passed through
## `BuildEngineConfig.portableNixStoreDir` (production leaves it empty, which
## means `/nix/store`), and the resolver is a table: querying a real store is
## the resolver's job and is tested with it. The engine, the record, the memo
## store and the lookup are the real ones.

import std/[options, os, strutils, unittest]

from repro_test_support import testCaseScratchSlug

import repro_build_engine
import repro_core/paths
import repro_hash
import repro_local_store

let TmpDir = absolutePath("build/test-tmp/t_portable_nix_store_engine-" &
  testCaseScratchSlug())

const GlibcName = "0123456789abcdfghijklmnpqrsvwxyz-glibc-2.40"

proc fingerprintForPayload(payload: string): ContentDigest =
  casDigest(payload.toOpenArrayByte(0, payload.high),
            domain = hdActionFingerprint)

proc storeDir(): string = TmpDir / "nix" / "store"

proc project(name: string): string =
  result = TmpDir / name / "proj"
  createDir(result / "src")
  createDir(result / "out")
  writeFile(result / "src" / "main.c", "int main;\n")

type Probe = ref object
  prefetched: seq[seq[string]]
  asked: seq[string]

proc resolverFor(probe: Probe; narHash: string): NixStoreResolver =
  result = proc(basename: string): NixStoreBinding {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      probe.asked.add(basename)
    if basename == GlibcName:
      NixStoreBinding(kind: nsbBound, basename: basename, narHash: narHash)
    else:
      NixStoreBinding(kind: nsbUnregistered, basename: basename)

proc prefetchFor(probe: Probe): NixStorePrefetch =
  result = proc(basenames: seq[string]) {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      probe.prefetched.add(basenames)

proc build(p, sharedRoot: string; probe: Probe; narHash: string;
           lookup = false; resolver = true): BuildRunResult =
  let action = BuildAction(
    governingLockIdentity: lockIdentityOutsideSolvedGraph(),
    kind: bakWriteText, id: "t-pnse-write", deps: @[],
    inputs: @[p / "src" / "main.c", storeDir() / GlibcName / "lib" / "libc.so.6"],
    outputs: @[p / "out" / "result.txt"],
    cwd: p, cacheable: true, actionCachePolicy: ffpChecksum,
    weakFingerprint: fingerprintForPayload("t-pnse-write"),
    builtinText: "built\n")
  var config = defaultBuildEngineConfig(p.parentDir / "cache")
  config.maxParallelism = 1
  config.actionCacheRoot = sharedRoot
  config.portableRoots = @[
    LogicalRoot(label: "project", path: p, kind: lrkTracked)]
  config.portableLookup = lookup
  config.portableNixStoreDir = storeDir()
  if resolver:
    config.portableNixStore = resolverFor(probe, narHash)
    config.portableNixStorePrefetch = prefetchFor(probe)
  runBuild(graph(@[action], newSeq[BuildPool]()), config)

proc traceText(run: BuildRunResult): string =
  for event in run.trace:
    result.add($event & "\n")

suite "the engine binds Nix store reads through the configured resolver":

  setup:
    if dirExists(TmpDir):
      removeDir(extendedPath(TmpDir))
    createDir(storeDir() / GlibcName / "lib")
    writeFile(storeDir() / GlibcName / "lib" / "libc.so.6", "libc-bytes")

  test "a store input is bound by its NAR hash, after one prefetch":
    let probe = Probe()
    let run = build(project("a"), TmpDir / "shared", probe, "sha256-glibcA")
    require run.results.len == 1
    let r = run.results[0]
    checkpoint(r.portableReason)
    check r.portable
    check probe.prefetched == @[@[GlibcName]]
    check GlibcName in probe.asked
    let roots = @[LogicalRoot(label: "project", path: project("a"),
      kind: lrkTracked)]
    let hit = lookupMemo(TmpDir / "shared" / "portable-memo", roots,
      r.portableWeakHex, nixStore = resolverFor(Probe(), "sha256-glibcA"))
    require hit.isSome
    var sawStore = false
    for input in hit.get().inputs:
      if input.path == "nix-store:" & GlibcName:
        sawStore = true
        check input.digest == nixStoreRootIdentity("sha256-glibcA")
    check sawStore

  test "without a resolver the store input keeps the record on this host":
    let probe = Probe()
    let run = build(project("nil"), TmpDir / "shared-nil", probe,
      "sha256-glibcA", resolver = false)
    let r = run.results[0]
    check not r.portable
    check GlibcName in r.portableReason

  test "the engine's lookup on another checkout asks its own resolver":
    let shared = TmpDir / "shared-lookup"
    let producer = build(project("producer"), shared, Probe(), "sha256-glibcA")
    require producer.results[0].portable
    # Same NAR hash on the consumer: resolved from the record, not run.
    let same = Probe()
    let served = build(project("consumer-same/deeper"), shared, same,
      "sha256-glibcA", lookup = true)
    checkpoint(served.traceText())
    check not served.results[0].launched
    check "portable-resolved" in served.traceText()
    check same.prefetched.len > 0 and GlibcName in same.prefetched[0]
    # Another NAR hash: a miss naming the store path, and the action runs.
    let other = build(project("consumer-other/deeper"), shared, Probe(),
      "sha256-glibcB", lookup = true)
    checkpoint(other.traceText())
    check other.results[0].launched
    # The miss says the store path's identity DIFFERS, naming both NAR
    # identities: not that no resolver could identify it.
    let miss = other.traceText()
    check ("nix-store:" & GlibcName & " (pikRead) differs") in miss
    check nixStoreRootIdentity("sha256-glibcA") in miss
    check nixStoreRootIdentity("sha256-glibcB") in miss
    check "not bound by this host's Nix store" notin miss
