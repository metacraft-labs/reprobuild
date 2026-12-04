## The `bash` the engine provisions into the store root on Linux x86_64 is an
## image the monitor can observe, so a monitored edge that runs it publishes
## its record and the next build is served from the cache.
##
## The monitor enters a program by preloading its shim through the dynamic
## loader (`LD_PRELOAD`). A statically linked program has no loader to
## preload into (`ET_EXEC` without `PT_INTERP`), so io-mon reports
## `uninjectable image` for it, the engine grades the edge's capture as an
## unknown-scope loss, refuses to publish it, and disables the action cache
## for the rest of the build. The catalog's `bash` arm for Linux x86_64 used
## to be such a static build (robxu9/bash-static), so under
## `--tool-provisioning=tarball` no edge that ran `bash` was ever cached.
##
## What it checks, against the catalog's own pinned arms realized by the
## engine's own tarball realizer (`resolveTarballTool`) into a dedicated
## store root:
##   * the realized `bash` is dynamically linked: its `PT_INTERP` is the
##     loader in the realized `gcc` prefix (the catalog's Linux C toolchain,
##     which carries the C library), its run path names that prefix's C
##     library directory, and every absolute entry lies inside the store
##     root; it starts and reports its version;
##   * a monitored engine edge (`runBuild`, automatic monitor policy, full
##     capture as the `sh` tool declares) runs the realized `bash -c` with
##     `PATH` holding only the realized `bash`. It succeeds; the monitor
##     entered it (vacuity: its reads include the relocated C library); its
##     trace carries no monitor-loss refusal; and every access the monitor
##     saw lies inside a logical root of the invocation, by the engine's own
##     `computePortableFingerprint`;
##   * a second build of the same graph, with the output removed so the edge
##     is not merely up to date, is served from the cache (`asCacheHit`), and
##     restores the same bytes. This is the issue's effect, measured: with
##     the static build the first edge is refused and the second build runs
##     it again.
##
## Falsifying mutation, run: restoring the robxu9/bash-static arm in
## `packages/bash.nim` fails the interpreter check (no `PT_INTERP`), the
## vacuity check (the only read the monitor reports is the bash image), the
## monitor-loss checks (the `cache-skip-monitor-loss` trace event and the
## result's `cachePublishSkipReason`, `reasons=monitor-loss`) and the
## cache-hit check (`asSucceeded`, the edge ran again). io-mon's own
## `uninjectable image` diagnostic reaches neither the trace nor the
## result, so the test does not look for it.
##
## An `LD_PRELOAD` the test process inherited (a session's command tracer)
## reaches the actions too, because the engine passes it on. The read check
## leaves out the preloaded file and the loader's lookups of the libraries it
## names under its own run path, and nothing else, as
## `t_store_root_rustc_links_through_the_store_root_c_driver` does. The
## cache-hit check cannot be exempted that way: a preload that reads entropy
## in its constructor (agent-harbor's `libah_command_trace_shim.so` calls
## `getrandom` for its hash-map keys) makes the edge `unblessed-entropy`
## whatever bash does. Run the test where no such preload is injected, for
## example as `systemd-run --user --wait --pipe` from a traced session. bash
## itself emits no entropy record: measured with io-mon's text events on the
## relocated bash, whose `getrandom` calls (the loader's `security_init` and
## `__ptmalloc_init`) all run before the monitor's shim is initialized.
##
## Network: the first run on an empty store downloads the C toolchain (about
## 100 MB), the bash archive and `patchelf`, each verified against its pinned
## SHA-256. `REPRO_CONFORMANCE_STORE` names a store root that survives
## between runs; otherwise one under this checkout's `build/` is used and
## kept, so the downloads happen once.
##
## No mocks: the catalog's packages, the engine's realizer and build engine,
## the graph-built monitor and shim, a real bash. Linux x86_64 only: it is the
## one host whose `bash` arm is relocated onto the store root's C library.

import std/[os, strutils, unittest]

import repro_core/ambient_execution

import repro_build_engine
from repro_core/dependency_gathering import automaticMonitorGatheringPolicy
import repro_core/input_check_policy
import repro_project_dsl
import repro_project_dsl/install_mirror_relocation
import repro_interface_artifacts
import repro_tool_profiles
import repro_tool_profiles/tarball_conformance
# Imported for its effect: it registers every catalog package with a tarball
# arm, `bash` and `gcc` among them.
import repro_dsl_stdlib/catalog_tarball_packages
import repro_dsl_stdlib/linux_toolchain_pin
import repro_test_support
import repro_test_support/reasoned_skip
import repro_local_store/portable_fingerprint

const
  OutsideRoots = "outside every logical root"

proc toolUseFor(packageName: string): InterfaceToolUse =
  ## The tool use a recipe declaring `uses: "<packageName>"` gets, from the
  ## registered stdlib package.
  doAssert CatalogTarballModules.len > 0
  let iface = toProjectInterface(PackageDef(
    packageName: "storeRootBash",
    nativeBuildDeps: @[PackageUseDef(rawConstraint: packageName,
      packageSelector: packageName, executableName: packageName,
      depKind: "native")]), registeredPackages())
  doAssert iface.toolUses.len == 1
  iface.toolUses[0]

proc realize(packageName: string; storeRoot: string):
    tuple[prefix, executable: string] =
  ## Realize the package's Linux x86_64 arm through the engine's tarball
  ## realizer.
  var use = toolUseFor(packageName)
  var chosen: seq[InterfaceTarballProvisioning]
  for arm in use.tarballProvisioning:
    if armMatchesTarget(arm, "linux", "x86_64"):
      chosen.add(arm)
  doAssert chosen.len > 0, "no Linux x86_64 arm of " & packageName
  use.tarballProvisioning = @[chosen[0]]
  let profile = resolveTarballTool(use, storeRoot / "tool-store")
  (profile.selectedStorePath, profile.resolvedExecutablePath)

proc inside(path, root: string): bool =
  ## Whether `path` lies in `root`, both normalized (the monitor reports
  ## paths as the program spelled them).
  let p = normalizedPath(path)
  let r = normalizedPath(root).strip(leading = false, chars = {'/'})
  p == r or p.startsWith(r & "/")

type AmbientPreload = object
  ## One library of an `LD_PRELOAD` this test process inherited, and what
  ## the loader looks up on its behalf: each library it names
  ## (`DT_NEEDED`), in each absolute directory of its own run path.
  library: string
  needed: seq[string]
  runPaths: seq[string]

proc ambientPreloads(): seq[AmbientPreload] =
  ## The engine passes `LD_PRELOAD` on to the actions, so the monitor sees
  ## the preload's loads beside bash's. They belong to the session that runs
  ## the test, not to bash. Empty without a preload.
  for entry in getEnv("LD_PRELOAD").replace(' ', ':').split(':'):
    if entry.len == 0 or not fileExists(entry):
      continue
    let facts = readElfRuntimeFacts(entry)
    var preload = AmbientPreload(library: normalizedPath(entry),
      needed: facts.needed)
    for dir in facts.runPaths:
      if dir.startsWith("/"):
        preload.runPaths.add(dir)
    result.add(preload)

proc loadedForPreload(path: string; preloads: seq[AmbientPreload]): bool =
  ## Whether `path` is a preloaded library, or the loader's lookup of a
  ## library a preload names under a directory of that preload's run path.
  ## Any other file in those directories is NOT covered.
  for preload in preloads:
    if normalizedPath(path) == preload.library:
      return true
    if path.extractFilename in preload.needed:
      for dir in preload.runPaths:
        if path.inside(dir):
          return true
  false

suite "the store-root bash":
  when not (defined(linux) and defined(amd64)):
    test "is relocated on Linux x86_64 only":
      skip("the catalog relocates bash onto the store root's C library " &
        "on Linux x86_64 only")
  else:
    let storeRoot = absolutePath(getEnv("REPRO_CONFORMANCE_STORE",
      "build" / "test-store" / "store-root-bash"))
    createDir(storeRoot)
    let gcc = realize("gcc", storeRoot)
    let bash = realize("bash", storeRoot)

    test "is dynamically linked against the store root's C library":
      check gcc.prefix.inside(storeRoot)
      check bash.prefix.inside(storeRoot)
      let facts = readElfRuntimeFacts(bash.executable)
      require facts.isElf and facts.parsed
      checkpoint("PT_INTERP " & facts.interpreter & "; run path " &
        facts.runPaths.join(":") & "; needed " & facts.needed.join(","))
      # A static image has neither a loader nor a library to load: the
      # monitor's shim has nothing to enter through.
      check facts.interpreter == gcc.prefix / LinuxToolchainLoader
      check (gcc.prefix / LinuxToolchainRuntimeDir) in facts.runPaths
      for entry in facts.runPaths:
        if entry.startsWith("/"):
          check entry.inside(storeRoot)
      let version = uncontrolledExecCmdEx(
        quoteShellCommand([bash.executable, "--version"]))
      checkpoint(version.output)
      check version.exitCode == 0
      check "GNU bash" in version.output

    test "a monitored bash edge publishes its record and the next build hits":
      let base = absolutePath("build" / "test-tmp" /
        "t_store_root_bash_edge_is_observed_and_cached" /
        testCaseScratchSlug())
      if dirExists(base):
        removeDir(base)
      let project = base / "project"
      createDir(project / "out")
      writeFile(project / "in.txt", "store-root bash\n")
      let preloads = ambientPreloads()
      for preload in preloads:
        checkpoint("ambient preload left out of the read check: " &
          preload.library & " (its lookups of " & preload.needed.join(", ") &
          " under " & preload.runPaths.join(":") & "); it also reaches the " &
          "action, so an entropy read in it makes the cache-hit check fail")
      let tools = prepareMonitorTools(getCurrentDir(), base / "monitor",
        "store-root-bash")
      putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
      # Builtins only: the edge runs bash and nothing else, so the image the
      # monitor has to enter is the store-root bash itself.
      let script = "IFS= read -r line < in.txt; " &
        "printf '%s, observed\\n' \"$line\" > out/greeting.txt"
      let edge = action("bash-greeting",
        @[bash.executable, "-c", script],
        cwd = project, inputs = @["in.txt"],
        outputs = @["out/greeting.txt"], cacheable = true,
        actionCachePolicy = ffpHybrid,
        dependencyPolicy = automaticMonitorGatheringPolicy(),
        env = @["PATH=" & bash.executable.parentDir],
        governingLockIdentity = lockIdentityOutsideSolvedGraph())
      var config = BuildEngineConfig(
        cacheRoot: base / "cache",
        runQuotaCliPath: tools.monitorCliPath,
        monitorCliPath: tools.monitorCliPath,
        monitorCliArgs: tools.monitorCliArgs,
        maxParallelism: 1'u32,
        stdoutLimit: 256 * 1024,
        stderrLimit: 256 * 1024,
        bypassRunQuota: true)
      config.portableRoots = declaredFilesystemRoots(project, base / "work",
        storeRoot = storeRoot, outRoot = project / "out")

      proc traceOf(run: BuildRunResult; id: string): seq[string] =
        for entry in run.trace:
          if entry.actionId == id:
            result.add(entry.event & " " & entry.detail)

      let first = runBuild(graph([edge]), config)
      require first.results.len == 1
      let res = first.results[0]
      let events = traceOf(first, res.id)
      checkpoint("first build: status " & $res.status & ", exit " &
        $res.exitCode & "\nstderr: " & res.stderr & "\ntrace:\n  " &
        events.join("\n  "))
      var reads: seq[string]
      for path in res.evidence.monitorReads:
        reads.add(path)
      checkpoint("monitor reads:\n  " & reads.join("\n  "))
      require res.status == asSucceeded
      check readFile(project / "out" / "greeting.txt") ==
        "store-root bash, observed\n"
      # Vacuity guard: the shim entered bash, so the loader's reads of the
      # relocated C library were observed.
      var sawLibc = false
      for path in reads:
        if path.inside(gcc.prefix / LinuxToolchainRuntimeDir):
          sawLibc = true
      check sawLibc
      # No monitor loss: the issue's refusal, by its trace event and by the
      # reason the engine records on the result when it skips publication.
      for line in events:
        check not line.startsWith("cache-skip-monitor-loss")
      checkpoint("publication skip reason: " & res.cachePublishSkipReason)
      check res.cachePublishSkipReason.len == 0
      # Every access lies inside a logical root of this invocation, by the
      # engine's own classification, less the engine's shim and a session
      # preload.
      var kept, probes, enumerations: seq[string]
      proc keep(path: string): bool =
        path != tools.shim and not path.loadedForPreload(preloads)
      for path in reads:
        if keep(path): kept.add(path)
      for path in res.evidence.monitorProbes:
        if keep(path): probes.add(path)
      for path in res.evidence.monitorDirectoryEnumerations:
        if keep(path): enumerations.add(path)
      let verdict = computePortableFingerprint(config.portableRoots,
        [res.id], project, [], [], kept, probes, enumerations)
      checkpoint("read check: " & verdict.reason)
      check verdict.portable
      check OutsideRoots notin verdict.reason

      # The record was published: a second build of the same graph, with
      # the output gone so the edge is not merely up to date, restores it
      # from the cache instead of running bash again.
      removeFile(project / "out" / "greeting.txt")
      let second = runBuild(graph([edge]), config)
      require second.results.len == 1
      let again = second.results[0]
      checkpoint("second build: status " & $again.status & "\ntrace:\n  " &
        traceOf(second, again.id).join("\n  "))
      check again.status == asCacheHit
      check readFile(project / "out" / "greeting.txt") ==
        "store-root bash, observed\n"
