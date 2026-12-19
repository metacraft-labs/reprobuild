import std/[os, osproc, sequtils, streams, strtabs, strutils, tempfiles, times, unittest, uri]
import repro_core/process_env
import repro_test_support/reasoned_skip

proc serveDir(dir: string): tuple[server: Process, base: string] =
  ## A loopback HTTP server for `dir`, and its base URL. A fetch takes
  ## http(s) only (SEC-866), so the fixtures are served, not `file://`.
  let server = startProcess("python3", args = ["-u", "-m", "http.server",
    "--bind", "127.0.0.1", "0", "--directory", dir],
    options = {poStdErrToStdOut, poUsePath})
  let line = server.outputStream.readLine()
  let at = line.find("port ")
  doAssert at >= 0, "the fixture server did not report its port: " & line
  (server, "http://127.0.0.1:" & line[at + 5 .. ^1].split(' ')[0])

proc stop(server: Process) =
  server.terminate()
  discard server.waitForExit()
  server.close()

when defined(reproProviderMode):
  import std/options
  import repro_core
  import repro_core/cargo_lock as coreCargo
  import repro_core/hackage_closure as coreHackage
  import repro_project_dsl/cargo_vendor as dslCargo
  import repro_project_dsl/hackage_vendor as dslHackage
  import repro_project_dsl/npm_vendor as dslNpm
  import repro_standard_provider/conventions/cargo_vendor_action as provCargo
  import repro_core/ambient_execution
  from repro_core/paths import tarOperand
  import repro_project_dsl
  import repro_dsl_stdlib/constructors
  import repro_standard_provider/conventions/fetch_action
  import repro_dsl_stdlib/operations/pinned_fetch
  import repro_dsl_stdlib/adapters/rust_target_sysroot
  import nimcrypto/sha2

  proc expectedFetchEnv(): seq[(string, string)] =
    when defined(macosx):
      @[("LD_LIBRARY_PATH", ""), ("DYLD_LIBRARY_PATH", "")]
    elif defined(posix):
      @[("LD_LIBRARY_PATH", "")]
    else:
      @[]

  type ConstructorKind = enum
    ckCmake,
    ckMeson,
    ckAutotools

  proc dummyRequest(projectRoot, packageName: string): ProviderGraphRequest =
    ProviderGraphRequest(
      kind: prkGraphInvocation,
      providerArtifactId: "test-provider",
      entryPointId: packageName & ".root",
      entryPointBodyHash: "test-body",
      reason: girExplicitUserRequest,
      arguments: projectRoot,
      namespace: "project")

  proc extractActions(fragment: GraphFragment): seq[BuildActionDef] =
    for node in fragment.nodes:
      if node.kind == gnkAction:
        result.add(decodeBuildActionPayload(toBytes(node.payload)))

  proc findById(actions: openArray[BuildActionDef]; id: string): BuildActionDef =
    for action in actions:
      if action.id == id:
        return action
    raise newException(ValueError, "action not found: " & id)

  proc constructorActions(projectRoot, packageName: string;
                          kind: ConstructorKind): seq[BuildActionDef] =
    let pkg = PackageDef(
      packageName: packageName,
      sourceFile: projectRoot / "repro.nim",
      hasDevEnv: false,
      devEnvBodyHash: "",
      toolUses: @[])
    let fragment = buildPackageFragment(
      pkg,
      dummyRequest(projectRoot, packageName),
      proc() =
        case kind
        of ckCmake:
          discard cmake_package(srcDir = "src")
        of ckMeson:
          discard meson_package(srcDir = "src")
        of ckAutotools:
          discard autotools_package(srcDir = "src"),
      includeDefault = false)
    extractActions(fragment)

  proc registerTestFetch(packageName: string; hashAlg = dshaSha256) =
    registerFetchSpec(
      packageName = packageName,
      url = "https://example.invalid/source.tar.gz",
      gitRevision = "",
      hashAlg = hashAlg,
      hashHex = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
      kind = dfkTarball,
      extractStrip = 1,
      extractedRoot = "")

  proc customSynthActions(projectRoot, packageName: string):
      seq[BuildActionDef] =
    let pkg = PackageDef(
      packageName: packageName,
      sourceFile: projectRoot / "repro.nim",
      hasDevEnv: false,
      devEnvBodyHash: "",
      toolUses: @[])
    let fragment = buildPackageFragment(
      pkg,
      dummyRequest(projectRoot, packageName),
      proc() =
        resetDslPortShellStateForPackage(packageName)
        let state = beginBuildBlock(packageName, "executable", "probe")
        try:
          shell "mkdir -p $out/bin"
        finally:
          endBuildBlock(state)
        synthesizeCustomShellBuildActions(packageName),
      includeDefault = false)
    extractActions(fragment)

  proc executeArgv(argv: seq[string]): int =
    # Exercise emitted shell bytes directly; full engine reuse has a separate
    # integration probe. Inherit the test environment's declared host tools.
    let process = uncontrolledStartProcess(findExe(argv[0]), args = argv[1 .. ^1],
      options = {poParentStreams})
    try:
      result = process.waitForExit()
    finally:
      process.close()

  proc executeFetch(action: BuildActionDef): int =
    for argument in action.call.arguments:
      if argument.name == "argv":
        let argv = argument.encodedValue.split('\x1f')
        doAssert argv.len == 3
        return executeArgv(argv)
    raise newException(ValueError, "fetch has no argv")

  proc fetchFor(root, packageName: string; emitter: int;
                spec: DslFetchSpec): BuildActionDef =
    resetDslPortFetchState()
    registerFetchSpec(packageName, spec.url, spec.gitRevision, spec.hashAlg,
      spec.hashHex, spec.kind, spec.extractStrip, spec.extractedRoot)
    if emitter == 4:
      return emitFetchAction(root, packageName, spec)
    let actions =
      if emitter == 3: customSynthActions(root, packageName)
      else: constructorActions(root, packageName, ConstructorKind(emitter))
    for action in actions:
      if "-fetch-" in action.id:
        return action
    raise newException(ValueError, "missing emitted fetch action")

  proc servedUrl(base, servedRoot, path: string): string =
    ## `path`'s URL on the loopback server that serves `servedRoot`.
    base & "/" & relativePath(path, servedRoot).replace('\\', '/').split('/').mapIt(
      encodeUrl(it, usePlus = false)).join("/")

  proc dataFetchSpec(root, base, servedRoot: string): DslFetchSpec =
    let source = root / "payload"
    writeFile(source, "fetch-stamp-regression\n")
    DslFetchSpec(url: servedUrl(base, servedRoot, source),
      hashAlg: dshaSha256, hashHex: ($sha256.digest(readFile(source))).toLowerAscii(),
      kind: dfkDataFile, extractStrip: 0, extractedRoot: "src")

suite "constructor auxiliary tool identities":
  test "Meson timestamp refresh runs with only its declared shell tools":
    when defined(reproProviderMode):
      let root = createTempDir("repro-meson-refresh-tools-", "")
      defer: removeDir(root)
      writeFile(root / "repro.nim", "discard\n")
      let action = constructorActions(root, "refreshTools", ckMeson).findById(
        "meson-refresh-generated-mtime-refreshTools")
      check "sh" in action.toolIdentityRefs
      check "touch" in action.toolIdentityRefs
      when not defined(windows):
        let binDir = root / "bin"
        createDir(binDir)
        for name in action.toolIdentityRefs:
          let tool = findExe(name)
          require tool.len > 0
          createSymlink(tool, binDir / name)
        createDir(root / "build")
        let generated = root / "build" / "build.ninja"
        writeFile(generated, "# unchanged generated rules\n")
        setLastModificationTime(generated, fromUnix(1_700_000_000))
        let before = getLastModificationTime(generated)
        var argv: seq[string]
        for argument in action.call.arguments:
          if argument.name == "argv":
            argv = argument.encodedValue.split('\x1f')
        require argv.len == 3
        let environment = inheritedEnvTable()
        environment["PATH"] = binDir
        let execution = uncontrolledExecCmdEx(quoteShellCommand(argv),
          env = environment, workingDir = root)
        checkpoint execution.output
        check execution.exitCode == 0
        check readFile(generated) == "# unchanged generated rules\n"
        check getLastModificationTime(generated) > before
    else:
      skip()

suite "constructor fetch tool identities":
  test "verified unchanged fetches preserve consumer stamp timestamps":
    when defined(reproProviderMode):
      let root = createTempDir("repro-fetch-stamp-reuse-", "")
      let srv = serveDir(root)
      defer:
        srv.server.stop()
        resetDslPortFetchState()
        removeDir(root)
      for emitter in 0 .. 4:
        let project = root / $emitter
        createDir(project)
        writeFile(project / "repro.nim", "package stampReuse:\n  discard\n")
        let spec = dataFetchSpec(project, srv.base, root)
        let action = fetchFor(project, "stampReuse" & $emitter, emitter, spec)
        check not action.cacheable
        require executeFetch(action) == 0
        let stamp = action.outputs[0]
        require fileExists(project / "src" / "source")
        check readFile(project / "src" / "source") == "fetch-stamp-regression\n"
        setLastModificationTime(stamp, fromUnix(1_700_000_000))
        let before = getLastModificationTime(stamp)
        writeFile(project / "src" / "source", "locally damaged extraction")
        require executeFetch(action) == 0
        check readFile(project / "src" / "source") == "fetch-stamp-regression\n"
        check getLastModificationTime(stamp) == before
    else:
      skip()

  test "changed fetch programs update stamps and malformed stamps are repaired":
    when defined(reproProviderMode):
      let root = createTempDir("repro-fetch-stamp-identity-", "")
      let srv = serveDir(root)
      defer:
        srv.server.stop()
        resetDslPortFetchState()
        removeDir(root)
      for emitter in 0 .. 4:
        let project = root / $emitter
        createDir(project)
        writeFile(project / "repro.nim", "package stampIdentity:\n  discard\n")
        var spec = dataFetchSpec(project, srv.base, root)
        let action = fetchFor(project, "stampIdentity" & $emitter, emitter, spec)
        require executeFetch(action) == 0
        let stamp = action.outputs[0]
        let original = readFile(stamp)
        # A different URL with identical verified bytes still changes the
        # acquisition contract. The cached archive remains valid and local.
        spec.url.add("-new-location")
        let changed = fetchFor(project, "stampIdentity" & $emitter, emitter, spec)
        setLastModificationTime(stamp, fromUnix(1_700_000_000))
        let before = getLastModificationTime(stamp)
        require executeFetch(changed) == 0
        check getLastModificationTime(stamp) != before
        check readFile(stamp) != original
        let expected = readFile(stamp)
        for malformed in ["", "wrong\n", expected & "extra\n", expected & "tail"]:
          writeFile(stamp, malformed)
          require executeFetch(changed) == 0
          check readFile(stamp) == expected
        removeFile(stamp)
        require executeFetch(changed) == 0
        check readFile(stamp) == expected
    else:
      skip()

  test "failed verification leaves the previous stamp and extraction untouched":
    when defined(reproProviderMode):
      let root = createTempDir("repro-fetch-stamp-failure-", "")
      let srv = serveDir(root)
      defer:
        srv.server.stop()
        resetDslPortFetchState()
        removeDir(root)
      for emitter in 0 .. 4:
        let project = root / $emitter
        createDir(project)
        writeFile(project / "repro.nim", "package stampFailure:\n  discard\n")
        let spec = dataFetchSpec(project, srv.base, root)
        let action = fetchFor(project, "stampFailure" & $emitter, emitter, spec)
        require executeFetch(action) == 0
        let stamp = action.outputs[0]
        let expected = readFile(stamp)
        setLastModificationTime(stamp, fromUnix(1_700_000_000))
        let before = getLastModificationTime(stamp)
        writeFile(project / ".repro" / "fetch" / (spec.hashHex & ".tar"), "bad archive")
        check executeFetch(action) != 0
        check getLastModificationTime(stamp) == before
        check readFile(stamp) == expected
        check readFile(project / "src" / "source") == "fetch-stamp-regression\n"
    else:
      skip()

  test "archive replay preserves stamps but changed extraction settings invalidate them":
    when defined(reproProviderMode):
      let root = createTempDir("repro-fetch-stamp-archive-", "")
      let srv = serveDir(root)
      defer:
        srv.server.stop()
        resetDslPortFetchState()
        removeDir(root)
      createDir(root / "vendor" / "outer" / "inner")
      writeFile(root / "vendor" / "outer" / "inner" / "payload", "archive payload\n")
      let archive = root / "source.tar"
      var createArgs = @["tar"]
      when defined(windows):
        createArgs.add("--force-local")
      createArgs.add(@["-cf", tarOperand(archive), "-C", tarOperand(root / "vendor"), "outer"])
      require executeArgv(createArgs) == 0
      for emitter in 0 .. 4:
        let project = root / $emitter
        createDir(project)
        writeFile(project / "repro.nim", "package archiveStamp:\n  discard\n")
        var spec = DslFetchSpec(url: servedUrl(srv.base, root, archive),
          hashAlg: dshaSha256, hashHex: ($sha256.digest(readFile(archive))).toLowerAscii(),
          kind: dfkTarball, extractStrip: 1, extractedRoot: "src")
        let action = fetchFor(project, "archiveStamp" & $emitter, emitter, spec)
        require executeFetch(action) == 0
        let stamp = action.outputs[0]
        let original = readFile(stamp)
        setLastModificationTime(stamp, fromUnix(1_700_000_000))
        let before = getLastModificationTime(stamp)
        require executeFetch(action) == 0
        check getLastModificationTime(stamp) == before
        check readFile(project / "src" / "inner" / "payload") == "archive payload\n"
        spec.extractStrip = 2
        let changed = fetchFor(project, "archiveStamp" & $emitter, emitter, spec)
        require executeFetch(changed) == 0
        check readFile(project / "src" / "payload") == "archive payload\n"
        check not dirExists(project / "src" / "inner")
        check readFile(stamp) != original
        check getLastModificationTime(stamp) != before

        let invalidArchive = project / "invalid.tar"
        writeFile(invalidArchive, "valid hash, invalid tar")
        spec.url = servedUrl(srv.base, root, invalidArchive)
        spec.hashHex = ($sha256.digest(readFile(invalidArchive))).toLowerAscii()
        let failed = fetchFor(project, "archiveStamp" & $emitter, emitter, spec)
        check executeFetch(failed) != 0
        check not fileExists(failed.outputs[0])
        check readFile(project / "src" / "payload") == "archive payload\n"
    else:
      skip()

  test "CMake, Meson, and Autotools declare every shell command tool":
    when defined(reproProviderMode):
      resetDslPortFetchState()
      defer:
        resetDslPortFetchState()
      let root = getTempDir() / "repro-constructor-fetch-tool-refs"
      if dirExists(root):
        removeDir(root)
      createDir(root)
      defer:
        if dirExists(root):
          removeDir(root)
      writeFile(root / "repro.nim", "package fetchToolRefsTest:\n  discard\n")

      let cases = [
        ("cmakeFetchTest", ckCmake, "cmake-fetch-cmakeFetchTest"),
        ("mesonFetchTest", ckMeson, "meson-fetch-mesonFetchTest"),
        ("autotoolsFetchTest", ckAutotools,
          "autotools-fetch-autotoolsFetchTest"),
      ]
      let expected = @["sh", "rm", "mkdir", "curl", "mv", "sha256sum",
        "tar", "gzip"]
      check shellFetchToolIdentityRefs(@["b3sum"],
        copiesDataFile = true) ==
          @["sh", "rm", "mkdir", "curl", "mv", "b3sum",
            "cp"]
      check shellFetchToolIdentityRefs(@["sha256sum"],
        archiveUrl = "https://example.invalid/source.tar.xz?mirror=1") ==
          @["sh", "rm", "mkdir", "curl", "mv", "sha256sum", "tar", "xz"]
      for (packageName, kind, actionId) in cases:
        registerTestFetch(packageName)
        let action = findById(constructorActions(root, packageName, kind),
          actionId)
        check action.toolIdentityRefs == expected
        check action.env.filterIt(it[0] != "OUT_MIRROR") == expectedFetchEnv()
        check action.dependencyPolicy == automaticMonitorPolicy()
        for other in constructorActions(root, packageName, kind):
          if other.id != actionId:
            check ("LD_LIBRARY_PATH", "") notin other.env
    else:
      skip()

  test "custom-shell synthesis declares every fetch command tool":
    when defined(reproProviderMode):
      const PackageName = "customFetchTest"
      resetDslPortFetchState()
      resetDslPortShellStateForPackage(PackageName)
      defer:
        resetDslPortFetchState()
        resetDslPortShellStateForPackage(PackageName)
      let root = getTempDir() / "repro-custom-fetch-tool-refs"
      if dirExists(root):
        removeDir(root)
      createDir(root)
      defer:
        if dirExists(root):
          removeDir(root)
      writeFile(root / "repro.nim", "package customFetchTest:\n  discard\n")

      registerTestFetch(PackageName)
      let action = findById(customSynthActions(root, PackageName),
        "ccpp-fetch-" & PackageName)
      check action.toolIdentityRefs ==
        @["sh", "rm", "mkdir", "curl", "mv", "sha256sum", "tar", "gzip"]
      check action.env.filterIt(it[0] != "OUT_MIRROR") == expectedFetchEnv()
      check action.dependencyPolicy == automaticMonitorPolicy()
    else:
      skip()

  test "standard fetch isolates its loader paths for every source kind":
    when defined(reproProviderMode):
      let root = createTempDir("repro-standard-fetch-env-", "")
      defer: removeDir(root)
      for kind in DslFetchKind:
        let spec = DslFetchSpec(
          url: "https://example.invalid/source.tar.gz",
          gitRevision: "v1",
          hashAlg: dshaSha256,
          hashHex: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
          kind: kind,
          extractStrip: 1)
        let action = emitFetchAction(root, "standardFetchEnv", spec)
        check action.env == expectedFetchEnv()
        check action.dependencyPolicy == automaticMonitorPolicy()
        check not action.cacheable
    else:
      skip()

  test "BLAKE3 fetch commands and identities select b3sum together":
    when defined(reproProviderMode):
      resetDslPortFetchState()
      let root = createTempDir("repro-blake3-fetch-", "")
      defer:
        resetDslPortFetchState()
        removeDir(root)
      writeFile(root / "repro.nim", "package blake3FetchTest:\n  discard\n")
      for kind in ConstructorKind:
        let packageName = "blake3Fetch" & $kind
        registerTestFetch(packageName, dshaBlake3)
        var checked = false
        for action in constructorActions(root, packageName, kind):
          if "b3sum" notin action.toolIdentityRefs:
            continue
          checked = true
          check "b2sum" notin action.toolIdentityRefs
          check "blake3sum" notin action.toolIdentityRefs
          check "| b3sum -c --quiet -" in action.call.arguments[0].encodedValue
          check "b2sum -a" notin action.call.arguments[0].encodedValue
        check checked
    else:
      skip()

# The declared network escape hatch (`buildAction(networkEscapeHatch = ...)`):
# a shell fetch edge downloads a source named by a pinned digest and checks
# the digest before anything reads it, so it stays `netDenied` and declares
# the hatch, with the one justification `shell_fetch` holds. Without it the
# run-time enforcement of `netDenied` refuses curl's first connect (its
# resolver's, to 127.0.0.53:53, measured on the rust-std fetch edge).
#
# Falsifying mutation: dropping `networkEscapeHatch` from any one emitter
# fails the first case for the emitters it builds, and the second case for
# every emitter (its count of hatches falls below its count of fetch edges).
suite "shell fetch edges declare the network escape hatch":
  test "every fetch edge an emitter builds carries the shell fetch hatch":
    when defined(reproProviderMode):
      resetDslPortFetchState()
      let root = createTempDir("repro-fetch-hatch-", "")
      defer:
        resetDslPortFetchState()
        removeDir(root)
      writeFile(root / "repro.nim", "package fetchHatchTest:\n  discard\n")
      check ShellFetchNetworkEscapeHatch ==
        "downloads a pinned archive and verifies it against its SHA-256 " &
        "before anything reads it"
      check shellFetchNetworkEscapeHatch("sha256sum") ==
        ShellFetchNetworkEscapeHatch
      check "BLAKE3" in shellFetchNetworkEscapeHatch("b3sum")
      check "SHA-256" notin shellFetchNetworkEscapeHatch("b3sum")
      var checked = 0
      for alg in [dshaSha256, dshaBlake3]:
        # SEC-866: the standard library registers its hatch under a reserved
        # tag, which a recipe's own action is refused.
        let want = StdlibFetchHatchTag &
          shellFetchNetworkEscapeHatch(sourceFetchHashTool(alg))
        # 0 .. 2 the CMake, Meson and Autotools constructors, 3 the custom
        # shell synthesis, 4 the standard provider's fetch edge.
        for emitter in 0 .. 4:
          let packageName = "fetchHatch" & $emitter & $alg
          let spec = DslFetchSpec(
            url: "https://example.invalid/source.tar.gz", hashAlg: alg,
            hashHex: "0123456789abcdef0123456789abcdef" &
              "0123456789abcdef0123456789abcdef",
            kind: dfkTarball, extractStrip: 1)
          let action = fetchFor(root, packageName, emitter, spec)
          checkpoint action.id
          check action.networkEscapeHatch == want
          inc checked
          if emitter <= 2:
            # The hatch is the fetch edge's alone: a constructor's build
            # edges never reach the network.
            for other in constructorActions(root, packageName,
                ConstructorKind(emitter)):
              if other.id != action.id:
                check other.networkEscapeHatch.len == 0
      let pinned = emitPinnedFetchAction(root, "fetchHatchPinned",
        PinnedArchive(name: "src", url: "https://example.invalid/a.tar.gz",
          sha256: "0123456789abcdef0123456789abcdef" &
            "0123456789abcdef0123456789abcdef",
          kind: pakTarball, stripComponents: 1), root / "src")
      check pinned.networkEscapeHatch ==
        StdlibFetchHatchTag & ShellFetchNetworkEscapeHatch
      let rustStd = emitRustStdFetchAction(root, "fetchHatchRust",
        "x86_64-unknown-linux-musl")
      check rustStd.networkEscapeHatch ==
        StdlibFetchHatchTag & ShellFetchNetworkEscapeHatch
      check checked == 10
    else:
      skip("the fetch emitters are compiled only into the provider build " &
        "(-d:reproProviderMode)")

  test "every shell fetch emitter in the sources declares the hatch":
    # The emitters this suite cannot build without a whole workspace (the
    # Go, Node, Cabal and Cargo constructors, the vendor edges, the DSL
    # port's): every `buildAction` that takes the shell fetch runtime
    # environment is a shell fetch edge, and declares the hatch beside it.
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    var sites = 0
    for path in walkDirRec(repoRoot / "libs"):
      if not path.endsWith(".nim") or "/src/" notin path.replace('\\', '/'):
        continue
      let text = readFile(path)
      let fetchEdges = text.count("env = shellFetchRuntimeEnv()")
      if fetchEdges == 0:
        continue
      checkpoint path
      # A spec's edge takes `sourceFetchNetworkEscapeHatch(spec)`, which is
      # empty for a vendored `file:./` source (it needs no network).
      check text.count("networkEscapeHatch = shellFetchNetworkEscapeHatch") +
        text.count("networkEscapeHatch = sourceFetchNetworkEscapeHatch(") ==
        fetchEdges
      # SEC-866: each one registers the hatch as the standard library's, the
      # only spelling a recipe's own action is refused.
      check text.count("stdlibFetchHatch = true") == fetchEdges
      sites += fetchEdges
    # Anti-vacuity: the fifteen emitters of 2026-12-16 (agents 0f894e0405).
    check sites >= 15

when defined(reproProviderMode):
  proc argvOf(action: BuildActionDef): seq[string] =
    for argument in action.call.arguments:
      if argument.name == "argv":
        return argument.encodedValue.split('\x1f')

  proc sq0(text: string): string =
    ## An independent single quoting, not the helper under test.
    "'" & text.replace("'", "'\\''") & "'"

  proc fetchRunsFor(root, url: string): seq[tuple[name: string;
      action: BuildActionDef; expect: seq[string]]] =
    ## Every standard-library fetch edge (SEC-866), built under `root` with
    ## `url`: 5 emitters, 4 constructors, git, pinned_fetch and the four
    ## vendor edges. Each entry carries the values its script must quote.
    let zero = repeat('0', 64)
    var runs: seq[tuple[name: string; action: BuildActionDef;
                        expect: seq[string]]]
    let spec = DslFetchSpec(url: url, hashAlg: dshaSha256, hashHex: zero,
      kind: dfkTarball, extractStrip: 1, extractedRoot: "")
    # cmake, meson, autotools, the custom-shell synthesis, the provider.
    for emitter in 0 .. 4:
      let action = fetchFor(root, "n2e" & $emitter, emitter, spec)
      runs.add(("emitter " & $emitter, action, @[url, action.outputs[0]]))
    for (name, emit) in [("cabal", cabalSourceFetchAction),
                         ("cargo", cargoSourceFetchAction),
                         ("go", goSourceFetchAction),
                         ("node", nodeSourceFetchAction)]:
      resetDslPortFetchState()
      registerFetchSpec("n2" & name, url, "", dshaSha256, zero, dfkTarball,
        1, "")
      let action = emit("n2" & name, root, "src").get
      runs.add((name, action, @[url, action.outputs[0]]))
    block git:
      resetDslPortFetchState()
      var gitSpec = spec
      gitSpec.kind = dfkGitArchive
      gitSpec.gitRevision = repeat('a', 40)
      registerFetchSpec("n2git", url, gitSpec.gitRevision, dshaSha256, zero,
        dfkGitArchive, 1, "")
      let action = emitFetchAction(root, "n2git", gitSpec)
      runs.add(("git", action, @[url, action.outputs[0]]))
    block pinned:
      resetBuildActionRegistry()
      let action = emitPinnedFetchAction(root, "n2", PinnedArchive(name: "src",
        url: url, sha256: zero, kind: pakTarball, stripComponents: 1),
        root / "dist" / "src")
      runs.add(("pinned", action, @[url, action.outputs[0]]))
    writeFile(coreCargo.cargoVendorManifestPath(root),
      "# repro cargo vendor manifest v2\n")
    let cargoVendor = dslCargo.emitCargoVendorAction(root, "n2cv", @[], "", "")
    runs.add(("cargo vendor", cargoVendor, @[cargoVendor.outputs[0]]))
    writeFile(provCargo.cargoVendorManifestPath(root),
      "# repro cargo vendor manifest v2\n")
    let providerVendor = provCargo.emitCargoVendorAction(root, "n2pv", @[], "", "")
    runs.add(("provider cargo vendor", providerVendor,
      @[providerVendor.outputs[0]]))
    writeFile(coreHackage.hackageVendorManifestPath(root),
      coreHackage.HackageVendorManifestHeader & "\n")
    let hackage = dslHackage.emitHackageVendorAction(root, "n2h", @[], "", "")
    runs.add(("hackage vendor", hackage, @[hackage.outputs[0]]))
    writeFile(dslNpm.npmBuildClosureManifestPath(root), "")
    let npm = dslNpm.emitNpmVendorAction(root, "n2n", "", "")
    runs.add(("npm vendor", npm, @[npm.outputs[0]]))
    runs

suite "every fetch emitter quotes every value (SEC-866 N2)":
  test "a hostile root and URL reach each emitter as single-quoted words, and nothing runs":
    when defined(reproProviderMode):
      # The project root's NAME and the URL both carry a command substitution,
      # a backtick, a single quote and a trailing backslash (`${IFS}`, not a
      # space: a URL takes no whitespace). Each emitter must spell them as one
      # single-quoted word -- checked against an independent quoting, not the
      # helper under test -- and running its script must never create MARK.
      proc sq(text: string): string = "'" & text.replace("'", "'\\''") & "'"
      let base = createTempDir("sec866-n2-", "")
      defer: removeDir(base)
      let mark = base / "MARK"
      let payload = "$(touch${IFS}" & mark & ")`touch${IFS}" & mark & "`'q\\"
      let root = base / ("e" & payload)
      createDir(root)
      writeFile(root / "repro.nim", "package n2:\n  discard\n")
      let url = "https://x.invalid/u" & payload
      let runs = fetchRunsFor(root, url)
      # 5 emitters + 4 constructors + git + pinned + 4 vendor edges.
      check runs.len == 15
      for run in runs:
        checkpoint run.name
        let argv = argvOf(run.action)
        require argv.len == 3
        # The provider resolves `sh` with findExe, which follows its link.
        check argv[0].extractFilename in ["sh", "bash"]
        check argv[1] == "-c"
        for value in run.expect:
          checkpoint value
          check sq(value) in argv[2]
        discard uncontrolledExecCmdEx(quoteShellCommand(["sh", "-c", argv[2]]),
          workingDir = root)
        check not fileExists(mark)
      # The vendor edges wrote their configuration at the hostile root itself:
      # every path stayed one word (on POSIX a backslash is kept, not made '/').
      check fileExists(coreCargo.cargoConfigDir(root) / "config.toml")
      check fileExists(coreHackage.hackageCabalDir(root) / "config")
      # The rust sysroot takes no recipe value, but its paths are quoted the
      # same way.
      let rust = emitRustStdFetchAction(root, "n2rust", "x86_64-unknown-linux-musl")
      check sq(rust.outputs[0]) in argvOf(rust)[2]
      check sq(root / "sys") in rustSysrootMergeScript("1.0.0",
        "x86_64-unknown-linux-musl", root / "ex", root / "sys")
    else:
      skip("the fetch emitters are compiled only into the provider build " &
        "(-d:reproProviderMode)")

  test "a newline in any fetch value is refused before a script exists":
    when defined(reproProviderMode):
      let zero = repeat('0', 64)
      for (url, rev, hex, root) in [
          ("https://x.invalid/a\nb", "", zero, ""),
          ("https://x.invalid/r.git", "v1\nv2", zero, ""),
          ("https://x.invalid/a", "", zero[0 ..< 63] & "\n", ""),
          ("https://x.invalid/a", "", zero, "src\nx")]:
        checkpoint url & " | " & rev & " | " & root
        resetDslPortFetchState()
        expect ValueError:
          registerFetchSpec("n2nl", url, rev, dshaSha256, hex,
            (if rev.len > 0: dfkGitArchive else: dfkTarball), 1, root)
    else:
      skip("the fetch emitters are compiled only into the provider build " &
        "(-d:reproProviderMode)")

suite "every fetch edge checks the paths it changes (SEC-866)":
  test "a linked .repro stops every fetch edge before it changes anything":
    when defined(reproProviderMode):
      # Every edge keeps its cache or vendor tree under `<root>/.repro`. That
      # directory becomes a link to one outside the project: each of the
      # fifteen scripts must stop, naming the link, and leave the outside
      # directory exactly as it was.
      let base = createTempDir("sec866-r2-", "")
      defer: removeDir(base)
      let root = base / "proj"
      createDir(root)
      writeFile(root / "repro.nim", "package r2:\n  discard\n")
      let runs = fetchRunsFor(root, "https://x.invalid/u.tar")
      check runs.len == 15
      let outside = base / "outside"
      createDir(outside)
      writeFile(outside / "keep", "k")
      # The emitters created `.repro` as a real directory.
      require dirExists(root / ".repro") and not symlinkExists(root / ".repro")
      removeDir(root / ".repro")
      createSymlink(outside, root / ".repro")
      for run in runs:
        checkpoint run.name
        let (output, code) = uncontrolledExecCmdEx(
          quoteShellCommand(["sh", "-c", argvOf(run.action)[2]]),
          workingDir = root)
        checkpoint output
        check code != 0
        check "is a symbolic link" in output
        var seen: seq[string]
        for path in walkDirRec(outside, yieldFilter = {pcFile, pcDir,
            pcLinkToFile, pcLinkToDir}, relative = true):
          seen.add path
        check seen == @["keep"]
    else:
      skip("the fetch emitters are compiled only into the provider build " &
        "(-d:reproProviderMode)")

  test "the npm vendor edge checks its paths on the up-to-date branch too":
    when defined(reproProviderMode):
      # An empty manifest is up to date as soon as the stamp holds the
      # edge's token, so the script takes the branch that only clears the
      # npm cache's `_logs`. That directory, made a link to one outside the
      # project, must stop the script before anything in it is removed.
      let base = createTempDir("sec866-r2npm-", "")
      defer: removeDir(base)
      let root = base / "proj"
      createDir(root)
      writeFile(root / "repro.nim", "package r2n:\n  discard\n")
      writeFile(dslNpm.npmBuildClosureManifestPath(root), "")
      let script = argvOf(dslNpm.emitNpmVendorAction(root, "r2n", "", ""))[2]
      let at = script.find("\"repro-npm-vendor-v1:")
      require at >= 0
      let token = script[at + 1 ..< script.find('"', at + 1)]
      let npmCache = dslNpm.npmPrivateCacheDir(root)
      createDir(npmCache)
      writeFile(dslNpm.npmVendorStampPath(root), token & "\n")
      let outside = base / "logs-elsewhere"
      createDir(outside)
      writeFile(outside / "keep", "k")
      createSymlink(outside, npmCache / "_logs")
      proc run(): tuple[output: string, code: int] =
        let (o, c) = uncontrolledExecCmdEx(
          quoteShellCommand(["sh", "-c", script]), workingDir = root)
        (o, c)
      let linked = run()
      checkpoint linked.output
      check linked.code != 0
      check "is a symbolic link" in linked.output
      check fileExists(outside / "keep")
      # CONTROL: with `_logs` a real directory, the same script takes the
      # up-to-date branch, succeeds and clears it.
      removeFile(npmCache / "_logs")
      createDir(npmCache / "_logs")
      writeFile(npmCache / "_logs" / "old.log", "x")
      let real = run()
      checkpoint real.output
      check real.code == 0
      check "up to date" in real.output
      check not fileExists(npmCache / "_logs" / "old.log")
    else:
      skip("the fetch emitters are compiled only into the provider build " &
        "(-d:reproProviderMode)")

  test "files written into an extracted tree are checked at run time":
    when defined(reproProviderMode):
      # The vendor edges write into directories that came out of an archive
      # or a checkout; each such write is preceded by `repro_nolink` on its
      # own path, and each configuration file is in the static guard.
      let base = createTempDir("sec866-r2cfg-", "")
      defer: removeDir(base)
      let root = base / "proj"
      createDir(root)
      writeFile(root / "repro.nim", "package r2c:\n  discard\n")
      let runs = fetchRunsFor(root, "https://x.invalid/u.tar")
      for run in runs:
        let script = argvOf(run.action)[2]
        case run.name
        of "cargo vendor", "provider cargo vendor":
          checkpoint run.name
          # The command right before each write is the run-time check of
          # that same file.
          var writes = 0
          var at = script.find("printf '{\"files\"")
          while at >= 0:
            let before = script[0 ..< at]
            let call = before.rfind("repro_nolink ")
            check call >= 0
            if call >= 0:
              let tail = before[call .. ^1]
              check tail.endsWith("/.cargo-checksum.json\"; ")
              check tail.count("; ") == 1
            inc writes
            at = script.find("printf '{\"files\"", at + 1)
          check writes >= 1
          check sq0(coreCargo.cargoConfigDir(root) / "config.toml") in script
        of "hackage vendor":
          checkpoint run.name
          check ("if [ -L " & sq0(coreHackage.hackageCabalDir(root) / "config")) in script
        else: discard
      # The configuration files themselves, linked: the edge stops before
      # writing through them.
      let target = base / "outside-config"
      writeFile(target, "untouched")
      for (name, path) in [("hackage vendor",
                            coreHackage.hackageCabalDir(root) / "config"),
                           ("cargo vendor",
                            coreCargo.cargoConfigDir(root) / "config.toml")]:
        checkpoint name
        createDir(parentDir(path))
        if fileExists(path) or symlinkExists(path): removeFile(path)
        createSymlink(target, path)
        for run in runs:
          if run.name == name:
            let (output, code) = uncontrolledExecCmdEx(
              quoteShellCommand(["sh", "-c", argvOf(run.action)[2]]),
              workingDir = root)
            checkpoint output
            check code != 0
            check "is a symbolic link" in output
        check readFile(target) == "untouched"
        removeFile(path)
    else:
      skip("the fetch emitters are compiled only into the provider build " &
        "(-d:reproProviderMode)")

  test "the rust sysroot wrapper quotes its run-time paths with repro_sq":
    when defined(reproProviderMode):
      # The host rustc and the sysroot are learned when the script runs, so
      # the wrapper script it writes must get them as single-quoted words
      # built at run time, never wrapped in hand-written quotes.
      let merge = rustSysrootMergeScript("1.0.0", "x86_64-unknown-linux-musl",
        "/srv/ex", "/srv/sys")
      check ShellQuoteFunction in merge
      check "\"$(repro_sq \"$HOST_RUSTC\")\"" in merge
      check "\"$(repro_sq \"$OUT\")\"" in merge
      check "'$HOST_RUSTC'" notin merge
      check "'$OUT'" notin merge
    else:
      skip("the fetch emitters are compiled only into the provider build " &
        "(-d:reproProviderMode)")

  test "paths an edge creates inside its own cache are checked at run time":
    when defined(reproProviderMode):
      # An npm archive's download path is known only from the manifest: a
      # scope directory in the download cache that is a link must stop the
      # edge before `mkdir -p` creates anything through it.
      let base = createTempDir("sec866-r2cache-", "")
      defer: removeDir(base)
      let root = base / "proj"
      createDir(root)
      writeFile(root / "repro.nim", "package r2k:\n  discard\n")
      writeFile(dslNpm.npmBuildClosureManifestPath(root),
        "node_modules/@s/p " & repeat('0', 64) &
        " https://x.invalid/@s/p/-/p-1.0.0.tgz\n")
      let script = argvOf(dslNpm.emitNpmVendorAction(root, "r2k", "", ""))[2]
      let outside = base / "scope-elsewhere"
      createDir(outside)
      createDir(dslNpm.npmVendorCacheDir(root))
      createSymlink(outside, dslNpm.npmVendorCacheDir(root) / "@s")
      let (output, code) = uncontrolledExecCmdEx(
        quoteShellCommand(["sh", "-c", script]), workingDir = root)
      checkpoint output
      check code != 0
      check "is a symbolic link" in output
      var seen: seq[string]
      for path in walkDirRec(outside, yieldFilter = {pcFile, pcDir,
          pcLinkToFile, pcLinkToDir}, relative = true):
        seen.add path
      check seen.len == 0
      # The cargo and hackage edges check their run-time cache paths before
      # any test or command follows them.
      for run in fetchRunsFor(root, "https://x.invalid/u.tar"):
        let text = argvOf(run.action)[2]
        proc before(first, second: string): bool =
          let a = text.find(first)
          let b = text.find(second)
          a >= 0 and b >= 0 and a < b
        case run.name
        of "cargo vendor":
          checkpoint run.name
          check before("repro_nolink " & sq0(coreCargo.cargoVendorCacheDir(root)) &
            " \"$repro_crate.part\"", "if [ -f \"$repro_crate\" ]")
          check before("\"$repro_gitco\"; repro_nolink", "if [ ! -d \"$repro_gitco\" ]")
        of "provider cargo vendor":
          checkpoint run.name
          check before("repro_nolink " & sq0(provCargo.cargoVendorCacheDir(root)) &
            " \"$repro_crate.part\"", "if [ -f \"$repro_crate\" ]")
        of "hackage vendor":
          checkpoint run.name
          check before(" \"$repro_cached.part\"; ", "if [ -f \"$repro_cached\" ]")
        else: discard
    else:
      skip("the fetch emitters are compiled only into the provider build " &
        "(-d:reproProviderMode)")
