## An action that left a file it does not declare has no portable record
## (Edge-Derived-Identities.md section 3.5: no false accept). A hit puts the
## declared outputs back and completes the action; the other file would be
## missing, and the build would say nothing.
##
## The rule does not depend on `requireCompleteOutputEvidence`, and it holds
## for the record a later local hit derives from what the run stored.
##
## MOCK POLICY: NO MOCKS. The real `runBuild`, the real local memo plane and
## output store over real files. The monitor's capture is written by its own
## encoder, and the test writes the undeclared file, as the step's program
## would have.

import std/[os, strutils, unittest]

import repro_build_engine
import repro_hash
import repro_local_store
import io_mon/[capabilities, types, writer]

let TmpDir = absolutePath("build/test-tmp/t_undeclared_files_no_portable_record-" &
  $getCurrentProcessId())

proc capture(path: string; read: string; writes: seq[string]) =
  var records = profileRecords(defaultHooksMonitorProfile())
  records.add MonitorRecord(kind: mrFileRead, observationKind: moFileRead,
    osPid: 4242, threadId: 4242, path: read)
  for written in writes:
    records.add MonitorRecord(kind: mrFileWrite, observationKind: moFileWrite,
      osPid: 4242, threadId: 4242, path: written)
  let raw = encodeCanonical(records)
  var text = newString(raw.len)
  copyMem(addr text[0], unsafeAddr raw[0], raw.len)
  writeFile(path, text)

proc build(project, cache: string; lookup = true; roots = true;
           extra = "out/a.txt"; ignored: seq[string] = @[];
           complete = true; tree = ""; made = true;
           reported = ""): BuildRunResult =
  ## One step that copies `in.txt` to its stamp and was seen to write
  ## `extra` too, and `f.txt` in its declared write root `tree`. The files
  ## are there unless not `made`. It was also seen to write a file that is
  ## gone and to make a directory, which leave nothing behind. The monitor
  ## names what was written below `reported` (default: the project).
  let depfile = project.parentDir / (project.extractFilename & ".rdep")
  createDir(project / "made")
  let seen = if reported.len > 0: reported else: project
  var writes = @[seen / "s.stamp", seen / "gone.tmp", seen / "made"]
  for file in [extra, (if tree.len > 0: tree & "/f.txt" else: "")]:
    if file.len > 0:
      writes.add(seen & "/" & file)   # `/` would fold a `..`
      if made:
        createDir((project / file).parentDir)
        writeFile(project / file, "A\n")
  capture(depfile, project / "in.txt", writes)
  var step = BuildAction(
    governingLockIdentity: lockIdentityOutsideSolvedGraph(),
    kind: bakCopyFile, id: "step", inputs: @[project / "in.txt"],
    outputs: @[project / "s.stamp"], cwd: project, cacheable: true,
    actionCachePolicy: ffpChecksum, monitorDepfile: depfile,
    weakFingerprint: casDigest("step".toOpenArrayByte(0, 3),
      domain = hdActionFingerprint))
  if tree.len > 0:
    step.declaredOutputs = @[project / tree]
  for prefix in ignored:
    step.dependencyPolicy.ignoredInputPrefixes.add(project / prefix)
  var config = defaultBuildEngineConfig(cache)
  config.actionCacheRoot = cache
  config.maxParallelism = 1
  config.bypassRunQuota = true
  config.enableCachedOutputRestore()   # as `repro build` does
  config.requireCompleteOutputEvidence = complete
  config.filesystemRoots = @[
    LogicalRoot(label: "project", path: project, kind: lrkTracked)]
  if roots:
    config.portableRoots = config.filesystemRoots
    config.portableLookup = lookup
  result = runBuild(graph([step], newSeq[BuildPool]()), config)
  for r in result.results:
    checkpoint(r.id & ": " & $r.status & " launched=" & $r.launched & " " &
      r.reason & " portable=" & $r.portable & " " & r.portableReason)
  for event in result.trace:
    checkpoint($event)
  for r in result.results:
    require r.status in {asSucceeded, asCacheHit, asUpToDate}

proc newProject(name: string): string =
  result = TmpDir / name / "proj"
  createDir(result)
  writeFile(result / "in.txt", "A\n")

proc portableHit(run: BuildRunResult): bool =
  for event in run.trace:
    if event.event == "portable-resolved":
      return true

suite "a step that left undeclared files has no portable record":

  setup:
    if dirExists(TmpDir):
      removeDir(TmpDir)
    createDir(TmpDir)

  test "it says so, and names the file":
    let run = build(newProject("one"), TmpDir / "cache")
    check run.results[0].launched
    check not run.results[0].portable
    check "out/a.txt" in run.results[0].portableReason.replace('\\', '/')

  test "a build that does not ask for complete evidence has none either":
    let run = build(newProject("one"), TmpDir / "cache", complete = false)
    check run.results[0].launched
    check not run.results[0].portable

  test "it runs again when both files are gone":
    let p = newProject("one")
    check build(p, TmpDir / "cache").results[0].launched
    removeFile(p / "s.stamp")
    let again = build(p, TmpDir / "cache")
    check not again.portableHit
    check again.results[0].launched

  test "another checkout runs it":
    check build(newProject("one"), TmpDir / "cache").results[0].launched
    let second = build(newProject("two"), TmpDir / "cache")
    check not second.portableHit
    check second.results[0].launched

  test "a later local hit derives no record either":
    let p = newProject("one")
    # Without roots the run makes no portable record; what it stored beside
    # the local one says why none may be derived.
    check build(p, TmpDir / "cache", roots = false).results[0].launched
    let hit = build(p, TmpDir / "cache", lookup = false)
    check not hit.results[0].launched
    check not hit.results[0].portable
    check "out/a.txt" in hit.results[0].portableReason.replace('\\', '/')
    let second = build(newProject("two"), TmpDir / "cache")
    check not second.portableHit
    check second.results[0].launched

  test "a hit on a record from before the field derives none":
    let p = newProject("one")
    check build(p, TmpDir / "cache", roots = false,
      extra = "").results[0].launched
    var cut = 0
    for path in walkDirRec(TmpDir / "cache"):
      if path.endsWith(InputAccessFileExt):
        var raw = readFile(path)
        # A version 5 sidecar: without the trailing (empty) text.
        raw.setLen(raw.len - 4)
        # version-literal-ok: frozen historical sidecar version 5, the last one written before the undeclared writes; must not move with the current version
        raw[4] = char(5)
        writeFile(path, raw)
        inc cut
    require cut == 1
    let hit = build(p, TmpDir / "cache", lookup = false, extra = "")
    check not hit.results[0].launched
    check not hit.results[0].portable
    check hit.results[0].portableReason == PreUndeclaredWritesSidecarRefusal

  test "a step that declares all it writes is still shared":
    check build(newProject("one"), TmpDir / "cache",
      extra = "").results[0].portable
    let second = build(newProject("two"), TmpDir / "cache", extra = "")
    check second.portableHit
    check not second.results[0].launched

  test "what lies in a declared write root is shared with it":
    # The local record names such a file as undeclared; the portable one
    # carries the whole tree.
    check build(newProject("one"), TmpDir / "cache", extra = "",
      tree = "prefix").results[0].portable
    let p = newProject("two")
    let second = build(p, TmpDir / "cache", extra = "", tree = "prefix",
      made = false)
    check second.portableHit
    check not second.results[0].launched
    check readFile(p / "prefix" / "f.txt") == "A\n"

  test "a file beside a declared write root still counts":
    let run = build(newProject("one"), TmpDir / "cache", tree = "prefix")
    check not run.results[0].portable
    check "out/a.txt" in run.results[0].portableReason.replace('\\', '/')

  when not defined(windows):   # no link is followed there
    for spelling in ["prefix/pkg/x.js", "prefix/sub/../pkg/x.js"]:
      test "a file written through a link out of the write root counts: " &
          spelling:
        # The record holds the link, not what is behind it.
        let p = newProject("one")
        for d in ["prefix/sub", "packages"]:
          createDir(p / d)
        createSymlink("../packages", p / "prefix" / "pkg")
        let run = build(p, TmpDir / "cache", tree = "prefix",
          extra = spelling)
        check fileExists(p / "packages" / "x.js")
        check not run.results[0].portable
        check "pkg/x.js" in run.results[0].portableReason

    test "a file written where a write root that is a link leads counts":
      # The record makes a directory where the link stood, and nothing there.
      let p = newProject("one")
      createDir(p / "versions" / "1")
      createSymlink("versions/1", p / "current")
      let run = build(p, TmpDir / "cache", tree = "current",
        extra = "versions/1/x.js")
      check not run.results[0].portable
      # Both: the file behind the link, and the one written through it.
      check "current/f.txt and 1 more" in run.results[0].portableReason

    test "a file written through a link inside the write root is shared":
      let p = newProject("one")
      createDir(p / "prefix" / "v1")
      createSymlink("v1", p / "prefix" / "current")
      check build(p, TmpDir / "cache", tree = "prefix",
        extra = "prefix/current/x.js").results[0].portable
      let q = newProject("two")
      let second = build(q, TmpDir / "cache", tree = "prefix",
        extra = "prefix/current/x.js", made = false)
      check second.portableHit
      check readFile(q / "prefix" / "v1" / "x.js") == "A\n"

    test "a project behind a link, its writes reported where they are":
      let real = newProject("one")
      createSymlink(TmpDir / "one", TmpDir / "alias")
      check build(TmpDir / "alias" / "proj", TmpDir / "cache",
        tree = "prefix", extra = "",
        reported = expandFilename(real)).results[0].portable

  test "a file under a declared machine-local prefix does not count":
    let first = build(newProject("one"), TmpDir / "cache",
      ignored = @["out"])
    check first.results[0].portable
    let second = build(newProject("two"), TmpDir / "cache",
      ignored = @["out"])
    check second.portableHit
    check not second.results[0].launched
