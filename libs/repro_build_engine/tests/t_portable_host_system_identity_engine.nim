## The engine's use of the host system identity for portable records: an
## action that reads the macOS sealed system volume (`/usr/lib/dyld`, a
## plist under `/System/Library`) is published with those reads left out
## and the identity in its weak fingerprint, through
## `BuildEngineConfig.portableHostIdentity` / `portableHostClassifier`. The
## engine's own portable lookup on another checkout computes the same weak
## fingerprint only under the same identity, so another OS build misses.
##
## MOCK POLICY: the identity is read by the real macOS reader through a
## probe that wraps this host's own system calls and replaces only the
## answers a case needs (SIP's filesystem protection on, a sealed root where
## this host's is not, another `ProductBuildVersion`). Every other answer is
## the host's, the classifier is the real one, and the engine, the record,
## the memo store and the lookup are the real ones.

import std/[options, os, strutils, unittest]

from repro_test_support import testCaseScratchSlug
import repro_test_support/reasoned_skip

import repro_build_engine
import repro_core/paths
import repro_hash
import repro_local_store
import repro_local_store/host_system_identity_macos

when defined(macosx):
  import std/posix

  let TmpDir = absolutePath("build/test-tmp/t_portable_host_system_identity_" &
    "engine-" & testCaseScratchSlug())

  const SystemReads = ["/usr/lib/dyld", SealedSystemVersionPlist]

  proc fingerprintForPayload(payload: string): ContentDigest =
    casDigest(payload.toOpenArrayByte(0, payload.high),
              domain = hdActionFingerprint)

  proc project(name: string): string =
    result = TmpDir / name / "proj"
    createDir(result / "src")
    createDir(result / "out")
    writeFile(result / "src" / "main.c", "int main;\n")

  proc actionIn(p: string): BuildAction =
    BuildAction(
      governingLockIdentity: lockIdentityOutsideSolvedGraph(),
      kind: bakWriteText, id: "t-phsie-write", deps: @[],
      inputs: @[p / "src" / "main.c"] & @SystemReads,
      outputs: @[p / "out" / "result.txt"],
      cwd: p, cacheable: true, actionCachePolicy: ffpChecksum,
      weakFingerprint: fingerprintForPayload("t-phsie-write"),
      builtinText: "built\n")

  proc rootsOf(p: string): seq[LogicalRoot] =
    @[LogicalRoot(label: "project", path: p, kind: lrkTracked)]

  proc build(p, sharedRoot: string; identity: HostSystemIdentity;
             classifier: HostSystemPathClassifier = macosSystemPathCovered;
             lookup = false): BuildRunResult =
    var config = defaultBuildEngineConfig(p.parentDir / "cache")
    config.maxParallelism = 1
    config.actionCacheRoot = sharedRoot
    config.portableRoots = rootsOf(p)
    config.portableLookup = lookup
    config.portableHostIdentity = identity
    config.portableHostClassifier = classifier
    runBuild(graph(@[actionIn(p)], newSeq[BuildPool]()), config)

  proc traceText(run: BuildRunResult): string =
    for event in run.trace:
      result.add($event & "\n")

  # --- identities: this host's answers, one replaced at a time ---------------

  proc withCsr(probe: MacosSystemProbe; mask: uint32;
               answer: MacosCsrCheck): MacosSystemProbe =
    let inner = probe.csrCheck
    result = probe
    result.csrCheck = proc(m: uint32): MacosCsrCheck {.gcsafe, raises: [].} =
      if m == mask: answer else: inner(m)

  proc completeProbe(): MacosSystemProbe =
    ## SIP's filesystem protection on, and the root sealed, whatever this
    ## host says; every other answer is the host's.
    result = realMacosSystemProbe().withCsr(CsrAllowUnrestrictedFs,
      MacosCsrCheck(rc: -1, error: EPERM)).withCsr(CsrAllowUnauthenticatedRoot,
      MacosCsrCheck(rc: -1, error: EPERM))
    result.rootMount = proc(): MacosRootMount {.gcsafe, raises: [].} =
      MacosRootMount(ok: true, fsType: "apfs", readOnly: true, snapshot: true)
    result.rootSealedCapability =
      proc(): MacosSealedCapability {.gcsafe, raises: [].} =
        MacosSealedCapability(ok: true, valid: true, sealed: true)

  proc otherBuild(probe: MacosSystemProbe): MacosSystemProbe =
    ## The sealed volume's `ProductBuildVersion` with a letter appended.
    let inner = probe.readFile
    result = probe
    result.readFile = proc(p: string): MacosFileRead {.gcsafe, raises: [].} =
      result = inner(p)
      if p == SealedSystemVersionPlist:
        let at = result.content.find("<key>ProductBuildVersion</key>")
        if at >= 0:
          let close = result.content.find("</string>", at)
          if close > 0:
            result.content.insert("z", close)

  let complete = readMacosSystemIdentity(completeProbe())
  let moved = readMacosSystemIdentity(completeProbe().otherBuild())
  let incomplete = readMacosSystemIdentity(completeProbe().withCsr(
    CsrAllowUnrestrictedFs, MacosCsrCheck(rc: 0)))

  suite "the engine binds macOS system reads by the OS build identity":

    setup:
      if dirExists(TmpDir):
        removeDir(extendedPath(TmpDir))
      createDir(TmpDir)

    test "the seam identities are what the cases need":
      checkpoint complete.diagnostic()
      check complete.isComplete()
      check moved.isComplete()
      check moved.canonicalText() != complete.canonicalText()
      check incomplete.missingField == MacSipFs

    test "a complete identity publishes the record without the system reads":
      let p = project("a")
      let run = build(p, TmpDir / "shared", complete)
      require run.results.len == 1
      let r = run.results[0]
      checkpoint(r.portableReason)
      check r.portable
      # The record's weak fingerprint is the description's under the same
      # identity, which `repro cache key` prints too; without the identity
      # it is another key.
      let action = actionIn(p)
      check r.portableWeakHex == portableWeakFingerprint(
        portableKeyDescriptionOf(rootsOf(p), action, false, complete))
      check r.portableWeakHex != portableWeakFingerprint(
        portableKeyDescriptionOf(rootsOf(p), action, false))
      let hit = lookupMemo(TmpDir / "shared" / "portable-memo", rootsOf(p),
        r.portableWeakHex)
      require hit.isSome
      for input in hit.get().inputs:
        checkpoint input.path
        check input.path.startsWith("project:")

    test "an incomplete identity keeps the record here, naming the field":
      let run = build(project("b"), TmpDir / "shared-b", incomplete)
      let r = run.results[0]
      check not r.portable
      check MacSipFs in r.portableReason

    test "without an identity the system reads keep the record here":
      let run = build(project("c"), TmpDir / "shared-c", HostSystemIdentity(),
        nil)
      let r = run.results[0]
      check not r.portable
      check "/usr/lib/dyld" in r.portableReason

    test "another checkout is served under the same build, not another":
      let shared = TmpDir / "shared-lookup"
      let producer = build(project("producer"), shared, complete)
      require producer.results[0].portable
      let served = build(project("consumer-same/deeper"), shared, complete,
        lookup = true)
      checkpoint(served.traceText())
      check not served.results[0].launched
      check "portable-resolved" in served.traceText()
      let other = build(project("consumer-other/deeper"), shared, moved,
        lookup = true)
      checkpoint(other.traceText())
      check other.results[0].launched
      check other.results[0].portableWeakHex !=
        producer.results[0].portableWeakHex

else:
  suite "the engine binds macOS system reads by the OS build identity":
    test "the sealed system volume exists only on macOS":
      echo "[platform N/A] no sealed system volume off macOS"
      skip("platform N/A: no sealed system volume off macOS")
