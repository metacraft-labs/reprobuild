when defined(reproProviderMode):
  proc providerBodyHash(pkg: PackageDef): string =
    pkg.packageName & ".build.v1"

  proc rootEntryPointId(pkg: PackageDef): string =
    pkg.packageName & ".root"

  proc devEnvEntryPointId(pkg: PackageDef): string =
    devEnvIntrospectionEntryPointId(pkg.packageName)

  proc sanitizeNodePart(value: string): string =
    for ch in value:
      if ch in {'a' .. 'z'} or ch in {'A' .. 'Z'} or ch in {'0' .. '9'} or
          ch in {'-', '_', '.'}:
        result.add(ch)
      else:
        result.add('_')
    if result.len == 0:
      result = "node"

  proc effectiveDevEnvBodyHash(pkg: PackageDef): string =
    if pkg.devEnvBodyHash.len > 0:
      return pkg.devEnvBodyHash

    # Constructors can append tool requirements after parsePackageDef's
    # implicit-dev-env hash pass. Hash the final floor here as well so those
    # packages never expose a manifest entry with an empty body hash.
    var floorRepr = pkg.packageName & ".dev-env.implicit-floor.v1\n"
    for useDef in pkg.allToolUses():
      floorRepr.add(useDef.rawConstraint & "\x1f" & useDef.packageSelector &
        "\x1f" & useDef.executableName & "\x1f" &
        useDef.policyPath.join("/") & "\x1f" & useDef.gateVariant & "\x1f" &
        useDef.gateValue & "\n")
    stableHashHex(floorRepr)

  proc providerManifest(pkg: PackageDef; providerArtifactId: string;
                        foreachDefs: openArray[ProviderForeachDef]):
      ProviderManifest =
    result = ProviderManifest(
      providerArtifactId: providerArtifactId,
      protocolVersion: ProviderProtocolVersion,
      entryPoints: @[
        GraphEntryPointDescriptor(
          id: rootEntryPointId(pkg),
          kind: gpkProjectRoot,
          stableName: pkg.packageName,
          bodyHash: providerBodyHash(pkg),
          argumentSchemaId: "reprobuild.project-root.v1",
          outputSchemaId: "reprobuild.graph-fragment.v1")
      ])
    # Every provider exposes dev-env introspection, so ``repro exec`` /
    # ``repro shell`` / the direnv hook can always resolve an environment.
    # An explicit ``devEnv:`` block contributes shell ops / tasks / services
    # on top of the ``uses:`` toolchain floor; a ``uses:``-only recipe gets
    # the floor alone; a build-only recipe with neither gets the base
    # environment (no activity, no tools). ``effectiveDevEnvBodyHash`` is
    # content-derived in all three cases, so the entry has a stable id and
    # body hash.
    result.entryPoints.add(GraphEntryPointDescriptor(
      id: devEnvEntryPointId(pkg),
      kind: gpkDevEnvIntrospection,
      stableName: pkg.packageName & ":dev-env",
      bodyHash: effectiveDevEnvBodyHash(pkg),
      argumentSchemaId: "reprobuild.dev-env-request.v1",
      outputSchemaId: "reprobuild.dev-env-result.v1"))
    for def in foreachDefs:
      result.entryPoints.add(GraphEntryPointDescriptor(
        id: def.id,
        kind: gpkStructuralIteratorBody,
        stableName: def.stableName,
        bodyHash: def.bodyHash,
        argumentSchemaId: "reprobuild.foreach-member.v1",
        outputSchemaId: "reprobuild.graph-fragment.v1"))

  proc actionNode(namespace, id: string): string =
    namespace & ":action:" & sanitizeNodePart(id)

  proc outputNode(namespace, actionId, output: string): string =
    namespace & ":output:" & sanitizeNodePart(actionId) & ":" &
      sanitizeNodePart(output)

  proc serviceNode(namespace, serviceName: string): string =
    ## Shared-Development-Services L1 — the ``gnkService`` node id.
    ## Mirrors ``actionNode`` / ``outputNode``: namespace-scoped and
    ## sanitised, so two packages in one namespace with the same service
    ## name collide loudly rather than silently sharing a node.
    namespace & ":service:" & sanitizeNodePart(serviceName)

  proc defaultBuildActionNode(namespace: string): string =
    namespace & ":metadata:default-build-action"

  proc buildTargetNode(namespace, name: string): string =
    namespace & ":metadata:build-target:" & sanitizeNodePart(name)

  proc targetExportTableNode(namespace: string): string =
    ## Named-Targets M1: single metadata node id under which the
    ## project-scoped target-export table travels.
    namespace & ":metadata:target-export-table"

  proc addChildSpecsFromInputs(fragment: var GraphFragment) =
    for input in fragment.evaluationInputs:
      if input.kind != gevDirectoryEnumeration or
          input.memberEntryPointId.len == 0:
        continue
      let root =
        if input.memberArgumentRoot.len > 0: input.memberArgumentRoot
        else: input.identity
      for member in input.directoryMembers:
        fragment.childEntryPoints.add(GraphEntryPointInvocationSpec(
          entryPointId: input.memberEntryPointId,
          entryPointBodyHash: input.memberEntryPointBodyHash,
          arguments: root / member,
          namespace: fragment.namespace,
          stableName: input.memberEntryPointId & ":" & member))

  # -------------------------------------------------------------------------
  # Completion files of the executables a ``cli:`` section describes.
  #
  # When a package builds an executable whose declaration has a ``cli:``
  # section with ``nim c``, the compile also writes nim-entrypoints' entry
  # list (``-d:entrypointsManifest=<file>``, an optional output: a program
  # that does not use nim-entrypoints writes none), and a completion edge
  # writes the program's Bash, Zsh, Fish and PowerShell completion files
  # from the program's name and that list (``completion_files``). The edge
  # depends on the compile only for the list; it never reads or runs the
  # binary, so a binary the build host cannot run gets its files too.
  #
  # Which compile builds the executable: the ``nim c`` (or ``cpp`` /
  # ``objc``) call whose ``--out:`` names a file called the executable's
  # binary name (with ``.exe`` on Windows), in any directory. That is how a
  # recipe spells it whatever constructor it uses (``nim.c``,
  # ``nim_executable``, the typed ``nim.c(output = ...)``). An executable no
  # Nim compile of this fragment builds gets no edge: its program cannot
  # write the list, and whether it answers clispec's completion protocol is
  # not something the description says. Two compiles of one executable are
  # refused, naming both: they would write one set of files.
  #
  # Executables without a ``cli:`` section are left exactly as they were, so
  # neither their compiles' keys nor the graph around them move.
  #
  # The files go to ``build/completions/<binary>/``, the list to
  # ``build/entrypoints/<binary>.entrypoints.json``, both under the recipe
  # root, and under ``build@<triple>/`` instead of ``build/`` for a
  # ``--target`` build (``targetKeyedOutputName``, the rule the target's
  # compile outputs follow), so a cross build and a native build of one
  # recipe never write or read each other's; the edge's id is
  # ``<compile id>.completion-files``, and it joins every collection and
  # aggregate that lists the compile, so a build of those collections makes
  # the files with the binary.
  #
  # A packaging producer asks for the files of each executable it installs
  # (``cliCompletionFilesOf``, called from the ``build:`` body, before the
  # pass after it), which creates the edge then; the pass after the body
  # finds it already there. When the producer installs the executable under
  # another name than its program's, the scripts must complete that name, so
  # it gets a second edge, ``<compile id>.completion-files.<name>``, writing
  # files for that name into the same directory.

  const
    CompletionFilesBuiltin = "completionFiles"
    EntryListDefine = "entrypointsManifest"

  proc completionBuildDir(): string =
    ## ``build``, or ``build@<triple>`` under ``--target``.
    targetKeyedOutputName("build")

  proc completionEntryListPath(binaryName: string): string =
    ## Where the compile of ``binaryName`` writes its entry list, relative
    ## to the recipe root.
    completionBuildDir() & "/entrypoints/" & binaryName & ".entrypoints.json"

  proc completionFilesDir(binaryName: string): string =
    ## Where the completion files of ``binaryName`` are written, relative to
    ## the recipe root.
    completionBuildDir() & "/completions/" & binaryName

  proc completionFilesActionId(compileId: string; program = ""): string =
    ## The id of the completion edge of the compile ``compileId``; with
    ## ``program``, of the edge writing files for that other name.
    if program.len == 0: compileId & ".completion-files"
    else: compileId & ".completion-files." & program

  proc isNimCompile(action: BuildActionDef): bool =
    action.call.executableName == "nim" and
      action.call.subcommand in ["c", "cpp", "objc"]

  proc nimCompileOutput(action: BuildActionDef): string =
    ## The ``--out:`` of a Nim compile, as the call spells it.
    for arg in action.call.arguments:
      if arg.name == "output":
        return arg.encodedValue
    ""

  proc binaryBaseName(path: string): string =
    ## ``path``'s file name without the ``.exe`` a Windows compile adds.
    result = extractFilename(path.replace('\\', '/'))
    if result.toLowerAscii.endsWith(".exe"):
      result.setLen(result.len - 4)

  proc respelledFromCwd(action: BuildActionDef; rootRelative,
                        projectRoot: string): string =
    ## ``rootRelative`` (relative to the recipe root) spelled as ``action``
    ## must spell it: relative to the directory the action runs in, which is
    ## where Nim resolves a relative define value and the engine a relative
    ## output.
    let cwd =
      if action.cwdKind == acwdRecipeRoot: ""
      else: action.cwdCustomPath
    if cwd.len == 0 or cwd == ".":
      rootRelative
    elif cwd.isAbsolute:
      relativePath(projectRoot / rootRelative, cwd, '/')
    else:
      relativePath(rootRelative, cwd, '/')

  proc addEntryListDefine(action: var BuildActionDef; value: string) =
    ## Appends ``-d:<EntryListDefine>=<value>`` to a Nim compile's defines,
    ## once: a second call with the same value changes nothing.
    let define = EntryListDefine & "=" & value
    for arg in action.call.arguments.mitems:
      if arg.name == "defines":
        if define in arg.encodedValue.split('\x1f'):
          return
        arg.encodedValue =
          if arg.encodedValue.len == 0: define
          else: arg.encodedValue & "\x1f" & define
        return
    # The call recorded no defines at all: add the argument with the
    # spelling the ``nim`` tool declares for it (``-d:``, concatenated).
    action.call.arguments.add(PublicCliArg(name: "defines",
      nimType: "seq[string]", kind: cpkFlag, alias: "-d:",
      format: cafConcat, placement: capAfterSubcommand, repeated: true,
      encodedValue: define))

  proc cliProgramOf(pkg: PackageDef; exe: ExecutableDef): string =
    ## The program name of ``exe``'s ``cli:`` section, or "" when it has
    ## none. Whether it has one, and the name its description gives, come
    ## from the ``package`` macro's registration: a section of root-scope
    ## parameters alone yields no ``exe.commands``.
    for entry in registeredCliPrograms():
      if entry.packageName == pkg.packageName and
          entry.executable == exe.exportName:
        return entry.program
    ""

  proc exeBinaryName(exe: ExecutableDef): string =
    if exe.binaryName.len > 0: exe.binaryName else: exe.exportName

  proc completionCompileIndex(exe: ExecutableDef; binaryName: string): int =
    ## The registry index of the one Nim compile building ``binaryName``, or
    ## -1 when none does. Two are refused, naming both.
    var compiles: seq[int]
    for i in 0 ..< buildActionRegistry.len:
      let action = buildActionRegistry[i]
      if action.isNimCompile and
          binaryBaseName(action.nimCompileOutput) == binaryName:
        compiles.add(i)
    if compiles.len == 0:
      return -1
    if compiles.len > 1:
      var ids: seq[string]
      for i in compiles:
        ids.add(buildActionRegistry[i].id)
      raise newException(ValueError, "executable " & exe.exportName &
        " (`" & binaryName & "`) has a `cli:` section, so its compile " &
        "gets a completion edge, but " & $compiles.len & " Nim compiles " &
        "build a file of that name: " & ids.join(", ") & ". Build it " &
        "once, or give the other binaries other names.")
    compiles[0]

  proc registeredActionIndex(id: string): int =
    for i in 0 ..< buildActionRegistry.len:
      if buildActionRegistry[i].id == id:
        return i
    -1

  proc ensureCompletionEdge(exe: ExecutableDef; at: int; binaryName,
                            program, idProgram, projectRoot: string):
      CliCompletionFileSet =
    ## The completion edge writing ``program``'s files for the compile at
    ## registry index ``at`` (and the entry-list define on that compile),
    ## created on the first call and returned as it is on later ones.
    if not validCompletionProgram(program):
      raise newException(ValueError, "executable " & exe.exportName &
        ": its program name `" & program & "` cannot name completion " &
        "files")
    let compileId = buildActionRegistry[at].id
    let entryList = completionEntryListPath(binaryName)
    block compile:
      var action = buildActionRegistry[at]
      let fromCwd = action.respelledFromCwd(entryList, projectRoot)
      action.addEntryListDefine(fromCwd)
      if fromCwd notin action.optionalOutputs:
        action.optionalOutputs.add(fromCwd)
      buildActionRegistry[at] = action
    let outDir = completionFilesDir(binaryName)
    result.program = program
    var outputs: seq[string]
    for shell in CompletionShells:
      let name = completionFileName(shell, program)
      outputs.add(outDir & "/" & name)
      result.files.add(CliCompletionFile(shell: $shell,
        path: outDir & "/" & name, fileName: name))
    let completionId = completionFilesActionId(compileId, idProgram)
    let existing = registeredActionIndex(completionId)
    if existing >= 0:
      result.edge = buildActionRegistry[existing]
      return
    let call = publicCliCall(BuiltinPackageName, CompletionFilesBuiltin,
      "write", BuiltinPackageName & "." & CompletionFilesBuiltin & ".write",
      [cliArg("program", program), cliArg("entryList", entryList),
       cliArg("outDir", outDir)])
    result.edge = buildAction(completionId, call, deps = [compileId],
      outputs = outputs, cacheable = true,
      dependencyPolicy = automaticMonitorPolicy())

  proc joinCompileTargets(compileId, completionId: string) =
    ## Adds ``completionId`` to every collection and aggregate that lists
    ## the compile ``compileId``.
    for target in buildTargetRegistry.mitems:
      if target.kind != btkTarget and compileId in target.actions and
          completionId notin target.actions:
        target.actions.add(completionId)
    for target in collectionRegistry.mitems:
      if compileId in target.actions and completionId notin target.actions:
        target.actions.add(completionId)

  proc cliCompletionFilesOf*(packageName, binaryPath, installedName: string):
      CliCompletionFileSet {.dynOrStatic.} =
    ## The completion files of the executable of ``packageName`` (the package
    ## whose ``build:`` body is running when empty) that a build writes to
    ## ``binaryPath``, for a packaging producer that installs it as
    ## ``installedName`` (".exe" ignored; empty = its own name). Empty
    ## (``program == ""``) when no executable of the package is built under
    ## that file name, when it has no ``cli:`` section, or when no Nim
    ## compile builds it. Creates the completion edge when it does not exist
    ## yet, so the producer can order its staging after it; the scripts and
    ## file names are for ``installedName``, which is the command a user
    ## types. Call it from a ``build:`` body, after the executable's compile.
    let name =
      if packageName.len > 0: packageName else: currentOwningPackage()
    let binaryName = binaryBaseName(binaryPath)
    if name.len == 0 or binaryName.len == 0:
      return
    for pkg in registeredPackages():
      if pkg.packageName != name:
        continue
      for exe in pkg.executables:
        if exe.exeBinaryName != binaryName:
          continue
        let program = cliProgramOf(pkg, exe)
        if program.len == 0:
          continue
        let at = completionCompileIndex(exe, binaryName)
        if at < 0:
          return
        let installed =
          if installedName.len > 0: binaryBaseName(installedName)
          else: program
        let idProgram = if installed == program: "" else: installed
        return ensureCompletionEdge(exe, at, binaryName, installed,
          idProgram, currentProviderProjectRoot)
      return

  proc addCompletionEdges(pkg: PackageDef; projectRoot: string) =
    ## Gives each ``cli:`` executable that a Nim compile of this fragment
    ## builds its entry-list define and its completion edge (see above), and
    ## puts every completion edge of a compile, including those a producer
    ## asked for, into the compile's collections and aggregates. Mutates the
    ## action and target registries; runs after the ``build:`` body, while
    ## the project root is still active.
    for exe in pkg.executables:
      let program = cliProgramOf(pkg, exe)
      if program.len == 0:
        continue
      let binaryName = exe.exeBinaryName
      let at = completionCompileIndex(exe, binaryName)
      if at < 0:
        continue
      let compileId = buildActionRegistry[at].id
      discard ensureCompletionEdge(exe, at, binaryName, program, "",
        projectRoot)
      let prefix = completionFilesActionId(compileId)
      var completionIds: seq[string]
      for action in buildActionRegistry:
        if action.id == prefix or action.id.startsWith(prefix & "."):
          completionIds.add(action.id)
      for completionId in completionIds:
        joinCompileTargets(compileId, completionId)

  proc buildPackageFragment*(pkg: PackageDef; request: ProviderGraphRequest;
                             buildProc: proc (); includeDefault = true):
      GraphFragment {.dynOrStatic.} =
    # The package's ``validate:`` predicates run first: before its body
    # runs and before any of its edges is emitted, on every request, so a
    # configurable that changed since the last request is checked again.
    # A false predicate raises ``EConfigViolation`` and nothing is built.
    evaluateValidates(pkg.packageName)
    resetBuildActionRegistry()
    resetBuildTargetRegistry()
    resetBuildPoolRegistry()
    resetDefaultBuildActionRegistry()
    resetTargetExportRegistry()
    resetCertificateRegistry()
    resetProviderEvaluationInputRegistry()
    currentProviderProjectRoot = request.arguments
    # Named-Targets M1: stash the current package as the per-edge
    # owning-package override so typed-tool wrappers defined in a
    # different package still attribute edges to THIS package's
    # ``build:`` body when they fire.
    setCurrentOwningPackageOverride(pkg.packageName)
    try:
      if buildProc != nil:
        buildProc()
      addCompletionEdges(pkg, request.arguments)
    finally:
      currentProviderProjectRoot = ""
      clearCurrentOwningPackageOverride()
    # Shared-Development-Services L1 — re-evaluate this package's
    # ``service <ident>:`` bodies now that ``buildProc`` has run.
    #
    # A service's rendered configuration is a BUILD OUTPUT, and in
    # provider mode the ``build:`` body does not execute at module-init
    # time (``emitM4BuildActions`` gates the splice on ``not
    # defined(reproProviderMode)``) — it runs in the line above. So a
    # service body evaluated only at module init would read an unassigned
    # handle and record an empty path with no diagnostic. The re-run
    # replaces this package's registry bucket; packages that declared no
    # service keep theirs untouched.
    # Root fragment only, for the same reason the emission below is: a
    # structural-iterator MEMBER's ``buildProc`` is that member's lift, not
    # the package's ``build:`` body, so re-running the service bodies there
    # would re-record them against whatever the last ROOT invocation left in
    # the module-level handles.
    let isRootFragment = request.entryPointId == rootEntryPointId(pkg)
    if isRootFragment:
      rerunServiceDeclarators(pkg.packageName)
      # #498: the build lane folds the deferred argv slots too, so the
      # two lanes cannot disagree about one service's command line. The
      # re-run above rebuilt the templates; this fills them.
      discard foldDeferredServiceArgv(pkg.packageName)
    let actions = inferDeclaredActionDeps(
      registeredBuildActions(), request.arguments)
    var targets = registeredBuildTargets()
    let pools = registeredBuildPools()
    let defaultAction = registeredDefaultBuildAction()
    # Named-Targets M1: roll up explicit ``target "name", handle``
    # declarations into the same project-scoped export table as the
    # implicit names recorded at typed-tool call sites. The implicit
    # rows were registered during ``buildProc`` evaluation; the
    # explicit rows go in here because the package name only becomes
    # available at fragment-construction time.
    for target in targets:
      registerExplicitTargetExport(target, pkg.packageName)
    # Test-Certificates TC-9a: resolve the ``certificate "<name>", <handle>``
    # declarations now that every target and implicit name is registered.
    # A certificate name is exported into the target-export table here, so
    # this runs before the table is read below.
    let certificateExports =
      resolveCertificateExports(pkg.packageName, targets)
    let exportTable = registeredTargetExports()
    result = GraphFragment(
      entryPointId: request.entryPointId,
      entryPointBodyHash: request.entryPointBodyHash,
      arguments: request.arguments,
      namespace: request.namespace)
    if includeDefault and fileExists(extendedPath(pkg.sourceFile)):
      result.evaluationInputs.add(fileReadInput(pkg.sourceFile))
    for input in registeredProviderEvaluationInputs():
      result.evaluationInputs.add(input)
    result.addChildSpecsFromInputs()
    for action in actions:
      let nodeId = actionNode(request.namespace, action.id)
      result.nodes.add(GraphNode(
        id: nodeId,
        kind: gnkAction,
        stableName: action.id,
        payload: actionPayload(action)))
    for target in targets:
      result.nodes.add(GraphNode(
        id: buildTargetNode(request.namespace, target.name),
        kind: gnkMetadata,
        stableName: "reprobuild.build-target.v1",
        payload: targetPayload(target)))
    for pool in pools:
      result.nodes.add(GraphNode(
        id: request.namespace & ":metadata:build-pool:" & sanitizeNodePart(pool.name),
        kind: gnkMetadata,
        stableName: "reprobuild.build-pool.v1",
        payload: poolPayload(pool)))
    # Named-Targets M1: surface the project-scoped target-export table
    # as a single ``gnkMetadata`` node so ``repro graph`` and the M2
    # CLI resolver can consume it directly out of the GraphFragment.
    # Always emitted (even when empty) so consumers can rely on the
    # node's presence as a schema version marker.
    #
    # Spec-Implementation M5: schema-version bump from v1 to v2. The
    # stable-name string moves to ``...v2``; the aggregator at
    # ``aggregateTargetExportTable`` matches both v1 and v2 nodes so
    # on-disk artifacts from older fragments continue to flow through
    # the decoder per Build-Graph-Collections.md §"Persistence and
    # the Target-Export Table"'s backward-compat rule.
    result.nodes.add(GraphNode(
      id: targetExportTableNode(request.namespace),
      kind: gnkMetadata,
      stableName: "reprobuild.target-export-table.v2",
      payload: targetExportTablePayload(exportTable)))
    # Test-Certificates TC-9a: the certificate-export table (name → node),
    # beside the target-export table, so the engine can tell which nodes
    # produce a named certificate from the stored graph without running the
    # provider. Emitted only when the package has a marking, explicit or the
    # implicit one on what its ``test`` selector names. Absence means "no
    # certificate-producing node", so a package with no marking keeps a
    # byte-identical fragment.
    if certificateExports.entries.len > 0:
      result.nodes.add(GraphNode(
        id: request.namespace & ":metadata:certificate-export-table",
        kind: gnkMetadata,
        stableName: "reprobuild.certificate-export-table.v1",
        payload: certificateExportTablePayload(certificateExports)))
    # Test-Certificates TC-9b: the enacted branch policy. Every name it
    # requires must be one this package's table now holds: the compile-time
    # check covered the literal declarations, and this one covers `test`
    # (possibly the implicit marking) and names computed by the body. The
    # policy then travels as a metadata node carrying the same emission the
    # lock writer reads, so a reader holding this graph (the certifying
    # run's lock-update node) needs no second provider run. Root fragment
    # only: a structural member is not the package.
    var enactedPolicy: BranchCertificatePolicy
    if isRootFragment and
        enactedCertificatePolicy(pkg.packageName, enactedPolicy):
      var certificateNames: seq[string]
      for entry in certificateExports.entries:
        certificateNames.add(entry.name)
      let undeclared = undeclaredRequirement(enactedPolicy, certificateNames)
      if undeclared.len > 0:
        raise newException(ValueError, undeclared)
      result.nodes.add(GraphNode(
        id: request.namespace & ":metadata:certificate-policy",
        kind: gnkMetadata,
        stableName: CertificatePolicyGraphStableName,
        payload: renderCertificatePolicyEmission(enactedPolicy,
          pkg.packageName)))
    # A ``devEnv:`` block reaches the package's run-edges
    # (``DevEnvDeclaredGraphStableName``): say so in the stored graph, so
    # the CLI can tell without running the provider again. Root fragment
    # only, like the policy above: a structural member is not the package.
    if isRootFragment and pkg.hasDevEnv:
      result.nodes.add(GraphNode(
        id: request.namespace & ":metadata:dev-env-declared",
        kind: gnkMetadata,
        stableName: DevEnvDeclaredGraphStableName,
        payload: pkg.packageName))
    # Named-Runnable-Edges N2: carry the resource-lane graph (the
    # ``stateGroup`` resource subgraph + membership) that this package's
    # ``buildProc()`` collected to the CLI, so the ``repro run`` leased-
    # consumes bridge can reconcile the group without re-evaluating the
    # recipe. Emitted only when a ``repro_resources`` encoder is linked AND
    # it produced a non-empty payload (a package that declares no resources
    # yields ``""`` ⇒ no node ⇒ byte-identical to a pre-N2 fragment).
    let resourceGraphPayload = harvestResourceGraphPayload()
    if resourceGraphPayload.len > 0:
      result.nodes.add(GraphNode(
        id: request.namespace & ":metadata:resource-graph",
        kind: gnkMetadata,
        stableName: "reprobuild.resource-graph.v1",
        payload: resourceGraphPayload))
    if includeDefault and defaultAction.len > 0:
      var found = false
      for action in actions:
        if action.id == defaultAction:
          found = true
          break
      if not found:
        for target in targets:
          if target.name == defaultAction:
            found = true
            break
      if not found:
        raise newException(ValueError,
          "default build action does not match a declared build action or target: " &
            defaultAction)
      result.nodes.add(GraphNode(
        id: defaultBuildActionNode(request.namespace),
        kind: gnkMetadata,
        stableName: "reprobuild.default-build-action.v1",
        payload: defaultAction))
    for action in actions:
      let nodeId = actionNode(request.namespace, action.id)
      for dep in action.deps:
        result.edges.add(GraphEdge(
          id: request.namespace & ":dep:" & sanitizeNodePart(action.id) & ":" &
            sanitizeNodePart(dep),
          kind: gekDependsOn,
          fromNode: nodeId,
          toNode: actionNode(request.namespace, dep)))
      for output in action.outputs:
        let outNode = outputNode(request.namespace, action.id, output)
        result.nodes.add(GraphNode(
          id: outNode,
          kind: gnkGeneratedOutput,
          stableName: output,
          payload: output))
        result.edges.add(GraphEdge(
          id: request.namespace & ":produces:" & sanitizeNodePart(action.id) &
            ":" & sanitizeNodePart(output),
          kind: gekProduces,
          fromNode: nodeId,
          toNode: outNode))
        result.effectClaims.add(OwnedEffectClaim(
          kind: oekFile,
          stableName: output,
          identity: output,
          cleanupPolicy: cplDeleteWhenUnclaimed,
          payload: action.id))
    # Shared-Development-Services L1 — the service lane.
    #
    # ``GraphNodeKind.gnkService`` existed from the start of the provider
    # protocol and nothing had ever emitted one: a service reached the
    # engine only as ``DevEnvServiceMetadata.metadata``, the opaque JSON
    # string ``Shared-Development-Services.md`` §1 names as the defect
    # ("a name, an activity list and an **opaque metadata string** the
    # engine interprets. There is no composition, no typed reference").
    #
    # Each service now travels as a TYPED record plus real edges:
    #
    #   * ``gekDependsOn`` service -> producing action, once per distinct
    #     producer, so the service orders after everything it reads;
    #   * ``gekConsumes`` service -> generated output, once per declared
    #     output path it references on argv, declares as a
    #     ``runtimeFile`` or watches with ``on change``.
    #
    # An edge is emitted only when the fragment actually contains the
    # producing action; a service whose handle came from another package
    # records the producer in its payload and is left to L3's interface
    # lift rather than being given a dangling edge here.
    # ROOT FRAGMENT ONLY. ``foreachDispatch`` also routes through this proc,
    # once per structural-iterator MEMBER (``foreachDispatchCode`` in
    # ``macros_b.nim``), and every member fragment shares the root's
    # namespace -- so emitting here unconditionally would put N+1 copies of
    # the same service node, under the same node id, into one snapshot. A
    # service belongs to the PACKAGE, not to a member of one of its
    # iterations, so it is emitted exactly where the package's own build is.
    var fragmentActionIds: seq[string] = @[]
    for action in actions:
      fragmentActionIds.add(action.id)
    for service in (if isRootFragment:
                      registeredServices(pkg.packageName)
                    else:
                      @[]):
      if service.serviceName.len == 0:
        continue
      let svcNodeId = serviceNode(request.namespace, service.serviceName)
      result.nodes.add(GraphNode(
        id: svcNodeId,
        kind: gnkService,
        stableName: service.serviceName,
        payload: servicePayload(service)))
      for producer in service.serviceProducerActionIds():
        if fragmentActionIds.find(producer) < 0:
          continue
        result.edges.add(GraphEdge(
          id: request.namespace & ":service-depends:" &
            sanitizeNodePart(service.serviceName) & ":" &
            sanitizeNodePart(producer),
          kind: gekDependsOn,
          fromNode: svcNodeId,
          toNode: actionNode(request.namespace, producer)))
      for consumed in service.serviceConsumedOutputs():
        if fragmentActionIds.find(consumed.actionId) < 0:
          continue
        result.edges.add(GraphEdge(
          id: request.namespace & ":service-consumes:" &
            sanitizeNodePart(service.serviceName) & ":" &
            sanitizeNodePart(consumed.actionId) & ":" &
            sanitizeNodePart(consumed.path),
          kind: gekConsumes,
          fromNode: svcNodeId,
          toNode: outputNode(request.namespace, consumed.actionId,
            consumed.path)))
    result.fragmentDigest = computeGraphFragmentDigest(result)


  proc typedServiceScopeWord(scope: ServiceScope): string =
    ## The scope's recipe spelling.
    ##
    ## DERIVED FROM THE ENUM NAME, by the same formula
    ## `repro_resources/service_identity.nim`'s `scopeWord` uses, and
    ## NOT by a `case` listing the four words. A `case` here would be a
    ## second spelling of one fact and would read as correct while
    ## disagreeing; the derivation cannot. `repro_resources` DEPENDS ON
    ## this library so its proc cannot be imported, which is why the
    ## formula is repeated rather than the call -- and
    ## `t_l8_typed_service_facts_reach_the_dev_env_artifact.nim` asserts
    ## the two agree for every value of the enum, which a test can do
    ## because a test may import both.
    ($scope)[3 .. ^1].normalize

  proc typedServiceIdentityKindWord(kind: ServiceIdentityKind): string =
    ## `derived` / `stable`. Same derivation, same reason.
    ($kind)[3 .. ^1].normalize

  proc typedServiceCommand(service: DslServiceDef): seq[string] =
    ## The typed `service` block's own command line: its `executable`
    ## followed by its `args`, one token per element.
    ##
    ## Empty when the service declared no executable. An executable with
    ## an empty path contributes NO token rather than an empty one: a
    ## supervisor handed `["", "--flag"]` would try to exec the empty
    ## string, which is a worse failure than "this service declares no
    ## command".
    if service.executableTyped.path.len > 0:
      result.add(service.executableTyped.path)
    elif service.executableTyped.executableName.len > 0:
      result.add(service.executableTyped.executableName)
    else:
      return @[]
    for arg in service.typedArgs:
      result.add(arg.value)

  proc typedServiceConsumedActionIds(service: DslServiceDef): seq[string] =
    ## Shared-Development-Services F1 (§4.8) — the ids of the build
    ## actions whose outputs THIS service names, which is the edge the
    ## dev session orders on.
    ##
    ## ONE DERIVATION OF "CONSUMES", READ FROM THE TYPED EDGE. `args
    ## <output>.path` and `runtimeFile <output>` each record the
    ## producing action's id on the service record, so this is an
    ## identifier match rather than a search for a path in argv text.
    ## `buildPackageDevEnv`'s PRODUCED-AND-NEVER-CONSUMED check reads
    ## this same proc over every service of the package: the diagnostic
    ## that refuses an unconsumed action and the ordering that builds a
    ## consumed one must not be able to disagree about what consumption
    ## is, and two derivations of it is exactly how they would.
    ##
    ## Order is `args` first then `runtimeFile`, each in declaration
    ## order, deduplicated -- a stable order so the field is a function
    ## of the recipe and not of a table's iteration.
    for arg in service.typedArgs:
      if arg.producerActionId.len > 0 and
         arg.producerActionId notin result:
        result.add(arg.producerActionId)
    for runtimeFile in service.runtimeFiles:
      if runtimeFile.producerActionId.len > 0 and
         runtimeFile.producerActionId notin result:
        result.add(runtimeFile.producerActionId)

  proc typedServiceReadinessWord(kind: ServiceReadinessKind): string =
    ## Shared-Development-Services L9: the wire word for a typed
    ## `readiness` probe, or `""` when the body declared none.
    ##
    ## The words are the ones `readinessOk` in
    ## `repro_cli_support/dev_session.nim` switches on, normalized by
    ## that proc, which is why `fileExists` can be written here in the
    ## author's camelCase and still match. There is deliberately no
    ## `else` arm that invents a word: a kind this proc did not expect
    ## reports UNDECLARED, which sends the supervisor to the
    ## placeholder's probe rather than to a probe that can never pass.
    case kind
    of srkUnset: ""
    of srkNone: "none"
    of srkFileExists: "fileExists"
    of srkHttpGet: "httpGet"

  proc providerSharedResolutions(packageName: string;
                                 selected: openArray[string]):
      seq[DevEnvSharedResolution] =
    ## Shared-Development-Services D-SS11 (§4.6): project this package's
    ## resolver calls onto the provider wire.
    ##
    ## FILTERED ON THE CONSUMING PACKAGE, for the reason
    ## `toProjectInterface`'s service fold is: one process may lower
    ## several `package` blocks (a sibling shim `include`), and a
    ## resolution recorded by one package must not travel on another's
    ## result. The filter is the `consumerPackage` the dev-env lowering's
    ## own ambient set, so it names the package whose `enable` site wrote
    ## the resolver.
    ##
    ## THE ENUMS CROSS AS THEIR OWN NAMES (`$`), not as ordinals: a
    ## reordered enum would silently re-map an ordinal, and the reading
    ## side refuses an unknown name rather than defaulting it. `coReplace`
    ## is ordinal 0 and is the one operation a consumer may not use, so a
    ## dropped ordinal would decode to a destructive contribution.
    for resolution in registeredSharedServiceResolutions():
      if resolution.consumerPackage != packageName or
          not resolution.requestedThisEvaluation:
        continue
      # Only selected consumer activities may attach or contribute. Filter
      # before the wire/artifact so cache hits preserve the same selection.
      # The owner's activityName is an address and cannot serve as this gate.
      var active = resolution.consumerActivities.len == 0
      for activityName in resolution.consumerActivities:
        if activityName in selected:
          active = true
          break
      if not active:
        continue
      var row = DevEnvSharedResolution(
        ownerPackage: resolution.declaration.ownerPackage,
        serviceName: resolution.declaration.serviceName,
        activityName: resolution.declaration.activityName,
        ownerRecipeDir: resolution.declaration.ownerRecipeDir,
        consumerPackage: resolution.consumerPackage,
        # Derived here from the SAME proc `setActiveServiceInstance`
        # derives the owner's instance environment from, so the two
        # sides of one instance key cannot be read differently.
        environment: selectedEnvironmentName(),
        sourceFile: resolution.sourceFile,
        sourceLine: int64(resolution.sourceLine))
      for c in resolution.contributions:
        row.contributionPoints.add(c.point)
        row.contributionOperations.add($c.operation)
        row.contributionPrecedences.add($c.precedence)
        row.contributionSites.add(
          if c.sourceFile.len == 0: ""
          else: c.sourceFile & ":" & $c.sourceLine)
        for member in c.members:
          row.contributionMemberPoints.add(c.point)
          row.contributionMembers.add(member)
      result.add(row)

  proc mergeTypedServiceFacts(packageName: string;
                              selected: openArray[string];
                              services: seq[DevEnvServiceMetadata]):
                              seq[DevEnvServiceMetadata] =
    ## Shared-Development-Services L8 — CLOSE THE PLUMBING GAP L7's
    ## review assigned here.
    ##
    ## Before this, the typed `service` block and the `devEnv:`
    ## `servicePlaceholder` were two disjoint channels joined by nothing
    ## but a NAME, and only the second reached `DevEnvArtifact.services`
    ## -- the one channel the dev-session supervisor reads. So a recipe
    ## that wanted a shared instance declared its service twice.
    ##
    ## This proc is the join, and it joins ON THE NAME because the name
    ## is what both channels already agree on: `servicePlaceholder
    ## "zitadel"` and `service zitadel:` are the same service by the
    ## author's reckoning, and nothing else in either record could
    ## identify the other.
    ##
    ## TYPED FACTS WIN, AND A PLACEHOLDER CANNOT RESTATE THEM. The typed
    ## block is the declaration; a placeholder carries command and
    ## readiness. `dev_session.nim` already REFUSES `identity` and
    ## `scope` keys inside the placeholder's JSON by name, so there is
    ## no second source for either to disagree with.
    ##
    ## A TYPED SERVICE WITH NO PLACEHOLDER IS APPENDED rather than
    ## dropped, which is the half that makes "declared once" true: the
    ## summary then carries the typed command and the supervisor can
    ## launch it. Appended AFTER the placeholders, in declaration order,
    ## so an existing recipe's service list keeps its order.
    result = services
    for typed in registeredServices(packageName):
      if typed.serviceName.len == 0:
        continue
      var compatibility = 0'u32
      var declaringActivity = ""
      for iface in registeredServiceInterfaces():
        if iface.packageName == packageName and iface.name == typed.serviceName:
          compatibility = iface.compatibilityMajor
          declaringActivity = iface.activityName
      # THE ACTIVITY GATE, and it is not optional: a typed `service`
      # declared inside an activity reaches this record only when that
      # activity is SELECTED.
      #
      # `DslServiceDef` carries no activity name -- L2 extracted the
      # service emitter precisely so the package-level and the dev-env
      # walkers share it, and only the second knows one -- so the
      # activity is read from the LIFTED row, which has carried
      # `activityName` since L3. One reading, not a second copy.
      #
      # WHY IT CANNOT BE LEFT TO `registeredServices` BEING EMPTY. It is
      # not empty: `rerunServiceDeclarators` re-runs every declarator
      # registered in this process, so a process that resolved activity
      # `api` and then resolved activity `worker` has BOTH services in
      # the registry on the second resolve. Measured as a real regression
      # against `da3916089`: without this gate,
      # `t_activity_params_reach_the_services_they_declare`'s "an
      # unselected activity still gates its placeholder out" saw 3
      # services where it declares 0, because three typed services from
      # earlier resolutions were appended. A placeholder's gate is its
      # `activityRequirements`; this is the typed lane's equivalent.
      if declaringActivity.len == 0:
        # A PACKAGE-LEVEL `service` is not a dev-env session service and
        # does not belong on this channel at all.
        #
        # `devEnv:` is where a session's services are declared; a
        # package-level `service` block is the deployment lane (its
        # `execStart` / `wantedBy` / `restart` setters are systemd's) and
        # the supervisor must not be handed one to run. Measured as a
        # real regression against `da3916089`: appending them made
        # `t_service_lowers_typed_edges_into_the_graph_fragment`'s "a
        # placeholder is activity-gated exactly as before" see 1 service
        # where it declares 0 -- a package-level `sso` with no activity
        # requirement, i.e. ungated, which the supervisor would have
        # started on every `repro up`.
        #
        # So the facts this proc routes are an ACTIVITY's typed
        # services, and that is also exactly the set §4 keys an instance
        # over. The L1 claim that "the typed service lane and the
        # placeholder lane are disjoint" therefore still holds at
        # package level and no longer holds inside an activity, which is
        # what L8 set out to change.
        continue
      if not activityRecordIsActive(@[declaringActivity], selected):
        continue
      # Shared-Development-Services L8: resolve and FOLD every
      # `converge <point>` now, so the members this service must
      # register travel on the record that reaches the CLI. Folding here
      # rather than at `repro up` time is the point of §7's split: the
      # member SET is configuration, resolved at evaluation; only the
      # minted identifier is a resource attribute computed later.
      var points: seq[string] = @[]
      var registrationMembers: seq[string] = @[]
      var registrationContributors: seq[string] = @[]
      for bareName in typed.convergePoints:
        let key = resolveServiceConvergePoint(packageName, bareName)
        points.add(key)
        for pair in contributionMemberAttribution(key):
          registrationMembers.add(pair.member)
          registrationContributors.add(pair.package)
      var landed = false
      for existing in result.mitems:
        if existing.name != typed.serviceName:
          continue
        existing.identityKind = typedServiceIdentityKindWord(typed.identity.kind)
        existing.identityStableId = typed.identity.stableId
        existing.scope = typedServiceScopeWord(typed.scope)
        existing.compatibilityMajor = compatibility
        existing.typedCommand = typedServiceCommand(typed)
        existing.registrationPoints = points
        existing.registrationMembers = registrationMembers
        existing.registrationContributors = registrationContributors
        # Shared-Development-Services L9. The same ONE-WAY shape L8
        # gave the command: the typed facts are written onto the
        # record, and `serviceSpecFromSummary` prefers whatever the
        # PLACEHOLDER stated and falls back to these. A recipe carrying
        # both is mid-migration, and silently preferring the typed side
        # would change what an existing recipe supervises.
        existing.readinessKind =
          typedServiceReadinessWord(typed.readiness.kind)
        existing.readinessPath = typed.readiness.path
        existing.readinessUrl = typed.readiness.url
        existing.readinessTimeoutMs = int64(typed.readiness.timeoutMs)
        existing.workingDirectory = typed.workingDirectory
        existing.stateDirectories = typed.stateDirectories
        existing.instanceDeclared = typed.instance.declared
        existing.instanceLeaseTtlSeconds = typed.instance.leaseTtlSeconds
        existing.instanceEnvironment = typed.instance.environment
        # F1 (§4.8): the edge to the actions this service consumes.
        existing.consumedActionIds = typedServiceConsumedActionIds(typed)
        landed = true
      if landed:
        continue
      result.add(DevEnvServiceMetadata(
        name: typed.serviceName,
        activityRequirements: @[],
        metadata: "",
        identityKind: typedServiceIdentityKindWord(typed.identity.kind),
        identityStableId: typed.identity.stableId,
        scope: typedServiceScopeWord(typed.scope),
        compatibilityMajor: compatibility,
        typedCommand: typedServiceCommand(typed),
        registrationPoints: points,
        registrationMembers: registrationMembers,
        registrationContributors: registrationContributors,
        readinessKind: typedServiceReadinessWord(typed.readiness.kind),
        readinessPath: typed.readiness.path,
        readinessUrl: typed.readiness.url,
        readinessTimeoutMs: int64(typed.readiness.timeoutMs),
        workingDirectory: typed.workingDirectory,
        stateDirectories: typed.stateDirectories,
        instanceDeclared: typed.instance.declared,
        instanceLeaseTtlSeconds: typed.instance.leaseTtlSeconds,
        instanceEnvironment: typed.instance.environment,
        consumedActionIds: typedServiceConsumedActionIds(typed)))

  proc buildPackageDevEnv*(pkg: PackageDef; request: ProviderGraphRequest;
                           devEnvProc: proc ()): DevEnvResult {.dynOrStatic.} =
    # As in ``buildPackageFragment``: a violated ``validate:`` predicate
    # stops the evaluation before the package's body runs.
    evaluateValidates(pkg.packageName)
    # Windows-dev-env M1: a ``uses:``-only recipe exposes dev-env
    # introspection but has NO explicit ``devEnv:`` body, so the DSL emits
    # no ``devEnv<Package>`` proc and ``runPackageProvider`` is called with
    # ``devEnvProc = nil``. That is the IMPLICIT floor-derived dev-env: run
    # no extra body, and let the ``pkg.toolUses`` append below carry the
    # toolchain-floor env — the same append an explicit-``devEnv:`` recipe
    # gets. A nil proc is therefore no longer an error; it is the implicit
    # case.
    resetProviderEvaluationInputRegistry()
    resetDevEnvRegistry()
    beginSharedResolutionEvaluation(pkg.packageName)
    # Shared-Development-Services F1: the action registry is reset HERE
    # for the same reason `buildPackageFragment` resets it at its own
    # start -- so the actions this evaluation reports are exactly the
    # ones this `devEnv:` body registered, and not a previous request's
    # in the same provider process.
    resetBuildActionRegistry()
    currentProviderProjectRoot = request.arguments
    try:
      if devEnvProc != nil:
        devEnvProc()
    finally:
      currentProviderProjectRoot = ""

    # Shared-Development-Services, reprobuild issue #498 —
    # FINALIZATION, and it must be HERE: after every activity body in
    # the package has run and before anything reads a service's argv.
    #
    # `args <contributionPoint>` records a deferred slot rather than the
    # point's folded members, because a contribution made by one
    # activity's body to another activity's point lands at a moment
    # decided by source order. Folding it here puts the argv fold at the
    # same instant as `mergeTypedServiceFacts`' fold of
    # `registrationMembers` below, so one artifact cannot state two
    # different member sets for one point -- which is what #498
    # measured, with the launcher started without a member the converge
    # lane simultaneously handed to the registrar.
    #
    # Unconditional and not gated on the SELECTED activity: an
    # unselected activity's service is gated out of `result.services` by
    # `mergeTypedServiceFacts`' activity gate, and a registry row whose
    # argv was left half-folded is a row a later re-resolution in the
    # same process would read.
    discard foldDeferredServiceArgv(pkg.packageName)

    # ── Shared-Development-Services F1 — THE ACTIONS CHANNEL ─────────
    #
    # L9's F1: `renderConfigFile` registers a build ACTION, and
    # `DevEnvResult` had no actions field, "so an action registered
    # while the `devEnv:` body runs reaches nothing". Observed end to
    # end: the session came up, the daemon reported `Materialise ok`,
    # and `etc/sso/` did not exist -- the path reached argv and the file
    # never did. F1's own closing sentence names the fix: "an actions
    # channel on the dev-env entry point".
    #
    # The actions travel as the `gnkAction` nodes the BUILD lane already
    # produces, from the same `actionPayload` codec and the same
    # `actionNode` id derivation, so there is one representation of an
    # action and nothing for a second one to drift from.
    let devEnvActions = registeredBuildActions()
    var devEnvActionNodes: seq[GraphNode] = @[]
    for action in devEnvActions:
      devEnvActionNodes.add(GraphNode(
        id: actionNode(request.namespace, action.id),
        kind: gnkAction,
        stableName: action.id,
        payload: actionPayload(action)))
    # AN ACTION NOTHING CONSUMES IS AN ERROR, NAMED. This campaign's
    # dominant failure is a construct declared, apparently wired and
    # silently dropped, and carrying the actions without this check
    # would move that failure one hop downstream instead of closing it:
    # a recipe would declare a `renderConfigFile`, the node would reach
    # the caller, nothing would reference its output, and the file would
    # again not be there at launch.
    #
    # CONSUMPTION IS READ FROM THE TYPED EDGE, not from a path string.
    # `args <buildOutput>.path` and `runtimeFile <buildOutput>` both
    # record the producing action's id on the service record
    # (`ServiceArgDef.producerActionId` /
    # `ServiceRuntimeFileDef.producerActionId`), so "consumed" is an
    # identifier match and a renamed output cannot satisfy it by
    # accident.
    #
    # EVERY SERVICE THIS PACKAGE REGISTERED COUNTS, not only those of
    # the selected activity. That direction is deliberate: it
    # OVER-counts consumption, so the diagnostic cannot fire for an
    # action that some other activity of the same package legitimately
    # consumes. Narrowing it to the selected activity would make the
    # error depend on `--activity`, which is a different claim than the
    # one this check makes.
    #
    # AND IT IS THE SAME DERIVATION THE SERVICE RECORD CARRIES.
    # `typedServiceConsumedActionIds` is read here and at the two sites
    # in `mergeTypedServiceFacts` that fill
    # `DevEnvServiceMetadata.consumedActionIds`, so the diagnostic that
    # refuses an unconsumed action and the ordering the dev session
    # derives from the same field cannot disagree about what
    # consumption is. It was open-coded here before F1's second half,
    # and two copies of this loop is precisely the drift this campaign
    # keeps finding.
    var consumedActionIds: seq[string] = @[]
    for typed in registeredServices(pkg.packageName):
      for id in typedServiceConsumedActionIds(typed):
        if id notin consumedActionIds:
          consumedActionIds.add(id)
    for action in devEnvActions:
      if action.id in consumedActionIds:
        continue
      diagnostic(
        "dev-env action `" & action.id & "` of package `" &
        pkg.packageName & "` is PRODUCED AND NEVER CONSUMED: nothing " &
        "this dev-env declares reaches it. A build action registered " &
        "inside a `devEnv:` body exists to produce a file something " &
        "else then uses -- a service's `args <output>.path` or its " &
        "`runtimeFile <output>` -- and no service of this package " &
        "names it, so the file would be built for nobody or (before " &
        "Shared-Development-Services F1's actions channel existed) not " &
        "built at all while its path still reached argv. Refused as an " &
        "ERROR rather than reported as information: this is the " &
        "declared-looks-wired-silently-dropped shape, and an `info` " &
        "line in a log is how it stayed invisible. Pass the output on " &
        "a service's argv, declare it as a `runtimeFile`, or delete " &
        "the action.",
        dedsError)

    let selectedActivities = selectedActivityList(request.activity)
    # An activity selector naming nothing this dev-env declares is an
    # ERROR, recorded before `diagnostics:` below reads the registry (see
    # `reportUnknownActivitySelection`).
    reportUnknownActivitySelection(pkg.packageName, selectedActivities)
    result = DevEnvResult(
      schemaVersion: 1'u32,
      providerArtifactId: request.providerArtifactId,
      providerEntryPointId: request.entryPointId,
      providerEntryPointBodyHash: request.entryPointBodyHash,
      projectRoot: request.arguments,
      lockSliceId: request.lockSliceId,
      selectedActivities: selectedActivities,
      declaredActivities: devEnvActivityRegistry,
      shellOps: activeShellOps(selectedActivities),
      toolRequirements: activeToolRequirements(selectedActivities),
      tasks: activeTasks(selectedActivities),
      services: mergeTypedServiceFacts(pkg.packageName,
        selectedActivities, activeServices(selectedActivities)),
      diagnostics: devEnvDiagnosticRegistry,
      sharedResolutions: providerSharedResolutions(pkg.packageName,
        selectedActivities),
      # F1: the actions channel. Collected above -- before this
      # constructor, because the unconsumed-action check RECORDS A
      # DIAGNOSTIC and `diagnostics:` above reads the registry.
      actions: devEnvActionNodes)
    if fileExists(extendedPath(pkg.sourceFile)):
      let input = fileReadInput(pkg.sourceFile)
      result.evaluationInputs.add(input)
      result.sourceFingerprints.add(DevEnvSourceFingerprint(
        kind: "provider-source",
        identity: input.identity,
        digest: input.digest))
    result.evaluationInputs.add(GraphEvaluationInput(
      kind: gevActivitySelection,
      identity: request.activity,
      digest: request.activity))
    for input in registeredProviderEvaluationInputs():
      result.evaluationInputs.add(input)
      if input.kind == gevFileRead:
        result.sourceFingerprints.add(DevEnvSourceFingerprint(
          kind: "file-read",
          identity: input.identity,
          digest: input.digest))
    for useDef in pkg.allToolUses():
      result.toolRequirements.add(DevEnvToolRequirement(
        logicalName: useDef.executableName,
        packageSelector: useDef.packageSelector,
        executableName: useDef.executableName,
        policyPath: useDef.policyPath))

  proc dispatchProviderGraphRequest(pkg: PackageDef;
                                    request: ProviderGraphRequest;
                                    manifest: ProviderManifest;
                                    buildProc: proc ();
                                    foreachDispatch: proc (
                                      request: ProviderGraphRequest):
                                      GraphFragment;
                                    devEnvProc: proc ()):
      ProviderGraphResponse =
    ## The single dispatch shared by the pre-RP2 file path and the RP2
    ## stdio serve loop: route a decoded ``ProviderGraphRequest`` to the
    ## existing entry-point machinery.
    case request.kind
    of prkManifest:
      manifestResponse(manifest)
    of prkGraphInvocation:
      if request.entryPointId == rootEntryPointId(pkg):
        graphResponse(manifest, buildPackageFragment(pkg, request, buildProc))
      elif foreachDispatch != nil:
        graphResponse(manifest, foreachDispatch(request))
      else:
        raise newException(ValueError,
          "unknown provider entry point: " & request.entryPointId)
    of prkDevEnvIntrospection:
      if request.entryPointId == devEnvEntryPointId(pkg):
        devEnvResponse(manifest, buildPackageDevEnv(pkg, request, devEnvProc))
      else:
        raise newException(ValueError,
          "unknown provider dev-env entry point: " & request.entryPointId)

  # RP2 (Provider-Runtime-Protocol-v1.md §2): the InvokeEntryPoint arg and the
  # EntryPointResult value travel as ``(typeId, jsonStr)`` BoxedValues through
  # the Typed-Graph-Extensions ``extensionRegistry`` — the same registry the
  # resource lane (repro_resources/marshal.nim) marshals its attribute box
  # through. The v1 §3 InvokeEntryPoint carries the provider's decoded request
  # as its single arg; the EntryPointResult's value carries the produced
  # fragment (or dev-env result) inside a ``ProviderGraphResponse``.
  #
  # The two payload types nest enums + object graphs that the default
  # ``registerExtension[T]`` marshaller (a versioned SSZ envelope over a
  # flat record, see ``attr_ssz``) does not model, but a canonical binary
  # codec (``encode/decodeProviderRequest`` /
  # ``…Response`` in repro_provider_runtime) already exists and is the tested
  # serializer for exactly these types. So the two typeIds are registered with
  # a CUSTOM ``ExtensionMarshaler`` on the SAME shared registry whose payload
  # string is that canonical codec's bytes carried verbatim in the (opaque)
  # payload string — the registry stays the single codec of record (no
  # parallel registry), while the proven binary serializer carries the
  # enum/graph payload.
  const
    ProviderGraphRequestTypeId* = "reprobuild.provider-graph-request.v1"
    ProviderGraphResponseTypeId* = "reprobuild.provider-graph-response.v1"

  proc rpBytesToStr(bytes: openArray[byte]): string =
    result = newString(bytes.len)
    for i, b in bytes:
      result[i] = char(b)

  proc rpStrToBytes(text: string): seq[byte] =
    result = newSeq[byte](text.len)
    for i, ch in text:
      result[i] = byte(ord(ch))

  block:
    extensionRegistry[ProviderGraphRequestTypeId] = ExtensionMarshaler(
      marshal: proc(box: ExtensionBox): string =
        rpBytesToStr(encodeProviderRequest(
          TypedExtensionBox[ProviderGraphRequest](box).val)),
      unmarshal: proc(jsonStr: string): ExtensionBox =
        TypedExtensionBox[ProviderGraphRequest](
          typeId: ProviderGraphRequestTypeId,
          val: decodeProviderRequest(rpStrToBytes(jsonStr))))
    extensionRegistry[ProviderGraphResponseTypeId] = ExtensionMarshaler(
      marshal: proc(box: ExtensionBox): string =
        rpBytesToStr(encodeProviderResponse(
          TypedExtensionBox[ProviderGraphResponse](box).val)),
      unmarshal: proc(jsonStr: string): ExtensionBox =
        TypedExtensionBox[ProviderGraphResponse](
          typeId: ProviderGraphResponseTypeId,
          val: decodeProviderResponse(rpStrToBytes(jsonStr))))

  proc boxGraphRequest(request: ProviderGraphRequest): BoxedValue =
    BoxedValue(typeId: ProviderGraphRequestTypeId,
      jsonStr: extensionRegistry[ProviderGraphRequestTypeId].marshal(
        TypedExtensionBox[ProviderGraphRequest](
          typeId: ProviderGraphRequestTypeId, val: request)))

  proc unboxGraphRequest(box: BoxedValue): ProviderGraphRequest =
    if box.typeId != ProviderGraphRequestTypeId:
      raise newException(ValueError,
        "InvokeEntryPoint arg has unexpected typeId '" & box.typeId & "'")
    TypedExtensionBox[ProviderGraphRequest](
      extensionRegistry[ProviderGraphRequestTypeId].unmarshal(box.jsonStr)).val

  proc boxGraphResponse(response: ProviderGraphResponse): BoxedValue =
    BoxedValue(typeId: ProviderGraphResponseTypeId,
      jsonStr: extensionRegistry[ProviderGraphResponseTypeId].marshal(
        TypedExtensionBox[ProviderGraphResponse](
          typeId: ProviderGraphResponseTypeId, val: response)))

  proc unboxGraphResponse*(box: BoxedValue): ProviderGraphResponse =
    ## Engine-side helper: re-hydrate the EntryPointResult value into the
    ## typed ``ProviderGraphResponse`` through the same registry.
    if box.typeId != ProviderGraphResponseTypeId:
      raise newException(ValueError,
        "EntryPointResult value has unexpected typeId '" & box.typeId & "'")
    TypedExtensionBox[ProviderGraphResponse](
      extensionRegistry[ProviderGraphResponseTypeId].unmarshal(box.jsonStr)).val

  proc marshalGraphRequest*(request: ProviderGraphRequest): BoxedValue =
    ## Engine-side helper: marshal a ``ProviderGraphRequest`` into the
    ## InvokeEntryPoint arg BoxedValue through the shared registry.
    boxGraphRequest(request)

  # RP3 (Provider-Runtime-Protocol-v1.md §4): the dependency bindings the
  # engine wired into THIS provider session via BindDependencies. A build body
  # reaches a dependency ONLY through this table — there is no ambient/global
  # sibling discovery. The table is (re)set by the serve loop when a
  # BindDependencies frame arrives.
  var providerDependencyBindings: seq[DependencyBinding] = @[]

  proc setProviderDependencyBindings(bindings: seq[DependencyBinding]) =
    providerDependencyBindings = bindings

  proc boundDependencyResult*(logicalName: string): ProviderGraphResponse =
    ## Provider-side (v1 §4): resolve a dependency the engine bound under
    ## ``logicalName`` into the dependency's already-computed result. Raises a
    ## clean error when the engine did NOT bind that name — the provider must
    ## NOT fall back to ambient discovery.
    for binding in providerDependencyBindings:
      if binding.logicalName == logicalName:
        if not binding.hasResult:
          raise newException(ValueError,
            "dependency '" & logicalName & "' is bound but carries no result")
        return unboxGraphResponse(binding.result)
    raise newException(ValueError,
      "no dependency bound under logical name '" & logicalName &
      "' (providers receive handles from the engine; ambient sibling " &
      "discovery is not permitted)")

  proc boundDependencyNames*(): seq[string] =
    ## The logical names the engine bound for this session (v1 §4).
    for binding in providerDependencyBindings:
      result.add(binding.logicalName)

  proc useBoundDependency*(logicalName: string) {.dynOrStatic.} =
    ## Consumer-side (v1 §3+§4): reach a dependency the engine bound under
    ## ``logicalName`` and record its realization as a
    ## ``gevProviderDependencyResult`` evaluation input on the CURRENT fragment.
    ## The identity is the dependency's ProviderArtifactId + entry point; the
    ## digest is the dependency's fragment digest, so a change to the
    ## dependency's realization re-keys this consumer input. Raises cleanly if
    ## the engine did not bind ``logicalName`` (no ambient sibling discovery).
    ##
    ## The DSL runs a ``build:`` body once at module-init (to pre-populate the
    ## shell registry) with NO active invocation and NO bindings; this call is
    ## a no-op there (``activeProviderProjectRoot`` is empty) so init does not
    ## spuriously demand a binding. During a REAL invocation the project root
    ## is set, so an unbound dependency raises exactly as the contract requires.
    if activeProviderProjectRoot().len == 0:
      return
    var binding: DependencyBinding
    var found = false
    for candidate in providerDependencyBindings:
      if candidate.logicalName == logicalName:
        binding = candidate
        found = true
        break
    if not found:
      raise newException(ValueError,
        "no dependency bound under logical name '" & logicalName &
        "' (providers receive handles from the engine; ambient sibling " &
        "discovery is not permitted)")
    let response = boundDependencyResult(logicalName)
    let digest =
      if response.kind == pskGraphResult: response.fragment.fragmentDigest
      elif response.kind == pskDevEnvResult: response.devEnv.providerArtifactId
      else: binding.providerSessionKey
    providerEvaluationInputRegistry.add(GraphEvaluationInput(
      kind: gevProviderDependencyResult,
      identity: binding.providerArtifactId & ":" & binding.entryPointId & ":" &
        logicalName,
      digest: digest))

  # RP5b (Provider-Runtime-Protocol-v1.md §5): the resource-driver dispatch
  # hook. A provider binary that registers a resource TYPE (via the RP4
  # ``resourceType`` macro / ``registerResourceProvider``) links
  # ``repro_resources``, whose ``installResourceOpDispatch`` sets this hook so
  # the serve loop can route a ``<typeId>.observe/plan/apply/identity/digest``
  # InvokeEntryPoint to the registered driver. The DSL cannot import
  # ``repro_resources`` (the dependency runs the other way — ``repro_resources``
  # imports the DSL), so the resource lane installs itself here at module init.
  # The hook takes the entry-point id + the marshalled args and returns a fully
  # formed EntryPointResult; ``nil`` means "no resource lane linked", in which
  # case an unknown entry point is the usual hard error.
  type ResourceOpDispatch* = proc (entryPointId: string;
                                   args: seq[BoxedValue]): EntryPointResult
                                  {.nimcall.}
  var resourceOpDispatchHook: ResourceOpDispatch = nil

  proc setResourceOpDispatchHook*(hook: ResourceOpDispatch) =
    ## Installed by ``repro_resources`` (RP5b) so the provider serve loop can
    ## dispatch resource driver ops as protocol entry points.
    resourceOpDispatchHook = hook

  proc isResourceOpEntryPoint(entryPointId: string): bool =
    ## A resource op entry point is ``<typeId>.<op>`` for one of the five
    ## driver ops. Package/foreach/dev-env ids never collide with these
    ## suffixes (``.root`` / ``:dev-env`` / foreach stable names).
    for op in [".identity", ".digest", ".observe", ".plan", ".apply"]:
      if entryPointId.endsWith(op):
        return true
    false

  proc serveProviderSession(pkg: PackageDef; buildProc: proc ();
                            foreachDefs: openArray[ProviderForeachDef];
                            foreachDispatch: proc (
                              request: ProviderGraphRequest): GraphFragment;
                            devEnvProc: proc ()): int =
    ## RP2 serve loop (v1 §2-4). Reads EngineHello, replies with the
    ## ProviderManifest, then services InvokeEntryPoint frames against the
    ## existing entry-point machinery until the engine closes the pipe (EOF).
    ##
    ## The frames travel on the private descriptors ``protocol_channel``
    ## set up before any recipe code ran, never on ``stdout`` / ``stdin``,
    ## which recipe code owns (Low-Level-Provider-Protocol.md §2.2). Without
    ## that channel the provider refuses to serve.
    var channel: tuple[fromEngine, toEngine: Stream]
    try:
      channel = openProviderProtocolStreams()
    except IOError as err:
      stderr.writeLine("repro provider serve: " & err.msg)
      return 2
    let toEngine = channel.toEngine
    let fromEngine = channel.fromEngine
    # Handshake: EngineHello -> ProviderManifest. Nothing is negotiated yet,
    # so the hello is read under its own fixed bound.
    let helloFrame = fromEngine.readFrame(ProviderSessionHelloFrameLength)
    if helloFrame.messageType != smtEngineHello:
      stderr.writeLine("repro provider serve: expected EngineHello, got " &
        $ord(helloFrame.messageType))
      return 2
    let hello = decodeEngineHello(helloFrame.payload)
    if hello.maxFrameLength < ProviderSessionMinFrameLength:
      stderr.writeLine("repro provider serve: engine frame bound " &
        $hello.maxFrameLength & " is below the minimum " &
        $ProviderSessionMinFrameLength)
      return 2
    # The bound for the rest of the session, both directions (§2.1).
    let maxFrame = min(hello.maxFrameLength, ProviderSessionMaxFrameLength)
    proc sendResult(res: EntryPointResult) =
      ## A result the engine would refuse as oversized is replaced by a
      ## failure naming the size, which always fits (§2.1).
      let payload = encodeEntryPointResult(res)
      if payload.len + 2 > int(maxFrame):
        toEngine.writeFrame(smtEntryPointResult, encodeEntryPointResult(
          EntryPointResult(ok: false, hasValue: false,
            diagnostics: @[SessionDiagnostic(severity: "error",
              message: "entry point result of " & $(payload.len + 2) &
                " bytes exceeds the negotiated frame maximum of " &
                $maxFrame & " bytes")])), maxFrame)
      else:
        toEngine.writeFrame(smtEntryPointResult, payload, maxFrame)
    # The manifest's providerArtifactId is the identity the engine reconciles
    # against its expected RP1 ProviderArtifactId; the EngineHello does not
    # carry one, so v1 keeps the manifest self-reported id (see the RP2
    # fingerprint-reconciliation note in the milestone). ``lockSliceId`` from
    # the hello flows into each request below.
    let manifest = providerManifest(pkg, "", foreachDefs)
    var wireManifest = manifest
    wireManifest.maxFrameLength = maxFrame
    toEngine.writeFrame(smtProviderManifest,
      encodeProviderManifestMsg(wireManifest), maxFrame)
    while true:
      var frame: tuple[messageType: SessionMessageType; payload: seq[byte]]
      try:
        frame = fromEngine.readFrame(maxFrame)
      except ProviderSessionClosed:
        # EOF at a frame boundary = the engine tore the session down.
        break
      except ProviderSessionError as err:
        # Any other framing error leaves the stream position unknown, so the
        # provider stops serving and says why (§2.6).
        stderr.writeLine("repro provider serve: " & err.msg)
        return 2
      if frame.messageType == smtBindDependencies:
        # RP3 (v1 §4): the engine wires dependency handles into this session.
        # Store them for the build body to reach via ``boundDependencyResult``,
        # then acknowledge so the engine knows the bind took effect before it
        # invokes an entry point that needs a dependency.
        let bindMsg = decodeBindDependencies(frame.payload)
        setProviderDependencyBindings(bindMsg.bindings)
        toEngine.writeFrame(smtBindDependenciesAck, @[], maxFrame)
        continue
      if frame.messageType != smtInvokeEntryPoint:
        stderr.writeLine("repro provider serve: expected InvokeEntryPoint, got " &
          $ord(frame.messageType))
        return 2
      let invoke = decodeInvokeEntryPoint(frame.payload)
      # RP5b (v1 §5): a resource driver op (``<typeId>.observe`` etc.) is
      # dispatched to the registered driver through the resource lane's hook,
      # bypassing the ``ProviderGraphRequest`` request/fragment machinery the
      # package/foreach entry points use — its args + result are the
      # resource-lane BoxedValues (ResourceInstance / ObservedState /
      # ResourceBinding), not a graph request/response.
      if resourceOpDispatchHook != nil and
          isResourceOpEntryPoint(invoke.entryPointId):
        var resResult: EntryPointResult
        try:
          resResult = resourceOpDispatchHook(invoke.entryPointId, invoke.args)
        except CatchableError as err:
          resResult = EntryPointResult(ok: false, hasValue: false,
            diagnostics: @[SessionDiagnostic(severity: "error",
              message: err.msg)])
        sendResult(resResult)
        continue
      var result = EntryPointResult(ok: false)
      try:
        if invoke.args.len != 1:
          raise newException(ValueError,
            "InvokeEntryPoint expects exactly one request arg, got " &
            $invoke.args.len)
        var request = unboxGraphRequest(invoke.args[0])
        if request.entryPointId.len == 0:
          request.entryPointId = invoke.entryPointId
        if request.lockSliceId.len == 0:
          request.lockSliceId = hello.lockSliceId
        let response = dispatchProviderGraphRequest(pkg, request, manifest,
          buildProc, foreachDispatch, devEnvProc)
        result.ok = true
        result.value = boxGraphResponse(response)
        result.hasValue = true
        if response.kind == pskGraphResult:
          result.evaluationInputs = response.fragment.evaluationInputs
        elif response.kind == pskDevEnvResult:
          result.evaluationInputs = response.devEnv.evaluationInputs
      except CatchableError as err:
        result.ok = false
        result.hasValue = false
        result.diagnostics = @[SessionDiagnostic(severity: "error",
          message: err.msg)]
      sendResult(result)
    0

  proc runPackageProvider*(pkg: PackageDef; buildProc: proc ();
                           foreachDefs: openArray[ProviderForeachDef] = [];
                           foreachDispatch: proc (
                             request: ProviderGraphRequest): GraphFragment = nil;
                           devEnvProc: proc () = nil): int {.dynOrStatic.} =
    try:
      # Any body that raised during the startup pass is reported here,
      # once per process, before a single request is answered. The pass is
      # speculative and its failures are contained -- a recipe must not be
      # able to abort a binary that also carries every OTHER recipe in the
      # project -- but contained is not the same as unreported, and this
      # is the only place an operator can be told which package it was.
      for failure in providerStartupBodyFailures():
        stderr.writeLine(ProviderStartupBodyFailurePrefix & failure)
      let params = commandLineParams()
      if ProviderServeFlag in params:
        # RP2: long-lived stdio session (v1 §2-4).
        return serveProviderSession(pkg, buildProc, foreachDefs,
          foreachDispatch, devEnvProc)
      # Pre-RP2: single-shot, file-based request/response.
      let paths = parseProviderProtocolArgs(params)
      let request = readProviderRequestFile(paths.requestPath)
      let manifest = providerManifest(pkg, request.providerArtifactId,
        foreachDefs)
      let response = dispatchProviderGraphRequest(pkg, request, manifest,
        buildProc, foreachDispatch, devEnvProc)
      writeProviderResponseFile(paths.responsePath, response)
      0
    except CatchableError as err:
      stderr.writeLine("repro project provider: error: " & err.msg)
      1

else:
  # Outside provider mode the two entry points above do not exist, and a
  # call to one used to fail as `undeclared identifier: 'buildPackageFragment'`
  # followed by spelling suggestions. That reads as a missing import or a
  # rename and never names the define, so the reader looks in the wrong
  # place (reprobuild-pm issues/2026-11-14-test-from-source-custom-convention-
  # does-not-compile-buildpackagefragment-undeclared.md). These stand-ins
  # accept every call shape the real procs do and carry the `{.error.}`
  # pragma, which Nim reports at each CALL SITE, naming the define instead.
  #
  # The receivers are `untyped` template parameters so that those arguments
  # are not type-checked first: `ProviderGraphRequest`, `GraphFragment` and
  # `DevEnvResult` come from `repro_provider_runtime`, which this module
  # re-exports only in provider mode. A template that is never called costs
  # nothing, and an unexpanded reference in another template or generic does
  # not trigger the error, so code that only mentions these names outside
  # provider mode is unaffected.
  const ProviderModeOnlyMessage =
    "exists only when compiled with -d:reproProviderMode. The engine and " &
    "the provider binaries compile with it, and repro_tests.nim enrolls " &
    "every test that reaches it with defines: @[\"reproProviderMode\"]; " &
    "a standalone `nim c` or `nim check` must pass -d:reproProviderMode too"

  template buildPackageFragment*(pkg, request, buildProc: untyped;
                                 includeDefault = true): untyped {.
      error: "buildPackageFragment " & ProviderModeOnlyMessage.} =
    discard

  template buildPackageDevEnv*(pkg, request, devEnvProc: untyped): untyped {.
      error: "buildPackageDevEnv " & ProviderModeOnlyMessage.} =
    discard
