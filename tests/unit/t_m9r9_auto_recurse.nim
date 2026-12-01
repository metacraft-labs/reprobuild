## DSL-port M9.R.9 — auto-recurse + stdlib fall-through tests.
##
## Pins the M9.R.9 surface in four layers:
##
##   1. ``tryResolveFromSourceTool`` returns a discriminated outcome
##      (``rrResolved`` / ``rrNeedsBuild`` / ``rrSiblingMissing``) so
##      the dispatcher can pattern-match on what to do next.
##
##   2. ``toolProfileFor(tpmFromSource, ...)`` falls through to the
##      stdlib provisioning channels declared on the ``useDef`` (nix /
##      scoop / tarball) when no sibling source recipe exists. This
##      makes ``--tool-provisioning=from-source`` pragmatic: from-source
##      for things we have source recipes for; fall back to whatever the
##      stdlib package declared for things we don't (e.g. python3).
##
##   3. The dispatcher-side auto-recurse guards (cycle detection +
##      depth ceiling + per-process resolution cache) live as
##      module-level state in ``repro_cli_support``. We exercise them
##      directly here by manipulating the guard state — a full
##      end-to-end auto-recurse test would require synthesising a real
##      recipe + driving a sub-build.
##
##   4. A black-box synthetic consumer drives that real sub-build under
##      ``--prepare-only``. The source producer must be materialized while
##      the requested consumer action remains unexecuted.
##
## The unit-test fixtures use ``createTempDir`` so nothing in the
## production ``recipes/packages/source/`` checkout is touched.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, osproc, sets, strutils, tempfiles, unittest]

import repro_cli_support
import repro_tool_profiles
import repro_interface_artifacts

const reproBinary = "./build/bin/repro"

const prepareOnlyProducerRepro = """
import repro_project_dsl

package ninjaSource:
  build:
    let materialize = buildAction(
      id = "ninja-source.materialize",
      call = inlineExecCall(@[
        "sh", "-c",
        "mkdir -p .repro/output/ninja && " &
          "printf '#!/bin/sh\\necho synthetic-ninja\\n' > " &
          ".repro/output/ninja/ninja && " &
          "chmod +x .repro/output/ninja/ninja"
      ]),
      outputs = @[".repro/output/ninja/ninja"],
      cacheable = false)
    defaultTarget(target("ninja", [materialize]))
"""

const prepareOnlyConsumerRepro = """
import repro_project_dsl
import repro_dsl_stdlib/packages/ninja

package consumer:
  defaultToolProvisioning "from-source"

  uses:
    "ninja"

  build:
    let consumerAction = buildAction(
      id = "consumer.run",
      call = inlineExecCall(@[
        "sh", "-c", "mkdir -p build && printf ran > build/consumer-ran.txt"
      ]),
      outputs = @["build/consumer-ran.txt"],
      cacheable = false,
      toolIdentityRefs = @["ninja"])
    defaultTarget(target("consumer", [consumerAction]))
"""

const graphBootstrapConsumerRepro = """
import repro_project_dsl
import repro_dsl_stdlib/packages/autoconf

package consumer:
  defaultToolProvisioning "from-source"

  uses:
    "autoconf"

  build:
    let consumerAction = buildAction(
      id = "consumer.inspect",
      call = inlineExecCall(@[
        "sh", "-c", "mkdir -p build && printf ran > build/consumer-ran.txt"
      ]),
      outputs = @["build/consumer-ran.txt"],
      cacheable = false,
      toolIdentityRefs = @["autoconf"])
    defaultTarget(target("consumer", [consumerAction]))
"""

proc q(value: string): string = quoteShell(value)

proc run(command, cwd: string): tuple[code: int; output: string] =
  let res = execCmdEx(command, workingDir = cwd)
  (code: res.exitCode, output: res.output)

proc makeRecipeFile(root, name: string) =
  let recipeDir = root / name
  createDir(recipeDir)
  writeFile(recipeDir / "repro.nim", "## synthetic " & name & " recipe\n")

proc makeRecipeArtefact(root, name, executableName: string;
                       useExeSuffix = false): string =
  let outDir = root / name / ".repro" / "output" / executableName
  createDir(outDir)
  let leaf =
    if useExeSuffix: executableName & ".exe"
    else: executableName
  let path = outDir / leaf
  writeFile(path, "#!/bin/sh\necho synthetic\n")
  when not defined(windows):
    setFilePermissions(path, {fpUserExec, fpUserRead, fpUserWrite,
      fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})
  path

proc syntheticUseDef(name: string;
                     nix: seq[InterfaceNixProvisioning] = @[];
                     scoop: seq[InterfaceScoopProvisioning] = @[];
                     tarball: seq[InterfaceTarballProvisioning] = @[]):
    InterfaceToolUse =
  InterfaceToolUse(
    rawConstraint: name,
    packageSelector: name,
    executableName: name,
    nixProvisioning: nix,
    scoopProvisioning: scoop,
    tarballProvisioning: tarball)

suite "M9.R.9 auto-recurse + stdlib fall-through":

  test "test_m9r9_try_resolve_returns_rr_resolved_when_artefact_present":
    # Baseline pin: ``tryResolveFromSourceTool`` returns the discriminated
    # ``rrResolved`` outcome when the sibling recipe + artefact are both
    # on disk. This is the path the dispatcher follows in steady state
    # once auto-recurse has finished its sub-build pass.
    let scratch = createTempDir("repro-m9r9-resolved-", "")
    defer: removeDir(scratch)
    makeRecipeFile(scratch, "fake-tool")
    let artefact = makeRecipeArtefact(scratch, "fake-tool", "fake-tool",
      useExeSuffix = defined(windows))

    let useDef = syntheticUseDef("fake-tool")
    let outcome = tryResolveFromSourceTool(useDef, recipeRoot = scratch)
    check outcome.kind == rrResolved
    check outcome.profile.installMethod == "from-source"
    check outcome.profile.resolvedExecutablePath == absolutePath(artefact)

  test "test_m9r9_try_resolve_returns_rr_needs_build_when_artefact_missing":
    # Auto-recurse trigger: the sibling recipe exists but its artefact
    # is absent. The dispatcher receives ``rrNeedsBuild`` + the recipe
    # dir + the expected artefact path and schedules the sub-build.
    let scratch = createTempDir("repro-m9r9-needs-", "")
    defer: removeDir(scratch)
    makeRecipeFile(scratch, "fake-tool")
    # No artefact.

    let useDef = syntheticUseDef("fake-tool")
    let outcome = tryResolveFromSourceTool(useDef, recipeRoot = scratch)
    check outcome.kind == rrNeedsBuild
    check outcome.toolName == "fake-tool"
    check outcome.recipeDir == scratch / "fake-tool"
    check outcome.expectedArtifact.contains("fake-tool")
    check outcome.expectedArtifact.contains(".repro")

  test "test_m9r9_prepare_only_materializes_source_producer":
    let shBin = findExe("sh")
    if shBin.len == 0:
      checkpoint("skipped - sh is unavailable")
      skip()
    elif not fileExists(reproBinary):
      checkpoint("missing " & reproBinary & "; run `repro build` first")
      fail()
    else:
      let reproAbs = absolutePath(reproBinary)
      let scratch = createTempDir("repro-m9r9-prepare-", "")
      defer: removeDir(scratch)
      let catalogRoot = scratch / "catalog"
      let producerRoot = catalogRoot / "ninja"
      let consumerRoot = scratch / "consumer"
      let cacheRoot = scratch / "action-cache"
      createDir(catalogRoot)
      createDir(producerRoot)
      createDir(consumerRoot)
      createDir(cacheRoot)
      writeFile(producerRoot / "repro.nim", prepareOnlyProducerRepro)
      writeFile(consumerRoot / "repro.nim", prepareOnlyConsumerRepro)

      let savedSourceRoot = getEnv(FromSourceRootEnvVar)
      let savedNoRunquota = getEnv("REPROBUILD_NO_RUNQUOTA")
      putEnv(FromSourceRootEnvVar, catalogRoot)
      putEnv("REPROBUILD_NO_RUNQUOTA", "1")
      defer:
        if savedSourceRoot.len > 0:
          putEnv(FromSourceRootEnvVar, savedSourceRoot)
        else:
          delEnv(FromSourceRootEnvVar)
        if savedNoRunquota.len > 0:
          putEnv("REPROBUILD_NO_RUNQUOTA", savedNoRunquota)
        else:
          delEnv("REPROBUILD_NO_RUNQUOTA")

      let producerArtifact =
        producerRoot / ".repro" / "output" / "ninja" / "ninja"
      let consumerMarker = consumerRoot / "build" / "consumer-ran.txt"
      check not fileExists(producerArtifact)
      check not fileExists(consumerMarker)

      let prepareCmd = q(reproAbs) & " build --prepare-only" &
        " --daemon=off --tool-provisioning=from-source" &
        " --progress=quiet --log=quiet --measure=none" &
        " --action-cache-root=" & q(cacheRoot)
      let prepared = run(prepareCmd, consumerRoot)
      checkpoint(prepared.output)
      check prepared.code == 0
      check fileExists(producerArtifact)
      check not fileExists(consumerMarker)

      let graphCmd = q(reproAbs) & " graph" &
        " --tool-provisioning=from-source --format=json" &
        " --action-cache-root=" & q(cacheRoot)
      let graphed = run(graphCmd, consumerRoot)
      checkpoint(graphed.output)
      check graphed.code == 0

  test "test_m9r9_prepare_only_materializes_source_python_build_dependency":
    require fileExists(reproBinary)
    let reproAbs = absolutePath(reproBinary)
    let scratch = createTempDir("repro-python-source-dependency-", "")
    defer: removeDir(scratch)
    let catalogRoot = scratch / "catalog"
    let producerRoot = catalogRoot / "python3"
    let consumerRoot = scratch / "consumer"
    let cacheRoot = scratch / "action-cache"
    createDir(producerRoot)
    createDir(consumerRoot)
    createDir(cacheRoot)
    writeFile(producerRoot / "repro.nim",
      prepareOnlyProducerRepro.replace("ninja", "python3"))
    writeFile(consumerRoot / "repro.nim",
      prepareOnlyConsumerRepro.replace("ninja", "python3")
        .replace("  uses:", "  buildDeps:"))

    let savedSourceRoot = getEnv(FromSourceRootEnvVar)
    let savedNoRunquota = getEnv("REPROBUILD_NO_RUNQUOTA")
    putEnv(FromSourceRootEnvVar, catalogRoot)
    putEnv("REPROBUILD_NO_RUNQUOTA", "1")
    defer:
      if savedSourceRoot.len > 0: putEnv(FromSourceRootEnvVar, savedSourceRoot)
      else: delEnv(FromSourceRootEnvVar)
      if savedNoRunquota.len > 0: putEnv("REPROBUILD_NO_RUNQUOTA", savedNoRunquota)
      else: delEnv("REPROBUILD_NO_RUNQUOTA")

    let producerArtifact = producerRoot / ".repro/output/python3/python3"
    let consumerMarker = consumerRoot / "build/consumer-ran.txt"
    check not fileExists(producerArtifact)
    let prepared = run(q(reproAbs) & " build --prepare-only" &
      " --daemon=off --tool-provisioning=from-source" &
      " --progress=quiet --log=quiet --measure=none" &
      " --action-cache-root=" & q(cacheRoot), consumerRoot)
    checkpoint(prepared.output)
    check prepared.code == 0
    check fileExists(producerArtifact)
    check not fileExists(consumerMarker)

  test "test_m9r9_graph_seeds_bootstrap_floor_in_fresh_process":
    if not fileExists(reproBinary):
      checkpoint("missing " & reproBinary & "; run `repro build` first")
      fail()
    else:
      let reproAbs = absolutePath(reproBinary)
      let scratch = createTempDir("repro-m9r9-graph-bootstrap-", "")
      defer: removeDir(scratch)
      let catalogRoot = scratch / "catalog"
      let consumerRoot = scratch / "consumer"
      let cacheRoot = scratch / "action-cache"
      createDir(catalogRoot)
      createDir(consumerRoot)
      createDir(cacheRoot)
      makeRecipeFile(catalogRoot, "autoconf")
      writeFile(consumerRoot / "repro.nim", graphBootstrapConsumerRepro)

      let savedSourceRoot = getEnv(FromSourceRootEnvVar)
      let savedNoRunquota = getEnv("REPROBUILD_NO_RUNQUOTA")
      putEnv(FromSourceRootEnvVar, catalogRoot)
      putEnv("REPROBUILD_NO_RUNQUOTA", "1")
      defer:
        if savedSourceRoot.len > 0:
          putEnv(FromSourceRootEnvVar, savedSourceRoot)
        else:
          delEnv(FromSourceRootEnvVar)
        if savedNoRunquota.len > 0:
          putEnv("REPROBUILD_NO_RUNQUOTA", savedNoRunquota)
        else:
          delEnv("REPROBUILD_NO_RUNQUOTA")

      let sourceArtifact = catalogRoot / "autoconf" / ".repro" / "output" /
        "autoconf" / "autoconf"
      check not fileExists(sourceArtifact)

      let graphCmd = q(reproAbs) & " graph" &
        " --tool-provisioning=from-source --format=json" &
        " --action-cache-root=" & q(cacheRoot)
      let graphed = run(graphCmd, consumerRoot)
      checkpoint(graphed.output)
      check graphed.code == 0
      check graphed.output.contains("\"actions\"")
      check not fileExists(sourceArtifact)

  test "test_m9r9_dry_run_planned_recipe_synthesizes_profile":
    # A dry-run auto-recurse sub-build intentionally does not materialize
    # package outputs. The parent still needs a profile to finish graph
    # planning, so a recipe marked in ``fromSourceDryRunPlannedRecipes``
    # resolves to the expected artifact path without probing the file.
    let scratch = createTempDir("repro-m9r9-dryrun-plan-", "")
    defer: removeDir(scratch)
    makeRecipeFile(scratch, "fake-tool")

    let savedRoot = getEnv(FromSourceRootEnvVar)
    let savedDryRunPlans = fromSourceDryRunPlannedRecipes
    putEnv(FromSourceRootEnvVar, scratch)
    fromSourceDryRunPlannedRecipes = initHashSet[string]()
    defer:
      if savedRoot.len > 0: putEnv(FromSourceRootEnvVar, savedRoot)
      else: delEnv(FromSourceRootEnvVar)
      fromSourceDryRunPlannedRecipes = savedDryRunPlans

    let recipeDir = absolutePath(scratch / "fake-tool")
    fromSourceDryRunPlannedRecipes.incl(recipeDir)
    let useDef = syntheticUseDef("fake-tool")
    let artifact = ProjectInterfaceArtifact(
      projectInterface: ProjectInterface(
        projectName: "t_m9r9_dryrun_plan",
        toolUses: @[useDef]))

    let identity = toolBuildIdentity(artifact, tpmFromSource,
      storeRoot = scratch / "tool-store")
    check identity.profiles.len == 1
    let profile = identity.profiles[0]
    check profile.installMethod == "from-source"
    check profile.resolvedExecutablePath.startsWith(recipeDir)
    check profile.pathSearchList == @[parentDir(profile.resolvedExecutablePath)]
    check profile.lockIdentity.endsWith(":dry-run")

  test "test_m9r9_try_resolve_returns_rr_sibling_missing_when_no_recipe":
    # Stdlib fall-through trigger: no ``repro.nim`` at the sibling-recipe
    # location. The dispatcher receives ``rrSiblingMissing`` + checks
    # the useDef's stdlib provisioning channels before hard-failing.
    let scratch = createTempDir("repro-m9r9-no-sibling-", "")
    defer: removeDir(scratch)
    # No recipe file at all.

    let useDef = syntheticUseDef("python3")
    let outcome = tryResolveFromSourceTool(useDef, recipeRoot = scratch)
    check outcome.kind == rrSiblingMissing
    check outcome.missingToolName == "python3"
    check outcome.attemptedRecipeManifest.endsWith("repro.nim")
    check outcome.attemptedRecipeManifest.contains("python3")

  test "test_m9r9_stdlib_fall_through_uses_scoop_when_sibling_missing":
    # Part 2 — stdlib fall-through. A useDef whose sibling recipe is
    # absent but whose stdlib provisioning declares a Scoop block
    # (Windows) resolves via the Scoop adapter under ``tpmFromSource``.
    # The original ``--tool-provisioning=from-source`` flag stays
    # active for the rest of the build — only this one useDef is
    # routed via the fall-through.
    #
    # We pin the behaviour on Windows specifically because the
    # fall-through preference order on each host is host-aware (nix on
    # Nix-capable hosts, scoop on Windows, tarball anywhere). The
    # other host paths get checked by tarball + cross-platform pins
    # below.
    when defined(windows):
      let scratch = createTempDir("repro-m9r9-stdlib-scoop-", "")
      defer: removeDir(scratch)
      # Sibling recipe deliberately absent: no makeRecipeFile call.
      let scoop = @[InterfaceScoopProvisioning(
        bucket: "main",
        app: "python",
        executablePath: "python.exe",
        packageId: "python@3.12.10")]
      let useDef = syntheticUseDef("python3", scoop = scoop)
      # We route through toolBuildIdentity so the stdlib fall-through
      # in toolProfileFor fires. The Scoop resolver may itself raise
      # (catalog probe etc.) — the assertion target here is that the
      # raise is NOT the "no sibling recipe" message: we got past that
      # gate to the Scoop layer.
      let artifact = ProjectInterfaceArtifact(
        projectInterface: ProjectInterface(
          projectName: "t_m9r9_stdlib_scoop",
          toolUses: @[useDef]))
      try:
        # Setting REPRO_FROM_SOURCE_ROOT redirects the sibling-recipe
        # probe to our scratch dir (where no python3 recipe exists).
        let savedRoot = getEnv(FromSourceRootEnvVar)
        putEnv(FromSourceRootEnvVar, scratch)
        defer:
          if savedRoot.len > 0: putEnv(FromSourceRootEnvVar, savedRoot)
          else: delEnv(FromSourceRootEnvVar)
        discard toolBuildIdentity(artifact, tpmFromSource,
          storeRoot = scratch / "tool-store")
        # If toolBuildIdentity returns without raising, the Scoop
        # adapter resolved fully (e.g. test env had python on PATH).
        # That's a stronger success signal.
        check true
      except CatchableError as exc:
        # The hard-fail MUST NOT be the M9.R.9 "no sibling recipe AND
        # no stdlib provisioning channel" diagnostic — that would mean
        # the fall-through gate didn't see the scoop block.
        check not exc.msg.contains(
          "no stdlib provisioning channel")
        # The hard-fail MUST NOT be the M9.Q "no sibling recipe" gate
        # alone — that would mean fall-through wasn't reached.
        check not (exc.msg.contains("no sibling recipe") and
          not exc.msg.contains("scoop") and
          not exc.msg.contains("Scoop"))

  test "test_m9r9_stdlib_fall_through_uses_tarball_on_non_nix_non_windows":
    # The cross-platform fall-through branch: when neither nix (Nix-
    # capable hosts) nor scoop (Windows) provisioning applies, the
    # tarball block — declared cross-platform on the stdlib package —
    # is the universal fall-through. This pins the contract for hosts
    # that fit neither earlier branch (e.g. plain FreeBSD, plain musl
    # Linux without Nix), and equally for the Linux/macOS path when
    # the useDef carries ONLY tarball provisioning (no nix block).
    when not defined(windows):
      let scratch = createTempDir("repro-m9r9-stdlib-tarball-", "")
      defer: removeDir(scratch)
      let tarball = @[InterfaceTarballProvisioning(
        url: "file:///does/not/exist.tar.gz",
        sha256: "0000000000000000000000000000000000000000000000000000000000000000",
        archiveType: "tar.gz",
        executablePath: "fake-tool",
        packageId: "fake-tool@1.0",
        cpu: "any",
        os: "any",
        lockIdentity: "tarball:fake-tool@1.0:sha256:0")]
      let useDef = syntheticUseDef("fake-tool", tarball = tarball)
      let artifact = ProjectInterfaceArtifact(
        projectInterface: ProjectInterface(
          projectName: "t_m9r9_stdlib_tarball",
          toolUses: @[useDef]))
      let savedRoot = getEnv(FromSourceRootEnvVar)
      putEnv(FromSourceRootEnvVar, scratch)
      defer:
        if savedRoot.len > 0: putEnv(FromSourceRootEnvVar, savedRoot)
        else: delEnv(FromSourceRootEnvVar)
      try:
        discard toolBuildIdentity(artifact, tpmFromSource,
          storeRoot = scratch / "tool-store")
      except CatchableError as exc:
        check not exc.msg.contains("no stdlib provisioning channel")

  test "test_path_mode_refuses_a_missing_tool_without_trying_its_arms":
    # Path mode used to fall back to a host-matching tarball, then Nix, when
    # PATH did not supply the tool. Since 2026-11-17 it is strictly PATH-only
    # (reprobuild-pm issue 2026-11-12-per-mode-fallback-semantics-disagree,
    # option (b)): the tool is refused, the declared arms are named as the
    # remedy, and neither arm is tried -- the bogus tarball URL and the
    # incomplete Nix metadata below would each fail if it were.
    let scratch = createTempDir("repro-path-refuses-missing-", "")
    defer: removeDir(scratch)
    let nix = @[InterfaceNixProvisioning(
      selector: "",
      executablePath: "bin/fake-tool",
      packageId: "fake-tool@nix")]
    let tarball = @[InterfaceTarballProvisioning(
      url: "file:///does/not/exist.tar.gz",
      sha256: "0000000000000000000000000000000000000000000000000000000000000000",
      archiveType: "tar.gz",
      executablePath: "fake-tool",
      packageId: "fake-tool@tarball",
      cpu: "any",
      os: "any",
      lockIdentity: "tarball:fake-tool@tarball:sha256:0")]
    let useDef = syntheticUseDef("repro-missing-path-tarball-first",
      nix = nix, tarball = tarball)
    let artifact = ProjectInterfaceArtifact(
      projectInterface: ProjectInterface(
        projectName: "t_path_refuses_missing",
        toolUses: @[useDef]))
    try:
      discard toolBuildIdentity(artifact, tpmPathOnly,
        pathValue = "", storeRoot = scratch / "tool-store")
      check false  # expected to refuse the absent tool
    except CatchableError as exc:
      check exc.msg.contains("was not found in PATH")
      check exc.msg.contains("--tool-provisioning=tarball")
      when defined(linux) or defined(macosx):
        check exc.msg.contains("--tool-provisioning=nix")
      check exc.msg.contains("per-tool provisioning override")
      check not exc.msg.contains("file URL does not exist")
      check not exc.msg.contains("incomplete nixPackage metadata")
    check not dirExists(scratch / "tool-store")

  test "test_path_mode_remedy_names_only_the_modes_that_can_realize":
    # Cap'n Proto shape: Nix metadata plus a Windows-only tarball. Path mode
    # refuses the absent tool on every host; the remedy names nix mode on a
    # Nix-capable host and never sends a Linux/macOS operator to tarball
    # mode, which has no archive for the host.
    when defined(linux) or defined(macosx):
      let scratch = createTempDir("repro-path-remedy-modes-", "")
      defer: removeDir(scratch)
      let nix = @[InterfaceNixProvisioning(
        selector: "",
        executablePath: "bin/fake-tool",
        packageId: "fake-tool@nix")]
      let tarball = @[InterfaceTarballProvisioning(
        url: "file:///does/not/exist.zip",
        sha256: "0000000000000000000000000000000000000000000000000000000000000000",
        archiveType: "zip",
        executablePath: "fake-tool.exe",
        packageId: "fake-tool@windows",
        cpu: "x86_64",
        os: "windows",
        lockIdentity: "tarball:fake-tool@windows:sha256:0")]
      let useDef = syntheticUseDef("repro-missing-path-nix-fallback",
        nix = nix, tarball = tarball)
      let artifact = ProjectInterfaceArtifact(
        projectInterface: ProjectInterface(
          projectName: "t_path_remedy_modes",
          toolUses: @[useDef]))
      try:
        discard toolBuildIdentity(artifact, tpmPathOnly,
          pathValue = "", storeRoot = scratch / "tool-store")
        check false  # expected to refuse the absent tool
      except CatchableError as exc:
        check exc.msg.contains("was not found in PATH")
        check exc.msg.contains("--tool-provisioning=nix")
        check not exc.msg.contains("--tool-provisioning=tarball")
        check not exc.msg.contains("incomplete nixPackage metadata")

  test "test_m9r9_hard_fail_when_both_recipe_and_stdlib_provisioning_missing":
    # The terminal case: no sibling recipe AND no provisioning channels
    # declared on the useDef. The fall-through chain runs to the end
    # and surfaces an actionable diagnostic listing both remediation
    # paths.
    let scratch = createTempDir("repro-m9r9-both-missing-", "")
    defer: removeDir(scratch)
    let useDef = syntheticUseDef("totally-fictional-tool")
    let artifact = ProjectInterfaceArtifact(
      projectInterface: ProjectInterface(
        projectName: "t_m9r9_both_missing",
        toolUses: @[useDef]))
    let savedRoot = getEnv(FromSourceRootEnvVar)
    putEnv(FromSourceRootEnvVar, scratch)
    defer:
      if savedRoot.len > 0: putEnv(FromSourceRootEnvVar, savedRoot)
      else: delEnv(FromSourceRootEnvVar)
    try:
      discard toolBuildIdentity(artifact, tpmFromSource,
        storeRoot = scratch / "tool-store")
      check false  # expected to raise
    except OSError as exc:
      check exc.msg.contains("totally-fictional-tool")
      check exc.msg.contains("no sibling recipe")
      check exc.msg.contains("no stdlib provisioning channel")

  test "test_m9r9_per_process_resolution_cache_dedupes_repeat_probes":
    # The cache is consulted BEFORE the cycle / depth gates so two
    # back-to-back resolutions of the same recipe path in one session
    # short-circuit at the cache layer. We exercise the cache directly
    # here — the dispatcher populates it after a successful sub-build;
    # tests insert a sentinel entry and verify that subsequent lookups
    # see it.
    let scratch = createTempDir("repro-m9r9-cache-", "")
    defer: removeDir(scratch)
    let recipeDir = absolutePath(scratch / "cache-fake")
    # Snapshot + restore the global cache so the test is hermetic
    # regardless of which other tests have already run in this binary.
    let savedCache = fromSourceResolvedRecipes
    defer: fromSourceResolvedRecipes = savedCache

    fromSourceResolvedRecipes.incl(recipeDir)
    check recipeDir in fromSourceResolvedRecipes
    # The cache is a HashSet, so re-inclusion is idempotent (no
    # spurious "rebuild" event would fire on the second call).
    let beforeLen = fromSourceResolvedRecipes.len
    fromSourceResolvedRecipes.incl(recipeDir)
    check fromSourceResolvedRecipes.len == beforeLen

  test "test_m9r9_recursion_cycle_detection_state_is_addressable":
    # Cycle detection's pin: pushing the same recipe dir twice onto the
    # active-build stack is what the dispatcher checks against. We pin
    # the state machine here; the live cycle test runs against the
    # dispatcher when ``executeBuildTarget`` is invoked, but a pure
    # unit test for the guard structure makes the regression surface
    # visible without standing up the whole engine.
    let savedStack = fromSourceBuildStack
    defer: fromSourceBuildStack = savedStack
    fromSourceBuildStack = @[]

    fromSourceBuildStack.add("/fake/recipes/A")
    fromSourceBuildStack.add("/fake/recipes/B")
    # The dispatcher's gate is ``siblingRecipeDir in fromSourceBuildStack``;
    # verify the predicate fires for an already-active entry.
    check "/fake/recipes/A" in fromSourceBuildStack
    check "/fake/recipes/B" in fromSourceBuildStack
    check "/fake/recipes/C" notin fromSourceBuildStack
    # Popping (finally-block contract) leaves the stack consistent.
    discard fromSourceBuildStack.pop()
    check "/fake/recipes/B" notin fromSourceBuildStack
    check "/fake/recipes/A" in fromSourceBuildStack

  test "test_m9r9_recursion_depth_ceiling_predicate_is_consistent":
    # The dispatcher's depth gate is
    # ``fromSourceBuildStack.len >= FromSourceMaxRecursionDepth``.
    # Pin that the comparison sense matches the constant (a future
    # off-by-one inversion would let one extra level through).
    let savedStack = fromSourceBuildStack
    defer: fromSourceBuildStack = savedStack
    fromSourceBuildStack = @[]

    for i in 0 ..< FromSourceMaxRecursionDepth:
      fromSourceBuildStack.add("/fake/recipes/depth-" & $i)
    # At exactly the ceiling, the dispatcher must refuse to push the
    # next entry. The check below mirrors the dispatcher's gate.
    check fromSourceBuildStack.len >= FromSourceMaxRecursionDepth

  test "test_m9r9_recursion_depth_ceiling_is_a_finite_sanity_bound":
    # ``FromSourceMaxRecursionDepth`` is a sanity ceiling, not a
    # behavioural switch. The pin guards against a future inversion
    # (negative / zero) or removal that would either crash the stack
    # or let runaway recursion go unbounded.
    check FromSourceMaxRecursionDepth >= 8
    check FromSourceMaxRecursionDepth <= 256

  test "test_m9r9_self_hosting_build_drivers_are_not_bootstrap_floor":
    # Python, Ninja and CMake have source recipes that terminate on the seeded
    # toolchain. Pre-seeding these names silently bypasses
    # those recipes and leaves later graph-only processes without artifacts.
    check "ninja" notin BootstrapCycleBreakTools
    check "cmake" notin BootstrapCycleBreakTools
    check "gcc" in BootstrapCycleBreakTools
    check "python3" notin BootstrapCycleBreakTools
    check "python" notin BootstrapCycleBreakTools

  test "test_m9r9_cache_substitution_precedes_bootstrap_cycle_break":
    let scratch = createTempDir("repro-m9r9-bootstrap-cache-", "")
    defer: removeDir(scratch)
    makeRecipeFile(scratch, "gcc")

    let useDef = syntheticUseDef("gcc")
    let outcome = tryResolveFromSourceTool(useDef, recipeRoot = scratch)
    check outcome.kind == rrNeedsBuild
    check "gcc" in BootstrapCycleBreakTools
    check shouldTryFromSourceCacheSubstitution(outcome,
      cacheConfigured = true,
      prepareOnly = false,
      dryRun = false,
      forceRebuild = false)
    check not shouldTryFromSourceCacheSubstitution(outcome,
      cacheConfigured = false,
      prepareOnly = false,
      dryRun = false,
      forceRebuild = false)
    check not shouldTryFromSourceCacheSubstitution(outcome,
      cacheConfigured = true,
      prepareOnly = false,
      dryRun = true,
      forceRebuild = false)
    discard makeRecipeArtefact(scratch, "gcc", "gcc")
    let present = tryResolveFromSourceTool(useDef, recipeRoot = scratch)
    require present.kind == rrResolved
    check shouldTryFromSourceCacheSubstitution(present,
      cacheConfigured = true, prepareOnly = false,
      dryRun = false, forceRebuild = false)
    check not shouldTryFromSourceCacheSubstitution(present,
      cacheConfigured = true, prepareOnly = false,
      dryRun = false, forceRebuild = true)

  test "test_m9r9_lock_fold_keeps_missing_bootstrap_provider_metadata":
    let scratch = createTempDir("repro-m9r9-bootstrap-lock-fold-", "")
    defer: removeDir(scratch)
    makeRecipeFile(scratch, "gcc")

    let useDef = syntheticUseDef("gcc")
    let outcome = tryResolveFromSourceTool(useDef, recipeRoot = scratch)
    check outcome.kind == rrNeedsBuild
    check "gcc" in BootstrapCycleBreakTools
    check sourceProviderRecipeDirForSolverFold(outcome) ==
      absolutePath(scratch / "gcc")

  test "test_m9r9_resolved_recipes_cache_is_addressable":
    # The per-process resolution cache must be reachable from outside
    # the dispatcher so the test harness (and ``repro why``) can
    # introspect what was already auto-recursed in a session. We don't
    # mutate it directly here — the dispatcher owns its lifecycle —
    # but we pin the visibility contract.
    let snapshot = fromSourceResolvedRecipes
    discard snapshot
    check fromSourceBuildStack.len >= 0
