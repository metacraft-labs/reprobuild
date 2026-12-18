## The provider-compile edge's published trace substitutes on a separately
## rooted consumer, and what it serves behaves like a fresh compile.
##
## The project's recipe has a `build:` block, so its provider is compiled from
## the recipe rather than served by the prebuilt standard provider. The
## producer and the consumer run in one leased Incus container
## (`published_trace_consumer_fixture`) and use the same installed engine,
## because the provider compile's identity includes the engine's own
## installation and environment: a producer on the host's dev shell keys it
## differently for that reason alone. They differ in what V2 asks: each is
## an ordinary account of its own, with another `HOME`, checkout path and
## depth, store root and an empty action cache. Neither is the container's
## root: root's `nix` would use the store directly, which is mounted
## read-only, instead of the host's daemon (`guestNixQueryEnv`), so no store
## path's identity could be asked. Not root, they build without RunQuota.
## Every side compiles the provider with the dev shell's Nim and C compiler,
## by their `/nix/store` paths (`pinnedNimCompiler`, `pinnedCCompiler` say
## why). The producer builds with portable records on, publishing signed to
## the gate's cache server; the consumer builds a fresh copy of the same
## sources, and its provider compile (`__repro_provider_compile`) must be
## served from the producer's published trace: zero hits fails.
##
## The provider binary is not byte-reproducible across checkout depths, so
## V1 is met by a named behavioural check, "provider-graph equivalence":
##
## - the served provider and a fresh one emit the same build graph at the
##   consumer's checkout (`repro graph --json`, both written by the same
##   consumer engine), leaving out the fields that record how the graph was
##   obtained rather than what it is;
## - the graph was emitted by the served provider, not by a recompile: the
##   provider binary's digest is the same before and after the graph run;
## - the build the served provider drives produces outputs byte-identical to
##   the fresh build's.
##
## The fresh side is the oracle of §3: the same mutated sources at the
## consumer's checkout path, after the consumer's tree is removed, with an
## empty `HOME`, no remote cache and every local cache disabled.
##
## The provider-compile edge's own text-scan cache
## (`REPRO_PROVIDER_COMPILE_CACHE`) is off on every side, so a hit can only
## come from the published trace.
##
## A second case edits a file the provider compile reads inside the build
## body (`staticRead`), so the provider must change while the compile's
## lookup key does not: the consumer must not be served the producer's
## provider, or if it is, its graph must still equal the fresh one. A
## verifier that accepts a record on its lookup key alone serves the stale
## provider here, and the graph comparison turns red.
##
## Each case prints `[case] <name>: substituted+equivalent | missed`; a
## violation prints a `[V1-FAIL]` line, which the falsifier gate reads.
##
## V7: the gate's sources must not import the identity code. That is checked
## at compile time below.
##
## MOCK POLICY: none (see the fixture).

import std/[exitprocs, json, os, strutils, tables, unittest]

# The container is driven through gosti, an optional sibling: without it
# the gate prints a skip (not a pass) instead of failing to compile.
when not defined(gostiAvailable):
  echo "[skip] the gosti sibling is not checked out; the gate drives its " &
    "consumer container through it"
else:
  import library_cache_sharing_fixture
  import published_trace_consumer_fixture

  const
    ForbiddenImports = ["repro_local_store", "portable_fingerprint",
      "portable_memo", "trace_codec", "logical_root",
      "repro_binary_cache_client", "cache_key"]
      ## The fingerprinting, the trace codec, `deriveCacheEntryKey` and the
      ## logical-root resolver (§3). An expected value computed with them
      ## would agree with the code under test by construction.

  static:
    for source in [
        staticRead("t_e2e_published_trace_substitutes_on_separately_rooted_consumer.nim"),
        staticRead("published_trace_consumer_fixture.nim"),
        staticRead("library_cache_sharing_fixture.nim")]:
      # Every code line is checked, not only lines starting with `import`,
      # so a name on the continuation line of an import list is caught too.
      # Comments and strings may name the modules. The modules the sources
      # import are checked by `t_published_trace_gate_imports_no_identity_code`.
      for line in source.splitLines():
        var code = line.strip()
        let hash = code.find('#')
        if hash >= 0:
          code = code[0 ..< hash]
        if code.len == 0 or code.startsWith("\"") or code.startsWith("##"):
          continue
        var outsideStrings = ""
        var inString = false
        for c in code:
          if c == '"':
            inString = not inString
          elif not inString:
            outsideStrings.add(c)
        for name in ForbiddenImports:
          for token in outsideStrings.split({' ', ',', '[', ']', '/', '(',
              ')', '.', ':'}):
            doAssert token != name, "V7: the gate names " & name & ": " &
              line.strip()

  const
    GateName = "t_e2e_published_trace_substitutes_on_separately_rooted_consumer"
    ProviderEdge = "__repro_provider_compile"
    ProvenanceFields = ["providerCompileCacheHit", "providerGraphCacheHit",
      "loweredGraphCacheHit", "providerInvocations"]
      ## Graph members that record how the graph was obtained, not what it
      ## is. A served provider and a fresh one differ in them by
      ## construction.
    TextScanCacheOff = ("REPRO_PROVIDER_COMPILE_CACHE", "off")
      ## The provider compile's older cache, keyed by a text scan of the
      ## recipe. Off on every side, so only the published trace can serve.
    Recipe = """import repro_project_dsl

package m17Provider:
  build:
    # `m17_extra.txt` is read when the provider is compiled, inside the
    # build body; the edited-recipe case changes it.
    const extra = staticRead("m17_extra.txt")
    fs.writeText(actionId = "m17-write-marker", output = "out/marker.txt",
      text = "built by the project's provider\n" & extra)
"""
      ## A recipe the standard provider cannot serve (a `build:` block), so
      ## the project's own provider is compiled from it: the
      ## `__repro_provider_compile` edge the gate is about. It also declares
      ## an action with an output, so the build the provider drives has bytes
      ## to compare.
    ExtraUnedited = ""
      ## `m17_extra.txt` as the producer has it.
    ExtraEdited = "edited by the consumer\n"
      ## `m17_extra.txt` in the edited-recipe case. The provider compile reads
      ## it inside the build body, which the project interface does not
      ## evaluate, so the compile's lookup key is unchanged and only its
      ## observed inputs differ: a verifier that accepts a record on its key
      ## alone serves the stale provider, whose graph names the old text.
      ## (The file is read in the build body, not included at the top level:
      ## an included declaration changes the interface, and so the key, and
      ## no verifier fault could serve a stale provider for it.)

  proc writeProject(dest: string) =
    ## The gate's project: `Recipe` and its included file, unedited.
    createDir(dest)
    writeFile(dest / "repro.nim", Recipe)
    writeFile(dest / "m17_extra.txt", ExtraUnedited)

  proc pinnedNimCompiler(): string =
    ## The Nim compiler every side's provider compile runs: the dev shell's
    ## (the pinned fork), by its `/nix/store` path, which the container
    ## reaches through its read-only store mount. Without it the engine
    ## provisions a stock Nim, whose link step runs through `/bin/sh`: a
    ## host file outside every logical root, which keeps the record local,
    ## so nothing would be published and the gate would judge nothing.
    let found = findExe("nim")
    if found.len == 0:
      raise newException(OSError, "no `nim` on PATH; run the gate from the " &
        "dev shell, whose Nim is the pinned fork")
    result = expandFilename(found)
    if not result.startsWith("/nix/store/"):
      raise newException(OSError, "`nim` resolves to " & result &
        ", not under /nix/store, so the container cannot run it")

  proc pinnedCCompiler(): string =
    ## The C compiler every side's provider compile runs: the dev shell's
    ## `CC` (gcc), by its `/nix/store` path, given as `REPRO_BOOTSTRAP_CC`,
    ## which outranks `CC` and the toolchain the tarball bootstrap realizes
    ## (`repro_core/c_compiler`). Without it the container's engine compiles
    ## with that toolchain's clang wrapper, whose Linux driver reads
    ## `/etc/os-release`, `/etc/lsb-release`, `/etc/redhat-release` and
    ## `/etc/debian_version` to choose its defaults: host files outside every
    ## logical root, which keep the record local (they are real inputs of
    ## its output, so that is right), and the gate would judge nothing.
    let found = findExe(getEnv("CC", "gcc"))
    if found.len == 0:
      raise newException(OSError, "no C compiler for `CC` on PATH; run the " &
        "gate from the dev shell")
    result = expandFilename(found)
    if not result.startsWith("/nix/store/"):
      raise newException(OSError, "`CC` resolves to " & result &
        ", not under /nix/store, so the container cannot run it")

  proc isDeclared(path, output, checkout: string): bool =
    ## `path` (relative to `checkout`, from `guestTreeDigests`) is the file
    ## the report's declared `output` names. A report names an output
    ## absolute, or relative to the directory its action writes in, which
    ## for a `build:` block's action lies under `.repro/build`: there it is
    ## a suffix of the path.
    if output.isAbsolute:
      path == output.relativePath(checkout)
    else:
      path == output or path.endsWith("/" & output)

  proc withDeclaredOutputs(tree: OrderedTable[string, string];
                           checkout: string; declared: openArray[string]):
                           OrderedTable[string, string] =
    ## What V1 compares: `sourcesAndOutputs`, plus every file of `tree` a
    ## declared output names relatively, which `sourcesAndOutputs` (matching
    ## absolute paths) leaves out when it lies under `.repro/build`.
    result = sourcesAndOutputs(tree, checkout, declared)
    for path, digest in tree:
      for output in declared:
        if path.isDeclared(output, checkout):
          result[path] = digest

  proc served(run: GuestRun): bool =
    ## The provider binary came from the cache: some consultation of the
    ## provider-compile edge hit, and none launched a compile.
    ## Only that edge is judged: the provider-compile results also carry
    ## the interface-extraction edges it depends on.
    var hit = false
    for item in run.providerCompile:
      if item.id != ProviderEdge: continue
      if item.launched: return false
      if item.cacheDecision == "cdHit": hit = true
    hit

  proc compiled(run: GuestRun): bool =
    ## Some consultation of the provider-compile edge launched a compile.
    for item in run.providerCompile:
      if item.id == ProviderEdge and item.launched: return true

  proc providerAccount(run: GuestRun): string =
    ## Every consultation of the provider-compile edge, and its trace: why it
    ## hit, missed, published or was refused.
    if run.providerCompile.len == 0:
      return ProviderEdge & ": not in the report"
    for item in run.providerCompile:
      result.add(item.id & ": launched=" & $item.launched &
        " decision=" & item.cacheDecision &
        (if item.cacheMissReason.len > 0: " miss=" & item.cacheMissReason
         else: "") &
        (if item.cachePublishSkipReason.len > 0:
           " publish-skip=" & item.cachePublishSkipReason else: ""))
      for event in item.trace:
        if event.event.contains("portable") or event.event.contains("cache") or
            event.event.contains("publish"):
          result.add(" | " & event.event & ": " & event.detail)
      result.add("\n")

  proc withoutProvenance(node: JsonNode): JsonNode =
    ## `node` with every `ProvenanceFields` member removed, at any depth.
    case node.kind
    of JObject:
      result = newJObject()
      for key, value in node.pairs:
        if key notin ProvenanceFields:
          result[key] = withoutProvenance(value)
    of JArray:
      result = newJArray()
      for item in node.items:
        result.add(withoutProvenance(item))
    else:
      result = node

  proc graphText(json: string): string =
    ## The graph as compared: parsed, provenance removed, written back as
    ## compact text. "" when the run wrote no parsable graph.
    try: $withoutProvenance(parseJson(json))
    except JsonParsingError, ValueError: ""

  proc firstDifference(a, b: string): string =
    ## Where two graph texts first differ, with a little context.
    var i = 0
    while i < min(a.len, b.len) and a[i] == b[i]: inc i
    let start = max(0, i - 80)
    "at offset " & $i & ": served ..." & a[start ..< min(a.len, i + 80)] &
      "... fresh ..." & b[start ..< min(b.len, i + 80)] & "..."

  proc v1Fail(what: string) =
    ## One line per V1 violation; `t_published_trace_verifier_falsifiers`
    ## reads these lines.
    echo "  [V1-FAIL] ", what

  var gate = startGate(GateName, nixDaemon = true)
  # The container, the server and the scratch tree are removed however the
  # program ends, pass or fail.
  addExitProc(proc () = gate.stopGate())

  # The exit procedure covers `quit`; the `finally` covers an unhandled
  # exception, which runs no exit procedure.
  try:
    suite "the provider-compile edge's trace on a separately rooted consumer":

      # The producer is an ordinary account in the SAME container, running
      # the consumer's installed engine: the provider compile's identity
      # includes the engine's own installation and environment (its helper,
      # its wrapper variables, its tool path), so a producer on the host's
      # dev shell computes another key for that reason alone. What differs
      # between the two is what V2 asks: user, `HOME`, checkout path and
      # depth, store root and action cache.
      const
        ProducerHome = "/srv/m17-producer/home"
        ProducerParent = "/srv/m17-producer/ws"
      let producerCheckout = ProducerParent / "project"
      let producerSource = gate.scratch / "producer-src" / "project"
      writeProject(producerSource)
      gate.prepareGuestProducer(ProducerHome)
      gate.pushTree(producerSource, ProducerParent)
      doAssert gate.guestExec(@["chown", "-R",
        $GuestProducerUid & ":" & $GuestProducerUid, ProducerParent]).code == 0
      let nimCompiler = ("REPRO_NIM_COMPILER", pinnedNimCompiler())
      let cCompiler = ("REPRO_BOOTSTRAP_CC", pinnedCCompiler())
      echo "  [gate] provider compilers: ", nimCompiler[1], " ", cCompiler[1]
      # The engine asks the Nix store each store path's identity; the
      # container has the host's store but no `nix` (`guestNixQueryEnv`).
      let nixQuery = guestNixQueryEnv()
      let produced = gate.guestProducerBuild(producerCheckout, ProducerHome,
        extraEnv = @[TextScanCacheOff, nimCompiler, cCompiler] & nixQuery)
      doAssert produced.code == 0, "producer build failed:\n" & produced.output
      # The producer's own account of its provider compile: whether it
      # published, or why not, so a consumer miss can be told apart from a
      # record that was never offered. The compile runs as a build of its
      # own, whose key and publication are in the console output.
      echo "  [producer] ", providerAccount(produced)
      for line in produced.output.splitLines():
        if line.contains("providerCompileEdge") or
            line.strip().startsWith("portable-"):
          echo "  [producer] ", line.strip()

      # The consumer (and the oracle) are an ordinary account too, not the
      # container's root: as root, `nix` uses the store directly instead of
      # the daemon, and the store is mounted read-only, so no store path's
      # identity could be asked (`guestNixQueryEnv`). It differs from the
      # producer's account, so the user still differs as V2 asks. Not root,
      # it builds without RunQuota, as the producer does.
      const ConsumerAccount = GuestOrdinaryConsumerUid
      gate.prepareGuestAccount(ConsumerAccount, "m17consumer", ConsumerHome,
        signingKey = false)

      var caseIndex = 0

      proc runCase(name, mutation: string):
          tuple[consumer, oracle: GuestRun; graphsEqual: bool;
                servedUnchanged: bool; diff: seq[string]; outputs: int;
                graphDiff: string] =
        ## One case: the consumer builds and renders its graph with the
        ## producer's cache trusted, then the oracle does the same from a
        ## fresh copy. `mutation` is a shell command run in each fresh copy
        ## before its build, as the consumer; "" for none.
        inc caseIndex
        # The consumer and the oracle build the same sources at the SAME
        # path, and with the same `HOME` path emptied in between: the
        # toolchain writes the checkout path into outputs, and a graph may
        # name paths under `HOME`, so both read the same and the comparison
        # judges only the provider. The path still differs from the
        # producer's in root and depth, as V2 asks.
        let parent = "/work/c/deeper/e2e-" & $caseIndex
        let checkout = parent & "/project"
        let home = ConsumerHome & "/e2e-" & $caseIndex
        let source = gate.scratch / ("sources-" & $caseIndex) / "project"
        writeProject(source)
        proc prepare() =
          ## A fresh copy of the sources at `checkout`, mutated, and an empty
          ## `HOME`.
          doAssert gate.guestExec(@["rm", "-rf", parent, home]).code == 0
          doAssert gate.guestExec(@["mkdir", "-p", home]).code == 0
          gate.pushTree(source, parent)
          gate.chownGuest(ConsumerAccount, parent)
          gate.chownGuest(ConsumerAccount, home)
          if mutation.len > 0:
            let r = gate.guestExec(@["sh", "-c", mutation],
              user = ConsumerAccount, cwd = checkout)
            doAssert r.code == 0, name & ": mutation failed: " & r.output
        let env = @[TextScanCacheOff, nimCompiler, cCompiler,
          ("REPROBUILD_NO_RUNQUOTA", "1")] & nixQuery

        prepare()
        result.consumer = gate.guestBuild(checkout, home, substitute = true,
          extraEnv = env, user = ConsumerAccount)
        let servedDigest = gate.guestFileDigest(result.consumer.providerBinary)
        let consumerGraph = gate.guestGraph(checkout, home, substitute = true,
          extraEnv = env, user = ConsumerAccount)
        checkpoint("consumer graph run:\n" & consumerGraph.output)
        # The graph must come from the provider the build was served: a graph
        # run that recompiled would replace the binary.
        result.servedUnchanged = servedDigest.len > 0 and
          gate.guestFileDigest(result.consumer.providerBinary) == servedDigest
        let consumerTree = gate.guestTreeDigests(checkout)

        prepare()
        result.oracle = gate.guestBuild(checkout, home, substitute = false,
          extraEnv = env, user = ConsumerAccount)
        let oracleGraph = gate.guestGraph(checkout, home, substitute = false,
          extraEnv = env, user = ConsumerAccount)
        checkpoint("oracle graph run:\n" & oracleGraph.output)
        let oracleTree = gate.guestTreeDigests(checkout)

        let a = graphText(consumerGraph.json)
        let b = graphText(oracleGraph.json)
        result.graphsEqual = consumerGraph.code == 0 and oracleGraph.code == 0 and
          a.len > 0 and a == b
        if not result.graphsEqual and a.len > 0 and b.len > 0:
          result.graphDiff = firstDifference(a, b)
        let declared = result.consumer.declaredOutputs &
          result.oracle.declaredOutputs
        let consumerOutputs = withDeclaredOutputs(consumerTree, checkout,
          declared)
        result.diff = treeDifference(consumerOutputs,
          withDeclaredOutputs(oracleTree, checkout, declared))
        for output in declared:
          for path in consumerOutputs.keys:
            if path.isDeclared(output, checkout):
              inc result.outputs
              break

      test "control: the unmutated provider is served, equivalent to a fresh compile":
        let r = runCase("control", "")
        checkpoint(r.consumer.output)
        checkpoint(r.oracle.output)
        require r.consumer.code == 0
        require r.oracle.code == 0
        echo "  [provider] consumer:\n", providerAccount(r.consumer)
        echo "  [provider] oracle:\n", providerAccount(r.oracle)
        # Zero hits fails (§1): a consumer that always recompiles would pass
        # every comparison below vacuously.
        echo "  [control-hits] provider: ", (if r.consumer.served: 1 else: 0),
          " of 1"
        check r.consumer.served
        # The oracle is fresh: it compiled its own provider.
        check r.oracle.compiled
        check r.servedUnchanged
        check r.graphsEqual
        if r.consumer.served and not r.graphsEqual:
          v1Fail("control: the served provider's graph differs from a fresh " &
            "one " & r.graphDiff)
        check r.outputs > 0
        check r.diff.len == 0
        if r.consumer.served and r.diff.len > 0:
          v1Fail("control: outputs differ from the oracle: " & r.diff.join(", "))
        echo "  [case] control: ",
          (if not r.consumer.served: "missed"
           elif r.graphsEqual and r.diff.len == 0: "substituted+equivalent"
           else: "SUBSTITUTED+DIFFERENT")

      test "mutation: an edited file the recipe reads is not served the old provider":
        # The provider compile reads `m17_extra.txt` in the build body; the
        # case changes it, so the provider must emit another graph.
        let mutation = "printf '%s' " & quoteShell(ExtraEdited) &
          " > m17_extra.txt"
        let r = runCase("edited-read-file", mutation)
        checkpoint(r.consumer.output)
        checkpoint(r.oracle.output)
        echo "  [provider] consumer:\n", providerAccount(r.consumer)
        # A build that fails where the fresh one succeeds (or the reverse) is
        # a V1 violation as well.
        check r.consumer.code == r.oracle.code
        if r.consumer.code != r.oracle.code:
          v1Fail("edited-read-file: consumer exit " & $r.consumer.code &
            ", fresh exit " & $r.oracle.code)
        # The fresh graph must actually carry the edit, or the comparison
        # below would judge nothing.
        check r.oracle.code == 0
        if r.consumer.served:
          check r.graphsEqual
          if not r.graphsEqual:
            v1Fail("edited-read-file: served the producer's provider, " &
              "whose graph differs from a fresh one " & r.graphDiff)
          check r.diff.len == 0
          if r.diff.len > 0:
            v1Fail("edited-read-file: outputs differ from the oracle: " &
              r.diff.join(", "))
        echo "  [case] edited-read-file: ",
          (if not r.consumer.served: "missed"
           elif r.graphsEqual and r.diff.len == 0: "substituted+equivalent"
           else: "SUBSTITUTED+DIFFERENT")
  finally:
    gate.stopGate()
