## Distributed-Execution M0 gate: two-phase peer-cache round trip over real
## TCP between two workspace checkouts at different roots.
##
## Two separate OS PROCESSES, each a full peer-cache node (`PeerCacheHost`,
## the same object `repro-daemon` hosts) bound to the interface its policy
## declares — loopback here, as no `bind=` is given; never a wildcard
## (Distributed-Execution M7, FLOW-6) — on its own port, authenticated by
## its own host CA over TLS (M7: the memoization plane only accepts entries
## whose issuer attestation verifies), and backed by its own disk stores, build the same C program from two
## checkouts of one workspace that sit under DIFFERENT parent directories at
## different depths (`.../pa/x/ws-a`, `.../pb/ws-b`). The compile is a
## MONITORED edge (owner decision 2026-10-29, Edge-Derived-Identities.md §3.4
## item 1 rider: only a monitored or builtin record crosses hosts; until then
## the gate's edge was evidenced by its make depfile). `main.c` includes
## `config.h`, which the monitor observes the compiler read — a DYNAMIC input
## the static weak fingerprint does not see — and the shell's and compiler's
## walk up the working directory's parents is observed too, so each record
## carries its own checkout's ancestors by absolute path. (The build script
## still appends that walk to `out/hello.d`, the edge's depfile in step 7.)
##
##   1. Node A (child process) builds in ws-a and publishes through the
##      two-phase memo store: PathSet blob + output blob into its CAS, memo
##      entry under (WeakFingerprint, StrongFingerprint).
##   2. Node B (this process) builds the same action in ws-b. Its local
##      cache is empty; the engine asks the peer cache, which runs Steps
##      1–4 against A over TCP: selectors, PathSet blob (BLAKE3-verified),
##      strong fingerprint recomputed from ws-b's own files, memo entry,
##      output blob (BLAKE3-verified). The record's `$WORKSPACE/...` paths
##      are rebased onto ws-b and the binary is restored there without
##      running the compiler.
##      A warm re-run of B right after executes nothing: the restored
##      record is reusable in place on B, which it is only because the
##      engine refreshes a restored record's output state to the files it
##      wrote (before that, every warm build after a peer hit re-ran the
##      edge).
##   3. B edits `config.h` (main.c and the weak fingerprint unchanged). The
##      peer lookup finds A's selector but the recomputed strong fingerprint
##      differs: a strong-fingerprint miss, not a false hit. B rebuilds and
##      publishes a SECOND selector under the same weak fingerprint; A's
##      entry is untouched and both are served side by side.
##   4. B reverts `config.h`. B's own records hold the original execution
##      (installed from A in step 2, describing the v1 binary as restored
##      there) and the reverted file matches its checksum again, but the
##      build runs IN PLACE and `out/hello` holds the v2 binary step 3
##      compiled, not the output that record describes, so it is not
##      reused in place (Incremental-Invalidation.md §"Minimum check set"
##      Step 3.3). The record is payload-backed and every input still
##      matches, so B RESTORES the v1 binary from its own CAS instead of
##      recompiling, and reports the overwrite (path, the v2 binary's hash,
##      the v1 binary's hash). Owner decision 2026-11-03 ("Adopt + opt-in
##      keep mode", BuildXL and Bazel both restore); until then this step
##      asserted that B rejected the record and recompiled (agents
##      5427fcd2f8). Nothing is compiled or published, no peer is asked, B
##      still holds two selectors, A's entry in it is byte-identical, and
##      A's own store is untouched.
##   4b. A payload B stores fails verification: B's blob of the v1 binary is
##      overwritten with other bytes under its name, and `out/hello` is
##      modified again. B's lookup drops the corrupt blob and falls through
##      to the next tier, A, which serves the v1 selector and blob; B
##      restores from it. The build does not fail and nothing is compiled
##      (owner decision 2026-11-03: a stored payload that fails verification
##      is separated from "an output differs from the record" and falls
##      through, never failing the build).
##
## Campaign M17 (Edge-Derived-Identities.md §3.3a and §3.6 riders of
## 2026-10-27, §10 decision 11): the build runs under `ffpChecksum`. It ran
## under `ffpTimestamp` until then, and a timestamp-policy record now never
## crosses hosts. Two steps pin that, at both ends:
##
##   5. B builds a checkout under `ffpTimestamp`. B does not publish it: the
##      engine never hands it to the publisher, the trace names the policy,
##      and B's memo store gains no entry.
##   6. A timestamp-policy record is hand-injected into A's memo store,
##      attested by A and claiming Level 0, as an older or non-conforming A
##      would have published it, and A serves it as such an A would (this
##      build's entry reader declines it; node A falls back to the raw store
##      for what the reader declines). B, from a checkout with no record of the
##      edge, looks it up over TCP: A serves the selector, the strong
##      fingerprint matches, the attestation verifies, and B still refuses
##      the entry (`fetchTwoPhase`, naming the policy), installs nothing and
##      executes the action. The refusal is a miss, not a suspicion.
##
## Owner decision 2026-10-29 ("builtins yes, depfiles no"; Edge-Derived-
## Identities.md §3.4 item 1 rider, §10 decision 23), at both ends:
##
##   7. B builds the edge evidenced by its make depfile instead of the
##      monitor: it runs and serves B, but it is not offered to the publisher
##      and the trace names the format. A record of that edge, hand-injected
##      into A's store as a producer that ignores the rule would publish it
##      (Level 0, `ffpChecksum`, attested by A), is refused by B's lookup,
##      naming `make-depfile`; B installs nothing and executes the action.
##
## The peer key is the portable weak fingerprint, the action's static
## description over logical paths (Peer-Cache.md §"Two-phase memoization
## plane", Identities). A test-only `weakFingerprint` override is not part
## of it, so two actions that differ in nothing else are ONE edge to every
## peer; the edges of steps 5 and 6 therefore differ from the hello edge in
## their description (the output they declare), not only in their local key.
##
## Throughout, no content-plane reply fails verification, so no peer is
## ever marked suspect.
##
## TRUST PROFILES (Distributed-Execution M7): the gate runs twice — with
## hardened nodes (one-hour host-CA leaves) and with trusted nodes (pinned
## long-lived host keys, the product default) — every node of a run in the
## same profile. On Linux the hardened run's consumers also apply the
## hardened network rule (SRE-M3, `hardenedConsumer`): A's entry states the
## enforced level, so it still crosses. Falsifying mutation: the engine's
## peer publish not passing the level (`publishPeerCacheBundle`), so the
## entry states none and B's hardened lookup misses at step 2.
##
## WINDOWS (campaign M17 chunk 2). There is no `/bin/sh`, so the build step
## is this test binary in its `--build-tool` mode, which compiles with the
## same compiler and appends the same parent walk to the depfile
## (`runBuildTool`). The host identities' key files are owner-only there
## too (`owner_only_file.nim`); before chunk 2 node A could not even mint
## its host CA on Windows.
##
## THE GATE DOES NOT PASS ON WINDOWS YET, for two reasons outside this test,
## measured by the independent verification of chunk 2 (Windows 11 26200,
## gcc 16.1.0, io-mon at the `flake.lock` pin):
##   * every process of that toolchain (gcc, cc1, as, collect2, ld; not
##     cmd.exe) draws entropy at start-up (`ProcessPrng`, `RtlGenRandom`,
##     `caller=system`), and the engine withholds the cache record of an
##     unblessed edge that read entropy (Windows-Build-Correctness M6), so
##     node A records and publishes nothing ("unblessed-entropy");
##   * with that waived (scratch only), A publishes but B misses: the
##     monitored record lists gcc's random-named temporary files under
##     `%TEMP%` (`cc*.s`, `cc*.o`, `cc*.res`, `cc*.cdtor.*`) as observed
##     reads, so no two executions share a PathSet.
## Where it ran that far, step 7's producer refusal (`make-depfile`) and
## step 4's then-asserted rejection behaved as asserted. Step 4's restore and
## step 4b (owner decision 2026-11-03) have not run on any host yet: the same
## two blockers stop the gate before them on Windows, and no Linux host was
## available. Their engine paths are exercised without a compiler by
## `t_modified_output_restores_the_recorded_result` (LOCAL CAS, PEER,
## CORRUPT).
##
## MOCK POLICY — none. Real sockets (no in-process `TableRef` peer table),
## real processes, the real build engine, a real C compiler, real CAS /
## action-cache / memo stores on disk. The roots are unique per run under
## the test TMPDIR rather than the literal `/tmp/ws-a` / `/tmp/ws-b` so
## concurrent suite runs cannot collide; they are distinct, unrelated
## directories, which is the property the gate is about.

import std/[algorithm, asyncdispatch, options, os, osproc, strutils, tables,
            times, unittest]

import repro_build_engine
import repro_hash
import repro_local_store
import repro_peer_cache
import repro_cas_store
import repro_cli_support/peer_cache_wiring
from repro_test_support import prepareMonitorTools, ReprobuildRepoRoot
import repro_test_support/reasoned_skip

import ./m7_test_pki

const
  ConfigV1 = "#define GREETING \"hello from config v1\"\n"
  ConfigV2 = "#define GREETING \"hello from config v2\"\n"
  MainSource = """
#include <stdio.h>
#include "config.h"
int main(void) {
  printf("%s\n", GREETING);
  return 0;
}
"""
  ActionId = "two-phase-hello"
  HelloName = addFileExt("hello", ExeExt)
    ## The compiled program: `hello`, or `hello.exe` on Windows, where the
    ## compiler appends the extension to an output named without one.
  BuildScript = """#!/bin/sh
# Compile, then report what a monitored compile reports beyond the depfile:
# the walk up the parent chain of the working directory (every shell and
# compiler that resolves its cwd performs it). The build engine records each
# ancestor as an existence-only directory input, by absolute path.
set -eu
"$1" -O1 -MD -MF out/hello.d -o "$2" main.c
d=$(pwd -P)
printf '%s:' "$2" >> out/hello.d
while [ "$d" != "/" ]; do
  d=$(dirname "$d")
  printf ' %s' "$d" >> out/hello.d
done
printf '\n' >> out/hello.d
"""

type AssertionFailure = object of CatchableError

template ensure(cond: bool) =
  ## `require` without its `quit`: unittest's `require` exits the process on
  ## failure, which skips the `defer` that stops the processes this test
  ## started. Raising instead fails the test AND runs the cleanup.
  let ok = cond
  check ok
  if not ok:
    raise newException(AssertionFailure, "precondition failed: " & astToStr(cond))

proc runBuildTool(cc, output: string): int =
  ## Windows: what `BuildScript` does under a POSIX shell, run by this test
  ## binary (`--build-tool`): compile, then append to the depfile the walk up
  ## the working directory's parents a monitored compile reports, as
  ## absolute paths (forward slashes; the depfile reader takes a drive
  ## prefix as such, not as the rule separator). Added by campaign M17
  ## chunk 2 so the gate runs on Windows, where there is no `/bin/sh`.
  result = execCmd(quoteShellCommand([cc, "-O1", "-MD", "-MF", "out/hello.d",
    "-o", output, "main.c"]))
  if result != 0:
    return
  var line = output.replace('\\', '/') & ":"
  var dir = expandFilename(getCurrentDir())
  while true:
    let parent = dir.parentDir
    if parent.len == 0 or parent == dir:
      break
    dir = parent
    line.add(" " & dir.replace('\\', '/'))
  let f = open("out/hello.d", fmAppend)
  f.write(line & "\n")
  f.close()

when defined(windows):
  if paramCount() >= 3 and paramStr(1) == "--build-tool":
    quit(runBuildTool(paramStr(2), paramStr(3)))

proc ccPath(): string =
  ## The compiler of the edge whose record crosses hosts. On Linux that is
  ## GCC when there is one, not whatever `cc` is: the dev shell's `cc` is
  ## clang, and clang draws `arc4random` to name the temporary files it
  ## writes its output and depfile through, which the monitor reports as an
  ## entropy read by an unblessed image. Such an edge's record is withheld
  ## from publication (`unblessed-entropy`), so a fixture compiled by clang
  ## never has a record to serve and nothing this case is about happens.
  ## The same monitored GCC compile reports no entropy read.
  when defined(linux):
    result = findExe("gcc")
    if result.len > 0:
      return
  result = findExe("cc")
  if result.len == 0:
    result = findExe("clang")

proc normalizedRoot(path: string): string =
  normalizedPath(absolutePath(path))


proc writeWorkspace(ws: string; config: string) =
  createDir(ws / "out")
  writeFile(ws / "main.c", MainSource)
  writeFile(ws / "config.h", config)
  writeFile(ws / "build.sh", BuildScript)

proc helloGraph(ws: string; policy = ffpChecksum; variant = "";
                depfileEvidence = false): BuildGraph =
  ## One compile+link action. Absolute output path (so the record names a
  ## path INSIDE the workspace that must be rebased), relative inputs, and
  ## a depfile that reports `config.h`.
  ##
  ## `variant` names a DIFFERENT edge: it is spelled into the output the
  ## action declares, which is in the portable weak fingerprint peers key
  ## on (`portableStaticFieldsOf`), and into the local weak fingerprint.
  ## A weak text alone would change only the latter.
  ##
  ## The edge is MONITORED (the engine's io-monitor observes the compile,
  ## the default dependency policy): only a monitored or builtin record may
  ## cross hosts (owner decision 2026-10-29, Edge-Derived-Identities.md §3.4
  ## item 1 rider). `depfileEvidence` builds the same edge evidenced by its
  ## make depfile instead (`out/hello.d`, which the build script writes
  ## either way), whose record stays on its host (step 7).
  let output = ws / "out" / addFileExt("hello" & variant, ExeExt)
  let compile = action(ActionId,
    (when defined(windows):
       [getAppFilename(), "--build-tool", ccPath(), output]
     else: ["/bin/sh", "build.sh", ccPath(), output]),
    cwd = ws,
    inputs = ["main.c", "build.sh"],
    outputs = [output],
    depfile = (if depfileEvidence: "out/hello.d" else: ""),
    cacheable = true,
    weakFingerprint = weakFingerprintFromText(
      "t-peer-cache-two-phase.hello" & variant),
    actionCachePolicy = policy,
    governingLockIdentity = lockIdentityOutsideSolvedGraph())
  graph([compile])

proc withMonitor(config: var BuildEngineConfig) =
  ## The engine's own io-monitor over every launch, as `repro build` runs it
  ## (the graph-built `repro` driver and monitor shim), through the direct
  ## RunQuota-bypass launch path, as the engine's other monitored tests do.
  let tools = prepareMonitorTools(ReprobuildRepoRoot, getTempDir(),
    "two-phase-lan")
  putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
  config.runQuotaCliPath = tools.monitorCliPath
  config.monitorCliPath = tools.monitorCliPath
  config.monitorCliArgs = tools.monitorCliArgs

proc nodeEngineConfig(cacheRoot, ws: string;
                      hooks: PeerCacheEngineHooks): BuildEngineConfig =
  ## The configuration `repro build` runs with (warm in-place mode), plus
  ## portable caching over the workspace root — what
  ## `REPRO_PORTABLE_CACHE=1` wires — and the peer-cache hooks.
  result = defaultBuildEngineConfig(cacheRoot)
  result.rebuildMissingOutputsOnCacheHit = true
  result.deferLocalOutputBlobs = true
  result.bypassRunQuota = true
  result.maxParallelism = 1'u32
  result.portableRoots = @[LogicalRoot(label: "project", path: ws,
    kind: lrkTracked)]
  withMonitor(result)
  wireEngineConfig(result, hooks, ws)

proc traceOf(res: BuildRunResult): string =
  for event in res.trace:
    result.add("\n    " & event.event & ": " & event.detail)

proc byId(res: BuildRunResult; id: string): ActionResult =
  for item in res.results:
    if item.id == id:
      return item
  raise newException(ValueError, "missing result " & id)

proc nodePeerId(tag: char): PeerId =
  var raw: array[32, byte]
  raw[0] = byte(ord(tag))
  let pid = uint64(getCurrentProcessId())
  for k in 0 ..< 8:
    raw[1 + k] = byte((pid shr uint64(k * 8)) and 0xff'u64)
  peerIdFromBytes(raw)

# ---------------------------------------------------------------------------
# Node A: the producer process.
# ---------------------------------------------------------------------------

proc hardenedConsumer(profile: TrustProfile): bool =
  ## SRE-M3 (Sandbox-And-Monitoring.md, "Where M3-b and M3-w1 apply"): a
  ## hardened consumer refuses a memo entry whose `netDenied` confinement
  ## was not fully enforced, or that states none. The compile is `netDenied`
  ## (the default) and on Linux it is enforced, so this gate's hardened run
  ## carries a version 5 entry across a hardened consumer end to end. On
  ## macOS (enforced-lossy) and Windows (observed) a hardened consumer
  ## refuses that entry by design, which `t_memo_entry_network_level` pins;
  ## there the hooks keep the trusted rule, so the round trip is still about
  ## the two-phase protocol, and only the level the entry states is checked.
  profile == tpHardened and defined(linux)

# What the compile's `netDenied` confinement is on this platform.
const ProducerNetworkLevel =
  when defined(linux): nelEnforced
  elif defined(macosx): nelEnforcedLossy
  else: nelObserved

proc runProducerNode(ws, cacheRoot, stateDir, readyFile, stopFile: string;
                     profile: TrustProfile): int =
  ## Child-process entry. Starts a node serving `cacheRoot`, builds in `ws`
  ## (publishing attested entries through the hooks), reports its port, then
  ## serves until the parent drops `stopFile`. Its host CA was minted by the
  ## parent under `<base>/a` (the base is `stateDir`'s parent).
  let node = newTestNode(stateDir.parentDir, "a")
  let host = startPeerCacheHost(tlsConfig(node, profile = profile),
    nodePeerId('A'),
    cacheRoot = cacheRoot, stateDir = stateDir)
  # Step 6 injects into this node's store an entry that only an OLDER or
  # non-conforming build serves: this build's entry reader applies the M17
  # publication rule to what it serves (`entryReaderFor`), so it declines a
  # timestamp-policy record (`t_peer_cache_refuses_timestamp_records_across_
  # hosts`, "the producer does not serve a non-conforming entry already in
  # its memo store"). Node A plays that older build for what its reader
  # declines, serving it straight from the store, so that B's own refusal
  # is what step 6 exercises. Everything A's reader serves goes through it
  # unchanged.
  let conformingReader = host.server.memoEntryReader
  let rawStorage = openPeerCacheStorage(cacheRoot)
  host.server.memoEntryReader = proc(weak, strong: BlobDigest):
      Option[seq[byte]] {.gcsafe.} =
    {.cast(gcsafe).}:
      result = conformingReader(weak, strong)
      if result.isNone:
        result = rawStorage.memo.readMemoEntryBytes(weak, strong)
  let hooks = newPeerCacheEngineHooks(host.client,
    openPeerCacheStorage(cacheRoot), host.registry, host.attestorFor(),
    hardened = hardenedConsumer(profile))
  let res = runBuild(helloGraph(ws), nodeEngineConfig(cacheRoot, ws, hooks))
  let item = res.byId(ActionId)
  if item.status != asSucceeded or hooks.stats.publishes != 1:
    # The engine withholds a record before the publisher is ever called --
    # the publication rule refused it, or the action cache skipped it (a
    # monitor loss, for one) -- and says why only in its trace. Name those
    # events here, so a withheld publish is not a bare `publishes=0`.
    var refused = ""
    for ev in res.trace:
      if ev.actionId == ActionId and (ev.event == "peer-cache-publish-refused" or
          ev.event.startsWith("cache-skip")):
        refused.add(" " & ev.event & "=" & ev.detail)
    stderr.writeLine("node A: build status=" & $item.status & " reason=" &
      item.reason & " publishes=" & $hooks.stats.publishes &
      " publishSkip=" & hooks.stats.lastPublishReason & refused)
    host.stop()
    return 1
  writeFile(readyFile & ".tmp", $int(host.actualPort) & "\n")
  moveFile(readyFile & ".tmp", readyFile)
  let deadline = epochTime() + 300.0
  while not fileExists(stopFile) and epochTime() < deadline:
    host.tick(20)
  host.stop()
  0

if paramCount() >= 8 and paramStr(1) == "--producer-node":
  # The child's output goes to a log file the parent reads on failure; a
  # pipe nobody drains could block the child mid-build.
  discard reopen(stdout, paramStr(7), fmWrite)
  discard reopen(stderr, paramStr(7), fmAppend)
  quit(runProducerNode(paramStr(2), paramStr(3), paramStr(4), paramStr(5),
    paramStr(6), (if paramStr(8) == $tpTrusted: tpTrusted else: tpHardened)))

# ---------------------------------------------------------------------------
# Node B (this process) + assertions.
# ---------------------------------------------------------------------------

proc readStatus(stateDir: string): Table[string, string] =
  result = initTable[string, string]()
  let path = stateDir / PeerCacheStatusFileName
  if not fileExists(path):
    return
  for line in readFile(path).splitLines():
    let eq = line.find('=')
    if eq > 0:
      result[line[0 ..< eq]] = line[eq + 1 .. ^1]

proc statusInt(status: Table[string, string]; key: string): int =
  try: parseInt(status.getOrDefault(key, "0")) except ValueError: 0

proc waitForFile(path: string; process: Process; timeoutSeconds: float): bool =
  let deadline = epochTime() + timeoutSeconds
  while epochTime() < deadline:
    if fileExists(path):
      return true
    if not process.running:
      return fileExists(path)
    sleep(50)
  false

proc runTwoPhaseRoundtrip(profile: TrustProfile): bool =
  ## The gate, run once per trust profile (Distributed-Execution M7): the
  ## producer child, node B and the third-party querier all run `profile`.
  ## Every step `check`s its own property; true once the whole round trip
  ## ran to its end.
  if ccPath().len == 0:
    # The gate is about a real C build; without a compiler it proves
    # nothing, so it fails rather than skipping into a vacuous pass.
    checkpoint("no C compiler (cc or clang) on PATH")
    fail()
  else:
    let base = normalizedRoot(getTempDir() / ("repro-m0-two-phase-" &
      $profile & "-" & $getCurrentProcessId()))
    if dirExists(base):
      removeDir(base)
    # Different parents AT DIFFERENT DEPTHS: the cross-host shape, where
    # every ancestor of the workspace differs between the two checkouts.
    let wsA = base / "pa" / "x" / "ws-a"
    let wsB = base / "pb" / "ws-b"
    let cacheA = base / "node-a-cache"
    let cacheB = base / "node-b-cache"
    let stateA = base / "node-a-state"
    let readyFile = base / "node-a.ready"
    let stopFile = base / "node-a.stop"
    let logA = base / "node-a.log"
    createDir(base)
    # Host CAs for A, B and the third-party querier Q, all pinning each
    # other (M7: authenticated peers, attested memo entries).
    let nodeA = newTestNode(base, "a")
    let nodeB = newTestNode(base, "b")
    let nodeQ = newTestNode(base, "q")
    mutualTrust([nodeA, nodeB, nodeQ])
    writeWorkspace(wsA, ConfigV1)
    writeWorkspace(wsB, ConfigV1)
    check wsA != wsB

    # -- Node A: a separate process --------------------------------------
    let producer = startProcess(getAppFilename(),
      args = ["--producer-node", wsA, cacheA, stateA, readyFile, stopFile,
              logA, $profile],
      options = {})
    var hostB: PeerCacheHost = nil
    var hostQ: PeerCacheHost = nil
    var queryClient: PeerCacheClient = nil
    defer:
      writeFile(stopFile, "stop\n")
      if not hostQ.isNil:
        hostQ.stop()
      elif not queryClient.isNil:
        try: waitFor queryClient.stop() except CatchableError: discard
      if not hostB.isNil:
        hostB.stop()
      let exitDeadline = epochTime() + 30.0
      while producer.running and epochTime() < exitDeadline:
        sleep(50)
      if producer.running:
        producer.terminate()
      discard producer.waitForExit()
      producer.close()
      if fileExists(logA):
        checkpoint("node A log:\n" & readFile(logA))
      removeDir(base)

    let producerReady = waitForFile(readyFile, producer, 240.0)
    if not producerReady:
      checkpoint("node A output: " &
        (if fileExists(logA): readFile(logA) else: "<no log>"))
    ensure producerReady
    let portA = Port(parseInt(readFile(readyFile).strip()))
    check fileExists(wsA / "out" / HelloName)
    # Node A's build REPORTED its checkout's ancestors (the build script
    # appends the parent walk to the depfile), so the evidence the engine
    # folded names them by absolute path — the shape that made checkouts
    # under different parents miss. Whether the LOCAL record keeps them is
    # the engine's business (it drops existence probes of an output's
    # ancestors, `outputAncestorDirectoryKeys`); what the gate needs is that
    # they were observed and that the PUBLISHED record (checked below)
    # carries none of them.
    var reportedAncestors = 0
    for token in readFile(wsA / "out" / "hello.d").splitWhitespace():
      if token.isAbsolute and isWorkspaceAncestor(token, wsA):
        inc reportedAncestors
    checkpoint("node A depfile ancestor entries: " & $reportedAncestors)
    check reportedAncestors >= 3
    # Cross-host, node A's checkout path does not exist on node B's machine
    # at all. Both nodes share one filesystem here, so make that true: hide
    # A's checkout (A keeps serving from its cache root, outside it). B
    # evaluating any of A's ancestor paths now sees them ABSENT, which is
    # what a consumer on another host sees.
    let wsAResolved = expandFilename(wsA)
    moveDir(base / "pa", base / "pa-hidden")
    check not dirExists(wsA)

    # -- Node B: this process, seeded with A ------------------------------
    hostB = startPeerCacheHost(
      tlsConfig(nodeB, seeds = @[initEndpoint("127.0.0.1", portA)],
        profile = profile),
      nodePeerId('B'), cacheRoot = cacheB)
    # The declared interface (none given: loopback), never a wildcard.
    check hostB.server.listenAddr == "127.0.0.1"
    check hostB.bindResolution.isLoopback
    ensure hostB.client.connectedPeers().len == 1
    let peerA = hostB.client.connectedPeers()[0]
    let storageB = openPeerCacheStorage(cacheB)
    let hooksB = newPeerCacheEngineHooks(hostB.client, storageB,
      hostB.registry, hostB.attestorFor(),
      hardened = hardenedConsumer(profile))
    let configB = nodeEngineConfig(cacheB, wsB, hooksB)

    # ---- (2) peer hit across roots ---------------------------------------
    check not fileExists(wsB / "out" / HelloName)
    let first = runBuild(helloGraph(wsB), configB)
    let hit = first.byId(ActionId)
    checkpoint("first B build: status=" & $hit.status & " reason=" &
      hit.reason & " fetch=" & hooksB.stats.lastFetchReason & " install=" &
      hooksB.stats.lastInstallReason & traceOf(first))
    check hooksB.stats.hits == 1
    check hooksB.stats.installs == 1
    check hit.cacheDecision == cdHit
    check not hit.launched
    check fileExists(wsB / "out" / HelloName)
    check execProcess(wsB / "out" / HelloName).strip() == "hello from config v1"
    # Both blobs (PathSet + binary) crossed the wire, content-addressed.
    check hostB.client.fetchRoundTripCount >= 2
    check hostB.client.memoRoundTripCount >= 2

    # The weak fingerprint peers agreed on, and what A served for it.
    let weaks = storageB.memo.weakFingerprints()
    ensure weaks.len == 1
    let weak = weaks[0]
    let selectorsAfterHit = storageB.memo.listSelectors(weak)
    ensure selectorsAfterHit.len == 1
    let selectorA = selectorsAfterHit[0]
    let entryA = storageB.memo.readMemoEntry(weak,
      selectorA.strongFingerprint).get()
    # The entry B re-serves still carries A's attestation (M7): who
    # computed it survives the hop.
    check entryA.issuerHostId == nodeA.identity.hostId
    # SRE-M3: A signed the compile's network level into the entry (version
    # 5), and on Linux B's hardened run accepted it above.
    check entryA.formatVersion == 5'u16
    check entryA.networkLevel == ProducerNetworkLevel
    # The published record is workspace-normalized: it names
    # `$WORKSPACE/...`, never node A's checkout path.
    let recordA = decodeActionResultRecord(entryA.recordBytes)
    check recordA.outputs.len == 1
    check recordA.outputs[0].path == WorkspaceMarker & "/out/" & HelloName
    var sawWorkspaceInput = false
    for input in recordA.inputs:
      check not input.path.contains(wsA)
      if input.path == WorkspaceMarker & "/config.h":
        sawWorkspaceInput = true
    check sawWorkspaceInput
    # The PUBLISHED record carries none of A's ancestors.
    for input in recordA.inputs:
      check not (input.path.isAbsolute and
        isWorkspaceAncestor(input.path, wsAResolved))
      check not input.path.contains(base)
      check not input.path.contains(expandFilename(base))
    # A advertised both its selector set (memo key) and its CAS blobs.
    check peerA in hostB.registry.findPeersWithBlob(memoAdvertKey(weak))
    check peerA in hostB.registry.findPeersWithBlob(entryA.pathSetDigest)
    check peerA in hostB.registry.findPeersWithBlob(entryA.outputDigests[0])

    # ---- (2b) a warm re-run after the peer hit executes nothing -----------
    # The installed record described A's inodes; the restore wrote fresh
    # ones. The engine refreshes the record to what it restored
    # (`refreshRestoredOutputs`), so B's in-place consultation now reuses it:
    # no execution, no second trip to A (Incremental-Invalidation.md
    # §"Validation Criteria": a warm re-run of an unchanged graph executes
    # zero actions). Before the refresh existed the record was rejected here
    # on every warm build ("output metadata changed") and the edge re-ran.
    let memoTripsBeforeWarm = hostB.client.memoRoundTripCount
    let warm = runBuild(helloGraph(wsB), configB)
    let warmItem = warm.byId(ActionId)
    checkpoint("warm B build: status=" & $warmItem.status & " reason=" &
      warmItem.reason & traceOf(warm))
    check warmItem.cacheDecision == cdHit
    check warmItem.status == asUpToDate
    check not warmItem.launched
    check hooksB.stats.hits == 1
    check hostB.client.memoRoundTripCount == memoTripsBeforeWarm
    for event in warm.trace:
      check event.event != "cache-rejected"

    # ---- (3) dynamic header edit: strong-fingerprint miss ---------------
    sleep(20)  # a fresh mtime too, though the checksum policy needs none
    writeFile(wsB / "config.h", ConfigV2)
    let missesBefore = hooksB.stats.strongMisses
    let hitsBefore = hooksB.stats.hits
    let second = runBuild(helloGraph(wsB), configB)
    let rebuilt = second.byId(ActionId)
    checkpoint("second B build: status=" & $rebuilt.status & " reason=" &
      rebuilt.reason & " fetch=" & hooksB.stats.lastFetchReason &
      " publish=" & hooksB.stats.lastPublishReason & traceOf(second))
    check hooksB.stats.strongMisses > missesBefore
    check hooksB.stats.hits == hitsBefore           # no false hit
    check rebuilt.status == asSucceeded
    check rebuilt.launched
    check execProcess(wsB / "out" / HelloName).strip() == "hello from config v2"
    check hooksB.stats.publishes == 1

    # Two selectors under ONE weak fingerprint on B; A's is byte-identical.
    let selectorsB = storageB.memo.listSelectors(weak)
    check selectorsB.len == 2
    check selectorA in selectorsB
    var selectorBOwn: MemoSelector
    for sel in selectorsB:
      if sel != selectorA:
        selectorBOwn = sel
    check selectorBOwn.strongFingerprint != selectorA.strongFingerprint
    check storageB.memo.readMemoEntryBytes(weak,
      selectorA.strongFingerprint).get() == encodeMemoEntry(entryA)
    # A's own store still holds exactly its one entry.
    let storageA = openPeerCacheStorage(cacheA)
    check storageA.memo.listSelectors(weak) == @[selectorA]

    # Both nodes serve their selector sets over TCP to a third party.
    if profile == tpHardened:
      let queryLeaf = mintLeaf(nodeQ.identity, lrDaemon)
      queryClient = newPeerCacheClient(nodeQ.identity.hostId, 0'u16,
        newPeerRegistry(nodeQ.identity.hostId,
          initEndpoint("127.0.0.1", Port(0))),
        @[initEndpoint("127.0.0.1", portA),
          initEndpoint("127.0.0.1", hostB.actualPort)],
        @[parseCidrV4("127.0.0.0/8")], trustMode = tmTls,
        ourCert = queryLeaf.cert,
        trustAnchorSet = loadTrustAnchorDir(nodeQ.anchorsDir))
      queryClient.leafProvider = proc(): LeafCredential {.gcsafe.} =
        queryLeaf
      queryClient.requireShortLivedLeaves = true
      waitFor queryClient.start()
    else:
      # Trusted (the default profile): the third party is a trusted node
      # presenting its pinned long-lived host key.
      hostQ = startPeerCacheHost(tlsConfig(nodeQ,
        seeds = @[initEndpoint("127.0.0.1", portA),
                  initEndpoint("127.0.0.1", hostB.actualPort)],
        profile = tpTrusted), nodeQ.identity.hostId,
        cacheRoot = base / "node-q-cache")
      queryClient = hostQ.client
    check queryClient.connectedPeers().len == 2
    var servedCounts: seq[int] = @[]
    for peerId in queryClient.connectedPeers():
      let answer = waitFor queryClient.requestSelectorsFrom(peerId, weak)
      check answer.isSome
      if answer.isSome:
        check selectorA in answer.get()
        servedCounts.add(answer.get().len)
    servedCounts.sort()
    check servedCounts == @[1, 2]

    # ---- (4) revert: the original record is found, and its result is ----
    # ---- RESTORED from B's own CAS (owner decision 2026-11-03) -----------
    sleep(20)
    writeFile(wsB / "config.h", ConfigV1)
    let publishesBeforeRevert = hooksB.stats.publishes
    let memoTripsBeforeRevert = hostB.client.memoRoundTripCount
    let v2Name = $toContentHash(casFileHash(wsB / "out" / HelloName))
    let third = runBuild(helloGraph(wsB), configB)
    let again = third.byId(ActionId)
    checkpoint("third B build: status=" & $again.status & " reason=" &
      again.reason & " publish=" & hooksB.stats.lastPublishReason &
      traceOf(third))
    # The newest record whose inputs are unchanged is the v1 record B
    # installed from A, which describes the v1 binary as the restore wrote
    # it in step 2 (step 2b reused it in place on that basis). The build
    # runs in place (`nodeEngineConfig`) and `out/hello` now holds the v2
    # binary step 3 compiled, so the output on disk is not the one the
    # record describes and it is not reused in place
    # (Incremental-Invalidation.md §"Minimum check set" Step 3.3). The
    # record is payload-backed and its inputs are unchanged, so the engine
    # RESTORES the v1 binary from the local CAS and nothing is compiled.
    # Owner decision 2026-11-03; until then the engine re-executed here, and
    # this step asserted it (agents 5427fcd2f8).
    check again.cacheDecision in {cdHit, cdHybridCutoff}
    check not again.launched
    check again.status == asCacheHit
    var restoredInPlace = 0
    for event in third.trace:
      if event.event == "cache-restore-modified-outputs":
        inc restoredInPlace
    check restoredInPlace == 1
    check execProcess(wsB / "out" / HelloName).strip() == "hello from config v1"
    # The overwrite is reported: the path, the v2 binary that was there, the
    # v1 binary the record restored.
    check again.outputOverwrites.len == 1
    if again.outputOverwrites.len == 1:
      check again.outputOverwrites[0].onDisk == "blake3:" & v2Name
      check again.outputOverwrites[0].restored == "blake3:" &
        $toContentHash(casFileHash(wsB / "out" / HelloName))
    # Served from B's own store: no trip to A, nothing published, B still
    # holds exactly its two selectors, A's attested entry in B's store is
    # byte-identical, and A's store is untouched.
    check hostB.client.memoRoundTripCount == memoTripsBeforeRevert
    check hooksB.stats.publishes == publishesBeforeRevert
    let selectorsAfterRevert = storageB.memo.listSelectors(weak)
    check selectorsAfterRevert.len == 2
    check selectorA in selectorsAfterRevert
    check selectorBOwn in selectorsAfterRevert
    check storageB.memo.readMemoEntryBytes(weak,
      selectorA.strongFingerprint).get() == encodeMemoEntry(entryA)
    check storageA.memo.listSelectors(weak) == @[selectorA]

    # ---- (4b) a corrupt local payload falls through to the peer --------
    # B's blob of the v1 binary keeps its name and loses its bytes; the
    # output is modified again. B drops the blob and asks the next tier: A
    # serves the v1 selector (config.h is v1 again) and its blob, and B
    # restores from it. Nothing is compiled; the build does not fail.
    let v1Hash = toContentHash(entryA.outputDigests[0].bytes)
    block:
      var casB = openCasStore(cacheB)
      defer: casB.close()
      require casB.casExists(v1Hash)
      writeFile(casB.casPath(v1Hash), "not the v1 binary\n")
      require not casB.casVerify(v1Hash)
    writeFile(wsB / "out" / HelloName, "modified again\n")
    let hitsBeforeCorrupt = hooksB.stats.hits
    let publishesBeforeCorrupt = hooksB.stats.publishes
    let fourth = runBuild(helloGraph(wsB), configB)
    let healed = fourth.byId(ActionId)
    checkpoint("fourth B build: status=" & $healed.status & " reason=" &
      healed.reason & " fetch=" & hooksB.stats.lastFetchReason &
      traceOf(fourth))
    check healed.status == asCacheHit
    check not healed.launched
    check healed.droppedCorruptPayloads == @[$v1Hash]
    var unservable = 0
    for event in fourth.trace:
      if event.event == "cache-payload-unservable":
        inc unservable
    check unservable == 1
    check hooksB.stats.hits == hitsBeforeCorrupt + 1
    check hooksB.stats.publishes == publishesBeforeCorrupt
    check execProcess(wsB / "out" / HelloName).strip() == "hello from config v1"
    block:
      var casB = openCasStore(cacheB)
      defer: casB.close()
      check casB.casVerify(v1Hash)
    check storageA.memo.listSelectors(weak) == @[selectorA]

    # ---- (5) M17: B does not publish a timestamp-policy record ----------
    let wsBT = base / "pb" / "ws-b-timestamp"
    writeWorkspace(wsBT, ConfigV1)
    let publishesBeforeT = hooksB.stats.publishes
    let skipsBeforeT = hooksB.stats.publishSkips
    # Its own edge (see `helloGraph`): A holds nothing for it, so B's lookup
    # misses on the peers and the action runs.
    let tsBuilt = runBuild(helloGraph(wsBT, ffpTimestamp, "-timestamp-producer"),
      nodeEngineConfig(cacheB, wsBT, hooksB))
    let tsItem = tsBuilt.byId(ActionId)
    checkpoint("timestamp B build: status=" & $tsItem.status & " publish=" &
      hooksB.stats.lastPublishReason & traceOf(tsBuilt))
    check tsItem.status == asSucceeded
    check tsItem.launched
    # Never handed to the publisher: no publish, and no skip either.
    check hooksB.stats.publishes == publishesBeforeT
    check hooksB.stats.publishSkips == skipsBeforeT
    var tsRefusals = 0
    for event in tsBuilt.trace:
      if event.event == "peer-cache-publish-refused" and
          "ffpTimestamp input-check policy" in event.detail:
        inc tsRefusals
    check tsRefusals == 1
    check storageB.memo.weakFingerprints() == @[weak]

    # ---- (6) M17: B refuses a timestamp-policy entry A serves ----------
    # The record: one execution of the edge under ffpTimestamp, in a
    # checkout of its own, with its output blob kept in its CAS.
    let tsVariant = "-timestamp-consumer"
    let wsT = base / "pt" / "ws-t"
    writeWorkspace(wsT, ConfigV1)
    let cacheT = base / "node-t-cache"
    var configT = defaultBuildEngineConfig(cacheT)
    configT.bypassRunQuota = true
    configT.maxParallelism = 1'u32
    configT.deferLocalOutputBlobs = false
    configT.portableRoots = @[LogicalRoot(label: "project", path: wsT,
      kind: lrkTracked)]
    withMonitor(configT)
    let madeT = runBuild(helloGraph(wsT, ffpTimestamp, tsVariant), configT)
    let tsMade = madeT.byId(ActionId)
    checkpoint("timestamp record build: status=" & $tsMade.status &
      traceOf(madeT))
    ensure tsMade.status == asSucceeded
    ensure tsMade.portableWeakHex.len == 64
    let tsKey = digestFromHex(tsMade.portableWeakHex)
    let tsRaw = readFile(dependencyEvidencePath(cacheT, ActionId))
    var tsRecordBytes = newSeq[byte](tsRaw.len)
    if tsRaw.len > 0:
      copyMem(addr tsRecordBytes[0], unsafeAddr tsRaw[0], tsRaw.len)
    let tsRecord = decodeActionResultRecord(tsRecordBytes)
    ensure tsRecord.policy == ffpTimestamp
    ensure tsRecord.outputPayloadKind == opkCasBlobs
    # The entry `publishTwoPhase` wrote for it before M17, claiming Level 0,
    # attested by A with the credential A's own host attests with, and put
    # into A's stores (memo entry, PathSet blob, output blob) on disk, where
    # A serves them from.
    let ctxT = TwoPhaseContext(peerKey: tsKey, cwd: wsT, workspaceRoot: wsT,
      portable: true)
    let normalizedT = normalizeRecord(tsRecord, ctxT)
    let pathSetT = pathSetOf(normalizedT, ctxT)
    let pathSetBytesT = encodePeerPathSet(pathSetT)
    let pathSetDigestT = digestOf(pathSetBytesT)
    var forged = MemoEntry(weakFingerprint: tsKey,
      pathSetDigest: pathSetDigestT,
      strongFingerprint: twoPhaseStrongFingerprint(tsKey, pathSetDigestT,
        identitiesFor(pathSetT, ctxT)),
      recordBytes: encodeActionResultRecord(normalizedT),
      evidenceLevel: elComplete,
      evidenceSource: MonitoredEvidence)
    block:
      var tsStore = openCasStore(cacheT)
      var aStore = openCasStore(cacheA)
      defer:
        tsStore.close()
        aStore.close()
      discard aStore.casPut(pathSetBytesT)
      for output in tsRecord.outputs:
        forged.outputDigests.add(blobDigestFromBytes(output.blob.digest.bytes))
        discard aStore.casPut(tsStore.casGet(
          toContentHash(output.blob.digest.bytes)))
    attest(forged, mintNodeCredential(nodeA.identity, lrDaemon,
      identityPolicyOf(profile)))
    check storageA.memo.writeMemoEntry(forged)
    # B looks the edge up from a checkout and a cache root with no record
    # of it, so the lookup goes to the peers.
    let wsBC = base / "pb" / "ws-b-consumer"
    writeWorkspace(wsBC, ConfigV1)
    let hitsBeforeT = hooksB.stats.hits
    let installsBeforeT = hooksB.stats.installs
    let consumedT = runBuild(helloGraph(wsBC, ffpChecksum, tsVariant),
      nodeEngineConfig(base / "node-b-consumer-cache", wsBC, hooksB))
    let consumed = consumedT.byId(ActionId)
    checkpoint("timestamp consumer B build: status=" & $consumed.status &
      " fetch=" & hooksB.stats.lastFetchReason & " install=" &
      hooksB.stats.lastInstallReason & traceOf(consumedT))
    # The same edge: B asked the peers for exactly the injected key.
    check consumed.portableWeakHex == tsMade.portableWeakHex
    check consumed.status == asSucceeded
    check consumed.launched
    check hooksB.stats.hits == hitsBeforeT
    check hooksB.stats.installs == installsBeforeT
    check "ffpTimestamp input-check policy" in hooksB.stats.lastFetchReason

    # ---- (7) owner decision 2026-10-29: a depfile record stays local ----
    # (7a) B builds an edge evidenced by its make depfile, not the monitor:
    # it runs, its record serves B, and it is not offered to the publisher;
    # the refusal names the format.
    let wsBD = base / "pb" / "ws-b-depfile"
    writeWorkspace(wsBD, ConfigV1)
    let publishesBeforeD = hooksB.stats.publishes
    let skipsBeforeD = hooksB.stats.publishSkips
    # What B's memo store held before: since step (6) that is two keys, the
    # hello edge's and the one B executed (and, under ffpChecksum, published)
    # after refusing A's timestamp-policy entry for it. The depfile build
    # must add none.
    let memoBeforeD = storageB.memo.weakFingerprints()
    let depBuilt = runBuild(helloGraph(wsBD, ffpChecksum,
      "-depfile-producer", depfileEvidence = true),
      nodeEngineConfig(cacheB, wsBD, hooksB))
    let depItem = depBuilt.byId(ActionId)
    checkpoint("depfile B build: status=" & $depItem.status & " publish=" &
      hooksB.stats.lastPublishReason & traceOf(depBuilt))
    check depItem.status == asSucceeded
    check depItem.launched
    check hooksB.stats.publishes == publishesBeforeD
    check hooksB.stats.publishSkips == skipsBeforeD
    var depRefusals = 0
    for event in depBuilt.trace:
      if event.event == "peer-cache-publish-refused" and
          "make-depfile" in event.detail:
        inc depRefusals
    check depRefusals == 1
    check storageB.memo.weakFingerprints() == memoBeforeD
    # (7b) A serves an entry for a depfile record (Level 0, ffpChecksum,
    # attested by A, as a producer that does not apply the rule publishes
    # it); B, from a checkout with no record of the edge, refuses it, names
    # the format, installs nothing and executes the action.
    let depVariant = "-depfile-consumer"
    let wsD = base / "pd" / "ws-d"
    writeWorkspace(wsD, ConfigV1)
    let cacheD = base / "node-d-cache"
    var configD = defaultBuildEngineConfig(cacheD)
    configD.bypassRunQuota = true
    configD.maxParallelism = 1'u32
    configD.deferLocalOutputBlobs = false
    configD.portableRoots = @[LogicalRoot(label: "project", path: wsD,
      kind: lrkTracked)]
    let madeD = runBuild(helloGraph(wsD, ffpChecksum, depVariant,
      depfileEvidence = true), configD)
    let depMade = madeD.byId(ActionId)
    checkpoint("depfile record build: status=" & $depMade.status &
      traceOf(madeD))
    ensure depMade.status == asSucceeded
    ensure depMade.portableWeakHex.len == 64
    let depKey = digestFromHex(depMade.portableWeakHex)
    let depRaw = readFile(dependencyEvidencePath(cacheD, ActionId))
    var depRecordBytes = newSeq[byte](depRaw.len)
    if depRaw.len > 0:
      copyMem(addr depRecordBytes[0], unsafeAddr depRaw[0], depRaw.len)
    let depRecord = decodeActionResultRecord(depRecordBytes)
    ensure depRecord.policy == ffpChecksum
    ensure depRecord.outputPayloadKind == opkCasBlobs
    let ctxD = TwoPhaseContext(peerKey: depKey, cwd: wsD, workspaceRoot: wsD,
      portable: true, declaredInputs: @[wsD / "main.c", wsD / "build.sh"])
    let normalizedD = normalizeRecord(depRecord, ctxD)
    let pathSetD = pathSetOf(normalizedD, ctxD)
    let pathSetBytesD = encodePeerPathSet(pathSetD)
    let pathSetDigestD = digestOf(pathSetBytesD)
    var depEntry = MemoEntry(weakFingerprint: depKey,
      pathSetDigest: pathSetDigestD,
      strongFingerprint: twoPhaseStrongFingerprint(depKey, pathSetDigestD,
        identitiesFor(pathSetD, ctxD)),
      recordBytes: encodeActionResultRecord(normalizedD),
      evidenceLevel: elComplete,
      evidenceSource: formatEvidence("make-depfile"))
    block:
      var dStore = openCasStore(cacheD)
      var aStore = openCasStore(cacheA)
      defer:
        dStore.close()
        aStore.close()
      discard aStore.casPut(pathSetBytesD)
      for output in depRecord.outputs:
        depEntry.outputDigests.add(
          blobDigestFromBytes(output.blob.digest.bytes))
        discard aStore.casPut(dStore.casGet(
          toContentHash(output.blob.digest.bytes)))
    attest(depEntry, mintNodeCredential(nodeA.identity, lrDaemon,
      identityPolicyOf(profile)))
    check storageA.memo.writeMemoEntry(depEntry)
    let wsBDC = base / "pb" / "ws-b-depfile-consumer"
    writeWorkspace(wsBDC, ConfigV1)
    let hitsBeforeD = hooksB.stats.hits
    let installsBeforeD = hooksB.stats.installs
    let consumedD = runBuild(helloGraph(wsBDC, ffpChecksum, depVariant),
      nodeEngineConfig(base / "node-b-depfile-consumer-cache", wsBDC, hooksB))
    let depConsumed = consumedD.byId(ActionId)
    checkpoint("depfile consumer B build: status=" & $depConsumed.status &
      " fetch=" & hooksB.stats.lastFetchReason & " install=" &
      hooksB.stats.lastInstallReason & traceOf(consumedD))
    check depConsumed.portableWeakHex == depMade.portableWeakHex
    check depConsumed.status == asSucceeded
    check depConsumed.launched
    check hooksB.stats.hits == hitsBeforeD
    check hooksB.stats.installs == installsBeforeD
    check "make-depfile" in hooksB.stats.lastFetchReason

    # ---- no markSuspect false positives, and A really served -------------
    check hostB.client.suspectMarks == 0
    check queryClient.suspectMarks == 0
    check not hostB.registry.entries[peerA].suspect
    # A writes its counters on its store-scan interval; give it a moment.
    var statusA = readStatus(stateA)
    let statusDeadline = epochTime() + 10.0
    while (statusInt(statusA, "memo_requests_served") < 3 or
        statusInt(statusA, "fetch_hits_served") < 2) and
        epochTime() < statusDeadline:
      sleep(50)
      statusA = readStatus(stateA)
    checkpoint("node A status: " & $statusA)
    check statusInt(statusA, "memo_requests_served") >= 3
    check statusInt(statusA, "fetch_hits_served") >= 2
    result = true

suite "Distributed-Execution M0: two-phase peer cache over real LAN sockets":

  test "t_peer_cache_two_phase_lan_roundtrip":
    # Hardened nodes (one-hour host-CA leaves).
    check runTwoPhaseRoundtrip(tpHardened)

  test "t_peer_cache_two_phase_lan_roundtrip (trusted profile, the default)":
    # Trusted nodes (pinned long-lived host keys) — the product default.
    check runTwoPhaseRoundtrip(tpTrusted)
