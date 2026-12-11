## The edit history of one dependency shape never evicts another shape
## (the per-edge action-cache store: one container per (path-set, input
## state), at most `MaxRecFilesPerEdge` containers per edge).
##
## THE PROPERTY. An edge whose observed inputs depend on its configuration
## has more than one dependency shape (path-set): here a flag file selects
## whether the edge reads `a.txt` (shape A) or `b.txt` (shape B). Under a
## content-keyed policy every content edit of a shape's input publishes a new
## container for that shape. A shape that was recently valid must stay
## servable while another shape accumulates edits: switching the flag back
## to A, with A's inputs byte for byte as they were when A was recorded,
## must be a cache hit, served from A's own container.
##
## THE HOSTILE INPUT. Build A, then switch to B, then edit `b.txt` and
## rebuild eight times. That is ten containers for one edge (A, B0 … B8)
## against a per-edge cap of eight. If the cap counts containers and evicts
## by recency alone, A's container is evicted by B's edit history and the
## return to A re-executes the edge.
##
## THE CONTROL. The same sequence with six edits keeps the edge at exactly
## eight containers. It must hit, which shows that the restore itself is
## byte-identical and that a miss in the first case comes from eviction,
## not from the fixture.
##
## Everything goes through the built `./build/bin/repro`: a real provider
## compile, a real monitored launch (the shape's reads are observed, not
## declared), the real per-edge action-cache store under an isolated
## `--action-cache-root`. Hit or miss is read from the engine's own
## `--write-report` (`launched`, `cacheDecision`, `cacheMissReason`).
##
## Every build passes `--restore-cached-outputs`, the production mode in
## which a record carries its output payload. Without it a record is
## metadata-only, and returning to a shape whose output another shape has
## since overwritten re-executes no matter what the store retained, so the
## control could never hit. The tool writes nothing but its declared output
## for the same reason: an undeclared write makes the engine publish the
## record without payloads.
##
## MOCK POLICY: none. The only stand-in is the shape-reading tool, a shell
## script on `PATH`, which is the ordinary way a project declares a tool; it
## is the workload, not a replacement for anything under test.

import std/[json, os, osproc, sequtils, sets, strutils, tempfiles, unittest]

import repro_test_support

proc reproBinary(): string =
  ## `repro` is a build-graph artifact (`reprobuild.apps.repro`); drive the
  ## built one rather than compiling the CLI at test time.
  requireBinary(currentSourcePath().parentDir.parentDir.parentDir / "build" /
    "bin" / addFileExt("repro", ExeExt), "reprobuild.apps.repro")

proc writeExecutable(path, content: string) =
  createDir(path.parentDir)
  writeFile(path, content)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec,
    fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})

const readerInterface = "import repro_project_dsl\n\n" &
  "defineCliInterface shapeReader, \"shape-reader\":\n" &
  "  call:\n" &
  "    flag inputs is string, alias = \"--inputs\", required = true\n" &
  "    flag output is string, alias = \"--output\", role = output, required = true\n" &
  "    outputs output\n"

type
  Fixture = object
    root: string
    binDir: string
    project: string
    inputs: string
    cacheRoot: string
    repro: string
  EdgeOutcome = object
    launched: bool
    cacheDecision, cacheMissReason: string

proc output(fx: Fixture): string = fx.project / "build" / "shape.txt"

proc describe(o: EdgeOutcome): string =
  "launched=" & $o.launched & " cacheDecision=" & o.cacheDecision &
    " cacheMissReason=" & o.cacheMissReason

proc newFixture(prefix: string): Fixture =
  ## A project with one checksum-policy edge. The tool reads `<inputs>/shape`
  ## and then `<inputs>/<shape>.txt`; neither path is declared, so the edge's
  ## path-set is whatever the monitor observes.
  result.root = createTempDir(prefix, "")
  result.binDir = result.root / "bin"
  result.project = result.root / "project"
  result.inputs = result.root / "inputs"
  result.cacheRoot = result.root / "cache"
  result.repro = reproBinary()
  createDir(result.inputs)
  writeFile(result.inputs / "shape", "a\n")
  writeFile(result.inputs / "a.txt", "alpha\n")
  writeFile(result.inputs / "b.txt", "beta 0\n")
  writeExecutable(result.binDir / "shape-reader",
    "#!/bin/sh\n" &
    "set -eu\n" &
    "if [ \"${1:-}\" = \"--version\" ]; then echo 'shape-reader 1.0.0'; exit 0; fi\n" &
    "inputs= output=\n" &
    "while [ \"$#\" -gt 0 ]; do\n" &
    "  case \"$1\" in\n" &
    "    --inputs) inputs=$2; shift 2 ;;\n" &
    "    --output) output=$2; shift 2 ;;\n" &
    "    *) echo \"unknown arg $1\" >&2; exit 64 ;;\n" &
    "  esac\n" &
    "done\n" &
    "mkdir -p \"$(dirname \"$output\")\"\n" &
    "read -r shape < \"$inputs/shape\"\n" &
    "cat \"$inputs/$shape.txt\" > \"$output\"\n")
  createDir(result.project / "reprobuild" / "packages")
  writeFile(result.project / "reprobuild" / "packages" / "shape_reader.nim",
    readerInterface)
  writeFile(result.project / "repro.nim",
    "import repro_project_dsl\n\n" &
    "package shapeProbe:\n" &
    "  usesImportPath \"reprobuild/packages\"\n" &
    "  uses:\n" &
    "    \"shape-reader >=1.0 <2.0\"\n\n" &
    "  build:\n" &
    "    discard shapeReader(actionId = \"shape\",\n" &
    "      inputs = " & escape(result.inputs) & ",\n" &
    "      output = \"build/shape.txt\",\n" &
    "      actionCachePolicy = acfpChecksum)\n")

var buildCount = 0

proc requireBuilt(fx: Fixture; label: string): EdgeOutcome {.discardable.} =
  ## `repro build` in the project, the tool on `PATH`, the action cache
  ## isolated under the fixture; returns the edge's outcome from the
  ## engine's report. A failed build is a setup failure, never the property
  ## under test, so it is asserted first and loudly.
  inc buildCount
  let report = fx.root / ("build-" & $buildCount & ".report.json")
  let command = "PATH=" & quoteShell(fx.binDir & $PathSep & getEnv("PATH")) &
    " " & quoteShell(fx.repro) & " build --tool-provisioning=path " &
    "--daemon=off --restore-cached-outputs --action-cache-root=" &
    quoteShell(fx.cacheRoot) & " --write-report=" & quoteShell(report) &
    " 2>&1"
  let res = execCmdEx(command, workingDir = fx.project)
  checkpoint(label & " (exit " & $res.exitCode & "):\n" & res.output)
  doAssert res.exitCode == 0, "setup: " & label & " failed:\n" & res.output
  doAssert fileExists(fx.output), "setup: " & label & " wrote no output"
  doAssert fileExists(report), "setup: " & label & " wrote no report"
  var found = false
  for action in parseJson(readFile(report))["actions"]:
    if action["id"].getStr() == "shape":
      found = true
      result.launched = action{"launched"}.getBool()
      result.cacheDecision = action{"cacheDecision"}.getStr()
      result.cacheMissReason = action{"cacheMissReason"}.getStr()
  doAssert found, "setup: " & label & " report has no `shape` action"

proc recFiles(fx: Fixture): HashSet[string] =
  ## Every per-edge container in the isolated action cache.
  let hot = fx.cacheRoot / "action-cache" / "hot-records"
  if dirExists(hot):
    for path in walkDirRec(hot):
      if path.endsWith(".rec"):
        result.incl(path)

proc runShapeHistory(prefix: string; edits: int):
    tuple[aRecSurvived, hit: bool; aRec: string; edgeRecs: int;
          back: EdgeOutcome; restored: string] =
  ## A, then B, then `edits` content edits of B's input, then back to A with
  ## A's inputs byte for byte as recorded.
  let fx = newFixture(prefix)
  defer: removeDir(fx.root)

  doAssert fx.requireBuilt("shape A").launched,
    "setup: shape A did not execute the edge"
  doAssert readFile(fx.output) == "alpha\n"
  doAssert not fx.requireBuilt("shape A, unchanged").launched,
    "setup: an unchanged rebuild of shape A re-ran the edge"
  let afterA = fx.recFiles

  writeFile(fx.inputs / "shape", "b\n")
  doAssert fx.requireBuilt("shape B").launched,
    "setup: switching to shape B did not re-run the edge"
  let newOnB = fx.recFiles - afterA
  doAssert newOnB.len == 1,
    "setup: expected one new container for the edge, got " & $newOnB.len
  let edgeDir = newOnB.toSeq[0].parentDir
  var aRecs: seq[string] = @[]
  for path in afterA:
    if path.parentDir == edgeDir:
      aRecs.add(path)
  doAssert aRecs.len == 1,
    "setup: expected shape A's one container in the edge directory, got " &
    $aRecs.len
  result.aRec = aRecs[0]

  for i in 1 .. edits:
    writeFile(fx.inputs / "b.txt", "beta " & $i & "\n")
    doAssert fx.requireBuilt("shape B, edit " & $i).launched,
      "setup: edit " & $i & " of b.txt was not a miss"

  for path in fx.recFiles:
    if path.parentDir == edgeDir:
      inc result.edgeRecs

  # Back to shape A: the flag and `a.txt` hold exactly the bytes recorded.
  writeFile(fx.inputs / "shape", "a\n")
  result.aRecSurvived = fileExists(result.aRec)
  result.back = fx.requireBuilt("back to shape A")
  result.hit = not result.back.launched
  result.restored = readFile(fx.output)

suite "an edit history of one dependency shape never evicts another shape":

  test "control: six edits of shape B keep shape A cached":
    let r = runShapeHistory("repro-shape-control-", edits = 6)
    checkpoint("edge containers before the return to A: " & $r.edgeRecs)
    checkpoint("back to shape A: " & r.back.describe)
    check r.restored == "alpha\n"
    check r.aRecSurvived
    check r.hit

  test "eight edits of shape B keep shape A's container and its cache hit":
    let r = runShapeHistory("repro-shape-eight-", edits = 8)
    checkpoint("edge containers before the return to A: " & $r.edgeRecs)
    check r.restored == "alpha\n"
    if not r.aRecSurvived:
      checkpoint("shape A's container was evicted by shape B's edit " &
        "history: " & r.aRec)
    check r.aRecSurvived
    if not r.hit:
      checkpoint("returning to shape A re-executed the edge: " &
        r.back.describe)
    check r.hit
