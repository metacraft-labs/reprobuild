## Proc-macros and build scripts are host units: built from the plan as the
## units cargo recorded, run inside each dependent's monitored compile, and
## never connecting out.
##
## THE FIXTURE. Three crates.io crates fetched into a private store root
## (`setupRegistry` with `withRegmid` and `withRegmac`): `regleaf`, a plain
## library; `regmid`, a library whose default feature `fast` changes what
## `mid()` returns (51 with it, 50 without); and `regmac`, a proc-macro crate
## that depends on `regmid` with its default features and expands
## `mid_at_expansion!()` to the value its own build of `regmid` returns. The
## workspace's one member `app` takes `regmac` and takes `regmid` without its
## default features, and prints the macro's expansion and its own
## `regmid::mid()`. Cargo (resolver 2) resolves a proc-macro's dependencies
## apart from the target's, so `regmid` is two units: the host unit the
## macro links, with `fast`, and the target unit `app` links, without it.
##
## THE ORACLE. A real `cargo build` of the same workspace, with the same
## closed environment and compiler; its binary prints `51 50`.
##
## WHAT IS CHECKED.
##
## 1. The plan (`recordCargoPlan`, the record-only edge's own run) holds the
##    proc-macro unit (`--crate-type proc-macro`, writing a dynamic library)
##    and `regmid` twice, under two of cargo's unit hashes, one with the
##    `fast` feature and one without; the proc-macro unit consumes the first
##    and `app` the second.
## 2. Every unit of the plan is an edge (`cargoPlanEdges`, nothing refused):
##    the proc-macro is a registry crate's edge compiled from its store
##    prefix, its one declared output the dynamic library; `app`'s edge
##    depends on it and names that library in its `--extern`; each `regmid`
##    unit is an edge of its own. Each edge equals the action the engine
##    creates from its `create-action` record, written and read back (same
##    key and outputs), and removes its outputs before it runs.
## 3. Built through the real engine and monitor, every edge succeeds, and the
##    binary `app`'s edge linked prints what cargo's prints, `51 50`: the
##    macro ran inside `app`'s compile with the host unit of `regmid`.
## 4. Built again, nothing runs: every edge is a cache hit or up to date.
## 5. Under a foreign `--target` (`wasm32-unknown-unknown`, whose standard
##    library the dev shell's rustc carries; the case is skipped, naming why,
##    for a rustc without it): cargo passes `--target` to the target units
##    only, so the proc-macro and the host `regmid` carry none and the target
##    `regmid` and `app` carry it, and `regleaf`, which both sides use, is
##    two units. Built through the engine, every edge succeeds; the host
##    units' outputs are ELF, the target units' hold WebAssembly modules;
##    cargo builds the same workspace for the target; and a rebuild is all
##    cache hits.
## 6. `test_rqe_cg5_proc_macro_connect_fails_its_consumer`: a workspace
##    member `netmac` is a proc-macro that, while it expands, connects to a
##    TCP listener of this test and expands to the same value either way.
##    Built through the engine, `netmac`'s compile succeeds and `app`'s
##    compile, where the macro runs, fails as a build error naming the
##    macro's library and the listener's address, and the listener accepts
##    nothing (run-time `netDenied` enforcement, Sandbox-And-Monitoring's
##    SRE-M1). Built again with `app` declaring the network escape hatch
##    (`networkEscapeHatches`), `app`'s compile succeeds, the macro's
##    connection is accepted, the build reports the hatch, and `app`'s edge
##    is keyed apart from the unhatched one. Positive control: cargo builds
##    the workspace outside the engine and the macro does connect.
##
## 7. Under a foreign `--target` whose standard library the toolchain lacks
##    (`x86_64-unknown-linux-musl`; the toolchain is the catalog's own
##    release, whose `rust-std` components the catalog lists), built with
##    `repro build --target=<triple>` through the Rust convention: the
##    fragment fetches the target's `rust-std` and merges it with the
##    toolchain (Rust.md § "Cross-compiling"), every target unit runs the
##    merged prefix's rustc and every host unit the toolchain's, the build
##    succeeds, each target rlib is for the target and each host output for
##    the host, and a third build launches no unit edge. The same workspace
##    built by Mode B (the registry lift off) builds for the target too:
##    cargo is given `--target` and the merged rustc, after the merge edge,
##    and its rlibs are the target's.
##
## Case 7's falsifying mutations are run against the cases that state the
## same wiring without a build (each applied, observed to fail, reverted):
## a target unit keeping cargo's rustc fails `t_plan_units` ("a target unit
## runs the target sysroot's rustc"); the plan recorded without `--target`,
## and Mode B's edges without `--target` or `RUSTC`, fail
## `t_rqe_cg5_registry_lift_graph_production`'s foreign-target cases.
##
## Falsifying mutations (each applied, the first case observed to fail,
## reverted; see the change's report): refusing a proc-macro crate type in
## `plan_units` again (the plan is refused); not removing a unit edge's
## outputs before it runs (`crate_compile.rustcUnitSpec`: the rebuilt
## proc-macro's `RUNPATH` names its own output directory, the determinism
## probe refuses it, check 4); refusing `-C prefer-dynamic` for a proc-macro
## too (the plan is refused); a unit's edge id without cargo's hash (the two
## `regmid` units collide); not declaring a planned proc-macro's dynamic
## library as its edge's output (`crate_compile.checkRegistryCrateUnit`).
##
## NO MOCKS: real cargo and rustc, the real record wrapper and launcher, the
## production fetch and store, the real engine and monitor, a real loopback
## socket.

import std/[json, os, osproc, sequtils, strutils, tempfiles, unittest]

import repro_build_engine
import repro_cargo_edge/[build_script_edges, cargo_plan, plan_units]
import repro_cargo_fetch/crate_rows
import repro_lock/identity
import repro_test_support
import repro_test_support/reasoned_skip

import repro_dsl_stdlib/adapters/rust_target_sysroot
import repro_standard_provider/conventions/rust_plan_mode

import ./rqe_cg5_plan_fixture
import ./rqe_cg5_mode_a_support
import ./rqe_cg5_repro_build_support
from ../../libs/repro_cargo_fetch/tests/store_root_rust import
  StoreRootRust, Realized, storeRootRust, foreignPreload

const
  Foreign = "wasm32-unknown-unknown"
    ## A target whose code cannot be mistaken for the host's.
  HostMagic = (when defined(macosx): "\xcf\xfa\xed\xfe" else: "\x7fELF")
  WasmMagic = "\0asm"
    ## The first bytes of a 64-bit Mach-O or an ELF file (the host's
    ## objects and libraries) and of a WebAssembly module; an rlib is an
    ## `ar` archive holding its objects, so the magic is found inside.

proc targetOf(argv: openArray[string]): string =
  ## The `--target` a rustc command line names, "" for none (the host).
  for i, a in argv:
    if a == "--target" and i + 1 < argv.len: return argv[i + 1]
    if a.startsWith("--target="): return a["--target=".len .. ^1]

proc unitsOf(plan: CargoPlan; package: string): seq[PlanUnit] =
  for u in plan.units:
    if u.package == package and not u.buildScriptCompile: result.add u

proc hasFeature(u: PlanUnit; feature: string): bool =
  ## Cargo passes each enabled feature as `--cfg feature="<name>"`.
  let cfg = "feature=\"" & feature & "\""
  for i, a in u.argv:
    if a == cfg and i > 0 and u.argv[i - 1] == "--cfg": return true
  false

proc engineConfig(tools: MonitorTools; cacheRoot: string): BuildEngineConfig =
  BuildEngineConfig(cacheRoot: cacheRoot,
    runQuotaCliPath: tools.monitorCliPath,
    monitorCliPath: tools.monitorCliPath,
    monitorCliArgs: tools.monitorCliArgs,
    maxParallelism: 1'u32, stdoutLimit: 1024 * 1024,
    stderrLimit: 1024 * 1024, bypassRunQuota: true)

proc report(run: BuildRunResult; what: string) =
  ## Each action's outcome, and the engine's cache and probe events, for the
  ## failure report.
  for r in run.results:
    checkpoint what & " " & r.id & ": " & $r.status & " " &
      $r.cacheDecision & " " & r.reason &
      (if r.stderr.len > 0: "\nstderr: " & r.stderr else: "")
  for t in run.trace:
    if "cache" in t.event or "probe" in t.event or "ineligib" in t.event or
        "evidence" in t.event or "network" in t.event or
        "violation" in t.event:
      checkpoint what & " trace " & t.actionId & " " & t.event & " " &
        t.detail[0 ..< min(t.detail.len, 600)]

proc binaryOf(e: PlanUnitEdge): string =
  ## The linked binary among an edge's declared outputs.
  for o in e.action.outputs:
    if not (o.endsWith(".rlib") or o.endsWith(".rmeta") or
        o.endsWith(".d") or o.endsWith(".rbsz")):
      return o

type Tools = object
  wrapper, launcher, cargo, rustc, cc, cxx, ar: string

proc findTools(repoRoot: string): Tools =
  result.wrapper = requireBinary(
    reproBinaryPath(repoRoot, "repro-rustc-wrapper"),
    "reprobuild.apps.repro-rustc-wrapper")
  result.launcher = requireBinary(
    reproBinaryPath(repoRoot, "repro-rustc-launcher"),
    "reprobuild.apps.repro-rustc-launcher")
  result.cargo = findExe("cargo")
  result.rustc = findExe("rustc")
  result.cc = findExe("cc")
  result.cxx = findExe("c++")
  result.ar = findExe("ar")

proc edgesConfig(t: Tools; ws, store, outRoot, tcBin: string;
                 rows: seq[CrateRow];
                 devEnv: seq[(string, string)]): BuildScriptEdgesConfig =
  BuildScriptEdgesConfig(
    units: PlanUnitsConfig(governingLockIdentity:
      lockIdentityOutsideSolvedGraph(), projectRoot: ws,
      storeRoot: store, outRoot: outRoot, registryCrates: rows,
      toolchainEnv: @["PATH=" & tcBin & ":" & storeOnlyPath()],
      launcher: t.launcher),
    devEnv: devEnv.mapIt(it[0] & "=" & it[1]), rustc: t.rustc,
    cToolchain: CToolchain(cc: t.cc, cxx: t.cxx, ar: t.ar, binDir: tcBin),
    interpreter: t.wrapper)

proc toolchainBin(work: string; t: Tools): string =
  ## A directory holding only the C compiler, which links a binary unit.
  result = work / "toolchain-bin"
  createDir(result)
  createSymlink(t.cc, result / "cc")

suite "proc-macros and build scripts as host units":

  test "test_rqe_cg5_proc_macro_cross_target: a proc-macro is a host " &
      "unit, built from the plan with its own host dependencies":
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let t = findTools(repoRoot)
    require t.cargo.len > 0 and t.rustc.len > 0
    require t.cc.len > 0 and t.cxx.len > 0 and t.ar.len > 0
    let work = createTempDir("cg5-proc-macro-", "")
    defer: removeTestTree(work)   # the store's prefixes are read-only
    let ws = work / "ws"
    writeFileIn(ws, "Cargo.toml",
      "[package]\nname = \"app\"\nversion = \"0.1.0\"\nedition = \"2021\"\n" &
      "\n[dependencies]\nregmac = \"0.1.0\"\n" &
      "regmid = { version = \"0.1.0\", default-features = false }\n")
    writeFileIn(ws, "src/main.rs",
      "fn main() {\n" &
      "    println!(\"{} {}\", regmac::mid_at_expansion!(), " &
      "regmid::mid());\n}\n")
    let reg = setupRegistry(work, smReal, withRegmid = true,
      withRegmac = true)
    let devEnv = @[("PATH", storeOnlyPath()),
      ("TMPDIR", getEnv("TMPDIR", work))]
    let plan = recordCargoPlan(t.wrapper, t.cargo, t.rustc, ws, reg,
      reg.crates.filterIt(it.name in ["regleaf", "regmid", "regmac"]),
      devEnv, work)

    # 1. The plan: the proc-macro, and regmid as a host and a target unit.
    let macs = plan.unitsOf("regmac")
    require macs.len == 1
    let mac = macs[0]
    check crateTypes(mac.argv) == @["proc-macro"]
    check "--target" notin mac.argv
    check mac.outputs.anyIt(it.endsWith(".so") or it.endsWith(".dylib") or
      it.endsWith(".dll"))
    let mids = plan.unitsOf("regmid")
    check mids.len == 2
    var hostMid, targetMid: PlanUnit
    for u in mids:
      if u.hasFeature("fast"): hostMid = u
      else: targetMid = u
    require hostMid.id.len > 0 and targetMid.id.len > 0
    check hostMid.id != targetMid.id
    check hostMid.id in mac.consumes
    let apps = plan.unitsOf("app")
    require apps.len == 1
    let appUnit = apps[0]
    check targetMid.id in appUnit.consumes
    check hostMid.id notin appUnit.consumes
    check mac.id in appUnit.consumes

    # The oracle: a real cargo build, and what its binary prints.
    let oracleTarget = work / "oracle-target"
    let real = runClosed(@[t.cargo] & reg.sourceArgs &
      @["--config", "build.rustc=\"" & t.rustc & "\"", "build",
        "--offline", "--locked", "-j", "1", "--target-dir", oracleTarget],
      ws, devEnv & cargoHomeEnv(work / "oracle"))
    checkpoint real.output
    require real.code == 0
    let cargoSays = execProcess(oracleTarget / "debug" / "app",
      options = {}).strip()
    check cargoSays == "51 50"

    # 2. Every unit is an edge.
    let outRoot = work / "edges-out"
    let tcBin = toolchainBin(work, t)
    let cfg = edgesConfig(t, ws, reg.store, outRoot, tcBin, reg.rows, devEnv)
    let edges = cargoPlanEdges(plan, cfg)
    check edges.scripts.len == 0
    # Indices, not values: the edge type has no default value.
    var macAt, appAt = -1
    var midEdges: seq[string]
    for i, e in edges.units:
      checkpoint "edge " & e.action.id
      # The action the engine creates from the edge's record, written and
      # read back as a units edge's fragment carries it.
      let created = createdAction(parseCreatedActionSpec(
        createActionRecord(e.spec)), cfg.units.governingLockIdentity)
      check created.weakFingerprint == e.action.weakFingerprint
      check created.outputs == e.action.outputs
      check created.removeBeforeRun == e.action.outputs
      check e.action.removeBeforeRun == e.action.outputs
      if e.unit.id == mac.id: macAt = i
      elif e.unit.id == appUnit.id: appAt = i
      elif e.unit.package == "regmid": midEdges.add e.action.id
    require macAt >= 0 and appAt >= 0
    let macEdge = edges.units[macAt]
    let appEdge = edges.units[appAt]
    check midEdges.len == 2 and midEdges[0] != midEdges[1]
    check macEdge.registry
    check macEdge.action.outputs.len == 1
    let macLib = if macEdge.action.outputs.len > 0:
      macEdge.action.outputs[0] else: ""
    check macLib.endsWith(".so") or macLib.endsWith(".dylib") or
      macLib.endsWith(".dll")
    check macEdge.action.id in appEdge.action.deps
    check externPaths(appEdge.rustcArgv).anyIt(it == macLib)

    # 3. Built through the engine: the binary prints what cargo's prints.
    let tools = prepareMonitorTools(repoRoot, work / "monitor",
      "cg5-proc-macro")
    putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
    let config = engineConfig(tools, work / "engine-cache")
    var actions: seq[BuildAction]
    for e in edges.units: actions.add e.action
    let first = runBuild(graph(actions), config)
    report(first, "first")
    for r in first.results:
      check r.status in {asSucceeded, asCacheHit}
    let bin = binaryOf(appEdge)
    require bin.len > 0 and fileExists(bin)
    check execProcess(bin, options = {}).strip() == cargoSays

    # 4. Built again (the engine's determinism probe, then settled), nothing
    # runs, and the binary is the same.
    discard runBuild(graph(actions), config)
    let settled = runBuild(graph(actions), config)
    report(settled, "settled")
    for r in settled.results:
      check r.status in {asCacheHit, asUpToDate}
    check execProcess(bin, options = {}).strip() == cargoSays

  test "test_rqe_cg5_proc_macro_cross_target: under a foreign --target " &
      "the proc-macro and its dependencies stay host units":
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let t = findTools(repoRoot)
    require t.cargo.len > 0 and t.rustc.len > 0
    require t.cc.len > 0 and t.cxx.len > 0 and t.ar.len > 0
    let sysroot = execProcess(t.rustc, args = ["--print", "sysroot"],
      options = {poUsePath}).strip()
    if not dirExists(sysroot / "lib" / "rustlib" / Foreign / "lib"):
      skip("the rustc on PATH has no standard library for " & Foreign &
        "; deliverable 4e supplies it as the rust-std target sysroot")
    else:
      let work = createTempDir("cg5-proc-macro-cross-", "")
      defer: removeTestTree(work)
      let ws = work / "ws"
      writeFileIn(ws, "Cargo.toml",
        "[package]\nname = \"app\"\nversion = \"0.1.0\"\n" &
        "edition = \"2021\"\n\n[dependencies]\nregmac = \"0.1.0\"\n" &
        "regmid = { version = \"0.1.0\", default-features = false }\n" &
        # Under incremental compilation (the dev profile's default for a
        # member) rustc names the rlib's object with a suffix that differs
        # on every run (measured with rustc 1.94: two compiles of one
        # library into an emptied directory give two rlibs with
        # `-C incremental=`, one without), so a member library's edge is
        # never cached; that is a gap of the member edges, not of host
        # units. Off here, so this case tests the host and target units it
        # is about.
        "\n[profile.dev]\nincremental = false\n")
      writeFileIn(ws, "src/lib.rs",
        "pub fn both() -> (u32, u32) {\n" &
        "    (regmac::mid_at_expansion!(), regmid::mid())\n}\n")
      let reg = setupRegistry(work, smReal, withRegmid = true,
        withRegmac = true)
      let devEnv = @[("PATH", storeOnlyPath()),
        ("TMPDIR", getEnv("TMPDIR", work))]
      let plan = recordCargoPlan(t.wrapper, t.cargo, t.rustc, ws, reg,
        reg.crates.filterIt(it.name in ["regleaf", "regmid", "regmac"]),
        devEnv, work, cargoArgs = @["--target", Foreign])

      # Cargo's answer: --target on the target units only.
      let macs = plan.unitsOf("regmac")
      require macs.len == 1
      check "--target" notin macs[0].argv
      var hostMid, targetMid: PlanUnit
      for u in plan.unitsOf("regmid"):
        if u.hasFeature("fast"): hostMid = u
        else: targetMid = u
      require hostMid.id.len > 0 and targetMid.id.len > 0
      check "--target" notin hostMid.argv
      check targetOf(targetMid.argv) == Foreign
      let apps = plan.unitsOf("app")
      require apps.len == 1
      check targetOf(apps[0].argv) == Foreign
      for u in plan.unitsOf("regleaf"):
        # Used by both sides: one unit per side, each with its own target.
        checkpoint "regleaf " & u.id & " " & targetOf(u.argv)
      check plan.unitsOf("regleaf").len == 2

      # Every unit is an edge, built through the engine.
      let outRoot = work / "edges-out"
      let tcBin = toolchainBin(work, t)
      let cfg = edgesConfig(t, ws, reg.store, outRoot, tcBin, reg.rows,
        devEnv)
      let edges = cargoPlanEdges(plan, cfg)
      let tools = prepareMonitorTools(repoRoot, work / "monitor",
        "cg5-proc-macro-cross")
      putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
      let config = engineConfig(tools, work / "engine-cache")
      var actions: seq[BuildAction]
      for e in edges.units: actions.add e.action
      let first = runBuild(graph(actions), config)
      report(first, "cross")
      for r in first.results:
        check r.status in {asSucceeded, asCacheHit}
      # The host units hold host code, the target units wasm code.
      for e in edges.units:
        checkpoint "outputs of " & e.action.id
        let foreign = targetOf(e.unit.argv) == Foreign
        for o in e.action.outputs:
          if o.endsWith(".rmeta"): continue
          let bytes = readFile(o)
          if foreign:
            check WasmMagic in bytes
          else:
            check HostMagic in bytes
            check WasmMagic notin bytes
      # And the oracle: cargo builds the same workspace for the target.
      let real = runClosed(@[t.cargo] & reg.sourceArgs &
        @["--config", "build.rustc=\"" & t.rustc & "\"", "build",
          "--offline", "--locked", "-j", "1", "--target", Foreign,
          "--target-dir", work / "oracle-target"],
        ws, devEnv & cargoHomeEnv(work / "oracle"))
      checkpoint real.output
      check real.code == 0
      discard runBuild(graph(actions), config)
      let settled = runBuild(graph(actions), config)
      report(settled, "cross settled")
      for r in settled.results:
        check r.status in {asCacheHit, asUpToDate}

  test "test_rqe_cg5_proc_macro_connect_fails_its_consumer: a proc-macro " &
      "that connects out fails its consumer's edge":
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let t = findTools(repoRoot)
    require t.cargo.len > 0 and t.rustc.len > 0
    require t.cc.len > 0 and t.cxx.len > 0 and t.ar.len > 0
    let work = createTempDir("cg5-proc-macro-net-", "")
    defer: removeTestTree(work)
    let listener = startListener()
    defer: listener.stop()
    let ws = work / "ws"
    writeFileIn(ws, "Cargo.toml",
      "[package]\nname = \"app\"\nversion = \"0.1.0\"\nedition = \"2021\"\n" &
      "\n[dependencies]\nnetmac = { path = \"netmac\" }\n\n" &
      "[workspace]\nmembers = [\"netmac\"]\n")
    writeFileIn(ws, "src/main.rs",
      "fn main() { println!(\"{}\", netmac::probe!()); }\n")
    writeFileIn(ws, "netmac/Cargo.toml",
      "[package]\nname = \"netmac\"\nversion = \"0.1.0\"\n" &
      "edition = \"2021\"\n\n[lib]\nproc-macro = true\n")
    # The macro tries the listener and expands to the same value whether or
    # not the connection was made, so only the engine can fail the compile.
    writeFileIn(ws, "netmac/src/lib.rs",
      "extern crate proc_macro;\n" &
      "use proc_macro::TokenStream;\n" &
      "#[proc_macro]\n" &
      "pub fn probe(_input: TokenStream) -> TokenStream {\n" &
      "    let _ = std::net::TcpStream::connect(\"" & listener.address &
      "\");\n" &
      "    \"1u32\".parse().unwrap()\n}\n")
    let devEnv = @[("PATH", storeOnlyPath()),
      ("TMPDIR", getEnv("TMPDIR", work))]
    let lock = runClosed([t.cargo, "generate-lockfile", "--offline"], ws,
      devEnv & cargoHomeEnv(work / "lock"))
    checkpoint lock.output
    require lock.code == 0
    let record = runClosed([t.wrapper, "--cargo-plan", "--plan",
      ".plan/app.rbsz", "--scratch", ".plan/scratch", "--cargo", t.cargo,
      "--rustc", t.rustc, "--"], ws, devEnv)
    checkpoint record.output
    require record.code == 0
    # The record run compiles nothing, so the macro never ran.
    check listener.accepted == 0
    let plan = readCargoPlan(ws / ".plan" / "app.rbsz")
    # Positive control: the macro does connect when cargo builds the
    # workspace outside the engine, so a later count of zero means the
    # connection was stopped, not that the macro never ran.
    let real = runClosed([t.cargo, "build", "--offline", "-j", "1",
      "--target-dir", work / "oracle-target"], ws,
      devEnv & cargoHomeEnv(work / "oracle"))
    checkpoint real.output
    require real.code == 0
    check listener.accepted > 0
    listener.resetCount()

    let outRoot = work / "edges-out"
    let tcBin = toolchainBin(work, t)
    let cfg = edgesConfig(t, ws, "", outRoot, tcBin, @[], devEnv)
    # Not refused: a macro's network use is seen only when it runs.
    let edges = cargoPlanEdges(plan, cfg)
    var macId, appId: string
    for e in edges.units:
      if e.unit.package == "netmac": macId = e.action.id
      if e.unit.package == "app": appId = e.action.id
    require macId.len > 0 and appId.len > 0

    let tools = prepareMonitorTools(repoRoot, work / "monitor",
      "cg5-proc-macro-net")
    putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
    let config = engineConfig(tools, work / "engine-cache")
    var actions: seq[BuildAction]
    for e in edges.units: actions.add e.action
    let run = runBuild(graph(actions), config)
    report(run, "net")
    var macAt, appAt = -1
    for i, r in run.results:
      if r.id == macId: macAt = i
      if r.id == appId: appAt = i
    require macAt >= 0 and appAt >= 0
    check run.results[macAt].status == asSucceeded
    # A build error naming the crate and the destination (item h).
    check run.results[appAt].status == asFailed
    check "netmac" in run.results[appAt].reason
    check listener.address in run.results[appAt].reason
    check listener.accepted == 0

    # With the escape hatch, declared for the package whose compile runs the
    # macro: the connection is made, and reported.
    listener.resetCount()
    var hatchedCfg = cfg
    hatchedCfg.networkEscapeHatches = @[("app",
      "the macro checks its queries against the fixture database")]
    let hatchedEdges = cargoPlanEdges(plan, hatchedCfg)
    var hatchedActions: seq[BuildAction]
    var hatchedAppAt = -1
    for e in hatchedEdges.units:
      if e.unit.package == "app":
        hatchedAppAt = hatchedActions.len
        check e.spec.networkEscapeHatch == e.action.networkEscapeHatch
      hatchedActions.add e.action
    require hatchedAppAt >= 0
    let hatchedApp = hatchedActions[hatchedAppAt]
    require hatchedApp.id == appId
    check hatchedApp.networkEscapeHatch.len > 0
    let hatched = runBuild(graph(hatchedActions),
      engineConfig(tools, work / "engine-cache-hatched"))
    report(hatched, "net hatched")
    for r in hatched.results:
      check r.status == asSucceeded
    check listener.accepted > 0
    check hatched.networkEscapeHatches.len == 1
    check hatched.networkEscapeHatches[0].actionId == appId
    # Keyed apart from the unhatched edge.
    for a in actions:
      if a.id == appId:
        check withNetworkEscapeHatchIdentity(hatchedApp).weakFingerprint !=
          withNetworkEscapeHatchIdentity(a).weakFingerprint

  test "test_rqe_cg5_proc_macro_cross_target: under a foreign --target " &
      "the target units run the rust-std target sysroot":
    when not (defined(linux) and defined(amd64)):
      skip("the catalog's Rust toolchain is relocated on Linux x86_64 only")
    else:
      const Triple = "x86_64-unknown-linux-musl"
      # The network: the first run on an empty store realizes the catalog's
      # Rust release and C toolchain (`storeRootRust`, kept between runs),
      # and the first run in a fresh workspace downloads the target's
      # `rust-std` (about 20 MB) into it; each archive is checked against its
      # pinned SHA-256.
      let preload = foreignPreload()
      if preload.len > 0:
        skip("a library is preloaded into every process (" & preload &
          "); run from a shell without it")
      else:
        let tc = storeRootRust()
        let work = createTempDir("cg5-proc-macro-sysroot-", "")
        defer: removeTestTree(work)
        let ws = work / "ws"
        writeFileIn(ws, "reprobuild.nim", "import repro_project_dsl\n" &
          "package app:\n  uses:\n    \"rust >=1.80\"\n")
        writeFileIn(ws, "Cargo.toml",
          "[package]\nname = \"app\"\nversion = \"0.1.0\"\n" &
          "edition = \"2021\"\n\n[dependencies]\nregmac = \"0.1.0\"\n" &
          "regmid = { version = \"0.1.0\", default-features = false }\n")
        writeFileIn(ws, "src/lib.rs",
          "pub fn both() -> (u32, u32) {\n" &
          "    (regmac::mid_at_expansion!(), regmid::mid())\n}\n")
        # The crate prefixes are fetched into the toolchain's store root, so
        # one store root covers both, as under a user's store root: the
        # record run refuses a plan naming a path under no root it knows,
        # and the toolchain's rustc is one. A prefix is named by its content,
        # so a later run finds the same one there.
        let reg = setupRegistry(work, smReal, withRegmid = true,
          withRegmac = true, store = tc.storeRoot)
        lockWorkspace(ws, work, reg)
        var env = reproBuildEnv(work, reg)
        # The convention resolves cargo, rustc and the C driver on `PATH`:
        # the catalog's release (one prefix holding rustc and cargo) and its
        # C toolchain come first; the rest is the shell tools the fetch and
        # merge edges run.
        let toolchainBin = tc.rustc.prefix / "bin"
        for i, (k, v) in env.vars:
          if k == "PATH":
            env.vars[i] = ("PATH", toolchainBin & ":" &
              parentDir(tc.gcc.executable) & ":" & v)
        let target = "--target=" & Triple
        let first = reproBuild(env, ws, [target])
        checkpoint first.describe
        require first.code == 0
        let name = edgeName(ws)
        let mergeId = rustSysrootActionId(name, Triple)
        check first.action(rustStdFetchActionId(name, Triple)){
          "status"}.getStr() == "asSucceeded"
        check first.action(mergeId){"status"}.getStr() in
          ["asSucceeded", "asCacheHit"]
        let sysrootRustc = rustTargetRustcPath(ws, Triple)
        check fileExists(sysrootRustc)

        # The units: target units run the merged rustc and wait for the
        # merge; host units (the proc-macro and its regmid) run the
        # toolchain's rustc.
        var targetUnits, hostUnits = 0
        for r in unitRecords(ws):
          checkpoint r.id & " " & r.argv[0]
          if targetOf(r.argv) == Triple:
            inc targetUnits
            check r.argv[0] == sysrootRustc
            check mergeId in r.deps
          else:
            inc hostUnits
            check r.argv[0] != sysrootRustc
            check mergeId notin r.deps
        check targetUnits >= 2   # app, regmid without `fast`, regleaf
        check hostUnits >= 2     # regmac, regmid with `fast`, regleaf

        # Each rlib names the target it was compiled for in its metadata.
        var targetRlibs, hostRlibs = 0
        for rlib in rlibsUnder(ws / UnitsOutRel):
          let bytes = readFile(rlib)
          checkpoint rlib
          if Triple in bytes:
            inc targetRlibs
          else:
            inc hostRlibs
        check targetRlibs >= 2
        check hostRlibs >= 1

        # A third build (the determinism probe sees the second) launches no
        # unit edge.
        var later: BuildOutcome
        for round in 2 .. 3:
          later = reproBuild(env, ws, [target])
          checkpoint later.describe
          require later.code == 0
        check later.launchedIds("cargo.rustc/").len == 0

        # Mode B: the same workspace, the registry lift off.
        let wsb = work / "wsb"
        for rel in ["reprobuild.nim", "Cargo.toml", "Cargo.lock",
                    "src/lib.rs"]:
          writeFileIn(wsb, rel, readFile(ws / rel))
        vendorCargoHome(work, reg)
        var envB = env
        envB.vars = env.vars.filterIt(it[0] != "REPRO_CARGO_MODE_A_REGISTRY")
        let modeB = reproBuild(envB, wsb, [target])
        checkpoint modeB.describe
        require modeB.code == 0
        let mergeB = rustSysrootActionId(edgeName(wsb), Triple)
        check modeB.action(mergeB){"status"}.getStr() in
          ["asSucceeded", "asCacheHit"]
        check modeB.idsWithPrefix("cargo.rustc/").len == 0
        var modeBTargetRlibs = 0
        for rlib in rlibsUnder(wsb / "target" / Triple):
          checkpoint rlib
          if Triple in readFile(rlib): inc modeBTargetRlibs
        check modeBTargetRlibs >= 2
