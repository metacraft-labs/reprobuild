## A read of one of reprobuild's installed images is named by the
## `reprobuild-images` root and identified by the image's content
## (Edge-Derived-Identities.md § 3.2, the amendment of 2026-11-29).
##
## An action can run one of reprobuild's own images as part of what it
## computes: cargo's plan edge runs the record wrapper as `RUSTC_WRAPPER`,
## and the graph's helper commands run `reprobuild-helper`. The image sits
## beside the engine (a Nix package's `bin`, a release archive's `bin`), under
## no declared root, so its read made every such record non-portable. The
## engine now names inputs by the declared roots plus the directory of the
## installed images (`portableInputRoots`), while outputs keep the declared
## roots alone.
##
## WHAT IS GRADED, through the whole engine (real `runBuild`, real files, the
## real portable fingerprint, memo plane and output store under a fresh
## action-cache root): one checksum-policy edge whose monitor capture reads
## its source and an image in an images directory.
##   * two checkouts at different paths, each with its own images directory
##     holding the same bytes: both records are portable with one strong
##     fingerprint, and the second checkout is served from the first's record
##     without executing;
##   * the same image with other bytes in the second images directory: a
##     different strong fingerprint, and the edge executes;
##   * positive control: with no images directory configured, the read is
##     outside every root and the record is not portable, naming it;
##   * an images directory inside, or around, a declared root adds no root,
##     nor does one reached through a symbolic link into a root;
##   * a directory that holds other programs (an engine installed in
##     `/usr/bin`) is not the images root, while one holding reprobuild's
##     images as built and as packaged is;
##   * by default the root is the monitor image's directory;
##   * every image `scripts/build_apps.sh` stages is one the root
##     recognises;
##   * an image the graph itself builds into the images directory is never
##     resolved from the stale bytes on disk before its producer runs;
##   * an output under the images directory makes the record non-portable,
##     so no record restores into the installed images.
##
## Falsifying mutations: the root declared untracked (the second case gets
## one fingerprint for two images); not declaring it (the first case is not
## portable); the lookup resolving inputs by the declared roots alone (the
## first case misses and executes); outputs named by the input roots (the
## last case is portable); the overlap check removed (the unit checks of
## the fourth case add the root); the overlap compared in the given
## spelling only (the link case adds it); the shipped-images check removed
## (the shared-directory case is portable); the producer not keyed by the
## images root (the stale-bytes case is served).
##
## Mocks: none. The one synthetic input is the monitor capture, a literal
## io-mon record stream (the shape `t_portable_record_from_local_hit` uses):
## what is graded is how the engine names and identifies the reads, not how
## the monitor reports them.

import std/[algorithm, os, strutils, unittest]

from repro_test_support import testCaseScratchSlug

import repro_build_engine
import repro_core
from repro_core/cli_images import isShippedImageEntry, ShippedImageNames
import repro_local_store
import io_mon/[capabilities, types, writer]

let TmpDir = absolutePath(
  "build/test-tmp/t_installed_images_are_named_by_their_content-" &
  testCaseScratchSlug())

const
  EdgeId = "t-runs-an-image"
  ImageName = "repro-rustc-wrapper"

proc fileRead(path: string): MonitorRecord =
  MonitorRecord(kind: mrFileRead, observationKind: moFileRead,
    osPid: 4242, threadId: 4242, path: path, detail: "")

proc writeCapture(path: string; records: seq[MonitorRecord]) =
  let raw = encodeCanonical(profileRecords(defaultHooksMonitorProfile()) &
    records)
  var text = newString(raw.len)
  if raw.len > 0:
    copyMem(addr text[0], unsafeAddr raw[0], raw.len)
  writeFile(path, text)

type Checkout = object
  project, images: string

proc newCheckout(name, imageBytes: string; images = ""): Checkout =
  ## A project and an images directory holding `ImageName` with
  ## `imageBytes`; `images` places the directory elsewhere.
  result.project = TmpDir / name / "proj"
  result.images = if images.len > 0: images else: TmpDir / name / "bin"
  createDir(result.project / "src")
  createDir(result.project / "out")
  createDir(result.images)
  writeFile(result.project / "src" / "main.rs", "fn main() {}\n")
  writeFile(result.images / ImageName, imageBytes)

proc build(c: Checkout; shared: string; imagesDir: string;
           output = ""): ActionResult =
  ## One build of the edge in `c`, keyed with `imagesDir` as the installed
  ## images ("" declares none), its records under `shared`.
  let outPath = if output.len > 0: output else: c.project / "out" / "plan"
  let capture = c.project.parentDir / "edge.rdep"
  writeCapture(capture, @[fileRead(c.project / "src" / "main.rs"),
    fileRead(c.images / ImageName)])
  var edge = builtinAction(bakWriteText, EdgeId, cwd = c.project,
    inputs = [c.project / "src" / "main.rs"], outputs = [outPath],
    text = "plan\n", actionCachePolicy = ffpChecksum,
    governingLockIdentity = lockIdentityOutsideSolvedGraph())
  edge.monitorDepfile = capture
  var config = defaultBuildEngineConfig(c.project.parentDir / "cache")
  config.maxParallelism = 1
  config.actionCacheRoot = shared
  config.portableRoots = @[
    LogicalRoot(label: "project", path: c.project, kind: lrkTracked)]
  config.portableContentCheckedOnly = true
  config.portableLookup = true
  config.installedImagesDir = imagesDir
  let run = runBuild(graph(@[edge], newSeq[BuildPool]()), config)
  for item in run.trace:
    if item.event.startsWith("portable"):
      checkpoint(item.actionId & " " & item.event & ": " & item.detail)
  for r in run.results:
    if r.id == EdgeId:
      checkpoint(r.id & ": " & $r.status & " launched=" & $r.launched &
        " portable=" & $r.portable & " " & r.portableReason)
      require r.status in {asSucceeded, asCacheHit, asUpToDate}
      return r
  raise newException(KeyError, "no result for " & EdgeId)

const ProducerId = "t-builds-the-image"

proc buildWithProducer(c: Checkout; shared, imageText: string): ActionResult =
  ## The edge, beside an action of the same graph that WRITES the image it
  ## reads (`imageText`) into the images directory: a graph that builds
  ## reprobuild's own images where the engine runs them from. The edge does
  ## not depend on that action (cargo's plan edge does not depend on the
  ## edge that rebuilds the wrapper), so the engine's rule that an action
  ## with an unresolved ancestor is not looked up does not cover it.
  let capture = c.project.parentDir / "edge.rdep"
  writeCapture(capture, @[fileRead(c.project / "src" / "main.rs"),
    fileRead(c.images / ImageName)])
  let producer = builtinAction(bakWriteText, ProducerId, cwd = c.project,
    inputs = [c.project / "src" / "main.rs"],
    outputs = [c.images / ImageName], text = imageText,
    actionCachePolicy = ffpChecksum,
    governingLockIdentity = lockIdentityOutsideSolvedGraph())
  var edge = builtinAction(bakWriteText, EdgeId, cwd = c.project,
    inputs = [c.project / "src" / "main.rs"],
    outputs = [c.project / "out" / "plan"], text = "plan\n",
    actionCachePolicy = ffpChecksum,
    governingLockIdentity = lockIdentityOutsideSolvedGraph())
  edge.monitorDepfile = capture
  var config = defaultBuildEngineConfig(c.project.parentDir / "cache")
  config.maxParallelism = 1
  config.actionCacheRoot = shared
  config.portableRoots = @[
    LogicalRoot(label: "project", path: c.project, kind: lrkTracked)]
  config.portableContentCheckedOnly = true
  config.portableLookup = true
  config.installedImagesDir = c.images
  let run = runBuild(graph(@[producer, edge], newSeq[BuildPool]()), config)
  for item in run.trace:
    if item.event.startsWith("portable"):
      checkpoint(item.actionId & " " & item.event & ": " & item.detail)
  for r in run.results:
    checkpoint(r.id & ": " & $r.status & " launched=" & $r.launched &
      " portable=" & $r.portable & " " & r.portableReason)
    require r.status in {asSucceeded, asCacheHit, asUpToDate}
    if r.id == EdgeId:
      result = r

suite "reprobuild's installed images are named by their content":

  setup:
    if dirExists(TmpDir):
      removeDir(extendedPath(TmpDir))
    createDir(TmpDir)

  test "the same image at another path serves another checkout":
    let shared = TmpDir / "shared"
    let a = newCheckout("a", "wrapper image v1")
    let b = newCheckout("b", "wrapper image v1")
    let first = build(a, shared, a.images)
    require first.launched
    check first.portable
    let second = build(b, shared, b.images)
    check second.portable
    check second.portableStrongHex == first.portableStrongHex
    check not second.launched
    check readFile(b.project / "out" / "plan") == "plan\n"

  test "another build of the image is another key":
    let shared = TmpDir / "shared"
    let a = newCheckout("a", "wrapper image v1")
    let b = newCheckout("b", "wrapper image v2")
    let first = build(a, shared, a.images)
    require first.portable
    let second = build(b, shared, b.images)
    check second.portable
    check second.launched
    check second.portableStrongHex != first.portableStrongHex

  test "without the images root the image is outside every root":
    let a = newCheckout("a", "wrapper image v1")
    let item = build(a, TmpDir / "shared", "")
    check item.launched
    check not item.portable
    check (a.images / ImageName) in item.portableReason

  test "an images directory inside or around a declared root adds none":
    let project = LogicalRoot(label: "project", path: TmpDir / "p" / "proj",
      kind: lrkTracked)
    check portableInputRoots(@[project], project.path / "build" / "bin") ==
      @[project]
    check portableInputRoots(@[project], project.path) == @[project]
    check portableInputRoots(@[project], TmpDir / "p") == @[project]
    check portableInputRoots(@[], TmpDir / "bin").len == 0
    check portableInputRoots(@[project], "") == @[project]
    createDir(TmpDir / "p" / "bin")
    writeFile(TmpDir / "p" / "bin" / ImageName, "wrapper image v1")
    let beside = portableInputRoots(@[project], TmpDir / "p" / "bin")
    check beside.len == 2
    check beside[^1] == LogicalRoot(label: InstalledImagesRootLabel,
      path: TmpDir / "p" / "bin", kind: lrkTracked)
    # Through the engine: an image under the project is the project's file,
    # and the record is portable by the project root alone.
    let inside = newCheckout("inside", "wrapper image v1",
      images = TmpDir / "inside" / "proj" / "build" / "bin")
    let item = build(inside, TmpDir / "shared", inside.images)
    check item.portable

  test "an images directory reached through a link into a root adds none":
    let project = TmpDir / "linked" / "proj"
    createDir(project / "build" / "bin")
    writeFile(project / "build" / "bin" / ImageName, "wrapper image v1")
    let link = TmpDir / "linked" / "bin"
    createSymlink(project / "build" / "bin", link)
    let declared = @[LogicalRoot(label: "project", path: project,
      kind: lrkTracked)]
    check portableInputRoots(declared, link) == declared

  test "a directory holding other programs is not the images root":
    # An engine installed in a shared directory such as `/usr/bin`: the
    # host's other programs there stay outside every root.
    let a = newCheckout("shared-bin", "wrapper image v1")
    writeFile(a.images / "gcc", "a host compiler")
    let declared = @[LogicalRoot(label: "project", path: a.project,
      kind: lrkTracked)]
    check portableInputRoots(declared, a.images) == declared
    let item = build(a, TmpDir / "shared", a.images)
    check item.launched
    check not item.portable
    # As built and as packaged (makeWrapper's hidden image) it is.
    removeFile(a.images / "gcc")
    writeFile(a.images / ".repro-rustc-wrapper-wrapped", "wrapped image")
    writeFile(a.images / "reprobuild-helper", "helper image")
    check portableInputRoots(declared, a.images).len == 2

  test "the images root is the monitor image's directory by default":
    var config = defaultBuildEngineConfig(TmpDir / "cache")
    check installedImagesDirOf(config) == ""
    config.monitorCliPath = TmpDir / "bin" / "reprobuild"
    check installedImagesDirOf(config) == TmpDir / "bin"
    config.installedImagesDir = TmpDir / "elsewhere"
    check installedImagesDirOf(config) == TmpDir / "elsewhere"

  test "every image the build stages is one the root recognises":
    # `scripts/build_apps.sh` puts the images in `build/bin`: the rows of
    # `apps/entrypoints.txt` and the support images it stages by name. A
    # new staged image the list does not know would leave `build/bin`
    # without the root, silently.
    let repo = currentSourcePath().parentDir.parentDir.parentDir.parentDir
    var staged: seq[string]
    for line in readFile(repo / "scripts" / "build_apps.sh").splitLines():
      let at = line.find("build/bin/")
      if at < 0 or "--out " notin line and "cp " notin line and
          not line.strip().startsWith("\"build/bin/") and
          not line.strip().startsWith("build/bin/"):
        continue
      var name = ""
      for ch in line[at + "build/bin/".len .. ^1]:
        if ch in {'A'..'Z', 'a'..'z', '0'..'9', '-', '_', '.'}: name.add ch
        else: break
      if name.len > 0 and not name.startsWith("$") and name notin staged:
        staged.add name
    checkpoint("staged: " & staged.join(" "))
    check "reprobuild-nix-daemon" in staged
    for name in staged:
      checkpoint(name)
      check isShippedImageEntry(name)
    var rows: seq[string]
    for line in readFile(repo / "apps" / "entrypoints.txt").splitLines():
      let row = line.strip()
      if row.len > 0 and not row.startsWith("#"):
        rows.add(row.splitWhitespace()[0])
    checkpoint("entrypoints: " & rows.join(" "))
    check sorted(rows) == sorted(@ShippedImageNames)
    for name in ShippedImageNames:
      check isShippedImageEntry(name)
    check "reprobuild" in ShippedImageNames
    check "repro-rustc-wrapper" in ShippedImageNames
    check not isShippedImageEntry("gcc")

  test "an image the graph builds is never resolved from its stale bytes":
    # Checkout A's graph builds the image (v1) and runs the edge that reads
    # it (v1 is on disk from the start, so A's record holds v1 whichever of
    # the two runs first). Checkout B builds v2 into its own images
    # directory, where v1's bytes are still on disk when the build starts.
    # Resolved from disk, the edge's read would match A's record in the
    # pre-pass and be served against v1, which the build is replacing; it
    # is unresolved until the producer has run, then misses on v2.
    let shared = TmpDir / "shared"
    let a = newCheckout("producer-a", "wrapper image v1")
    let first = buildWithProducer(a, shared, "wrapper image v1")
    require first.launched
    require first.portable
    let b = newCheckout("producer-b", "wrapper image v1")
    let second = buildWithProducer(b, shared, "wrapper image v2")
    check readFile(b.images / ImageName) == "wrapper image v2"
    check second.launched
    check second.portableStrongHex != first.portableStrongHex

  test "an output under the images directory is not portable":
    let a = newCheckout("a", "wrapper image v1")
    let item = build(a, TmpDir / "shared", a.images,
      output = a.images / "written-by-the-action")
    check item.launched
    check not item.portable

  removeDir(TmpDir)
