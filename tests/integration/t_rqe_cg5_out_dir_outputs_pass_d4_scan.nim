## A crate that `include!`s a file its build script generated into `OUT_DIR`
## yields outputs that pass the cache's embedded-path scan when its edge
## remaps the `OUT_DIR`, and fail it without the remap.
##
## Code that does `include!(concat!(env!("OUT_DIR"), "/gen.rs"))` makes rustc
## record the generated file's path in what it writes, as it records a
## crate's own source path. A fed unit's edge therefore passes
## `--remap-path-prefix=<OUT_DIR>=<package>-<version>/out` as part of its
## argv difference, beside a registry crate's source remap. This case
## measures that the remap is needed and that it is enough.
##
## THE FIXTURE. A workspace whose one member depends on the crates.io crate
## `regout` (`setupRegistry` with `withRegout`): its build script writes
## `gen.rs` into `OUT_DIR`, a function that can panic, so the compiled code
## carries the generated file's path as a source location, and its library
## `include!`s it. The workspace is planned by the real record run; `regout`'s
## build script becomes its compile and run edges (`build_script_edges`) and
## its library the fed unit edge (`plan_units.planUnitEdgesOf`), which runs
## rustc through the launcher; all three run through the real engine and
## monitor, under cargo's dev profile (debug information on).
##
## WHAT IS CHECKED.
##
## - The fed unit's argv difference is the store prefix's remap and then the
##   `OUT_DIR` remap; its launch record names `OUT_DIR` among the variables
##   the crate read (its `env!`).
## - The scan (`scanOutputForEmbeddedRoots`: raw bytes, decompressed ELF
##   sections and every `ar` member), with the physical paths of the
##   workspace, the store root and the output root (which holds every
##   `OUT_DIR`) as its needles, finds nothing in the unit's rlib or rmeta and
##   has nothing it cannot scan.
## - Positive control: the same edge without the `OUT_DIR` remap (the
##   engine's created action of the same spec with that one argument
##   removed) builds, and the same scan finds the output root in its rlib.
##   So the scan sees the embedding the remap removes.
##
## Falsifying mutation (applied, observed to fail, reverted; see the change's
## report): not adding the `OUT_DIR` remap to a fed unit's argv difference in
## `plan_units` fails the scan of the remapped edge.
##
## NO MOCKS: real cargo and rustc, the real record wrapper and launcher, the
## production fetch and store, the real engine and monitor.

import std/[os, sequtils, strutils, tempfiles, unittest]

import repro_build_engine
import repro_build_engine/embedded_root_scan
import repro_cargo_edge/[build_script_edges, cargo_plan, launcher,
                         plan_units]
import repro_lock/identity
import repro_test_support

import ./rqe_cg5_plan_fixture

suite "the outputs of a crate that includes from OUT_DIR":

  test "test_rqe_cg5_out_dir_outputs_pass_d4_scan: they pass the scan " &
      "with the OUT_DIR remap and fail it without":
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let wrapper = requireBinary(
      reproBinaryPath(repoRoot, "repro-rustc-wrapper"),
      "reprobuild.apps.repro-rustc-wrapper")
    let launcherExe = requireBinary(
      reproBinaryPath(repoRoot, "repro-rustc-launcher"),
      "reprobuild.apps.repro-rustc-launcher")
    let cargo = findExe("cargo")
    let rustc = findExe("rustc")
    require cargo.len > 0 and rustc.len > 0
    let work = createTempDir("cg5-out-dir-d4-", "")
    defer: removeTestTree(work)   # the store's prefixes are read-only
    let ws = work / "ws"
    writeFileIn(ws, "Cargo.toml",
      "[package]\nname = \"app\"\nversion = \"0.1.0\"\nedition = \"2021\"\n" &
      "\n[dependencies]\nregout = \"0.1.0\"\n")
    writeFileIn(ws, "src/main.rs",
      "fn main() { println!(\"{}\", regout::twice(1)); }\n")
    let reg = setupRegistry(work, smReal, withRegout = true)
    let devEnv = @[("PATH", storeOnlyPath()),
      ("TMPDIR", getEnv("TMPDIR", work))]
    # The record run is given only the crates the lock holds.
    let plan = recordCargoPlan(wrapper, cargo, rustc, ws, reg,
      reg.crates.filterIt(it.name == "regout"), devEnv, work)

    let outRoot = work / "edges-out"
    let tcBin = work / "toolchain-bin"
    createDir(tcBin)
    let cc = findExe("cc")
    let cxx = findExe("c++")
    let ar = findExe("ar")
    require cc.len > 0 and cxx.len > 0 and ar.len > 0
    createSymlink(cc, tcBin / "cc")
    let cfg = BuildScriptEdgesConfig(
      units: PlanUnitsConfig(governingLockIdentity:
        lockIdentityOutsideSolvedGraph(), projectRoot: ws,
        storeRoot: reg.store, outRoot: outRoot, registryCrates: reg.rows,
        toolchainEnv: @["PATH=" & tcBin & ":" & storeOnlyPath()],
        launcher: launcherExe),
      devEnv: devEnv.mapIt(it[0] & "=" & it[1]), rustc: rustc,
      cToolchain: CToolchain(cc: cc, cxx: cxx, ar: ar, binDir: tcBin),
      interpreter: wrapper)

    var runId, libId: string
    for r in plan.runs:
      if r.package == "regout": runId = r.id
    for u in plan.units:
      if u.package == "regout" and not u.buildScriptCompile: libId = u.id
    require runId.len > 0 and libId.len > 0
    let script = buildScriptEdgesOf(plan, runId, cfg)
    let units = planUnitEdgesOf(plan, @[libId], cfg.units)
    require units.len == 1
    let lib = units[0]
    check lib.registry and lib.launched
    check lib.unit.outDirRun == runId
    let outDirRemap = "--remap-path-prefix=" & script.outDir &
      "=regout-0.1.0/out"
    check lib.argvDifference.len == 2
    check lib.argvDifference.len > 0 and lib.argvDifference[0].startsWith(
      "--remap-path-prefix=" & reg.store & "/")
    check outDirRemap in lib.argvDifference

    let tools = prepareMonitorTools(repoRoot, work / "monitor",
      "cg5-out-dir-d4")
    putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
    let config = BuildEngineConfig(
      cacheRoot: work / "engine-cache",
      runQuotaCliPath: tools.monitorCliPath,
      monitorCliPath: tools.monitorCliPath,
      monitorCliArgs: tools.monitorCliArgs,
      maxParallelism: 1'u32,
      stdoutLimit: 1024 * 1024,
      stderrLimit: 1024 * 1024,
      bypassRunQuota: true)
    proc build(actions: seq[BuildAction]) =
      ## Run ``actions``; the last must run, the others may be cache hits
      ## (the build script's edges, on the control's build).
      let run = runBuild(graph(actions), config)
      check run.results.len == actions.len
      for r in run.results:
        checkpoint r.id & ": " & $r.status & " " & r.reason &
          (if r.stderr.len > 0: "\nstderr: " & r.stderr else: "")
        if r.id == actions[^1].id: check r.status == asSucceeded
        else: check r.status in {asSucceeded, asCacheHit}
    build(@[script.compile, script.runAction, lib.action])
    check fileExists(script.outDir / "gen.rs")
    check "OUT_DIR" in readLaunchRecord(lib.launchRecord).envDeps

    let needles = @[
      EmbeddedRootNeedle(label: "project", path: ws),
      EmbeddedRootNeedle(label: "store", path: reg.store),
      EmbeddedRootNeedle(label: "out", path: outRoot)]
    var scanned = 0
    for o in lib.action.outputs:
      if not (o.endsWith(".rlib") or o.endsWith(".rmeta")): continue
      inc scanned
      let f = scanOutputForEmbeddedRoots(o, needles)
      checkpoint "remapped " & extractFilename(o) & ": found=" & $f.found &
        " " & f.label & " " & f.where & " " & f.unscannable
      check not f.found
      check f.unscannable.len == 0
    check scanned == 2

    # The positive control: the same edge without the OUT_DIR remap.
    var spec = lib.spec
    spec.argv = spec.argv.filterIt(it != outDirRemap)
    check spec.argv.len == lib.spec.argv.len - 1
    let control = createdAction(spec, cfg.units.governingLockIdentity)
    build(@[script.compile, script.runAction, control])
    var rlib = ""
    for o in control.outputs:
      if o.endsWith(".rlib"): rlib = o
    require rlib.len > 0
    let f = scanOutputForEmbeddedRoots(rlib, needles)
    checkpoint "control: found=" & $f.found & " " & f.label & " " & f.where
    check f.found
    check f.label == "out"
