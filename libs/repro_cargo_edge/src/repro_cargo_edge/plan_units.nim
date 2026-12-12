## Build-graph edges for the library and binary units of cargo's plan.
##
## The record-only graph-production edge (`plan_edge`, `plan_run`) writes the
## PLAN: every unit cargo would compile, with the command line, working
## directory and environment cargo gave it (`cargo_plan`). This module turns
## the plan's units into rustc edges, one per unit, so that in a workspace
## these edges cover EVERY library and binary unit comes from the plan:
## workspace members as well as registry crates. A member's features and
## cfgs are the result of cargo's feature unification across the whole
## build, so they are read from what cargo passed, never derived from the
## manifests or from `cargo metadata`.
##
## WHAT AN EDGE RUNS. The unit's argv exactly as cargo wrote it, with the
## plan's root tokens expanded on this host (`${project}`, the workspace root;
## `${store}`, the store root; `${nix}`, the Nix store; `${out}`, the output
## root the caller gives), in the working directory cargo used. The one
## difference from cargo's command line is the registry crate's remap
## (`crate_compile.registryCrateUnitEdge`); a member's edge runs cargo's
## command line unchanged. The plan already gives every unit its own output
## directory (`${out}/<package>-<version>-<hash>`, cargo's own hash) and puts
## each unit of its closure on the search path as `-L dependency=`.
##
## THE ENVIRONMENT. An edge is launched from its declared environment alone
## (`isolateHostEnvironment`): the variables cargo set for the unit (the
## plan's difference from the record run's own environment, which keeps
## every variable cargo documents setting for a crate) and the TOOLCHAIN
## variables the caller names (`PlanUnitsConfig.toolchainEnv`, such as the
## `PATH` that finds the linker a binary is linked with). The project's
## development environment is not given to a compile: a registry crate's key
## must not move with a project's shell. The variables the dev shell's cargo
## wrapper changes for itself (`CargoWrapperVariables`: `PATH`, `SHLVL`,
## `PWD`, `OLDPWD`, `_`), which cargo does not set for a compile, are dropped
## from the difference, so the toolchain's `PATH` is an edge's only `PATH`.
## A toolchain variable that cargo also set for the unit, or removed from
## it, is refused: the edge would no longer get what cargo gave the unit.
##
## INCREMENTAL STATE. Cargo passes `-C incremental=<dir>` for a workspace
## member in a profile with incremental compilation. The argv keeps it (it
## is cargo's), and the directory is a SCRATCH directory of the edge: emptied
## before every run and never evidence, so a run never reads the state an
## earlier run left and its outputs depend on its declared inputs alone.
##
## OUTPUTS AND ORDERING. The declared outputs are the files the unit's
## `--emit` writes, except the dep-info file, which rustc still writes and
## which is not an output (as for the registry-crate edge: its paths are
## physical, and the monitor's evidence replaces it). An edge `deps` on the
## edges of the units it consumes (`PlanUnit.consumes`) and declares, to
## order it, the files its `--extern` flags name and, for each other unit
## of its closure, the file a compile of its kind reads (a binary links the
## rlibs; a library reads the rmetas). Its key comes from what the monitor
## records it reading, checked by content (`crate_compile.rustcUnitAction`).
##
## FED UNITS. A unit that takes part of its command line or environment from
## a build script's output (`cargo_plan.isFed`: a slot, or a run's
## `OUT_DIR`) is built when the caller names the launcher
## (`PlanUnitsConfig.launcher`, the `repro-rustc-launcher` executable). Its
## edge's process is the launcher, around the unit's rustc command line with
## its slots in place, which the launcher fills from the feeding runs'
## interpreted files when the edge runs (`launcher`). The edge declares as
## inputs the launcher, the `OUT_DIR` of the run whose `OUT_DIR` it receives,
## and every interpreted file a slot of it names; it depends on each feeding
## run's edge (`cargo.build-script-run/...`); and it declares the launch
## record (`launcher.LaunchRecordFileName` in its output directory), which
## holds the argv the launcher executed and the unit's `env-dep` names, as an
## output. The edge's own argv is the KEYED argv (`PlanUnitEdge.action`), the
## record's the EXECUTED one. A unit that receives an `OUT_DIR` passes
## `--remap-path-prefix=<OUT_DIR>=<package>-<version>/out` after cargo's
## arguments, as part of its argv difference (beside a registry crate's
## source remap), because code that `include!`s from `OUT_DIR` makes rustc
## record that path in its outputs. With a launcher the build-script compiles
## and runs are not built here: they are `build_script_edges`', which
## `build_script_edges.cargoPlanEdges` builds beside these.
##
## HOST UNITS. A proc-macro (`--crate-type proc-macro`) and a build script,
## with their dependencies, are compiled for the host, and they are exactly
## the units cargo recorded as host units: under a foreign `--target` cargo
## passes `--target` to target units only, and whether `RUSTFLAGS` reach a
## host unit follows cargo's own configuration (`target-applies-to-host`).
## Neither rule is reimplemented here; a unit's edge runs the command line
## cargo gave it. A crate used both by a host unit and by a target unit is
## two units of the plan, under two of cargo's hashes, so two edges, each
## keyed by its own flags. A proc-macro's edge writes the dynamic library
## its dependents' rustc loads through `--extern` (a declared output, named
## by the `--extern` that orders each dependent), linked against the host
## standard library of the rustc that compiles it. The macro's code then
## runs inside each dependent's monitored, network-denied edge, so what it
## reads is keyed like any other read of that edge.
##
## ONE WORKSPACE, ONE BUILDER. A workspace is built either wholly by these
## edges or wholly by cargo, never a mix. So `planUnitEdges` returns an edge
## for every unit of the plan or raises `PlanUnitsRefusal`, which names every
## unit it cannot build and why, and creates no edge and no directory (every
## check, the registry crates' too, is made before anything is written). Refused today, each
## until the change that builds it:
##
## - without a launcher: a build script's compile, each build-script run,
##   and every FED unit;
## - a fed unit that writes no dep-info file (its `env-dep` names could not
##   be recorded), or that carries a slot where the launcher does not fill
##   one;
## - a crate type other than `lib`, `rlib`, `bin` and `proc-macro`, and a
##   `proc-macro` given with any other crate type;
## - a test target (`--test`);
## - a unit that writes split debug information (`-C split-debuginfo`
##   other than `off`, explicitly or as rustc's default for an Apple or a
##   Windows MSVC target with debug information on), whose side files
##   (`.dwo`, `.dwp`, `.dSYM`, `.pdb`) are not declared outputs yet;
## - a unit other than a proc-macro passing `-C prefer-dynamic` (cargo
##   passes it to every proc-macro, which links the host standard library
##   dynamically);
## - a unit given a toolchain variable that cargo set or removed for it;
## - a registry crate the caller gives no lock row for, or one
##   `registryCrateUnitEdge` refuses (not fetched, a manifest that needs a
##   build script and a unit its run does not feed, `links`, a unit that
##   does not compile the crate from its prefix, or as the crate type its
##   manifest declares).

import std/[algorithm, os, sequtils, sets, strutils, tables]

import repro_build_engine
import repro_lock/identity
import repro_cargo_fetch/[crate_compile, crate_rows]

import ./[cargo_plan, directive_record, launcher, record_mode]

const
  MemberUnitStatsId* = "rust.rustc-member"
    ## The statistics id of a workspace member's unit edge.
  BuildableCrateTypes = ["lib", "rlib", "bin", "proc-macro"]
  CargoWrapperVariables* = ["PATH", "SHLVL", "PWD", "OLDPWD", "_"]
    ## Variables a unit's recorded difference can carry that cargo does not
    ## set for a compile on Linux and macOS: the dev shell's `cargo` is a
    ## shell script around the real one, which changes them for itself, and
    ## every process cargo starts inherits the change. They are not given
    ## to an edge, so a dev-shell bump does not change a unit's key, and the
    ## toolchain's `PATH` (`PlanUnitsConfig.toolchainEnv`) picks the linker.
    ## (Cargo extends `PATH` on Windows as its dynamic-library path; the
    ## record mode is refused there.)

type
  PlanUnitsRefusal* = object of CatchableError
    ## The plan holds units these edges do not build, so the workspace is
    ## built by cargo as a whole.
    refused*: seq[(string, string)]
      ## (plan id of the unit or run, why), sorted by id

  TargetSysroot* = object
    ## The rustc a target unit runs under a foreign `--target`: the merged
    ## prefix of the host toolchain and the target's `rust-std` component
    ## (`repro_dsl_stdlib/adapters/rust_target_sysroot`), and the edge that
    ## merges it. The default (no triple) leaves every unit with the rustc
    ## cargo recorded.
    triple*: string      ## the target triple the sysroot is for
    rustc*: string       ## absolute: the merged prefix's `bin/rustc`
    mergeEdge*: string   ## the id of the edge that writes the prefix

  PlanUnitsConfig* = object
    projectRoot*: string
      ## The workspace root, absolute: `${project}` in the plan.
    storeRoot*: string
      ## The store root, absolute: `${store}` in the plan ("" = none).
    outRoot*: string
      ## The root of the units' output directories, absolute: `${out}`.
    registryCrates*: seq[CrateRow]
      ## The lock rows of the crates.io crates the plan's registry units
      ## compile (name, version and checksum, as the fetch wave read them).
    toolchainEnv*: seq[string]
      ## `NAME=value` variables every edge is given besides cargo's, for the
      ## toolchain itself (the `PATH` that finds the linker).
    deferOutputDirs*: bool
      ## Leave the units' output directories to the engine, which creates an
      ## action's output parents before it runs (`ensureOutputParents`):
      ## the units edge writes the edges' records and must create nothing
      ## else. False (the default) creates them here.
    targetSysroot*: TargetSysroot
      ## The target sysroot of a foreign `--target` (see `TargetSysroot`).
      ## A unit cargo compiled for that triple runs its rustc and depends on
      ## its merge edge; a unit compiled for another triple is refused; a
      ## host unit (no `--target`) is unchanged.
    launcher*: string
      ## Absolute: the launcher (`launcher`, `repro-rustc-launcher`) that
      ## runs a fed unit's rustc, a declared input of each fed unit's edge.
      ## "" (the default) refuses every fed unit, and every build-script
      ## run and compile, as before build scripts were built as edges.
    governingLockIdentity*: LockIdentity
      ## The lock identity the edges are built under. When they are created
      ## from the units edge's fragment, the engine gives each the identity
      ## of the fragment's producer (Named-Lock-Files §4.1), so a caller that
      ## wants the keys the engine will compute passes that one. Required:
      ## an empty identity is refused, never defaulted (§7.2).

  PlanUnitEdge* = object
    ## One unit's edge and what a caller or test needs to see of it.
    unit*: PlanUnit
    registry*: bool
      ## a crates.io crate compiled from its store prefix
    cargoArgv*: seq[string]
      ## cargo's command line for the unit, expanded on this host
    argvDifference*: seq[string]
      ## what the edge's rustc command adds to `cargoArgv`: the remap of a
      ## registry crate, and for a unit that receives a run's `OUT_DIR` the
      ## remap of that `OUT_DIR`; nothing for an unfed member
    rustcArgv*: seq[string]
      ## the rustc command the edge runs: `cargoArgv & argvDifference`; for
      ## a fed unit with its slots, which the launcher fills
    launched*: bool
      ## a fed unit: the edge's process is the launcher, and its keyed argv
      ## (`action.argv`) is the launcher's, around `rustcArgv`
    launchRecord*: string
      ## a fed unit: the launch record, a declared output holding the argv
      ## the launcher executed and the unit's env-dep names ("" otherwise)
    feeders*: seq[LaunchFeeder]
      ## a fed unit: the runs it reads, with their directories
    env*: seq[string]
      ## the variables cargo set for the unit, expanded (`NAME=value`); a
      ## path list keeps its slot entries
    outDir*: string
    depInfo*: string
      ## the dep-info file rustc writes, not an output ("" when not emitted)
    spec*: CreatedActionSpec
      ## the edge as the `create-action` record of it states it
      ## (`repro_build_engine.createActionRecord`)
    action*: BuildAction
      ## `createdAction(spec, cfg.governingLockIdentity)`: the action the
      ## engine creates from that record, key included

proc planUnitEdgeId*(u: PlanUnit): string =
  ## `cargo.rustc/<package>@<version>-<hash>`, cargo's own hash: the id a
  ## registry crate's edge has had since it was built from the store.
  RegistryCrateEdgePrefix & u.package & "@" & u.version & "-" &
    u.id[u.id.rfind('-') + 1 .. ^1]

proc crateTypes*(argv: openArray[string]): seq[string] =
  ## The `--crate-type` values of a rustc command line, in order.
  var i = 0
  while i < argv.len:
    var value = ""
    if argv[i] == "--crate-type" and i + 1 < argv.len:
      value = argv[i + 1]
      inc i
    elif argv[i].startsWith("--crate-type="):
      value = argv[i]["--crate-type=".len .. ^1]
    for t in value.split(','):
      if t.len > 0: result.add t
    inc i

proc codegenOption*(argv: openArray[string]; key: string):
    tuple[found: bool, value: string] =
  ## The last `-C <key>[=<value>]` of a rustc command line (rustc takes the
  ## last), with "" for a key given without a value.
  var i = 0
  while i < argv.len:
    var opt = ""
    if argv[i] in ["-C", "--codegen"] and i + 1 < argv.len:
      opt = argv[i + 1]
      inc i
    elif argv[i].startsWith("-C") and argv[i].len > 2:
      opt = argv[i][2 .. ^1]
    elif argv[i].startsWith("--codegen="):
      opt = argv[i]["--codegen=".len .. ^1]
    if opt == key:
      result = (true, "")
    elif opt.startsWith(key & "="):
      result = (true, opt[key.len + 1 .. ^1])
    inc i

proc unitTarget*(argv: openArray[string]): string =
  ## The `--target` a rustc command line names, "" for none (a host unit,
  ## or a build with no foreign target).
  for i, a in argv:
    if a == "--target" and i + 1 < argv.len: result = argv[i + 1]
    elif a.startsWith("--target="): result = a["--target=".len .. ^1]

proc effectiveSplitDebuginfo*(argv: openArray[string]): string =
  ## The `-C split-debuginfo` a rustc command line compiles with: the value
  ## it passes, or, when it passes none, rustc's default for the target
  ## (`off` on Linux; `packed` for an Apple or a Windows MSVC target, where
  ## rustc writes a `.dSYM` or a `.pdb` beside a linked output) when it
  ## asks for debug information at all; `off` when it asks for none.
  ## https://doc.rust-lang.org/rustc/codegen-options/index.html#split-debuginfo
  let explicit = codegenOption(argv, "split-debuginfo")
  if explicit.found: return explicit.value
  let debug = codegenOption(argv, "debuginfo")
  var wantsDebug = debug.found and debug.value notin ["0", "none"]
  if "-g" in argv: wantsDebug = true
  if not wantsDebug: return "off"
  var target = ""
  for i, a in argv:
    if a == "--target" and i + 1 < argv.len: target = argv[i + 1]
    elif a.startsWith("--target="): target = a["--target=".len .. ^1]
  if target.len == 0:
    target = (when defined(macosx): "apple"
              elif defined(windows): "windows-msvc"
              else: "")
  if "apple" in target or "windows-msvc" in target: "packed" else: "off"

proc staticRefusal(u: PlanUnit; launched: bool): string =
  ## Why the plan alone says this unit is not built as an edge, or "".
  ## ``launched``: a launcher is given, so a fed unit is built through it.
  if u.buildScriptCompile and not launched:
    return "is the compile of a build script, and build scripts are not " &
      "built as edges yet"
  if u.isFed and not launched:
    var feeders = u.fedBy
    if u.outDirRun.len > 0 and u.outDirRun notin feeders:
      feeders.add u.outDirRun
    for s in u.envSlots:
      if s.run notin feeders: feeders.add s.run
    feeders.sort()
    return "takes part of its command line or environment from the output " &
      "of the build-script run " & feeders.join(", ") & ", and units fed " &
      "by a build script are built as edges only through a launcher, which " &
      "was not given"
  if "--test" in u.argv:
    return "is a test target, and test targets are not built from the plan " &
      "yet"
  let types = crateTypes(u.argv)
  if types.len == 0:
    return "names no crate type"
  if "proc-macro" in types and types.len > 1:
    return "compiles a proc-macro together with crate types " &
      types.filterIt(it != "proc-macro").join(", ") & ", which rustc does " &
      "not build in one compile"
  for t in types:
    if t notin BuildableCrateTypes:
      return "has crate type " & t & ", and only " &
        BuildableCrateTypes.join(", ") & " units are built from the plan"
  let split = effectiveSplitDebuginfo(u.argv)
  if split != "off":
    return "writes split debug information (-C split-debuginfo=" & split &
      "), whose side files are not declared outputs yet"
  # Cargo passes `-C prefer-dynamic` to every proc-macro: the macro links
  # the host standard library dynamically, from the sysroot of the rustc
  # that compiles it, and runs inside a dependent's rustc, which has that
  # library loaded already. Any other unit passing it is refused.
  let dynamic = codegenOption(u.argv, "prefer-dynamic")
  if dynamic.found and dynamic.value notin ["no", "n", "off", "false"] and
      types != @["proc-macro"]:
    return "passes -C prefer-dynamic, which links the standard library " &
      "dynamically from the toolchain, and is not built from the plan"
  ""

proc refusalMessage(refused: seq[(string, string)]): string =
  result = "the cargo plan holds units these edges do not build, so the " &
    "workspace is built by cargo as a whole:"
  for (id, why) in refused:
    result.add "\n  " & id & " " & why

proc raiseRefusal(refused: var seq[(string, string)]) {.noreturn.} =
  refused.sort(proc (a, b: (string, string)): int = cmp(a[0], b[0]))
  var e = newException(PlanUnitsRefusal, refusalMessage(refused))
  e.refused = refused
  raise e

proc planRoots*(cfg: PlanUnitsConfig): seq[RecordRoot] =
  ## The logical roots a plan names, on this host, from ``cfg``.
  var text = "project=" & cfg.projectRoot & "\n" & OutRootLabel & "=" &
    cfg.outRoot
  if cfg.storeRoot.len > 0: text.add "\nstore=" & cfg.storeRoot
  # Declared wherever the record run declares it (`plan_run`, POSIX only),
  # without looking: a plan recorded naming `${nix}` expands on every such
  # host, and the edges these roots reach have the same `--root` argv on
  # each.
  when defined(posix): text.add "\nnix=" & NixStoreRootPath
  parseRecordRoots(text)

proc expand(roots: openArray[RecordRoot]; text, where: string): string =
  try:
    expandRecorded(roots, text)
  except RecordModeError as err:
    raise newException(CargoPlanError, where & ": " & err.msg)

proc externPaths*(argv: openArray[string]): seq[string] =
  ## The files a command line's `--extern name=path` flags name.
  var i = 0
  while i < argv.len:
    var value = ""
    if argv[i] == "--extern" and i + 1 < argv.len:
      value = argv[i + 1]
      inc i
    elif argv[i].startsWith("--extern="):
      value = argv[i]["--extern=".len .. ^1]
    let eq = value.find('=')
    if eq > 0: result.add value[eq + 1 .. ^1]
    inc i

const
  BuildScriptRunEdgePrefix* = "cargo.build-script-run/"
  RunOutDirName* = "out"
    ## A run's `OUT_DIR` in its directory under the output root (the plan's
    ## `${out}/<run>/out`).
  RunDirectivesDir* = "directives"
    ## The directory of a run's interpreted files, beside its `OUT_DIR`.

proc buildScriptRunEdgeId*(r: PlanRun): string =
  ## `cargo.build-script-run/<package>@<version>-<hash>`, the hash of the
  ## directory cargo made for the run.
  BuildScriptRunEdgePrefix & r.package & "@" & r.version & "-" &
    r.id[r.id.rfind('-') + 1 .. ^1]

proc expandKeepingSlots*(roots: openArray[RecordRoot];
                         text, where: string): string =
  ## ``text`` with the plan's root tokens expanded and its slots kept as
  ## they are: an argument that is one slot, or the slot entries of a path
  ## list, which the launcher fills when the edge runs.
  if isSlotToken(text): return text
  if SlotTokenPrefix notin text: return expand(roots, text, where)
  var parts: seq[string]
  for entry in splitPathList(text):
    parts.add(if isSlotToken(entry): entry else: expand(roots, entry, where))
  parts.join(":")

type
  FedLaunch* = object
    ## What a unit fed by build-script runs adds to its edge: the runs it
    ## reads, their files it declares and the launcher that reads them.
    feeders*: seq[LaunchFeeder]  ## sorted by run id
    envSlots*: seq[string]       ## runs whose `rustc-env` values it gets
    deps*: seq[string]           ## the run edges' ids
    inputs*: seq[string]
      ## the launcher, the run's `OUT_DIR` the unit receives, and every
      ## interpreted file a slot names
    outDirRemap*: string
      ## `--remap-path-prefix=<OUT_DIR>=<package>-<version>/out` for the
      ## `OUT_DIR` the unit receives, "" when it receives none
    record*: string              ## the launch record, a declared output

proc fedLaunchOf*(u: PlanUnit; argv: openArray[string];
                  env: openArray[string]; outRoot, unitOutDir: string;
                  launcher: string; runs: Table[string, PlanRun]):
    tuple[launch: FedLaunch, why: string] =
  ## The launch of the fed unit ``u`` (``argv`` and ``env`` its expanded
  ## command line and `NAME=value` variables, slots kept), or why it is not
  ## built: a slot of a kind the launcher does not fill where it stands, or
  ## a run the plan does not hold.
  var runIds: seq[string]
  var kinds: seq[(string, string)]   # (run, kind) of every record read
  proc need(run, kind: string) =
    if run notin runIds: runIds.add run
    if (run, kind) notin kinds: kinds.add (run, kind)
  for a in argv:
    if not isSlotToken(a): continue
    let slot = parseSlotToken(a)
    if slot.kind notin SlotDirectiveKinds or slot.kind == "rustc-env":
      return (FedLaunch(), "carries a " & slot.kind & " slot in its " &
        "command line, which the launcher does not fill")
    need(slot.run, slot.kind)
  for entry in env:
    let value = entry[entry.find('=') + 1 .. ^1]
    if SlotTokenPrefix notin value: continue
    for part in splitPathList(value):
      if not isSlotToken(part): continue
      let slot = parseSlotToken(part)
      if slot.kind notin LinkSearchSlotKinds:
        return (FedLaunch(), "carries a " & slot.kind & " slot in the " &
          "variable " & entry[0 ..< entry.find('=')] & ", which the " &
          "launcher does not fill")
      need(slot.run, slot.kind)
  for s in u.envSlots:
    need(s.run, "rustc-env")
    if s.run notin result.launch.envSlots: result.launch.envSlots.add s.run
  if u.outDirRun.len > 0 and u.outDirRun notin runIds:
    runIds.add u.outDirRun
  runIds.sort()
  result.launch.inputs.add launcher
  for id in runIds:
    if id notin runs:
      return (FedLaunch(), "is fed by the run " & id & ", which the plan " &
        "does not hold")
    let dir = outRoot / id
    result.launch.feeders.add LaunchFeeder(run: id,
      directives: dir / RunDirectivesDir, outDir: dir / RunOutDirName)
    result.launch.deps.add buildScriptRunEdgeId(runs[id])
  if u.outDirRun.len > 0:
    let outDir = outRoot / u.outDirRun / RunOutDirName
    result.launch.inputs.add outDir
    result.launch.outDirRemap = "--remap-path-prefix=" & outDir & "=" &
      u.package & "-" & u.version & "/" & RunOutDirName
  for (run, kind) in kinds:
    result.launch.inputs.add outRoot / run / RunDirectivesDir /
      directiveFileName(kind)
  result.launch.record = unitOutDir / LaunchRecordFileName

type
  Prepared = object
    ## One unit's edge, computed in the checking pass, before anything is
    ## written.
    unit: PlanUnit
    registry: bool
    row: CrateRow
    argv, env, launchEnv, outputs, declared, inputs, deps, scratch: seq[string]
    cwd, outDir, depInfo: string
    fed: bool
    targetSysroot: bool   ## runs the target sysroot's rustc
    launch: FedLaunch
    lock: LockIdentity

proc registryUnit(p: Prepared): RegistryCrateUnit =
  RegistryCrateUnit(hash: p.unit.id[p.unit.id.rfind('-') + 1 .. ^1],
    crateName: p.unit.crateName, argv: p.argv, cwd: p.cwd,
    env: p.launchEnv, outDir: p.outDir, outputs: p.outputs, deps: p.deps,
    inputs: p.inputs, scratchDirs: p.scratch, isolateHostEnvironment: true,
    buildScriptFed: p.fed, governingLockIdentity: p.lock)

type PlanContext = object
  roots: seq[RecordRoot]
  rows: Table[string, CrateRow]
  byId: Table[string, PlanUnit]
  runs: Table[string, PlanRun]

proc planContext(plan: CargoPlan; cfg: PlanUnitsConfig): PlanContext =
  ## Checks ``cfg`` (raising `ValueError`) and ``plan`` (`validatePlan`).
  for (what, path) in [("workspace root", cfg.projectRoot),
                       ("output root", cfg.outRoot)]:
    if path.len == 0 or not path.isAbsolute:
      raise newException(ValueError, "the plan's units need an absolute " &
        what & ", not " & path.escape())
  if ($cfg.governingLockIdentity).len == 0:
    raise newException(ValueError, "the plan's units need the governing " &
      "lock identity they are built under")
  if cfg.storeRoot.len > 0 and not cfg.storeRoot.isAbsolute:
    raise newException(ValueError, "the store root must be absolute: " &
      cfg.storeRoot)
  if cfg.targetSysroot.triple.len > 0 and
      (not cfg.targetSysroot.rustc.isAbsolute or
       cfg.targetSysroot.mergeEdge.len == 0):
    raise newException(ValueError, "a target sysroot needs an absolute " &
      "rustc and the id of the edge that merges it: " &
      cfg.targetSysroot.rustc.escape() & ", " &
      cfg.targetSysroot.mergeEdge.escape())
  if cfg.launcher.len > 0 and (not cfg.launcher.isAbsolute or
      not fileExists(cfg.launcher)):
    raise newException(ValueError, "the launcher must be an absolute, " &
      "existing file: " & cfg.launcher.escape())
  for entry in cfg.toolchainEnv:
    if entry.find('=') <= 0:
      raise newException(ValueError, "a toolchain variable must be " &
        "NAME=value: " & entry.escape())
  validatePlan(plan)
  result.roots = planRoots(cfg)
  for row in cfg.registryCrates: result.rows[row.name & "@" & row.version] = row
  for u in plan.units: result.byId[u.id] = u
  for r in plan.runs: result.runs[r.id] = r

proc prepareUnit(u: PlanUnit; cfg: PlanUnitsConfig; ctx: PlanContext;
                 refused: var seq[(string, string)]): (bool, Prepared) =
  ## Every check of one unit and everything its edge declares, writing
  ## nothing. Adds its refusal to ``refused``.
  let why = staticRefusal(u, cfg.launcher.len > 0)
  if why.len > 0:
    refused.add (u.id, why)
    return
  var p = Prepared(unit: u, registry: u.cwd.startsWith("${store}/"),
    lock: cfg.governingLockIdentity, fed: u.isFed)
  if p.registry:
    if u.package & "@" & u.version notin ctx.rows:
      refused.add (u.id, "compiles the registry crate " & u.package & "@" &
        u.version & ", for which no lock row was given")
      return
    p.row = ctx.rows[u.package & "@" & u.version]
  let where = "the unit " & u.id
  for a in u.argv: p.argv.add expandKeepingSlots(ctx.roots, a, where)
  p.cwd = expand(ctx.roots, u.cwd, where)
  # A target unit under a foreign `--target` runs the target sysroot's
  # rustc, which has the target's standard library; cargo recorded the host
  # rustc for it. A host unit keeps the rustc cargo recorded.
  let target = unitTarget(p.argv)
  let sysroot = cfg.targetSysroot
  if target.len > 0 and sysroot.triple.len > 0:
    if target != sysroot.triple:
      refused.add (u.id, "is compiled for the target " & target &
        ", and the target sysroot given is for " & sysroot.triple)
      return
    p.argv[0] = sysroot.rustc
    p.targetSysroot = true
  var named: seq[string]
  for (name, value) in u.env:
    # What the dev shell's cargo wrapper changed for itself, which cargo
    # does not set for a compile: not given to the edge, so the
    # toolchain's `PATH` is the edge's only `PATH`.
    if name in CargoWrapperVariables: continue
    p.env.add name & "=" & expandKeepingSlots(ctx.roots, value,
      where & " (" & name & ")")
    named.add name
  for entry in cfg.toolchainEnv:
    let name = entry[0 ..< entry.find('=')]
    var clash = ""
    if name in named:
      clash = "is given " & name & " by cargo, and the toolchain " &
        "variables name it too"
    elif name in u.envRemoved:
      clash = "has " & name & " removed by cargo, and the toolchain " &
        "variables set it"
    if clash.len > 0:
      refused.add (u.id, clash)
      return
  p.launchEnv = p.env & cfg.toolchainEnv
  p.outDir = cfg.outRoot / u.id
  for o in u.outputs: p.outputs.add expand(ctx.roots, o, where)
  for o in p.outputs:
    if o.endsWith(".d"): p.depInfo = o
    else: p.declared.add o
  # Ordering: the files `--extern` names, and the matching file of every
  # other unit of the closure. A binary and a proc-macro (a dynamic library)
  # are linked, so they read their closure's rlibs; a library reads rmetas.
  let types = crateTypes(u.argv)
  let links = "bin" in types or "proc-macro" in types
  p.inputs = externPaths(p.argv)
  for c in u.closure:
    for o in ctx.byId[c].outputs:
      if o.endsWith(if links: ".rlib" else: ".rmeta"):
        let path = expand(ctx.roots, o, where)
        if path notin p.inputs: p.inputs.add path
  for c in u.consumes: p.deps.add planUnitEdgeId(ctx.byId[c])
  if p.targetSysroot:
    p.deps.add sysroot.mergeEdge
    p.inputs.add sysroot.rustc
  if u.cargoIncrementalDir.len > 0: p.scratch.add p.outDir / "incremental"
  if p.fed:
    if p.depInfo.len == 0:
      refused.add (u.id, "is fed by a build script and writes no dep-info " &
        "file, so the env-dep names of its compile cannot be recorded")
      return
    let (launch, fedWhy) = fedLaunchOf(u, p.argv, p.env, cfg.outRoot,
      p.outDir, cfg.launcher, ctx.runs)
    if fedWhy.len > 0:
      refused.add (u.id, fedWhy)
      return
    p.launch = launch
  if p.registry:
    try:
      discard checkRegistryCrateUnit(p.row, cfg.storeRoot, registryUnit(p))
    except RegistryCrateRefusal as err:
      refused.add (u.id, "is refused as a registry crate: " & err.msg)
      return
  (true, p)

proc buildUnit(p: Prepared; cfg: PlanUnitsConfig;
               roots: openArray[RecordRoot]): PlanUnitEdge =
  ## The edge of a checked unit, creating its output directory unless the
  ## engine is to (`PlanUnitsConfig.deferOutputDirs`).
  if p.registry and not p.fed:
    let e = registryCrateUnitEdge(p.row, cfg.storeRoot, registryUnit(p),
      createOutDir = not cfg.deferOutputDirs)
    return PlanUnitEdge(unit: p.unit, registry: true,
      cargoArgv: p.argv, argvDifference: e.argvDifference, env: p.env,
      outDir: p.outDir, depInfo: p.depInfo, rustcArgv: e.spec.argv,
      spec: e.spec, action: e.action)
  if not cfg.deferOutputDirs: createDir(p.outDir)
  var difference: seq[string]
  if p.registry: difference.add remapFlag(p.row, p.cwd)
  var argv = p.argv
  var deps = p.deps
  var inputs = p.inputs
  var outputs = p.declared
  if p.fed:
    if p.launch.outDirRemap.len > 0: difference.add p.launch.outDirRemap
    argv = launcherArgv(cfg.launcher, p.launch.record, p.depInfo,
      p.launch.feeders, p.launch.envSlots, roots, p.argv & difference)
    for d in p.launch.deps:
      if d notin deps: deps.add d
    for i in p.launch.inputs:
      if i notin inputs: inputs.add i
    outputs.add p.launch.record
  else:
    argv = p.argv & difference
  let spec = rustcUnitSpec(planUnitEdgeId(p.unit), argv, cwd = p.cwd,
    deps = deps, inputs = inputs, outputs = outputs, env = p.launchEnv,
    commandStatsId = (if p.registry: RegistryCrateStatsId
                      else: MemberUnitStatsId),
    isolateHostEnvironment = true, scratchDirs = p.scratch)
  PlanUnitEdge(unit: p.unit, registry: p.registry, cargoArgv: p.argv,
    argvDifference: difference, env: p.env, outDir: p.outDir,
    depInfo: p.depInfo, launched: p.fed, rustcArgv: p.argv & difference,
    launchRecord: (if p.fed: p.launch.record else: ""),
    feeders: p.launch.feeders, spec: spec,
    action: rustcUnitAction(spec, cfg.governingLockIdentity))

proc planUnitEdges*(plan: CargoPlan; cfg: PlanUnitsConfig): seq[PlanUnitEdge] =
  ## One rustc edge per unit of ``plan`` (see the module docstring), sorted
  ## by the units' plan ids. Raises `PlanUnitsRefusal` when any unit or run
  ## of the plan is one these edges do not build; `CargoPlanError` when the
  ## plan names a root this host does not have (`${nix}` without a Nix
  ## store, `${store}` with no store root given); `ValueError` for a
  ## configuration without the absolute roots it needs or with a malformed
  ## toolchain variable. Every check, the registry crates' included, is made
  ## before anything is written, so a refused or failed plan creates no
  ## directory; an accepted one creates each unit's output directory.
  ##
  ## With a launcher (`PlanUnitsConfig.launcher`), the build-script compiles
  ## and runs are not refused, and not built either: they are
  ## `build_script_edges`' edges, which the caller builds beside these
  ## (`build_script_edges.cargoPlanEdges` builds both, as a whole).
  let ctx = planContext(plan, cfg)
  var refused: seq[(string, string)]
  if cfg.launcher.len == 0:
    for r in plan.runs:
      refused.add (r.id, "is a build-script run, and build scripts are not " &
        "built as edges yet")
  var prepared: seq[Prepared]
  for u in plan.units:
    if u.buildScriptCompile and cfg.launcher.len > 0: continue
    let (ok, p) = prepareUnit(u, cfg, ctx, refused)
    if ok: prepared.add p
  if refused.len > 0: raiseRefusal(refused)
  for p in prepared: result.add buildUnit(p, cfg, ctx.roots)

proc planUnitEdgesOf*(plan: CargoPlan; ids: openArray[string];
                      cfg: PlanUnitsConfig): seq[PlanUnitEdge] =
  ## The edges of the plan's units ``ids`` alone, in that order, for a caller
  ## that builds part of a plan (a test of the units some runs feed). Raises
  ## `PlanUnitsRefusal` naming every one refused, before anything is
  ## created; `KeyError` for an id the plan does not hold; otherwise as
  ## `planUnitEdges`.
  let ctx = planContext(plan, cfg)
  var refused: seq[(string, string)]
  var prepared: seq[Prepared]
  for id in ids:
    let u = plan.unitById(id)
    if u.buildScriptCompile:
      refused.add (u.id, "is the compile of a build script, which " &
        "build_script_edges builds")
      continue
    let (ok, p) = prepareUnit(u, cfg, ctx, refused)
    if ok: prepared.add p
  if refused.len > 0: raiseRefusal(refused)
  for p in prepared: result.add buildUnit(p, cfg, ctx.roots)
