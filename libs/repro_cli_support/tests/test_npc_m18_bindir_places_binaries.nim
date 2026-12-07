## NPC-M18 verification `test_npc_m18_bindir_places_binaries`
## (Nimble-Package-Catalog NPC-AREQ23, § 11.3; § 4.2 `binDir`).
##
## Binary package `tool` sets `bin = @["tool"]` and `binDir = "out"`. Its
## binary plan places `tool` under `out/` of the package's output: the
## compile's `--out:` names `<output>/out/tool`, the built executable is
## there and not at `<output>/tool`, and the place the plan gives a
## consumer for it (``binaryOutput``) is where it runs from.
##
## Without `binDir` (package `plain`) the default place is unchanged: the
## plan's compile is, argument for argument, the one the start commit
## planned (`--out:<output>/plain`), and the executable is built there.
##
## A `binDir` that leaves the package's output (`../up`, or an absolute
## one) is refused, naming the package, and nothing is built.
##
## Falsifying mutation (recorded in the plan): ignoring `binDir` places
## `tool` at the default location (`<output>/tool`), and the test fails.
##
## No mock: a real index whose records are the production reader's reading
## of each `.nimble`, the production lock verbs, fetch edges, plan and
## engine-run `nim c`.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, osproc, strutils, unittest]

import repro_nimble_reader

import ./nimble_m7_fixtures

proc nimbleText(name, extra: string): string =
  "version = \"1.0.0\"\nauthor = \"x\"\ndescription = \"x\"\n" &
    "license = \"MIT\"\nsrcDir = \"src\"\nbin = @[\"" & name & "\"]\n" & extra

proc readRecord(f: Fixture; name: string; s: PublishedSource;
                tag, text: string): VersionRecord =
  ## The record the generator emits for ``text`` at ``tag``: the
  ## production reader's reading joined with the served source's digests.
  let base = f.recordOf(name, s, tag)
  let reading = readNimbleSource(text, name & ".nimble")
  doAssert reading.isStaticallyReadable, $reading.readerClass
  recordFromNimbleFile(reading, VersionFacts(tag: tag, commit: base.commit,
    tree: base.tree, archiveSha256: base.archiveSha256, size: base.size,
    firstSeen: base.firstSeen, nimbleFile: base.nimbleFile,
    modules: @[name]))

suite "NPC-M18: binDir places binaries":
  test "tool lands under out/; plain keeps its place; an escape is refused":
    var w = newWorld("m18-bindir")
    let mirrorDir = w.root / "mirror"
    createDir(mirrorDir)
    let f = newFixture("m18-bindir",
      @[Route(prefix: "/mirror/", serveDir: mirrorDir)])
    let local = parseMirror(mirrorDir)
    let texts = @[
      ("tool", nimbleText("tool", "binDir = \"out\"\n")),
      ("plain", nimbleText("plain", "")),
      ("esc", nimbleText("esc", "binDir = \"../up\"\n"))]
    var envelopes: seq[PackageEnvelope]
    for (name, text) in texts:
      let s = f.package("owner/" & name & ".git", @[
        file(name & ".nimble", text),
        file("src/" & name & ".nim", "echo \"" & name & " says M18\"\n")])
      local.putSource(s)
      envelopes.add f.envelope(name, @[f.readRecord(name, s, "v1.0.0", text)],
        s)
    check envelopes[0].versions[0].binaries.binDir == "out"
    check envelopes[1].versions[0].binaries.binDir == ""
    discard w.publish(envelopes, daysAgo(1), "gen 1",
      extraFiles = @[("nimble-sources.toml", sourceSetText(@[]))])
    let dir = w.newProject(@[("tool", ""), ("plain", ""), ("esc", "")])
    let locked = refreshProvisioning(dir)
    checkpoint locked.output
    require locked.rc == 0
    var cfg = f.fetchConfig(w.root / "fetch", @[], store = w.root / "store")
    cfg.useClosureIndex = false
    cfg.mirrors = @[local]
    let report = prepareLockedNimbleSources(dir, dir / "repro.lock",
      NimbleSourcesOptions(fetchConfig: some(cfg)))
    require report.packages.len == 3
    let nim = findExe("nim")
    require nim.len > 0
    var toolPkg, plainPkg, escPkg: LockedNimblePackage
    for p in report.packages:
      if p.row.name == "tool": toolPkg = p
      if p.row.name == "plain": plainPkg = p
      if p.row.name == "esc": escPkg = p

    # `tool`: under `out/` of its output.
    let toolPlan = planNimbleBinaries(report, toolPkg)
    checkpoint toolPlan.refusal
    check toolPlan.refusal == ""
    check toolPlan.binDir == "out"
    require toolPlan.binaries.len == 1
    let toolOut = w.root / "bin-tool"
    let placed = toolOut / "out" / addFileExt("tool", ExeExt)
    check binaryOutput(toolPlan, toolPlan.binaries[0], toolOut) == placed
    check ("--out:" & placed) in binaryArgv(toolPlan, toolPlan.binaries[0],
      nim, toolOut, w.root / "cache")
    let toolBuilt = buildNimbleBinaries(toolPlan, nim, toolOut,
      w.root / "bin-state")
    checkpoint toolBuilt.failures.join("\n")
    check toolBuilt.failures.len == 0
    check toolBuilt.outputs == @[placed]
    check fileExists(placed)
    check not fileExists(toolOut / addFileExt("tool", ExeExt))
    # The consumer's reference to the binary is the plan's place for it.
    let reference = binaryOutput(toolPlan, toolPlan.binaries[0], toolOut)
    let ran = execCmdEx(quoteShell(reference))
    check ran.exitCode == 0
    check ran.output.strip() == "tool says M18"

    # `plain`: no `binDir`, the start commit's plan, argument for argument.
    let plainPlan = planNimbleBinaries(report, plainPkg)
    check plainPlan.refusal == ""
    check plainPlan.binDir == ""
    require plainPlan.binaries.len == 1
    let plainOut = w.root / "bin-plain"
    let b = plainPlan.binaries[0]
    var before = @[nim, "c", "--skipUserCfg", "--skipParentCfg",
      "--noNimblePath", "--hints:off"]
    for d in report.nimPathDirs: before.add "--path:" & d
    before.add "--nimcache:" & (w.root / "cache" / "plain-plain")
    before.add "--out:" & (plainOut / addFileExt("plain", ExeExt))
    before.add plainPkg.srcPath / "plain.nim"
    check binaryArgv(plainPlan, b, nim, plainOut, w.root / "cache") == before
    let plainBuilt = buildNimbleBinaries(plainPlan, nim, plainOut,
      w.root / "bin-state")
    checkpoint plainBuilt.failures.join("\n")
    check plainBuilt.failures.len == 0
    check plainBuilt.outputs == @[plainOut / addFileExt("plain", ExeExt)]
    check execCmdEx(quoteShell(plainOut / addFileExt("plain", ExeExt))).
      output.strip() == "plain says M18"

    # `esc`: its `binDir` leaves the output; refused by name, nothing built.
    let escPlan = planNimbleBinaries(report, escPkg)
    checkpoint escPlan.refusal
    check escPlan.refusal ==
      "nimble:esc 1.0.0: binDir \"../up\" leaves the package's output"
    check escPlan.binaries.len == 0
    let escBuilt = buildNimbleBinaries(escPlan, nim, w.root / "bin-esc" / "o",
      w.root / "bin-state")
    check escBuilt.outputs.len == 0
    check escBuilt.failures == @[escPlan.refusal]
    check not dirExists(w.root / "bin-esc" / "up")
    # An absolute one is refused the same way.
    var absPkg = toolPkg
    absPkg.record.binaries.binDir = "/abs/out"
    check planNimbleBinaries(report, absPkg).refusal ==
      "nimble:tool 1.0.0: binDir \"/abs/out\" leaves the package's output"
