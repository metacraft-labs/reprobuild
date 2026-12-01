## The ``scratchEnv`` directive of a ``cli:`` block: Edge-Derived-Identities.md
## §3.4, the owner's decision 20 and the coordinator's specification under it
## ("A tool profile may name scratch variables ... the union applies, and an
## edge cannot remove a profile's name"). ReproOS M17 deliverable 12, case (1)
## of ``t_published_record_scratch_env_is_logical``: the profile's declaration
## reaches every edge its typed wrapper records, through the payload codec and
## the lowered-graph cache, as ``BuildAction.scratchEnv`` -- the field whose
## behaviour that integration test drives.
##
## Pinned on both doors onto a ``cli:`` declaration (``package … :
## executable … : cli:`` and ``defineCliInterface``), since a clause wired into
## one and not the other is ignored with no diagnostic. The refusals (``PATH``,
## an empty name) are checked through the real compiler with the repo's
## ``lock_file_compile_probe``, as ``t_cli_env_passthrough_directive`` checks
## its own, with a positive control first.
##
## MOCK POLICY: none. The tools are declared with the real macros in
## ``cli_scratch_env_fixtures``, their edges are read off the real registry,
## the payload and lowered-action codecs are the production ones, and the
## refusals are the real compiler's exit code and stderr.

import std/[strutils, unittest]

import repro_build_engine
import repro_cli_support
import repro_project_dsl

import ./cli_scratch_env_fixtures
import ./lock_file_compile_probe

proc registeredEdge(id: string): BuildActionDef =
  ## The LAST registration under `id`: the one the graph is built from.
  let actions = registeredBuildActions()
  for i in countdown(actions.high, 0):
    if actions[i].id == id:
      return actions[i]
  raise newException(KeyError, "no registered action " & id)

const RunNames = @["HOME", "TMPDIR"]
  ## What the fixtures' `run` subcommand carries: the inherited root name,
  ## then its own, each once.

suite "the scratchEnv directive parses, accumulates and is inherited":

  setup:
    resetBuildActionRegistry()
    resetTargetExportRegistry()

  test "the package door: a nested subcmd accumulates, deduplicated":
    let act = scratchenvprobe.run(output = "build/run.bin")
    check act.scratchEnv == RunNames
    check registeredEdge(act.id).scratchEnv == RunNames

  test "the package door: a subcmd that declares nothing inherits the root":
    let act = scratchenvprobe.plain(output = "build/plain.bin")
    check registeredEdge(act.id).scratchEnv == @["HOME"]

  test "the defineCliInterface door: the same accumulation and inheritance":
    check registeredEdge(scratchEnvIface.run(
      output = "build/iface-run.bin").id).scratchEnv == RunNames
    check registeredEdge(scratchEnvIface.plain(
      output = "build/iface-plain.bin").id).scratchEnv == @["HOME"]

  test "an edge can add its own names, and cannot remove the tool's":
    var act = scratchenvprobe.run(output = "build/run-extra.bin")
    appendRegisteredActionScratchEnv(act, ["XDG_CACHE_HOME", "HOME"])
    check registeredEdge(act.id).scratchEnv == RunNames & @["XDG_CACHE_HOME"]
    check not compiles(scratchenvprobe.run(output = "build/x.bin",
      scratchEnv = newSeq[string]()))

  test "the names survive the payload codec and the lowered-graph cache":
    let act = scratchenvprobe.run(output = "build/run-payload.bin")
    let decoded = decodeBuildActionPayload(encodeBuildActionPayload(
      registeredEdge(act.id)))
    check decoded.scratchEnv == RunNames
    var lowered = action("lowered", ["tool"],
      governingLockIdentity = lockIdentityOutsideSolvedGraph(),
      scratchEnv = decoded.scratchEnv)
    check decodeLoweredAction(encodeLoweredAction(lowered)).scratchEnv ==
      RunNames
    # An empty declaration is the identity on the weak fingerprint, and a
    # non-empty one moves it.
    let plain = action("lowered", ["tool"],
      governingLockIdentity = lockIdentityOutsideSolvedGraph())
    check lowered.weakFingerprint != plain.weakFingerprint
    check keyedOnScratchEnv(plain.weakFingerprint, []) ==
      plain.weakFingerprint

proc packageRecipeWith(line: string): string =
  "import repro_project_dsl\n" &
    "\n" &
    "package scratchenvrefusal:\n" &
    "  executable scratchenvrefusal:\n" &
    "    cli:\n" &
    "      subcmd \"run\":\n" &
    "        " & line & "\n" &
    "        flag output is string,\n" &
    "          alias = \"-o\",\n" &
    "          role = output,\n" &
    "          required = true\n" &
    "        outputs output\n"

proc interfaceRecipeWith(line: string): string =
  "import repro_project_dsl\n" &
    "\n" &
    "defineCliInterface probeTool, \"scratchenv-refusal\":\n" &
    "  " & line & "\n" &
    "  subcmd \"run\":\n" &
    "    flag output is string,\n" &
    "      alias = \"-o\",\n" &
    "      role = output,\n" &
    "      required = true\n" &
    "    outputs output\n"

suite "the scratchEnv directive refuses what it cannot honour":

  test "legal declarations compile -- the positive controls":
    for (recipe, tag) in [
        (packageRecipeWith("scratchEnv \"HOME\""), "scratchenv-ok"),
        (interfaceRecipeWith("scratchEnv \"HOME\""), "scratchenv-iface-ok")]:
      let probe = checkRecipeSource(recipe, tag)
      if not probe.ok:
        echo tag, " POSITIVE control did not compile:\n", probe.output
      check probe.ok

  test "PATH and an empty name are refused, and the diagnostic says why":
    for (recipe, tag, why) in [
        (packageRecipeWith("scratchEnv \"HOME\", \"Path\""),
          "scratchenv-path", "search path"),
        (interfaceRecipeWith("scratchEnv \"PATH\""),
          "scratchenv-iface-path", "search path"),
        (packageRecipeWith("scratchEnv \"\""), "scratchenv-empty",
          "empty variable")]:
      let probe = checkRecipeSource(recipe, tag)
      checkpoint(tag & ":\n" & probe.output)
      check not probe.ok
      check "scratchEnv cannot name" in probe.output
      check why in probe.output
