## Shared by the NPC-M20 tests: the probe's real tools, the monitor, and a
## source set that pins them.
##
## * `nim` is the one on `PATH` (the dev shell's); `nimble` is
##   `REPRO_TEST_NIMBLE` when set, else the one on `PATH`; bubblewrap is
##   `REPRO_TEST_BWRAP` when set, else the one on `PATH`. A test fails, it
##   does not skip, without them.
## * The monitor is the graph-built `repro` of this checkout
##   (`build/bin/repro`, `internal io monitor`) and its shim, as every
##   monitored-edge test uses them (`prepareMonitorTools`): run from the
##   repository root after `just build`.
## * Each tool's prefix is the directory above its `bin`, and the source set
##   pins its digest as the generator computes it (``toolTreeDigest``).

import std/[os, strutils]

import repro_core/cli_images
import repro_test_support

import repro_nimble_generator

import ./generator_fixtures

type
  ProbeTools* = object
    nimPrefix*, nimblePrefix*, bwrap*: string
    nimDigest*, nimbleDigest*: string
    repro*: string  ## the engine: the monitor driver
    helper*: string ## the graph helper image: the probe edge's process
    monitorArgs*: seq[string]

proc toolPath(name, env: string): string =
  result = if env.len > 0 and getEnv(env).len > 0: getEnv(env)
           else: findExe(name)
  doAssert result.len > 0, name & " is needed by this test" &
    (if env.len > 0: " (set " & env & ")" else: "")
  result = expandFilename(result)

proc prefixOf(bin: string): string =
  ## The realized prefix of a tool: the directory above its `bin`.
  let d = parentDir(bin)
  doAssert d.extractFilename == "bin", bin & " is not in a bin directory"
  parentDir(d)

proc probeTools*(): ProbeTools =
  result.nimPrefix = prefixOf(toolPath("nim", ""))
  result.nimblePrefix = prefixOf(toolPath("nimble", "REPRO_TEST_NIMBLE"))
  result.bwrap = toolPath("bwrap", "REPRO_TEST_BWRAP")
  result.nimDigest = toolTreeDigest(result.nimPrefix)
  result.nimbleDigest = toolTreeDigest(result.nimblePrefix)
  let tools = prepareMonitorTools(getCurrentDir(),
    getCurrentDir() / "build" / "test-npc-m20", "npc-m20")
  putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
  result.repro = tools.monitorCliPath
  result.monitorArgs = tools.monitorCliArgs
  # The probe edge's process is the graph helper image beside the engine
  # (`reprobuild-helper internal nimble-probe`), as `repro catalog
  # generate` names it.
  result.helper = graphHelperImagePath(tools.monitorCliPath)
  doAssert fileExists(result.helper), "the graph helper image is needed " &
    "beside " & tools.monitorCliPath & " (run `just build`)"

proc probeSourceSetText*(t: ProbeTools; registryUrl, registryCommit: string;
                         nimbleVersion = "0.20.1"; extra = ""): string =
  sourceSetText(registryUrl, registryCommit,
    "\n[policy]\nprobe = \"sandboxed\"\n\n[[probe_tool]]\npackage = \"nim\"\n" &
    "version = \"2.3.1\"\ndigest = \"" & t.nimDigest & "\"\n\n" &
    "[[probe_tool]]\npackage = \"nimble\"\nversion = \"" & nimbleVersion &
    "\"\ndigest = \"" & t.nimbleDigest & "\"\n" & extra)

const ProbePlatform* = "linux-amd64"

proc toolchain*(t: ProbeTools; wallSeconds = 60): ProbeToolchain =
  ProbeToolchain(nimPrefix: t.nimPrefix, nimblePrefix: t.nimblePrefix,
    sandboxBin: t.bwrap, helper: t.helper, monitorCliPath: t.repro,
    monitorCliArgs: t.monitorArgs, wallSeconds: wallSeconds,
    platform: ProbePlatform)

proc probeConfig*(f: Fixture; t: ProbeTools; ss: SourceSet;
                  generatedAt: uint64; stateDir: string;
                  wallSeconds = 60): GeneratorConfig =
  result = f.genConfig(ss, generatedAt, stateDir)
  result.probeToolchain = t.toolchain(wallSeconds)

proc probeCaptures*(stateDir: string): seq[string] =
  ## The monitor's captures of the probe edges of a generation's state.
  for f in walkFiles(stateDir / "engine-cache" / "monitor-depfiles" /
      "npc-probe-*.iomon"):
    result.add f

const NimbleHeader* = "author = \"x\"\ndescription = \"x\"\nlicense = \"MIT\"\n"

proc evidenceOf*(g: GenerationResult; name: string): ProbeEvidence =
  for p in g.probes:
    if p.name == name: return p
  doAssert false, "no probe of " & name & " in " & $g.probes.len & " probes"
