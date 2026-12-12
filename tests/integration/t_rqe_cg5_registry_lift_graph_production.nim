## Graph production for a crates.io workspace (the registry lift, switch on)
## is the declaration of edges: evaluating the workspace runs nothing, and
## what evaluation alone can tell sends the whole workspace to Mode B, with
## its reason.
##
## THE CASES.
##
## 1. Evaluation runs nothing. The fragment of a crates.io workspace holds its
##    graph-production edges (the fetch edges, the plan edge, the Mode B
##    record, the units edge, the collector) and no unit; nothing is
##    written under the workspace's `.repro/build/cargo-plan`, and the
##    fragment is keyed on `Cargo.lock`, from which the fetch edges come.
##    (A plan the units edge refuses at execution falls back to Mode B
##    there: `test_rqe_cg5_refused_plan_builds_through_mode_b`.)
## 2. A git dependency. A member depends on a git source as well as on a
##    crates.io crate: the decision is Mode B before anything runs, naming
##    item 6 and the git source class, and the fragment is Mode B's.
## 3. No record wrapper. `REPRO_RUSTC_WRAPPER_PATH` names a file that does
##    not exist: no plan edge can be declared, the fragment is Mode B's, and
##    it carries an input that is never fresh, naming the reason, so the
##    next evaluation tries again.
##
## 4. A foreign target (`repro build --target`, the `targetTriple` variant)
##    on a workspace built from the plan: the fragment holds the target
##    sysroot's two edges (the `rust-std` fetch and the merge), the plan
##    edge plans `--target <triple>`, the units edge is given the sysroot,
##    and the Mode B record the units edge falls back to runs cargo with
##    `--target`, `RUSTC` naming the merged rustc, after the merge.
## 5. The same target on a workspace Mode B builds (a git dependency): the
##    delegated `cargo build` carries `--target`, its `RUSTC` is the merged
##    rustc, it waits for the merge edge, and the fragment is keyed on the
##    variant.
## 6. A workspace Mode A's own emission builds (no crates.io dependency) is
##    built by Mode B under a foreign target, which builds for the target,
##    and natively by Mode A, keyed on the variant either way.
## 7. A target the catalog has no `rust-std` component for is refused at
##    evaluation, naming it.
##
## Falsifying mutations (applied, observed to fail, reverted; see the
## change's report): running the record run at evaluation (the inline form
## this replaced) writes under `.repro/build/cargo-plan` and fails case 1;
## taking every dependency source for crates.io fails case 2; leaving out
## the never-fresh input fails case 3; recording the plan without
## `--target`, or not giving the Mode B record the sysroot's `RUSTC`, fails
## case 4; leaving `--target` out of Mode B's arguments fails cases 5 and 6;
## not giving the static Mode B edge `RUSTC` fails case 5; letting Mode A's
## own emission keep a cross build fails case 6.
##
## MOCKS: none. Real cargo metadata and the real emitter; nothing contacts
## the network.

import std/[os, sequtils, strutils, tempfiles, unittest]

import repro_provider_runtime
import repro_project_dsl
import repro_standard_provider/conventions/rust as rust_convention
import repro_standard_provider/conventions/rust_plan_mode

import ./rqe_cg5_plan_fixture
import ./rqe_cg5_mode_a_support

proc tools(): PlanToolchain =
  PlanToolchain(cargo: findExe("cargo"), rustc: findExe("rustc"),
    cc: findExe("cc"))

proc isModeB(fragment: GraphFragment): bool =
  let defs = actionDefs(fragment)
  defs.anyIt(it.runsCargo) and not defs.anyIt(it.isGraphProductionEdge)

suite "the registry lift's graph production":

  test "evaluation declares the graph-production edges and runs nothing":
    let work = createTempDir("cg5-gp-edges-", "")
    defer: removeTestTree(work)
    let ws = work / "ws"
    writeRegistryWorkspace(ws)
    let reg = setupRegistry(work, smReal, withRegmid = true)
    lockWorkspace(ws, work, reg)
    discard prepareModeAEnv(work, "cg5-gp-edges")
    putEnv("REPRO_STORE_ROOT", reg.store)
    putEnv(ModeARegistrySwitch, "on")
    defer: delEnv(ModeARegistrySwitch)
    let fragment = emitWorkspace(ws)
    let defs = actionDefs(fragment)
    checkpoint defs.mapIt(it.id).join(" ")
    check defs.filterIt(it.id.startsWith("cargo.fetch/")).len == 2  # regleaf, regmid: the fixture's regbs is not locked
    check defs.filterIt(it.id.startsWith("cargo.plan/")).len == 1
    check defs.filterIt(it.id.startsWith("cargo.workspace/")).len == 1
    check not defs.anyIt(it.isPlanEdge)
    check not dirExists(ws / PlanDirRel)
    check fragment.evaluationInputs.anyIt(
      it.identity.endsWith("/Cargo.lock"))
    check switchInputDigest(fragment) != "<absent>"

  test "a git dependency keeps the workspace in Mode B, naming it":
    let work = createTempDir("cg5-gp-git-", "")
    defer: removeTestTree(work)
    let ws = work / "ws"
    writeRegistryWorkspace(ws)
    writeFileIn(ws, "util/Cargo.toml",
      "[package]\nname = \"util\"\nversion = \"0.1.0\"\nedition = \"2021\"\n" &
      "\n[dependencies]\nregleaf = \"0.1.0\"\n" &
      "gitdep = { git = \"https://example.invalid/gitdep.git\" }\n")
    discard prepareModeAEnv(work, "cg5-gp-git")
    putEnv(ModeARegistrySwitch, "on")
    defer: delEnv(ModeARegistrySwitch)
    let d = rustModeDecision(ws)
    checkpoint d.reason
    check d.kind == rmkModeB
    check "item 6" in d.reason and "git" in d.reason
    check emitWorkspace(ws).isModeB
    check not dirExists(ws / PlanDirRel)

  test "no record wrapper sends the workspace to Mode B, retried next time":
    let work = createTempDir("cg5-gp-wrapper-", "")
    defer: removeTestTree(work)
    let ws = work / "ws"
    writeRegistryWorkspace(ws)
    let reg = setupRegistry(work, smReal, withRegmid = true)
    lockWorkspace(ws, work, reg)
    discard prepareModeAEnv(work, "cg5-gp-wrapper")
    putEnv("REPRO_STORE_ROOT", reg.store)
    putEnv("REPRO_RUSTC_WRAPPER_PATH", work / "no-such-wrapper")
    putEnv(ModeARegistrySwitch, "on")
    defer: delEnv(ModeARegistrySwitch)
    check rustModeDecision(ws).kind == rmkPlan
    let g = planWorkspace(ws, tools(), getAppFilename())
    checkpoint g.reason
    check not g.ok
    check "record wrapper" in g.reason
    let fragment = emitWorkspace(ws)
    check fragment.isModeB
    let unobserved = fragment.evaluationInputs.filterIt(
      it.digest == UnobservedEvaluationDigest)
    checkpoint unobserved.mapIt(it.identity).join(" | ")
    check unobserved.anyIt("record wrapper" in it.identity)
    check switchInputDigest(fragment) != "<absent>"

const CrossTriple = "x86_64-unknown-linux-musl"
  ## A target the catalog's `rust-std` table has, foreign to every host
  ## this suite runs on (no host runs musl as its own ABI).

proc withTarget(triple: string) =
  putEnv("REPRO_VARIANTS", "targetTriple=" & triple)

proc variantKeyed(fragment: GraphFragment): bool =
  fragment.evaluationInputs.anyIt(
    it.identity == EnvironmentHostFactPrefix & "REPRO_VARIANTS")

proc sysrootRustc(ws: string): string =
  absolutePath(ws) / ".repro/build/cross" / CrossTriple / "rust-sysroot" /
    "bin" / "rustc"

suite "a foreign target in the Rust convention":

  test "the plan fragment fetches and merges the target sysroot":
    let work = createTempDir("cg5-gp-cross-", "")
    defer: removeTestTree(work)
    let ws = work / "ws"
    writeRegistryWorkspace(ws)
    let reg = setupRegistry(work, smReal, withRegmid = true)
    lockWorkspace(ws, work, reg)
    discard prepareModeAEnv(work, "cg5-gp-cross")
    putEnv("REPRO_STORE_ROOT", reg.store)
    putEnv(ModeARegistrySwitch, "on")
    withTarget(CrossTriple)
    defer:
      delEnv(ModeARegistrySwitch)
      delEnv("REPRO_VARIANTS")
    let fragment = emitWorkspace(ws)
    let defs = actionDefs(fragment)
    checkpoint defs.mapIt(it.id).join(" ")
    let mergeId = "rust-sysroot-ws-" & CrossTriple
    check defs.anyIt(it.id == "rust-std-fetch-ws-" & CrossTriple)
    check defs.anyIt(it.id == mergeId)
    check fragment.variantKeyed
    var planned, unitsGiven, recordCarries = false
    for d in defs:
      let argv = inlineArgvOf(d)
      if d.id.startsWith("cargo.plan/"):
        planned = CrossTriple in argv and "--target" in argv
      elif d.id.startsWith("cargo.plan-units/"):
        unitsGiven = "--target-sysroot" in argv and
          sysrootRustc(ws) in argv and mergeId in argv
      elif d.id.startsWith("cargo.mode-b-record/"):
        # The record is the edge's data: its command, environment, deps.
        let text = d.call.arguments.mapIt(it.encodedValue).join("\n")
        recordCarries = "RUSTC=" & sysrootRustc(ws) in text and
          CrossTriple in text and mergeId in text
    check planned
    check unitsGiven
    check recordCarries

  test "Mode B builds for the target with the target sysroot":
    let work = createTempDir("cg5-gp-cross-b-", "")
    defer: removeTestTree(work)
    let ws = work / "ws"
    writeRegistryWorkspace(ws)
    writeFileIn(ws, "util/Cargo.toml",
      "[package]\nname = \"util\"\nversion = \"0.1.0\"\nedition = \"2021\"\n" &
      "\n[dependencies]\nregleaf = \"0.1.0\"\n" &
      "gitdep = { git = \"https://example.invalid/gitdep.git\" }\n")
    discard prepareModeAEnv(work, "cg5-gp-cross-b")
    withTarget(CrossTriple)
    defer: delEnv("REPRO_VARIANTS")
    let fragment = emitWorkspace(ws)
    check fragment.isModeB
    check fragment.variantKeyed
    let defs = actionDefs(fragment)
    checkpoint defs.mapIt(it.id).join(" ")
    let mergeId = "rust-sysroot-ws-" & CrossTriple
    check defs.anyIt(it.id == mergeId)
    var builds = 0
    for d in defs:
      if d.runsCargo and "test" notin inlineArgvOf(d):
        inc builds
        let argv = inlineArgvOf(d)
        checkpoint d.id & ": " & argv.join(" ")
        check "--target" in argv and CrossTriple in argv
        check "RUSTC=" & sysrootRustc(ws) in d.envEntries
        check mergeId in d.deps
    check builds == 1

  test "Mode A's own workspace is built by Mode B for a foreign target":
    let work = createTempDir("cg5-gp-cross-a-", "")
    defer: removeTestTree(work)
    let ws = work / "ws"
    writeFileIn(ws, "reprobuild.nim", "import repro_project_dsl\n" &
      "package solo:\n  uses:\n    \"rust >=1.80\"\n")
    writeFileIn(ws, "Cargo.toml", "[package]\nname = \"solo\"\n" &
      "version = \"0.1.0\"\nedition = \"2021\"\n")
    writeFileIn(ws, "src/lib.rs", "pub fn one() -> u32 { 1 }\n")
    discard prepareModeAEnv(work, "cg5-gp-cross-a")
    let native = emitWorkspace(ws)
    check not native.isModeB
    check native.variantKeyed
    withTarget(CrossTriple)
    defer: delEnv("REPRO_VARIANTS")
    check rustModeDecision(ws).kind == rmkModeB
    let cross = emitWorkspace(ws)
    check cross.isModeB
    check cross.variantKeyed
    check actionDefs(cross).anyIt(it.runsCargo and
      CrossTriple in inlineArgvOf(it))

  test "a target with no rust-std component is refused, naming it":
    let work = createTempDir("cg5-gp-cross-none-", "")
    defer: removeTestTree(work)
    let ws = work / "ws"
    writeRegistryWorkspace(ws)
    discard prepareModeAEnv(work, "cg5-gp-cross-none")
    const Uncatalogued = "riscv64gc-unknown-linux-gnu"
    withTarget(Uncatalogued)
    defer: delEnv("REPRO_VARIANTS")
    try:
      discard emitWorkspace(ws)
      checkpoint "the fragment was emitted"
      check false
    except ValueError as err:
      checkpoint err.msg
      check Uncatalogued in err.msg
      check "rust-std" in err.msg
