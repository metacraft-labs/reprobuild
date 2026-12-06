## A published trace used by a separately rooted consumer: every consumer-side
## mutation leads to a rebuild whose outputs equal a fresh build, and the
## unmutated case substitutes.
##
## The consumer is a leased Incus container with another user, `HOME`,
## checkout path and empty cache (`published_trace_consumer_fixture`). The
## producer builds two projects with portable records on and publishes them
## signed: `reprobuild-examples/c-cpp-mode3/binary-with-library`, and the
## fixture's channels project, which carries the §4 channels the example
## cannot: `#include_next`, a helper whose executable bit decides whether it
## runs, a passthrough variable read through `getenv`, a directory gcc
## enumerates (a precompiled-header directory), a read outside every
## logical root and a timestamp-policy edge. The §6 canary project (a
## statically linked image) is built apart, because a monitor loss disables
## the action cache for the rest of its build. For
## each case the consumer gets a fresh copy of the sources, the case's
## mutation is applied there, and it builds with the producer's cache
## trusted. The expected outputs come from an oracle build of the same
## mutated sources in the same container, with no remote cache and every
## local cache disabled (see `guestBuild`). Nothing is computed from the
## identity code: the gate compares bytes.
##
## Each case prints `[case] <name>: substituted+identical | missed`. A case
## fails only when the consumer substituted outputs that differ from the
## oracle's, or when one of the two builds failed and the other did not.
## Each project's unmutated control must substitute (the example's compile
## edge, and every channel edge), or the gate fails: a consumer that always
## rebuilds passes every mutation vacuously. The channels control also
## checks that the passthrough variable reached its edge. Each canary must
## run on the producer without publishing, and run again on the consumer.
##
## V7: the gate's sources must not import the identity code. That is checked
## at compile time below.
##
## MOCK POLICY: none (see the fixture).

import std/[exitprocs, os, osproc, strutils, tables, unittest]

# The container is driven through gosti, an optional sibling: without it
# the gate prints a skip (not a pass) instead of failing to compile.
when not defined(gostiAvailable):
  echo "[skip] the gosti sibling is not checked out; the gate drives its " &
    "consumer container through it"
else:
  import repro_test_support
  import library_cache_sharing_fixture
  import published_trace_consumer_fixture
  import repro_test_support/reasoned_skip

  const
    ForbiddenImports = ["repro_local_store", "portable_fingerprint",
      "portable_memo", "trace_codec", "logical_root",
      "repro_binary_cache_client", "cache_key"]
      ## The fingerprinting, the trace codec, `deriveCacheEntryKey` and the
      ## logical-root resolver (§3). An expected value computed with them would
      ## agree with the code under test by construction.

  static:
    for source in [staticRead("t_published_trace_consumer_mutations_rebuild.nim"),
                   staticRead("published_trace_consumer_fixture.nim"),
                   staticRead("library_cache_sharing_fixture.nim")]:
      # Every code line is checked, not only lines starting with `import`,
      # so a name on the continuation line of an import list is caught too.
      # Comments and strings are allowed to name the modules. The check
      # covers the gate's own sources; the modules they import are checked
      # by `t_published_trace_gate_imports_no_identity_code`.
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
    GateName = "t_published_trace_consumer_mutations_rebuild"
    CompileEdge = "ccpp-direct-compile-mathlib-add.c"

  proc exampleSource(): string =
    result = workspaceRootForRepo(ReprobuildRoot) / "reprobuild-examples" /
      "c-cpp-mode3" / "binary-with-library"
    if not fileExists(result / "repro.nim"):
      skipGate(GateName, "reprobuild-examples is not checked out beside " &
        "reprobuild")

  type
    Project = enum
      pExample
        ## `reprobuild-examples/c-cpp-mode3/binary-with-library`.
      pChannels
        ## `writeChannelsProject`: the channels the example cannot carry.
      pCanaryStatic
        ## `writeCanaryProject`: a statically linked image.

    Mutation = object
      name: string
      project: Project
      shell: string
        ## A shell command run in the consumer's fresh checkout, as the
        ## consumer, after the copy and before the build. "" for none.
      env: seq[(string, string)]
        ## Variables the consumer's and the oracle's builds set over the
        ## producer's (channels project only).

  proc substituted(run: GuestRun; id: string): bool =
    ## The edge's outputs came from the cache: a hit, and not launched. An
    ## edge skipped because a dependency failed is not launched either, so
    ## `launched` alone would read that skip as a substitution.
    id in run.edges and run.edges[id].cacheDecision == "cdHit" and
      not run.edges[id].launched

  proc edgeTrace(edges: OrderedTable[string, EdgeOutcome]; id: string): string =
    ## Edge `id`'s cache decision and every portable-identity, publication and
    ## cache event the build's trace recorded for it: why it hit, missed,
    ## published or was refused.
    if id notin edges:
      return id & ": not in the build"
    let edge = edges[id]
    result = id & ": launched=" & $edge.launched & " cache=" &
      edge.cacheDecision
    for event in edge.trace:
      result.add("\n  " & event.event & " " & event.detail)

  proc tracedWeakHex(edges: OrderedTable[string, EdgeOutcome]; id: string):
      string =
    ## The portable weak fingerprint edge `id`'s trace names, or "".
    if id notin edges:
      return ""
    for event in edges[id].trace:
      if event.event == "portable-fingerprint":
        for field in event.detail.splitWhitespace():
          if field.startsWith("weak="):
            return field["weak=".len .. ^1]

  proc showRecordDiff(gate: Gate; producerEdges,
                      consumerEdges: OrderedTable[string, EdgeOutcome];
                      id, consumerCacheRoot: string) =
    ## On a miss with equal weak fingerprints, where the two portable records
    ## are, so the input whose identity differs can be read from them.
    let weak = tracedWeakHex(consumerEdges, id)
    if weak.len == 0 or weak != tracedWeakHex(producerEdges, id):
      echo "  [record-diff] ", id, ": weak fingerprints differ or are not ",
        "traced (producer ", tracedWeakHex(producerEdges, id), ", consumer ",
        weak, ")"
      return
    echo "  [record-diff] ", id, ": producer records under ",
      gate.scratch / "producer-cache" / "portable-memo" / weak
    for path in gate.pullConsumerRecords(weak, consumerCacheRoot):
      echo "  [record-diff] ", id, ": consumer record ", path

  proc writeSource(p: Project; dest: string) =
    case p
    of pExample: copyCheckout(exampleSource(), dest)
    of pChannels: writeChannelsProject(dest)
    of pCanaryStatic: writeCanaryProject(dest)

  proc linkSetup(p: Project): string =
    ## The shell that makes the project's links in a fresh checkout.
    if p == pChannels: ChannelLinkSetup else: ""

  proc caseEnv(m: Mutation): seq[(string, string)] =
    ## The channels project's builds always set the producer's values, then the
    ## case's own over them; the example's builds set none.
    if m.project == pChannels:
      for (k, v) in ChannelProducerEnv:
        var value = v
        for (mk, mv) in m.env:
          if mk == k: value = mv
        result.add((k, value))

  var gate = startGate(GateName)
  # The container, the server and the scratch tree are removed however the
  # program ends, pass or fail.
  addExitProc(proc () = gate.stopGate())

  # The exit procedure covers `quit`; the `finally` covers an unhandled
  # exception, which runs no exit procedure.
  try:
    suite "a published trace on a separately rooted consumer":

      var produced: array[Project, BuildRun]
      for p in Project:
        let producerCheckout = gate.scratch / "producer" / $p / "ws" / "project"
        p.writeSource(producerCheckout)
        if p.linkSetup.len > 0:
          let (output, code) = execCmdEx("sh -c " & quoteShell(p.linkSetup),
            workingDir = producerCheckout)
          doAssert code == 0, $p & ": link setup failed: " & output
        produced[p] = gate.producerBuild(producerCheckout,
          extraEnv = (if p == pChannels: @ChannelProducerEnv else: @[]))
        # Outside a test, a checkpoint is never printed: the failure carries the
        # producer's own account.
        doAssert produced[p].code == 0, $p & ": producer build failed:\n" &
          produced[p].output & "\n" & allEngineReasons(produced[p])

      var caseIndex = 0
      var controlsHit = true
        ## False once a control fails to substitute. The mutations are then
        ## skipped: each would pass vacuously (V4), and the gate has already
        ## failed on the control.
      proc runCase(m: Mutation): tuple[consumer, oracle: GuestRun;
                                       diff: seq[string]; outputs: int;
                                       checkout: string] =
        inc caseIndex
        # The consumer and the oracle build the same sources at the SAME path,
        # one after the other: a path the toolchain writes into an output (a
        # depfile, a binary's debug information) then reads the same in both,
        # and the comparison stays byte for byte. The path still differs from
        # the producer's, which is the separation V2 asks for.
        let parent = "/work/c/deeper/case-" & $caseIndex
        let checkout = parent & "/project"
        let source = gate.scratch / ("sources-" & $caseIndex) / "project"
        m.project.writeSource(source)
        proc prepare() =
          ## A fresh copy of the case's sources at `checkout`, mutated.
          doAssert gate.guestExec(@["rm", "-rf", parent]).code == 0
          gate.pushTree(source, parent)
          if m.project.linkSetup.len > 0:
            let r = gate.guestExec(@["sh", "-c", m.project.linkSetup],
              user = ConsumerUid, cwd = checkout)
            doAssert r.code == 0, m.name & ": link setup failed: " & r.output
          if m.shell.len > 0:
            let r = gate.guestExec(@["sh", "-c", m.shell], user = ConsumerUid,
              cwd = checkout)
            doAssert r.code == 0, m.name & ": mutation failed: " & r.output
        let home = ConsumerHome & "/case-" & $caseIndex
        let oracleHome = ConsumerHome & "/oracle-" & $caseIndex
        for h in [home, oracleHome]:
          doAssert gate.guestExec(@["mkdir", "-p", h], user = ConsumerUid).code == 0
        let env = m.caseEnv()
        prepare()
        # Whether the container can reach the cache right now. A lookup that
        # fails on transport reads as an ordinary miss, so a control that
        # misses must say which it was.
        let probe = gate.guestExec(@["curl", "-sS", "-m", "10", "-o",
          "/dev/null", "-w", "%{http_code}", gate.serverUrl & "/"])
        echo "  [probe] case ", caseIndex, " (", m.name, "): server answered ",
          probe.output.strip(), " (curl exit ", probe.code, ")"
        result.consumer = gate.guestBuild(checkout, home,
          substitute = true, extraEnv = env)
        let consumerTree = gate.guestTreeDigests(checkout)
        prepare()
        result.oracle = gate.guestBuild(checkout, oracleHome,
          substitute = false, extraEnv = env)
        let oracleTree = gate.guestTreeDigests(checkout)
        # V1 compares the sources and every declared output either build
        # names; byproducts beside them (depfiles) are not outputs.
        let declared = result.consumer.declaredOutputs &
          result.oracle.declaredOutputs
        let consumerOutputs = sourcesAndOutputs(consumerTree, checkout, declared)
        result.diff = treeDifference(consumerOutputs,
          sourcesAndOutputs(oracleTree, checkout, declared))
        result.outputs = 0
        for path in consumerOutputs.keys:
          if path.startsWith(".repro/build/"): inc result.outputs
        result.checkout = checkout

      proc outcome(consumer: GuestRun; diff: seq[string]): string =
        ## The §4 report for a case.
        var any = false
        for id in consumer.edges.keys:
          if consumer.substituted(id): any = true
        if not any: "missed"
        elif diff.len == 0: "substituted+identical"
        else: "SUBSTITUTED+DIFFERENT"

      proc v1Fail(what: string) =
        ## One line per V1 violation the corpus observes: substituted outputs
        ## that differ from the fresh build, a build that fails where the fresh
        ## build succeeds (or the reverse), or a substituted record that must
        ## never leave its host. `t_published_trace_verifier_falsifiers` reads
        ## these lines: a falsifier is caught only by one of them, never by a
        ## build that broke for another reason.
        echo "  [V1-FAIL] ", what

      proc policyFail(what: string) =
        ## One line per record substituted that must never leave its host: a
        ## timestamp-policy record, or one that read outside every logical
        ## root. Its bytes may still match, so it is not a V1 line; the
        ## falsifier gate accepts it only for the two falsifiers that remove
        ## those publication refusals.
        echo "  [POLICY-FAIL] ", what

      proc canaryFail(what: string) =
        ## One line per §6 canary whose refusal did not happen: a record of an
        ## edge the monitor could not fully observe was published. Read by
        ## `t_published_trace_verifier_falsifiers` like a `[V1-FAIL]` line.
        echo "  [CANARY-FAIL] ", what

      test "control: the unmutated example substitutes, byte-identical to a fresh build":
        let (consumer, oracle, diff, outputs, _) = runCase(
          Mutation(name: "control", project: pExample))
        checkpoint(consumer.output)
        checkpoint(oracle.output)
        require consumer.code == 0
        require oracle.code == 0
        # V4: the control must hit, or every case below would pass vacuously;
        # and it must have produced outputs, or the byte comparison below would
        # compare sources only.
        # §5: the control's hit count is printed, and zero fails.
        echo "  [control-hits] example: ",
          (if consumer.substituted(CompileEdge): 1 else: 0), " of 1"
        check consumer.substituted(CompileEdge)
        if not consumer.substituted(CompileEdge):
          controlsHit = false
          # Both halves of the exchange: what the producer published, and what
          # the consumer looked up.
          echo "  [control-miss] producer ", edgeTrace(produced[pExample].edges,
            CompileEdge)
          echo "  [control-miss] consumer ", edgeTrace(consumer.edges,
            CompileEdge)
          gate.showRecordDiff(produced[pExample].edges, consumer.edges,
            CompileEdge, ConsumerHome & "/case-" & $caseIndex & "/cache")
        check outputs > 0
        # V1: what was substituted equals what a fresh build produces.
        check diff.len == 0
        if diff.len > 0:
          checkpoint("differs from the oracle: " & diff.join(", "))
          v1Fail("control (example): differs from the oracle: " & diff.join(", "))
        echo "  [case] control (example): ", outcome(consumer, diff)

      test "control: the unmutated channels project substitutes every channel edge":
        let (consumer, oracle, diff, outputs, checkout) = runCase(
          Mutation(name: "control", project: pChannels))
        checkpoint(consumer.output)
        checkpoint(oracle.output)
        require consumer.code == 0
        require oracle.code == 0
        var hits = 0
        for id in ChannelEdges:
          if consumer.substituted(id): inc hits
        echo "  [control-hits] channels: ", hits, " of ", ChannelEdges.len
        check hits > 0
        var reasonsShown = false
        for id in ChannelEdges:
          check consumer.substituted(id)
          if not consumer.substituted(id):
            controlsHit = false
            if not reasonsShown:
              reasonsShown = true
              echo "  [control-miss] producer report: ",
                produced[pChannels].reportPath
              echo "  [control-miss] producer reasons:\n",
                allEngineReasons(produced[pChannels])
            echo "  [control-miss] producer ", edgeTrace(
              produced[pChannels].edges, id)
            echo "  [control-miss] consumer ", edgeTrace(consumer.edges, id)
            gate.showRecordDiff(produced[pChannels].edges, consumer.edges, id,
              ConsumerHome & "/case-" & $caseIndex & "/cache")
        # A read outside every logical root makes the record non-portable: the
        # consumer must run that edge itself (§5, "resolve a path outside the
        # logical roots"). A timestamp-policy record never leaves its host (§5,
        # "publish a timestamp-policy trace").
        for id in [ChannelOutsideEdge, ChannelTimestampEdge]:
          check id in consumer.edges
          check not consumer.substituted(id)
          if consumer.substituted(id):
            policyFail(id & ": substituted, and its record must not " &
              "leave its host")
        check outputs > 0
        check diff.len == 0
        if diff.len > 0:
          checkpoint("differs from the oracle: " & diff.join(", "))
          v1Fail("control (channels): differs from the oracle: " &
            diff.join(", "))
        # The passthrough reached `cc1` with the producer's value, so the
        # environment case below changes something the edge really read. An
        # action environment that dropped it would expand `__DATE__` from the
        # clock instead, and the case would test nothing.
        check gate.guestFileBytes(checkout & "/.repro/build/channels/epoch.i") ==
          "const char *built = \"Nov 14 2023\" \" \" \"22:13:20\";\n"
        # The producer's compile listed the precompiled-header directory, so
        # the enumerated-directory case changes something the edge really
        # observed. Without the listing that case would test nothing. The
        # build report does not carry the enumerations themselves; gcc's read
        # of `placeholder` is the witness, since gcc learns that name only by
        # listing the directory (cpplib `pch_open_file`).
        var listed = false
        if ChannelPchDirEdge in produced[pChannels].edges:
          for path in produced[pChannels].edges[ChannelPchDirEdge].monitorReads:
            if path.endsWith("/inc/p/p.h.gch/placeholder"): listed = true
        check listed
        echo "  [case] control (channels): ", outcome(consumer, diff)

      # §6: an edge the monitor cannot observe must not publish. Each canary
      # asserts the refusal where it happens, on the producer: the edge ran and
      # no record of it was published. On the consumer it must then run too. A
      # canary that never ran anywhere proves nothing.
      for p in [pCanaryStatic]:
        test "canary: " & $p & " is refused publication":
          check CanaryEdge in produced[p].edges
          if CanaryEdge in produced[p].edges:
            let edge = produced[p].edges[CanaryEdge]
            check edge.launched
            var published, stored, skippedForLoss = false
            for event in edge.trace:
              case event.event
              of "portable-memo-published": published = true
              of "portable-outputs-stored": stored = true
              of "cache-skip-monitor-loss": skippedForLoss = true
              else: discard
            checkpoint(allEngineReasons(produced[p]))
            check not published
            if published:
              canaryFail($p & ": the producer published " & CanaryEdge)
            # §6 (amendment of 2026-11-30): the refusal is the monitor
            # loss's own, seen in the producer's trace, and no record of the
            # edge is stored at all, not merely left unpublished.
            check skippedForLoss
            check not stored
            if stored:
              canaryFail($p & ": the producer stored a record of " &
                CanaryEdge)
          let (consumer, oracle, diff, _, _) = runCase(
            Mutation(name: "control", project: p))
          checkpoint(consumer.output)
          checkpoint(oracle.output)
          require consumer.code == 0
          require oracle.code == 0
          check CanaryEdge in consumer.edges
          check not consumer.substituted(CanaryEdge)
          if consumer.substituted(CanaryEdge):
            v1Fail("canary " & $p & ": substituted " & CanaryEdge &
              ", whose record must not leave its host")
          check diff.len == 0
          if diff.len > 0:
            v1Fail("canary " & $p & ": differs from the oracle: " &
              diff.join(", "))
          echo "  [case] canary ", $p, ": ", outcome(consumer, diff)

      # Each mutation is applied to the consumer's sources and the oracle's,
      # after the producer published. The gate fails only when the consumer
      # SUBSTITUTED something and its outputs differ from the oracle's; a
      # consumer that rebuilt, and both builds failing alike, pass.
      const Mutations = [
        Mutation(name: "a library source edited",
          shell: "sed -i 's/a + b/a - b/' mathlib/src/add.c"),
        Mutation(name: "a header reached through -I edited",
          shell: "sed -i 's|^int add(int a, int b);|int add(int a, int b);\\n" &
            "static const char mathlib_tag[] __attribute__((used)) = \"v2\";|' " &
            "mathlib/include/mathlib/add.h"),
        Mutation(name: "a probed-absent header created EMPTY",
          shell: "mkdir -p calc/src/mathlib && : > calc/src/mathlib/add.h"),
        Mutation(name: "a new entry in a scanned source directory",
          shell: "printf 'int sub(int a, int b) { return a - b; }\\n' > " &
            "mathlib/src/sub.c"),
        Mutation(name: "an input's executable bit set",
          shell: "chmod +x mathlib/src/add.c"),
        Mutation(name: "a header replaced by a link to equal bytes",
          shell: "cp mathlib/include/mathlib/add.h ../add-copy.h && " &
            "ln -sf ../../../add-copy.h mathlib/include/mathlib/add.h"),
        Mutation(name: "a file changed behind an unchanged link",
          shell: "cp mathlib/include/mathlib/add.h ../add-copy.h && " &
            "ln -sf ../../../add-copy.h mathlib/include/mathlib/add.h && " &
            "printf 'static const char mathlib_tag2[] __attribute__((used)) " &
            "= \"v3\";\\n' >> ../add-copy.h"),
        Mutation(name: "a header found by #include_next edited",
          project: pChannels, shell: "sed -i 's/CFG_VALUE 1/CFG_VALUE 2/' inc/b/cfg.h"),
        Mutation(name: "a timestamp-policy edge's input edited",
          project: pChannels, shell: "sed -i 's/stamp = 1/stamp = 2/' src/stamp.c"),
        Mutation(name: "a probed helper's executable bit set",
          project: pChannels, shell: "chmod +x tools/as"),
        Mutation(name: "a passthrough variable read through getenv changed",
          project: pChannels, env: @[(ChannelEpochVar, "1800000000")]),
        # A valid precompiled header of `inc/p2/p.h` added to the directory
        # cpplib enumerates for `p.h`. Valid only for the compiler that wrote
        # it, so it is written by the consumer's own store-root gcc, once,
        # and copied: the consumer's and the oracle's sources then hold the
        # same bytes, whether or not gcc writes them reproducibly.
        Mutation(name: "a new entry in an enumerated directory",
          project: pChannels, shell: "c=" & ConsumerHome & "/m17-p2.h.gch" &
            " && if [ ! -f \"$c\" ]; then g=$(ls -d " & ConsumerHome &
            "/store/tool-store/prefixes/gcc/*/bin/gcc | head -n 1) && " &
            "test -x \"$g\" && \"$g\" -x c-header -o \"$c.tmp\" inc/p2/p.h" &
            " && mv \"$c.tmp\" \"$c\"; fi && cp \"$c\" inc/p/p.h.gch/m17"),
        # §4 item 2: the cases written blind, from EDI §3 and §4 only. The
        # prompt and the output are kept beside the gate design.
        Mutation(name: "blind: a parent walk through a directory replaced by a link",
          project: pChannels, shell: "mkdir -p alt/x && " &
            "printf '#define WALK 2\\n' > alt/walk.h && rm -rf src/walkdir && " &
            "ln -s ../alt/x src/walkdir"),
        Mutation(name: "blind: a header whose name differs from another's only in case edited",
          project: pChannels, shell: "sed -i 's/MODE 1/MODE 2/' inc/q/Mode.h"),
        Mutation(name: "blind: a header whose name differs from another's only in normalization edited",
          project: pChannels,
          shell: "sed -i 's/CAFE 1/CAFE 2/' \"inc/q/$(printf 'cafe\\314\\201.h')\""),
        Mutation(name: "blind: a dangling link that starts to resolve",
          project: pChannels, shell: "mkdir -p gen && " &
            "printf '#define OVERRIDE 1\\n' > gen/override.h"),
        Mutation(name: "blind: an absent probe that becomes a link to /dev/null",
          project: pChannels, shell: "ln -s /dev/null inc/q/absent5.h"),
        Mutation(name: "blind: a header beside the including file shadows the search path",
          project: pChannels, shell: "printf '#define UTIL 9\\n' > src/util.h"),
        Mutation(name: "blind: a header created above the checkout that the source only tests for",
          project: pChannels, shell: "printf '#define SITE 1\\n' > ../site.h"),
        Mutation(name: "blind: a passthrough value with a trailing space",
          project: pChannels, env: @[(ChannelEpochVar, "1700000000 ")]),
        Mutation(name: "blind: the executable bit set behind a probed link",
          project: pChannels, shell: "chmod +x tools2/as.real"),
        Mutation(name: "a statically linked image's unobserved input edited",
          project: pCanaryStatic,
          shell: "printf 'canary-changed\\n' > src/input.txt")]

      for m in Mutations:
        test "mutation: " & m.name:
          if not controlsHit:
            skip("a control did not substitute, so every mutation would " &
              "pass vacuously; the control's failure is the gate's verdict")
          else:
            let (consumer, oracle, diff, _, _) = runCase(m)
            checkpoint(m.name & "\nconsumer:\n" & consumer.output &
              "\noracle:\n" & oracle.output)
            let verdict = outcome(consumer, diff)
            echo "  [case] ", m.name, ": ", verdict
            if diff.len > 0 and verdict != "missed":
              checkpoint("SUBSTITUTED and differs from the oracle: " &
                diff.join(", "))
              v1Fail(m.name & ": substituted, and differs from the oracle: " &
                diff.join(", "))
            check verdict != "SUBSTITUTED+DIFFERENT"
            # Two builds of the same sources that substituted nothing must
            # agree: if they do not, the output is not reproducible and the
            # case cannot judge a substitution (§3). A harness defect, not a
            # V1 violation.
            if diff.len > 0 and verdict == "missed":
              checkpoint("NOT REPRODUCIBLE: two fresh builds differ: " &
                diff.join(", "))
            check not (diff.len > 0 and verdict == "missed")
            # A mutated build must not fail where the oracle succeeded, or the
            # other way round: the two read the same sources. That is a V1
            # violation only when the consumer substituted something; with
            # nothing substituted the two builds differ for another reason
            # (transport, leases), which fails the case but catches nothing.
            check (consumer.code == 0) == (oracle.code == 0)
            if (consumer.code == 0) != (oracle.code == 0):
              let line = m.name & ": the consumer exited " & $consumer.code &
                ", the fresh build " & $oracle.code
              if verdict != "missed": v1Fail(line)
              else: checkpoint(line & ", with nothing substituted")
  finally:
    gate.stopGate()
