## The plan derived from a record run gives each unit the command line,
## working directory and environment cargo gives it in a real build, and the
## edges built from the plan run exactly those.
##
## THE CONTRACT (the part of it the plan alone completes). The record run
## (`repro-rustc-wrapper --cargo-plan`, the process of the record-only
## graph-production edge) plans the workspace without compiling anything.
## For every unit that takes nothing from a build script's output (an UNFED
## unit: no slot in its argv or environment), the plan's argv, working
## directory and environment, with Reprobuild's paths mapped back to cargo's
## target directory, must equal what a logging `RUSTC_WRAPPER` sees in a real
## cargo build of the same workspace: the transparency oracle of the thin
## cargo edge's wrapper cases. Every unit of the real build must be a unit of
## the plan (same crate, same `-C extra-filename`), and every unit's
## `--extern` links must be the real build's.
##
## THE FIRST CASE, the plan. The five-package workspace of
## `rqe_cg5_plan_fixture` (`writePlanWorkspace`), with build scripts that
## really run in the real build (they print a cfg, a check-cfg, an env and a
## rerun-if directive). The record run and the real build get the same
## closed environment and the same compiler; the real build uses `-j 1`, as
## the record run does, so that cargo's `NUM_JOBS` and jobserver are alike.
## The logger is a shell script; the four variables a shell sets for itself
## (`_`, `SHLVL`, `PWD`, `OLDPWD`) are left out on both sides, and so are
## the certificate variables cargo's own process sets
## (`CargoProcessVariables`), which the plan drops. The same plan is then
## refused as a whole by the edge emitter (`plan_units.planUnitEdges`): it
## holds build scripts and fed units, which these edges build only through a
## launcher this case does not give, and a workspace is never built partly by
## them. The refusal names exactly those, not the proc-macro (a host unit
## these edges build), and no unit's directory is created.
##
## THE SECOND CASE, the edges. A workspace whose members declare features
## (`writeFeatureWorkspace`: default features, a feature another member
## asks for, a feature enabling an optional crates.io dependency) and have no
## build script: every unit is a library or binary unit the plan completes.
## Its plan becomes one rustc edge per unit, members and the registry crate
## alike, and the edges run through the real engine and monitor. Each edge's
## argv, working directory and environment, mapped back, must equal what the
## logging wrapper saw in the real build, with the registry crate's remap as
## the one difference; the binaries the edges link must print what cargo's
## print, which names `feat`'s unified features (`fast extra leaf5`). Each
## edge is launched from its declared environment alone: cargo's variables
## without those the dev shell's cargo wrapper changed for itself (`PATH`,
## `SHLVL`, `PWD`, `OLDPWD`, `_`, checked absent), and the toolchain's
## variables, whose `PATH` differs from the record run's and is the only
## `PATH` an edge has. (The dev shell's rustc names its linker itself, so a
## link does not show which `PATH` an edge had; the environment checks
## do.) Planned again
## with another record-run `PATH`, which moves the wrapper's `PATH` in every
## unit's difference, every edge keeps its weak fingerprint.
##
## THE THIRD CASE, through the Rust convention's Mode A path. A workspace
## whose members declare no feature and depend on crates.io crates
## (`writeRegistryWorkspace`: a registry crate with features and a registry
## dependency of its own), emitted by the production Rust convention with the
## registry lift switched on (`REPRO_CARGO_MODE_A_REGISTRY=on`), and built
## with `repro build`, whose graph-production edges fetch the crates, plan
## the build and create one rustc edge per unit of the plan. Each created
## edge, as the units edge's fragment states it (argv, working directory,
## environment), mapped back, must equal what the logging wrapper saw in a
## real `cargo build --release --workspace` (the selection the convention
## plans), with the registry crates' remap as the one difference and the
## toolchain's `PATH` as the one variable beyond cargo's. The binaries the
## build made print what cargo's print.
##
## KNOWN DIFFERENCE, compared explicitly: the plan gives every unit its own
## output directory, so cargo's one `-L dependency=<deps>` becomes one
## `-L dependency=` per unit of the closure (checked against the closure),
## and a `deps` (or profile) directory on the dynamic-library path becomes
## the closure's directories (the real value is expanded the same way and
## compared exactly).
##
## FED UNITS (a slot, or an `OUT_DIR`) are compared too in the first case,
## on everything but their slots: the plan's side without its slot tokens,
## the real side without the values the fixture's build scripts printed.
##
## THE FOURTH CASE, the build scripts and the units they feed. The first
## case's workspace again, its build scripts now printing every modelled
## directive that reaches a library's compile, with real values
## (`smDirectives`): two values of a kind, `OUT_DIR` paths, a path under the
## package's own directory (the checkout, or a registry crate's store
## prefix), a host path under no root, a `$`, link-search paths inside and
## outside `OUT_DIR` printed interleaved through `rustc-link-search` and
## `rustc-flags`, a static library written into `OUT_DIR`, and a
## `rustc-link-arg`. Its build scripts become edges (`build_script_edges`):
## `sysdep`'s `links` metadata goes, in the plan, to `mid`'s run (its
## immediate dependent) and to no other, `app`'s (a transitive dependent)
## included, and no run edge built here names a provider; the plan as a
## whole is refused, naming exactly `mid`'s run, for one reason, that it is
## fed by `bdep`'s run through its dynamic-library path (which a later
## change builds), and not for the metadata it receives; `mid`'s compile, fed by
## `bdep`'s run, is not refused, because a launcher is given. Every other
## build script (`app`, `sysdep`, `bdep` and the registry crate `regbs`)
## becomes a compile and a run edge; each compile edge's argv, working
## directory and environment, mapped back, equal the real build's, with the
## registry crate's remap as the one difference. Then every fed unit whose
## every feeding run is among them (the libraries of `sysdep`, `bdep` and
## `regbs`) becomes an edge through the launcher (`plan_units`), which
## declares the launcher, the run's `OUT_DIR` and its interpreted files as
## inputs, depends on the run edge, and passes the `OUT_DIR` remap last in
## its argv difference. All of them build through the real engine and
## monitor. Each fed unit's EXECUTED argv, read from its launch record, and
## its environment (the edge's, with what the launcher set), mapped back,
## equal cargo's WITHOUT hiding anything, the printed values included, with
## the remaps as the one difference. Cargo 1.94.0 passes every link-search
## path inside `OUT_DIR` first, in printed order, and then every other, in
## printed order, whatever the interleaving; the plan's two link-search
## slots, each filled in printed order, are that order.
##
## WHAT IS LEFT for later deliverables: a run fed through its
## dynamic-library path, and with it `mid`'s run built as an edge receiving
## `DEP_SYSDEP_*` (the values a run edge receives are built and compared with
## cargo's in `test_rqe_cg5_build_script_cfg_and_links`), and the units
## `mid`'s run feeds.
##
## REGISTRY CRATES. Both workspaces depend on crates.io crates in a store
## root (`setupRegistry`); the first on one with a build script. The record
## run is given their prefixes; the real build reads them from the test's
## own copy of each prefix in a vendor directory, so a prefix in the plan
## (and in an edge) maps back to that copy. Their units compare like any
## other.
##
## Falsifying mutations (applied, observed to fail, reverted; see the
## change's reports): mapping a vendor entry to a prefix path guessed from
## the crate's name and version fails the registry units; rewriting a
## `--extern` path by re-deriving the file name (always the `.rmeta`) instead
## of reading the placeholder cargo named fails the unfed build-script compile
## of `mid`, which links `helper`'s `.rlib`; dropping the feature cfgs from
## an edge's argv fails the second case's argv comparison and its binaries'
## output; letting a fed unit through the emitter fails the first case's
## refusal; dropping the registry crate's remap fails the second case (its
## argv check, and the embedded-path scan of its rlib and rmeta); keeping
## the cargo wrapper's variables in an edge's environment fails the second
## case's PATH, wrapper-variable and fingerprint checks; leaving the
## toolchain's variables out of the launch fails its environment checks;
## dropping the registry crates' remap from the convention's edges (passing
## `cargoArgv` instead of the edge's argv) fails the third case's argv
## check; writing no `rustc-check-cfg` values from a run edge fails the
## fourth case's completed argv; dropping the remap from a registry crate's
## build-script compile fails its fourth-case argv check; filling one slot
## out of the printed order (the launcher filling a kind's values in
## reverse) fails the fourth case's executed-argv comparison.
##
## NO MOCKS: real cargo and rustc, the real wrapper, the real engine and
## monitor. The logging wrapper runs the real compiler with the arguments it
## was given and changes nothing.

import std/[algorithm, json, os, osproc, sequtils, sets, strutils, tables,
            tempfiles, unittest]

import repro_build_engine
import repro_build_engine/embedded_root_scan
import repro_cargo_edge/[build_script_edges, build_script_output, cargo_plan,
                         launcher, plan_run, plan_units, record_mode]
import repro_project_dsl
import repro_test_support
import repro_standard_provider/conventions/rust_plan_mode

import ./rqe_cg5_plan_fixture
import ./rqe_cg5_mode_a_support
import ./rqe_cg5_repro_build_support
import repro_lock/identity
import repro_standard_provider/conventions/rust

const
  ShellVariables = ["_", "SHLVL", "PWD", "OLDPWD"]
  PathListVariables = ["LD_LIBRARY_PATH", "DYLD_FALLBACK_LIBRARY_PATH"]
    ## The dynamic-library search paths cargo extends with its `deps` and
    ## profile directories.

proc writeOracleLogger(path, logDir: string) =
  ## A `RUSTC_WRAPPER` that, for every unit line (one naming a crate other
  ## than cargo's `___` probe), writes its argv, working directory and
  ## environment into a new directory under `logDir`, then runs
  ## `"$@"` (rustc, with cargo's arguments) unchanged.
  writeFile(path, "#!/bin/sh\n" &
    "case \" $* \" in\n" &
    "  *\" --crate-name ___ \"*) exec \"$@\" ;;\n" &
    "  *\" --crate-name \"*) ;;\n" &
    "  *) exec \"$@\" ;;\n" &
    "esac\n" &
    "d=$(mktemp -d " & quoteShell(logDir & "/u.XXXXXX") & ")\n" &
    "line=\nfor a in \"$@\"; do line=\"$line$a" & ArgSeparator &
    "\"; done\n" &
    "printf '%s' \"$line\" > \"$d/argv\"\n" &
    "pwd -P > \"$d/cwd\"\n" &
    "env -0 > \"$d/env\"\n" &
    "exec \"$@\"\n")
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

type OracleUnit = object
  argv: seq[string]
  cwd: string
  env: Table[string, string]

proc readOracle(logDir: string): seq[OracleUnit] =
  for dir in walkDirs(logDir / "u.*"):
    var u = OracleUnit(cwd: readFile(dir / "cwd").strip(chars = {'\n'}))
    u.argv = readFile(dir / "argv").split(ArgSeparator).filterIt(it.len > 0)
    for entry in readFile(dir / "env").split('\0'):
      let eq = entry.find('=')
      if eq > 0: u.env[entry[0 ..< eq]] = entry[eq + 1 .. ^1]
    result.add u

proc flag(argv: openArray[string]; name: string): string =
  for i, arg in argv:
    if arg == name and i + 1 < argv.len: return argv[i + 1]

proc codegen(argv: openArray[string]; key: string): string =
  for i, arg in argv:
    if arg == "-C" and i + 1 < argv.len and argv[i + 1].startsWith(key & "="):
      return argv[i + 1][key.len + 1 .. ^1]

proc externs(argv: openArray[string]): seq[string] =
  for i, arg in argv:
    if arg == "--extern" and i + 1 < argv.len: result.add argv[i + 1]
  result.sort()

proc withoutDependencySearch(argv: openArray[string]): seq[string] =
  var i = 0
  while i < argv.len:
    if argv[i] == "-L" and i + 1 < argv.len and
        argv[i + 1].startsWith("dependency="):
      i += 2
      continue
    result.add argv[i]
    inc i

proc dependencySearch(argv: openArray[string]): seq[string] =
  for i, arg in argv:
    if arg == "-L" and i + 1 < argv.len and
        argv[i + 1].startsWith("dependency="):
      result.add argv[i + 1]["dependency=".len .. ^1]
  result.sort()

type
  Tools = object
    wrapper, launcher, cargo, rustc: string

  Oracle = object
    ## A real cargo build of a workspace through the logging wrapper.
    units: seq[OracleUnit]
    target, logger: string
    base: Table[string, string]
      ## the build's own environment, as a process started with it sees it

proc findTools(): Tools =
  let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
  result.wrapper = requireBinary(
    reproBinaryPath(repoRoot, "repro-rustc-wrapper"),
    "reprobuild.apps.repro-rustc-wrapper")
  result.launcher = requireBinary(
    reproBinaryPath(repoRoot, "repro-rustc-launcher"),
    "reprobuild.apps.repro-rustc-launcher")
  # The toolchain's cargo, never the cargo shim a dev shell puts first on
  # PATH: run through the shim, the oracle build would carry the shim's
  # `REPRO_CARGO_SHIM_ACTIVE` and a `CARGO` naming the link the shim ran,
  # which no planned unit carries (`rust.cargoExecutable`, the convention's
  # own resolution).
  result.cargo = cargoExecutable()
  result.rustc = findExe("rustc")
  doAssert result.cargo.len > 0 and result.rustc.len > 0,
    "cargo and rustc must be on PATH"

proc recordPlan(t: Tools; ws: string; reg: RegistrySetup;
                crates: openArray[CratePrefix];
                devEnv: seq[(string, string)]; work: string;
                cargoArgs: seq[string] = @[]; planDir = ".plan"): CargoPlan =
  ## Lock the workspace, then plan it as the edge does.
  recordCargoPlan(t.wrapper, t.cargo, t.rustc, ws, reg, crates, devEnv,
    work, cargoArgs, planDir)

proc oracleBuild(t: Tools; ws: string; reg: RegistrySetup;
                 devEnv: seq[(string, string)]; work: string;
                 cargoArgs: seq[string] = @[]): Oracle =
  result.target = work / "oracle-target"
  let logDir = work / "oracle-log"
  createDir(logDir)
  result.logger = work / "oracle-logger"
  writeOracleLogger(result.logger, logDir)
  let oracleEnv = devEnv & cargoHomeEnv(work / "oracle")
  let real = runClosed(@[t.cargo,
    "--config", "build.rustc=\"" & t.rustc & "\"",
    "--config", "build.rustc-wrapper=\"" & result.logger & "\"",
    # The record run's two other `--config` values, which cargo mixes
    # into its unit hashes.
    "--config", "build.rustc-workspace-wrapper=\"\"",
    "--config", "build.build-dir=\"" & result.target & "\""] & reg.sourceArgs &
    @["build", "--offline", "--locked", "-j", "1",
    "--target-dir", result.target] & cargoArgs, ws, oracleEnv)
  checkpoint real.output
  doAssert real.code == 0, "the real cargo build failed"
  result.units = readOracle(logDir)
  # The real build's own environment, as a process started with it
  # receives it (a process tracer around the test may add variables to
  # every child; the record run's own environment carries them too).
  let envProbe = runClosed([findExe("env", followSymlinks = false), "-0"], ws,
    oracleEnv)
  checkpoint envProbe.output[0 ..< min(envProbe.output.len, 300)]
  doAssert envProbe.code == 0
  for entry in envProbe.output.split('\0'):
    let eq = entry.find('=')
    if eq > 0: result.base[entry[0 ..< eq]] = entry[eq + 1 .. ^1]

proc matchUnits(plan: CargoPlan; oracle: Oracle): Table[string, OracleUnit] =
  ## Each plan unit's real invocation: the same crate and `-C
  ## extra-filename`, exactly one of each.
  for o in oracle.units:
    let crate = flag(o.argv, "--crate-name")
    let extra = codegen(o.argv, "extra-filename")
    var found = 0
    for u in plan.units:
      if u.crateName == crate and "-" & u.id.split('-')[^1] == extra:
        inc found
        result[u.id] = o
    checkpoint crate & extra
    check found == 1
  check result.len == plan.units.len

type Mapper = object
  ## Reprobuild's paths back to the real build's: each (from, to) pair
  ## replaced, longest first, then the plan's root tokens expanded.
  pairs: seq[(string, string)]
  roots: seq[RecordRoot]

proc mapBack(mp: Mapper; s: string): string =
  var t = s
  for (token, path) in mp.pairs: t = t.replace(token, path)
  expandRecorded(mp.roots, t)

proc mapper(plan: CargoPlan; oracle: Oracle; reg: RegistrySetup; ws: string;
            outRoot = "${out}"; storeRoot = "${store}"): Mapper =
  ## `outRoot` and `storeRoot` are the spellings the mapped text uses for
  ## the output and store roots: the plan's tokens, or an edge's paths.
  for u in plan.units:
    if u.cargoIncrementalDir.len > 0:
      result.pairs.add (outRoot & "/" & u.id & "/incremental",
        oracle.target / u.cargoIncrementalDir)
    result.pairs.add (outRoot & "/" & u.id, oracle.target / u.cargoOutDir)
  for r in plan.runs:
    result.pairs.add (outRoot & r.outDir["${out}".len .. ^1],
      oracle.target / r.cargoOutDir)
  # A registry crate's prefix, in the real build, is the test's own copy
  # of it in its vendor directory.
  for c in reg.crates:
    result.pairs.add (storeRoot & c.prefix[reg.store.len .. ^1],
      reg.testVendor / (c.name & "-" & c.version))
  result.pairs.sort(proc (a, b: (string, string)): int =
    cmp(b[0].len, a[0].len))
  result.roots = parseRecordRoots("project=" & ws &
    (if dirExists("/nix/store"): "\nnix=/nix/store" else: ""))

proc isDirectiveValue(args: openArray[string]; i: int): bool =
  ## The values the fixture's build scripts print: exactly
  ## `rustc-cfg=built_<pkg>` and `rustc-check-cfg=cfg(built_<pkg>)`.
  (args[i] == "--cfg" and i + 1 < args.len and
    args[i + 1].startsWith("built_")) or
  (args[i] == "--check-cfg" and i + 1 < args.len and
    args[i + 1].startsWith("cfg(built_"))

proc compareToOracle(argv: seq[string]; cwd: string;
                     env: seq[(string, string)]; closureDirs: seq[string];
                     fed: bool; o: OracleUnit; oracle: Oracle; mp: Mapper;
                     edge = false) =
  ## One unit's command line, working directory and environment (the
  ## plan's, or an edge's) against the real build's. `closureDirs` are the
  ## closure's directories as `argv` spells them. For a fed unit the slots
  ## are left out of the plan's side and the build scripts' printed values
  ## out of the real side. For an EDGE nothing is hidden on its side: the
  ## variables the dev shell's cargo wrapper and the logging shell set
  ## (`CargoWrapperVariables`) must be absent from it, and are left out of
  ## the real side only, because the edge drops them by design.
  if edge:
    for (name, _) in env:
      checkpoint "edge variable " & name
      check name notin CargoWrapperVariables
  check dependencySearch(argv) == closureDirs
  let planArgv = withoutDependencySearch(argv).filterIt(
    not it.startsWith("${slot:")).mapIt(mp.mapBack(it))
  var realArgv: seq[string]
  block:
    let raw = withoutDependencySearch(o.argv)
    var i = 0
    while i < raw.len:
      if fed and isDirectiveValue(raw, i):
        i += 2
        continue
      realArgv.add raw[i]
      inc i
  checkpoint "plan: " & planArgv.join(" ")
  checkpoint "real: " & realArgv.join(" ")
  check planArgv == realArgv
  check mp.mapBack(cwd) == o.cwd
  # The environment, as a difference from each run's own; the variables
  # cargo documents setting for a crate are kept even when equal.
  var planEnv = initTable[string, string]()
  for (name, value) in env:
    if name in PathListVariables:
      # Closure directories stay as they are; a slot entry has no value in
      # the real build (its scripts print no link-search path).
      var parts: seq[string]
      for entry in value.split(':'):
        if entry.startsWith("${slot:"): continue
        parts.add(if entry in closureDirs: entry else: mp.mapBack(entry))
      planEnv[name] = parts.join(":")
    else:
      planEnv[name] = mp.mapBack(value)
  let depsDirs = toHashSet([oracle.target / "debug" / "deps",
    oracle.target / "debug", oracle.target / "release" / "deps",
    oracle.target / "release"])
  var realEnv = initTable[string, string]()
  for name, value in o.env:
    if name in ShellVariables or name in CargoProcessVariables: continue
    if edge and name in CargoWrapperVariables: continue
    if oracle.base.getOrDefault(name, "\0") == value and
        not cargoSetsVariable(name, false):
      continue
    if name == "CARGO_MAKEFLAGS": continue
    if name == "RUSTC_WRAPPER" and value == oracle.logger: continue
    if fed and name.startsWith("BUILT_"): continue
    if name in PathListVariables:
      # cargo's one `deps` (or profile) directory is, in the plan, the
      # closure's directories: expand it here and compare exactly.
      var parts: seq[string]
      for entry in value.split(':'):
        if entry in depsDirs:
          for dir in closureDirs:
            if dir notin parts: parts.add dir
        else:
          parts.add entry
      realEnv[name] = parts.join(":")
    else:
      realEnv[name] = value
  for name in toSeq(planEnv.keys) & toSeq(realEnv.keys):
    if not edge and name in ShellVariables: continue
    let p = planEnv.getOrDefault(name, "<unset>")
    let r = realEnv.getOrDefault(name, "<unset>")
    checkpoint name & ": plan " & p & " | real " & r
    check p == r

proc realRemoved(o: OracleUnit; oracle: Oracle): seq[string] =
  for name in oracle.base.keys:
    if name notin o.env and name notin ShellVariables:
      result.add name
  result.sort()

proc envPairsOf(entries: openArray[string]): seq[(string, string)] =
  for e in entries:
    let eq = e.find('=')
    result.add (e[0 ..< eq], e[eq + 1 .. ^1])

suite "the plan of a record run":

  test "test_rqe_cg5_plan_completes_to_cargos_argv: every unfed unit's " &
      "argv, working directory and environment equal a real cargo build's":
    let t = findTools()
    let work = createTempDir("cg5-plan-argv-", "")
    defer: removeTestTree(work)   # the store's prefixes are read-only
    let ws = work / "ws"
    writePlanWorkspace(ws, smReal, registry = true)
    let reg = setupRegistry(work, smReal)
    let devEnv = @[("PATH", storeOnlyPath()),
      ("TMPDIR", getEnv("TMPDIR", work))]
    let plan = recordPlan(t, ws, reg, reg.crates, devEnv, work)
    let oracle = oracleBuild(t, ws, reg, devEnv, work)
    let mp = mapper(plan, oracle, reg, ws)

    # The same units as the real build.
    check plan.units.len == 15
    check oracle.units.len == plan.units.len
    let matched = matchUnits(plan, oracle)

    # Every unit's links are the real build's.
    for u in plan.units:
      if u.id notin matched: continue
      checkpoint u.id
      check externs(u.argv).mapIt(mp.mapBack(it)) == externs(matched[u.id].argv)
      if u.outDirRun.len > 0:
        var outDir = ""
        for (name, value) in u.env:
          if name == "OUT_DIR": outDir = mp.mapBack(value)
        check outDir == matched[u.id].env.getOrDefault("OUT_DIR")

    # The unfed units: complete as the plan holds them.
    var unfed: seq[string]
    for u in plan.units:
      if not u.isFed: unfed.add u.crateName
    unfed.sort()
    checkpoint "unfed: " & unfed.join(" ")
    check unfed == @["build_script_build", "build_script_build",
      "build_script_build", "build_script_build", "helper", "helper", "pm",
      "regleaf"]
    # Every unit, fed or not: everything but the slots must be equal.
    for u in plan.units:
      if u.id notin matched: continue
      let o = matched[u.id]
      checkpoint "unit " & u.id & (if u.isFed: " (fed)" else: "")
      var closureDirs: seq[string]
      for c in u.closure: closureDirs.add "${out}/" & c
      closureDirs.sort()
      compareToOracle(u.argv, u.cwd, u.env, closureDirs, u.isFed, o, oracle, mp)
      check u.envRemoved.filterIt(it notin ShellVariables) ==
        realRemoved(o, oracle)

    # The edges: this plan holds units they do not build yet, so it is
    # refused as a whole, naming each, and nothing is created.
    let outRoot = work / "edges-out"
    var refused: seq[(string, string)]
    try:
      discard planUnitEdges(plan, PlanUnitsConfig(governingLockIdentity: lockIdentityOutsideSolvedGraph(),
      projectRoot: ws,
        storeRoot: reg.store, outRoot: outRoot, registryCrates: reg.rows,
        toolchainEnv: @["PATH=" & storeOnlyPath()]))
      checkpoint "the plan was not refused"
      check false
    except PlanUnitsRefusal as err:
      checkpoint err.msg
      refused = err.refused
    var expected: seq[string]
    for r in plan.runs: expected.add r.id
    for u in plan.units:
      if u.buildScriptCompile or u.isFed:
        expected.add u.id
    expected.sort()
    check refused.mapIt(it[0]) == expected
    for (id, why) in refused:
      let u = plan.units.filterIt(it.id == id)
      if u.len == 1 and u[0].isFed and not u[0].buildScriptCompile:
        check "fed by a build script" in why
    for u in plan.units:
      if u.crateName in ["helper", "regleaf", "pm"]:
        check u.id notin refused.mapIt(it[0])
    check not dirExists(outRoot)

  test "test_rqe_cg5_plan_completes_to_cargos_argv: the edges built from " &
      "the plan of a workspace whose members declare features run cargo's " &
      "argv and link what cargo links":
    let t = findTools()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let work = createTempDir("cg5-plan-edges-", "")
    defer: removeTestTree(work)
    let ws = work / "ws"
    writeFeatureWorkspace(ws)
    let reg = setupRegistry(work, smReal)
    # Only the plain registry crate is in this workspace's lock.
    let crates = reg.crates.filterIt(it.name == "regleaf")
    let rows = reg.rows.filterIt(it.name == "regleaf")
    let devEnv = @[("PATH", storeOnlyPath()),
      ("TMPDIR", getEnv("TMPDIR", work))]
    # `--workspace`: the root is a package, so cargo would otherwise build
    # it and its dependencies only, and not `util`'s binary.
    let plan = recordPlan(t, ws, reg, crates, devEnv, work, @["--workspace"])
    let oracle = oracleBuild(t, ws, reg, devEnv, work, @["--workspace"])
    check plan.runs.len == 0
    var names: seq[string]
    for u in plan.units:
      names.add u.crateName
      check not u.isFed
    names.sort()
    check names == @["app", "feat", "regleaf", "util", "util"]
    check oracle.units.len == plan.units.len
    let matched = matchUnits(plan, oracle)

    let outRoot = work / "edges-out"
    # The toolchain's PATH differs from the record run's: a directory of
    # its own holding the linker driver, ahead of the store entries. It is
    # the only PATH an edge gets.
    let tcBin = work / "toolchain-bin"
    createDir(tcBin)
    let cc = findExe("cc")
    require cc.len > 0
    createSymlink(cc, tcBin / "cc")
    let toolchain = @["PATH=" & tcBin & ":" & storeOnlyPath()]
    check toolchain[0] != "PATH=" & storeOnlyPath()
    let edges = planUnitEdges(plan, PlanUnitsConfig(governingLockIdentity: lockIdentityOutsideSolvedGraph(),
      projectRoot: ws,
      storeRoot: reg.store, outRoot: outRoot, registryCrates: rows,
      toolchainEnv: toolchain))
    check edges.len == plan.units.len
    let mp = mapper(plan, oracle, reg, ws, outRoot = outRoot,
      storeRoot = reg.store)
    var ids = initHashSet[string]()
    for e in edges:
      ids.incl e.action.id
    for e in edges:
      let u = e.unit
      checkpoint "edge " & e.action.id
      check e.action.id == "cargo.rustc/" & u.package & "@" & u.version &
        "-" & u.id.split('-')[^1]
      # The edge runs cargo's command line, plus the remap for the registry
      # crate and nothing for a member.
      check e.action.argv == e.cargoArgv & e.argvDifference
      if e.registry:
        check u.package == "regleaf"
        check e.argvDifference.len == 1 and
          e.argvDifference[0].startsWith("--remap-path-prefix=" & reg.store &
            "/prefixes/regleaf/") and
          e.argvDifference[0].endsWith("=regleaf-0.1.0")
      else:
        check e.argvDifference.len == 0
      # Launched from its declared environment alone: cargo's variables and
      # the toolchain's. The toolchain's PATH is the only PATH (the one the
      # dev shell's cargo wrapper put in the unit's difference is dropped).
      check e.action.isolateHostEnvironment
      check e.action.env.sorted == (e.env & toolchain).sorted
      check e.action.env.filterIt(it.startsWith("PATH=")) == toolchain
      check e.depInfo notin e.action.outputs
      for d in e.action.deps: check d in ids
      var closureDirs: seq[string]
      for c in u.closure: closureDirs.add outRoot / c
      closureDirs.sort()
      compareToOracle(e.cargoArgv, e.action.cwd, envPairsOf(e.env),
        closureDirs, false, matched[u.id], oracle, mp, edge = true)

    # The record run's PATH does not reach an edge's key: planned again
    # with another PATH (the wrapper's PATH in each unit's difference moves
    # with it, the positive control), every edge keeps its weak fingerprint.
    let extraBin = ws / "extra-bin"
    createDir(extraBin)
    let devEnv2 = @[("PATH", storeOnlyPath() & ":" & extraBin),
      ("TMPDIR", getEnv("TMPDIR", work))]
    let plan2 = recordPlan(t, ws, reg, crates, devEnv2, work, @["--workspace"],
      planDir = ".plan2")
    proc unitPaths(p: CargoPlan): seq[string] =
      for u in p.units:
        for (name, value) in u.env:
          if name == "PATH": result.add u.id & " " & value
    checkpoint "plan PATHs: " & unitPaths(plan).join(" | ")
    check unitPaths(plan).len > 0
    check unitPaths(plan) != unitPaths(plan2)
    let edges2 = planUnitEdges(plan2, PlanUnitsConfig(governingLockIdentity: lockIdentityOutsideSolvedGraph(),
      projectRoot: ws,
      storeRoot: reg.store, outRoot: outRoot, registryCrates: rows,
      toolchainEnv: toolchain))
    check edges2.len == edges.len
    for e in edges:
      for e2 in edges2:
        if e2.action.id == e.action.id:
          checkpoint "fingerprint of " & e.action.id
          check e2.action.weakFingerprint == e.action.weakFingerprint

    # Through the real engine and monitor.
    let tools = prepareMonitorTools(repoRoot, work / "monitor",
      "cg5-plan-edges")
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
    var actions: seq[BuildAction]
    for e in edges: actions.add e.action
    let run = runBuild(graph(actions), config)
    check run.results.len == edges.len
    for r in run.results:
      checkpoint r.id & ": " & $r.status & " " & r.reason &
        (if r.stderr.len > 0: "\nstderr: " & r.stderr else: "")
      check r.status == asSucceeded
    for e in edges:
      for o in e.action.outputs:
        checkpoint o
        check fileExists(o) and getFileSize(o) > 0
        # The registry crate's outputs name no store path: the remap is in
        # its argv (the cache's embedded-path scan).
        if e.registry:
          let f = scanOutputForEmbeddedRoots(o, [EmbeddedRootNeedle(
            label: "store", path: absolutePath(reg.store))])
          checkpoint "scan: found=" & $f.found & " " & f.where
          check not f.found

    # The binaries the edges linked print what cargo's print: `feat`'s
    # features as cargo unified them across the build.
    for (crate, bin) in [("app", "app"), ("util", "util")]:
      var built = ""
      for e in edges:
        if e.unit.crateName == crate and "bin" in crateTypes(e.cargoArgv):
          for o in e.action.outputs:
            if extractFilename(o).startsWith(crate & "-"): built = o
      checkpoint crate & ": " & built
      require built.len > 0
      let ours = execProcess(built, options = {})
      let theirs = execProcess(oracle.target / "debug" / bin, options = {})
      checkpoint "edges: " & ours & "cargo: " & theirs
      check ours == theirs
      check "fast extra leaf5 0.1.0" in ours

  test "test_rqe_cg5_plan_completes_to_cargos_argv: the Rust convention's " &
      "Mode A edges for a crates.io workspace run cargo's argv and link " &
      "what cargo links":
    let t = findTools()
    let work = createTempDir("cg5-plan-convention-", "")
    defer: removeTestTree(work)
    let ws = work / "ws"
    writeRegistryWorkspace(ws)
    let reg = setupRegistry(work, smReal, withRegmid = true)
    lockWorkspace(ws, work, reg)
    # Built with `repro build`: the units edge creates the unit edges from
    # the plan while the build runs, and its fragment states them.
    let built = reproBuild(reproBuildEnv(work / "build", reg), ws)
    checkpoint built.describe
    require built.code == 0
    let defs = unitRecords(ws)
    checkpoint "actions: " & defs.mapIt(it.id).join(" ")
    check defs.len == 5
    let plan = readCargoPlan(ws / PlanFileRel)
    check plan.runs.len == 0
    check plan.units.len == defs.len
    let devEnv = @[("PATH", storeOnlyPath()),
      ("TMPDIR", getEnv("TMPDIR", work))]
    let oracle = oracleBuild(t, ws, reg, devEnv, work, @PlanCargoArgs)
    check oracle.units.len == plan.units.len
    let matched = matchUnits(plan, oracle)
    let outRoot = ws / UnitsOutRel
    let mp = mapper(plan, oracle, reg, ws, outRoot = outRoot,
      storeRoot = reg.store)
    for def in defs:
      checkpoint "edge " & def.id
      var unit: PlanUnit
      var found = false
      for u in plan.units:
        if planUnitEdgeId(u) == def.id:
          unit = u
          found = true
      require found
      check def.isolateHostEnvironment
      let argv = def.argv
      let registry = unit.cwd.startsWith("${store}/")
      var cargoArgv = argv
      if registry:
        # The one difference from cargo's command line: the remap that keeps
        # the store path out of the crate's outputs.
        check argv.len > 0 and argv[^1].startsWith("--remap-path-prefix=" &
          reg.store & "/prefixes/" & unit.package & "/") and
          argv[^1].endsWith("=" & unit.package & "-" & unit.version)
        cargoArgv = argv[0 ..< ^1]
      else:
        check not argv.anyIt(it.startsWith("--remap-path-prefix="))
      # The environment: cargo's variables, and the toolchain's PATH as the
      # only PATH.
      var cargoEnv: seq[(string, string)]
      var paths = 0
      for entry in def.env:
        let eq = entry.find('=')
        let (name, value) = (entry[0 ..< eq], entry[eq + 1 .. ^1])
        if name == "PATH": inc paths
        else: cargoEnv.add (name, value)
      check paths == 1
      var closureDirs: seq[string]
      for c in unit.closure: closureDirs.add outRoot / c
      closureDirs.sort()
      compareToOracle(cargoArgv, def.cwd, cargoEnv, closureDirs,
        false, matched[unit.id], oracle, mp, edge = true)

    for def in defs:
      checkpoint def.id
      check built.action(def.id){"status"}.getStr() == "asSucceeded"
    for crate in ["app", "util"]:
      var built = ""
      for def in defs:
        if "bin" in def.argv and
            ("cargo.rustc/" & crate & "@") in def.id:
          for o in def.outputs:
            if extractFilename(o).startsWith(crate & "-") and
                not o.endsWith(".rlib"):
              built = o
      checkpoint crate & ": " & built
      require built.len > 0
      let ours = execProcess(built, options = {})
      let theirs = execProcess(oracle.target / "release" / crate,
        options = {})
      checkpoint "edges: " & ours & "cargo: " & theirs
      check ours == theirs

  test "test_rqe_cg5_plan_completes_to_cargos_argv: build scripts become " &
      "compile and run edges, and the units they feed, completed from the " &
      "run edges' output, are cargo's":
    let t = findTools()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let work = createTempDir("cg5-plan-scripts-", "")
    defer: removeTestTree(work)
    let ws = work / "ws"
    writePlanWorkspace(ws, smDirectives, registry = true)
    let reg = setupRegistry(work, smDirectives)
    let devEnv = @[("PATH", storeOnlyPath()),
      ("TMPDIR", getEnv("TMPDIR", work))]
    let plan = recordPlan(t, ws, reg, reg.crates, devEnv, work)
    let oracle = oracleBuild(t, ws, reg, devEnv, work)
    let matched = matchUnits(plan, oracle)
    let outRoot = work / "edges-out"
    let tcBin = work / "toolchain-bin"
    createDir(tcBin)
    let cc = findExe("cc")
    let cxx = findExe("c++")
    let ar = findExe("ar")
    require cc.len > 0 and cxx.len > 0 and ar.len > 0
    createSymlink(cc, tcBin / "cc")
    let toolchain = @["PATH=" & tcBin & ":" & storeOnlyPath()]
    let cfg = BuildScriptEdgesConfig(
      units: PlanUnitsConfig(governingLockIdentity:
        lockIdentityOutsideSolvedGraph(), projectRoot: ws, storeRoot: reg.store,
        outRoot: outRoot, registryCrates: reg.rows, toolchainEnv: toolchain,
        launcher: t.launcher),
      devEnv: devEnv.mapIt(it[0] & "=" & it[1]), rustc: t.rustc,
      cToolchain: CToolchain(cc: cc, cxx: cxx, ar: ar, binDir: tcBin),
      interpreter: t.wrapper)

    # sysdep's links metadata goes, by cargo's answer, to the run of mid, its
    # immediate dependent, and not to app's, a transitive one.
    var midRun, sysRun, appRun: PlanRun
    for r in plan.runs:
      if r.package == "mid": midRun = r
      if r.package == "sysdep": sysRun = r
      if r.package == "app": appRun = r
    require midRun.id.len > 0 and sysRun.id.len > 0 and appRun.id.len > 0
    check midRun.providers.len == 1 and
      midRun.providers[0].links == "SYSDEP" and
      midRun.providers[0].provider == sysRun.provider
    for r in plan.runs:
      if r.id != midRun.id:
        checkpoint "no provider: " & r.id
        check r.providers.len == 0
    # The plan as a whole: refused for mid's run only, which is fed by bdep's
    # run (its link-search paths on its dynamic-library path); the links
    # metadata it receives is no reason. Its compile, fed by bdep's run too,
    # is built through the launcher.
    try:
      discard buildScriptEdges(plan, cfg)
      checkpoint "the plan was not refused"
      check false
    except BuildScriptRefusal as err:
      checkpoint err.msg
      check err.refused.mapIt(it[0]) == @[midRun.id]
      check err.refused.anyIt("dynamic-library path" in it[1])
      check not err.refused.anyIt("DEP_" in it[1])
    check not dirExists(outRoot)

    # Every other build script: a compile and a run edge.
    var edges: seq[BuildScriptEdge]
    for r in plan.runs:
      if r.id != midRun.id: edges.add buildScriptEdgesOf(plan, r.id, cfg)
    var packages: seq[string]
    for e in edges: packages.add e.run.package
    check packages.sorted == @["app", "bdep", "regbs", "sysdep"]
    let mp = mapper(plan, oracle, reg, ws, outRoot = outRoot,
      storeRoot = reg.store)
    for e in edges:
      # None of these runs receives links metadata: app's is a transitive
      # dependent of sysdep, and none of the others depends on it.
      check "--dep" notin e.runAction.argv
      check e.runAction.deps == @[e.compile.id]
      let u = e.compileUnit
      checkpoint "compile edge " & e.compile.id
      check not e.compileLaunched
      check e.compile.argv == e.compileCargoArgv & e.compileArgvDifference
      if e.registry:
        check u.package == "regbs"
        check e.compileArgvDifference.len == 1 and
          e.compileArgvDifference[0].startsWith("--remap-path-prefix=" &
            reg.store & "/prefixes/regbs/") and
          e.compileArgvDifference[0].endsWith("=regbs-0.1.0")
      else:
        check e.compileArgvDifference.len == 0
      check e.compile.isolateHostEnvironment
      check e.compile.env.sorted == (e.compileEnv & toolchain).sorted
      var closureDirs: seq[string]
      for c in u.closure: closureDirs.add outRoot / c
      closureDirs.sort()
      compareToOracle(e.compileCargoArgv, e.compile.cwd,
        envPairsOf(e.compileEnv), closureDirs, false, matched[u.id], oracle,
        mp, edge = true)

    # Through the real engine and monitor.
    let tools = prepareMonitorTools(repoRoot, work / "monitor",
      "cg5-plan-scripts")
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
    var actions: seq[BuildAction]
    for e in edges: actions.add [e.compile, e.runAction]
    let run = runBuild(graph(actions), config)
    check run.results.len == actions.len
    for r in run.results:
      checkpoint r.id & ": " & $r.status & " " & r.reason &
        (if r.stderr.len > 0: "\nstderr: " & r.stderr else: "")
      check r.status == asSucceeded

    # The fed units every feeding run of which is an edge here: their edges,
    # built through the launcher, after the run edges.
    var byRun = initTable[string, int]()
    for i, e in edges: byRun[e.run.id] = i
    var fedIds: seq[string]
    for u in plan.units:
      if not u.isFed or u.buildScriptCompile: continue
      var feeders = u.fedBy
      if u.outDirRun.len > 0: feeders.add u.outDirRun
      for s in u.envSlots: feeders.add s.run
      if feeders.allIt(it in byRun): fedIds.add u.id
    let fed = planUnitEdgesOf(plan, fedIds, cfg.units)
    var fedCrates: seq[string]
    var fedActions: seq[BuildAction]
    for e in fed:
      fedCrates.add e.unit.crateName
      fedActions.add e.action
    check fedCrates.sorted == @["bdep", "regbs", "sysdep"]
    for e in fed:
      checkpoint "fed edge " & e.action.id
      let r = edges[byRun[e.unit.outDirRun]]
      check e.launched
      check e.action.argv[0] == t.launcher
      check t.launcher in e.action.inputs
      check r.outDir in e.action.inputs
      check e.launchRecord in e.action.outputs
      check r.runAction.id in e.action.deps
      # The keyed argv is the launcher's around rustc's, slots in place; the
      # unit's `OUT_DIR` remap is the last of the argv difference.
      check e.action.argv[^e.rustcArgv.len .. ^1] == e.rustcArgv
      check e.rustcArgv == e.cargoArgv & e.argvDifference
      check e.cargoArgv.anyIt(isSlotToken(it))
      check e.argvDifference[^1] == "--remap-path-prefix=" & r.outDir & "=" &
        e.unit.package & "-" & e.unit.version & "/out"
      check e.argvDifference.len == (if e.registry: 2 else: 1)
      check (r.directivesDir / directiveFileName("rustc-cfg")) in
        e.action.inputs
      # A fed unit's edge is a created action: the action the engine creates
      # from its `create-action` record is the edge, key included.
      let created = createdAction(parseCreatedActionSpec(
        createActionRecord(e.spec)), cfg.units.governingLockIdentity)
      check created.id == e.action.id
      check created.weakFingerprint == e.action.weakFingerprint
      check created.argv == e.action.argv and created.env == e.action.env
      check created.inputs == e.action.inputs and
        created.outputs == e.action.outputs and created.deps == e.action.deps
    # The units they consume (`regbs` links `regleaf`), unfed, built beside
    # them.
    var closureIds: seq[string]
    for e in fed:
      for c in e.unit.closure:
        if c notin fedIds and c notin closureIds: closureIds.add c
    var closureActions: seq[BuildAction]
    for e in planUnitEdgesOf(plan, closureIds, cfg.units):
      check not e.launched
      closureActions.add e.action
    let fedRun = runBuild(graph(actions & closureActions & fedActions),
      config)
    for r in fedRun.results:
      checkpoint r.id & ": " & $r.status & " " & r.reason &
        (if r.stderr.len > 0: "\nstderr: " & r.stderr else: "")
      check r.status in {asSucceeded, asCacheHit}

    # Each fed unit's EXECUTED command line, from its launch record, mapped
    # back, is cargo's, with nothing hidden: every value its build scripts
    # printed included, in cargo's order. The one difference is the argv
    # difference the edge declares (the remaps), which ends the command.
    let planRootsHere = planRoots(cfg.units)
    proc expandPlan(text: string): string = expandRecorded(planRootsHere, text)
    for e in fed:
      checkpoint "completed unit " & e.unit.id
      let rec = readLaunchRecord(e.launchRecord)
      let executed = rec.argv.mapIt(expandPlan(it))
      require executed.len > e.argvDifference.len
      check executed[^e.argvDifference.len .. ^1] == e.argvDifference
      let argv = executed[0 ..< executed.len - e.argvDifference.len]
      check SlotTokenPrefix notin argv.join(" ")
      var env: seq[(string, string)]
      var set = initTable[string, string]()
      for entry in rec.env:
        let eq = entry.find('=')
        set[entry[0 ..< eq]] = expandPlan(entry[eq + 1 .. ^1])
      for (name, value) in envPairsOf(e.env):
        if name notin set: env.add (name, value)
      for name, value in set: env.add (name, value)
      env.sort(proc (a, b: (string, string)): int = cmp(a[0], b[0]))
      # The values the scripts printed are all there.
      check "--cfg" in argv and ("again_" & e.unit.package) in argv
      check set.getOrDefault("DOLLAR_" & e.unit.package.toUpperAscii) == "a$b"
      var closureDirs: seq[string]
      for c in e.unit.closure: closureDirs.add outRoot / c
      closureDirs.sort()
      # `compareToOracle` maps its text back through the plan's tokens, so the
      # executed (physical) values go to it with a literal `$` escaped.
      proc esc(s: string): string = s.replace("$", "$$")
      compareToOracle(argv.mapIt(esc(it)), e.action.cwd,
        env.mapIt((it[0], esc(it[1]))), closureDirs, false,
        matched[e.unit.id], oracle, mp, edge = true)
      # The record names no physical path of the checkout or output root.
      let bytes = readFile(e.launchRecord)
      check ws notin bytes
      check outRoot notin bytes
