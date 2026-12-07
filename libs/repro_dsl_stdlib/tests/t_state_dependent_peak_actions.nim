## A cargo edge asks RunQuota never to cap its memory from its history.
##
## THE DEFECT. RunQuota's learned memory cap is f × the command's largest successful peak. cargo's
## target directory decides whether a run compiles every crate or none:
## measured with cargo 1.95 on codetracer's plugin host engine, a cold compile
## peaks at 1.3 GiB and an up-to-date rerun at 25.4 MiB, with the same command
## line. After three no-op runs the learned cap (its 1 GiB floor) killed the
## next compile. The edge is the only party that knows its tool keeps such
## state, so it says so: `BuildActionDef.stateDependentPeak`, which the engine
## sends as RunQuota's `StateDependentPeakBit`; RunQuota then caps the lease
## as a command with no recorded maximum (`docs/runquota-policy.md`).
##
## WHAT IS GUARDED, each with the mutation that breaks it:
##
## * The typed cargo calls (`cargo.build`, `install`, `test`, and
##   `cargo nextest run`) register a marked action. Mutation:
##   `stateDependentPeakFor` returning false, or `buildAction` not consulting
##   it.
## * Calls whose tool keeps no such state stay unmarked (`nim c`, `make`,
##   the cargo test-binary edge, `nextest` without `run`). Mutation: marking
##   every sized call.
## * A recipe marks a shell edge (`shell(stateDependentPeak = true)`), any
##   registered edge (`withStateDependentPeak`, which updates the REGISTERED
##   action the engine will run, not only the returned copy) and a
##   `buildAction` of its own. Mutation: `withStateDependentPeak` changing
##   only its result.
## * The mark travels in the action payload (v42), an older payload decodes
##   unmarked, and a corrupt sentinel byte is refused. Mutation: the encoder
##   or decoder dropping the byte.
##
## The assertions read the REGISTERED ACTION. No mocks.

{.experimental: "callOperator".}

import std/unittest

import repro_project_dsl
import repro_dsl_stdlib/packages/cargo as cargo_module
import repro_dsl_stdlib/packages/cargo_nextest as nextest_module
import repro_dsl_stdlib/packages/nim as nim_module
import repro_dsl_stdlib/packages/make as make_module
import repro_dsl_stdlib/packages/sh as sh_module

proc only(): BuildActionDef =
  let recorded = registeredBuildActions()
  check recorded.len == 1
  recorded[^1]

suite "cargo edges are marked state-dependent":

  test "cargo build, install and test":
    resetBuildActionRegistry()
    discard cargo.build(actionId = "b", locked = true, release = true,
      manifestPath = "src/plugin-host/engine/Cargo.toml")
    discard cargo.install(actionId = "i", path = ".")
    discard cargo.test(actionId = "t", noRun = true)
    let recorded = registeredBuildActions()
    check recorded.len == 3
    for action in recorded:
      checkpoint action.id
      check action.stateDependentPeak

  test "cargo nextest run":
    resetBuildActionRegistry()
    discard cargo_nextest.nextest(run = true, workspace = true,
      actionId = "nx")
    check only().stateDependentPeak

  test "tools that keep no such state stay unmarked":
    resetBuildActionRegistry()
    discard nim.c(source = "src/a.nim", binary = "build/a")
    discard make(workDir = "b", vars = @[], targets = @["all"], actionId = "m")
    let binary = CargoTestBinary(path: "target/debug/deps/x-1")
    discard binary.run(actionId = "r")
    discard cargo_nextest.nextest(actionId = "nl")
    let recorded = registeredBuildActions()
    check recorded.len == 4
    for action in recorded:
      checkpoint action.id
      check not action.stateDependentPeak

suite "a recipe marks its own edges":

  test "shell(stateDependentPeak = true), and a plain shell edge":
    resetBuildActionRegistry()
    discard shell("cd engine && cargo build --release",
      actionId = "marked", stateDependentPeak = true)
    discard shell("echo hi", actionId = "plain")
    let recorded = registeredBuildActions()
    check recorded.len == 2
    check recorded[0].id == "marked"
    check recorded[0].stateDependentPeak
    check recorded[1].id == "plain"
    check not recorded[1].stateDependentPeak

  test "withStateDependentPeak marks the registered action":
    resetBuildActionRegistry()
    let returned = withStateDependentPeak(
      nim.c(source = "src/a.nim", binary = "build/a"))
    check returned.stateDependentPeak
    # What the engine will run is the registry's row, not the copy.
    check only().stateDependentPeak

  test "buildAction(stateDependentPeak = true)":
    resetBuildActionRegistry()
    discard buildAction("own", inlineExecCall(["gradle", "build"]),
      stateDependentPeak = true)
    check only().stateDependentPeak

suite "the mark travels in the action payload":

  test "a marked action decodes marked, an unmarked one unmarked":
    resetBuildActionRegistry()
    discard cargo.build(actionId = "b")
    discard nim.c(source = "src/a.nim", binary = "build/a")
    let recorded = registeredBuildActions()
    check decodeBuildActionPayload(
      encodeBuildActionPayload(recorded[0])).stateDependentPeak
    check not decodeBuildActionPayload(
      encodeBuildActionPayload(recorded[1])).stateDependentPeak

  test "a payload from before the mark decodes unmarked":
    resetBuildActionRegistry()
    discard cargo.build(actionId = "b")
    let older = encodeBuildActionPayloadAtVersion(only(), 41'u16)
    check buildActionPayloadVersion(older) == 41'u16
    check not decodeBuildActionPayload(older).stateDependentPeak

  test "a sentinel byte other than 0 or 1 is refused":
    resetBuildActionRegistry()
    discard cargo.build(actionId = "b")
    var bytes = encodeBuildActionPayload(only())
    # The mark is the payload's last byte (v42 appends it last).
    check bytes[^1] == 1'u8
    bytes[^1] = 2'u8
    expect BuildActionPayloadError:
      discard decodeBuildActionPayload(bytes)
