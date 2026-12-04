## One read for both digests (Edge-Derived-Identities.md §3.3; ReproOS M17
## deliverable 4): when an execution is recorded, the local record's content
## hash and the portable record's published content digest of an input come
## from ONE read of its bytes. The portable recorder used to read every input
## again after the action, separately from the local hash, so the two records
## could make their content claims about different bytes.
##
## The engine brackets the local recording with a capture
## (`beginPublishedDigestCapture` / `takePublishedDigestCapture`); the
## portable recording takes the captured digests (`readIdentity(roots, path,
## knownDigests)`). Measured here through `publishedContentReadsOf`, the
## count of `fileContentHex` reads of a path:
##   * a content-checked edge recorded for the first time reads its input's
##     bytes zero times in the portable recorder, and the record still names
##     the input by exactly the identity a fresh read gives;
##   * positive control: the same identity function, asked directly with no
##     capture, does read the file (the counter counts).
##
## Falsifier: dropping the capture from the portable recording's `identify`
## makes the input's read count 1.
##
## MOCK POLICY: none. The real `runBuild` scheduler and recorders, a real
## builtin edge (`bakWriteText`, which reads its declared input), real files.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[options, os, tempfiles, unittest]

import repro_build_engine
import repro_core
import repro_hash
import repro_local_store

suite "t_portable_record_reads_each_input_once":
  test "the portable recorder reuses the local recorder's read of an input":
    let base = createTempDir("repro-one-read-", "")
    defer: removeDir(base)
    let project = base / "proj"
    createDir(project / "src")
    createDir(project / "out")
    let input = project / "src" / "main.c"
    writeFile(input, "int main;\n")
    let roots = @[LogicalRoot(label: "project", path: project,
      kind: lrkTracked)]
    let action = BuildAction(
      governingLockIdentity: lockIdentityOutsideSolvedGraph(),
      kind: bakWriteText, id: "one-read", deps: @[],
      inputs: @[input], outputs: @[project / "out" / "result.txt"],
      cwd: project, cacheable: true, actionCachePolicy: ffpChecksum,
      weakFingerprint: weakFingerprintFromText("one-read"),
      builtinText: "built\n")
    var config = defaultBuildEngineConfig(base / "cache")
    config.maxParallelism = 1
    config.portableRoots = roots
    config.actionCacheRoot = base / "shared"

    resetPublishedContentReads()
    let run = runBuild(graph(@[action], newSeq[BuildPool]()), config)
    require run.results.len == 1
    require run.results[0].status == asSucceeded
    for event in run.trace:
      checkpoint($event)
    require run.results[0].portable
    check publishedContentReadsOf(input) == 0
    # The RECORDED record names the input by the identity a fresh read gives.
    let expected = readIdentity(roots, input)
    check publishedContentReadsOf(input) == 1   # the control: it counts
    let recorded = lookupMemo(base / "shared" / "portable-memo", roots,
      run.results[0].portableWeakHex)
    require recorded.isSome
    var found = false
    for p in recorded.get().declared & recorded.get().observed:
      if p.path == "project:src/main.c" and p.kind == pikRead:
        found = true
        check p.digest == expected
    check found
