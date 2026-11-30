## Windows Level-1 kill-before-flush canary (M17 section 8, V6; spec:
## reprobuild-pm spec/Test-Designs/M17-Section-8-Gates.md section 6,
## amendment of 2026-11-30). An edge the monitor
## cannot observe completely must not publish.
##
## The canary: a REAL child process writes its own pid to a file FIRST,
## then sleeps 300 ms (letting the batch that opened at process/shim
## start-up age out and settle), makes one hooked call so that batch
## flushes and a fresh one opens, reads an input through libc
## (`fopen`/`fread`, which routes through `ReadFile`/`NtReadFile` -- hooked
## by `windows_interpose.nim`'s `emitReadObservation`, and is batched by
## io-mon's fragment writer, `io_mon/writer.nim`, flushing at 64 KiB or a
## 100 ms age), writes its output, then waits. A SEPARATE KILLER PROCESS --
## not the fixture, and not a second thread of this test -- waits for that
## pidfile and kills the fixture from OUTSIDE (`TerminateProcess`) before
## its fresh batch flushes, exactly as
## `t_macos_system_reads_bound_by_os_build_identity.nim`'s probes are
## killed from outside on macOS.
##
## It is a second PROCESS, not a thread of this test, for two reasons.
## First, `io_mon.startMonitor` / `pollMonitor` give no live handle on
## Windows to kill from this process while `runMonitored` waits: their own
## doc comments say so plainly ("WINDOWS -- this call BLOCKS.
## `runWithMonitorShim` gives no pollable handle: it spawns the child,
## waits for it and returns a completed result"), so `runMonitored` itself
## has to stay on this test's own main thread, blocking, exactly as it is
## designed to. Second, an earlier version of this file ran `runMonitored`
## on a second THREAD instead (so the main thread could discover the pid
## and kill independently) and that segfaulted inside `io_mon/encode.nim`'s
## `dealloc` on the very first call -- a real io-mon defect, filed as
## reprobuild-pm issues/2026-11-30-io-mon-windows-runmonitored-segfaults-
## when-driven-off-the-main-thread.md, and NOT worked around here with
## another `{.cast(gcsafe).}`. The killer process, started before
## `runMonitored` is even called, sidesteps both problems: `runMonitored`
## runs once, blocking, on this test's only thread, and the kill comes from
## a process `io_mon` never touches at all.
##
## An EARLIER version of the FIXTURE killed itself immediately after its
## own read; every one of its reads was found already flushed, as on
## macOS: a self-inflicted
## `TerminateProcess(GetCurrentProcess(), ...)` is still a Win32 API call
## running INSIDE the dying process, through code the shim may itself
## observe and settle around, where a kill applied from OUTSIDE runs no
## code in the victim at all.
##
## The resulting real `MonitorDepFile` is handed to the engine as
## `BuildAction.monitorDepfile`, exactly the seam
## `t_publishers_refuse_level1_records.nim` uses -- but there the capture
## is hand-built, because (that file's words) a kill-before-flush loss
## "cannot be produced on demand by a real process". This file is that
## production, on Windows. The engine's resulting execution must carry
## Level-1 evidence, must not be offered to either cross-host publisher,
## and a separately rooted consumer (another project root sharing only the
## action-cache root a portable hit would be served from) must not
## substitute a result for it.
##
## MOCK POLICY: none at the monitor layer -- the fixture process, the kill,
## the shim and the fragment merge are real. The outer action is a
## `bakWriteText` builtin (always succeeds; writes `builtinText`), carrying
## the real depfile as its monitor evidence, exactly as the existing
## Level-1 test wires a synthetic one: this is what decouples "did the
## action's own work succeed" from "what does its evidence say", which a
## real spawned-and-killed action conflates (its OWN exit status is a kill
## code, which the engine fails outright before any cache/publish question
## is reached -- confirmed by running it that way first). The portable-memo
## and peer-cache publishers are recording closures in the engine's own
## hook slots, as in that file, for the same reason: the real publishers
## behind those slots are exercised against real stores elsewhere.
##
## Falsifier `publish-level1-trace` (M17-Section-8-Gates.md §6, amendment
## 2026-11-30, as measured on macOS): removing EITHER
## guard alone leaves this canary green -- two independent guards keep a
## Level-1 capture on its host. F1 is `repro_build_engine.nim`'s
## `mesKnownScopeLoss` branch (`col.refuseCachePublication(cirMonitorLoss)`,
## checked by this file's own assertions 2 and 3); F2 is
## `publication_rule.nim`'s `level != elComplete`, caught independently by
## `t_publishers_refuse_level1_records`. Removing BOTH (confirmed by hand
## against this exact file, then reverted -- not committed) makes
## `live.peer.len` go from 0 to 1: the peer-cache publisher receives the
## record.

import std/[os, osproc, strutils, unittest]

from repro_test_support import testCaseScratchSlug, prepareMonitorTools
import repro_build_engine
import repro_local_store
import repro_core/paths
import io_mon
from repro_cas_store import CasStore
import repro_test_support/reasoned_skip

type
  PeerOffer = object
    level: EvidenceLevel

let TmpDir = absolutePath("build/test-tmp/" &
  "t_windows_level1_kill_before_flush-" & testCaseScratchSlug())

const FixtureSource = """
#include <stdio.h>
#include <windows.h>

/* argv[1]: a pidfile this process writes its own pid to, FIRST, so an
   outside killer can find it (io-mon's own Windows launcher gives no
   live handle to the caller: it spawns and waits in one call, so the
   kill cannot come through it -- it has to come through a pid this
   process names itself).
   argv[2]: a throwaway file to open+close, settling the start-up batch.
   argv[3]: the input to read (the one the canary means to lose).
   argv[4]: an output path to write, then the fixture waits to be killed. */
int main(int argc, char** argv) {
  FILE* p = fopen(argv[1], "w");
  if (p) {
    fprintf(p, "%lu", (unsigned long)GetCurrentProcessId());
    fclose(p);
  }
  Sleep(300);
  FILE* s = fopen(argv[2], "rb");
  if (s) fclose(s);
  FILE* f = fopen(argv[3], "rb");
  char buf[64];
  if (f) {
    fread(buf, 1, sizeof(buf), f);
  }
  FILE* o = fopen(argv[4], "wb");
  if (o) {
    fwrite("done\\n", 1, 5, o);
    fclose(o);
  }
  Sleep(10000);
  return 0;
}
"""

const KillerSource = """
#include <stdio.h>
#include <windows.h>

/* argv[1]: the pidfile to poll for (the fixture writes its own pid there,
   first thing). This process is never monitored and never touches
   io-mon: it is a second, independent process, so `runMonitored`'s wait
   for the fixture stays on the test's own main thread exactly as
   `io_mon.runMonitored` is designed to be called, and the kill itself
   runs no code inside the fixture at all. */
int main(int argc, char** argv) {
  unsigned long pid = 0;
  for (int tries = 0; tries < 2000 && pid == 0; tries++) {
    FILE* f = fopen(argv[1], "r");
    if (f) {
      fscanf(f, "%lu", &pid);
      fclose(f);
    }
    if (pid == 0) Sleep(5);
  }
  if (pid == 0) return 1;
  /* The fixture sleeps 300 ms before touching anything the monitor would
     see; 450 ms from here gives its settling call, its target read and
     its output write time to all have happened, well before its OWN
     10 s final sleep would let it exit on its own. */
  Sleep(450);
  HANDLE h = OpenProcess(PROCESS_TERMINATE, FALSE, pid);
  if (h) {
    TerminateProcess(h, 137);
    CloseHandle(h);
  }
  return 0;
}
"""

proc compileProgram(sourcePath, outputPath: string) =
  # `cc` is the POSIX name; this host's WinLibs toolchain ships `gcc.exe`
  # only, no `cc` shim.
  let res = execCmdEx("gcc " & quoteShell(sourcePath) & " -o " &
    quoteShell(outputPath))
  if res.exitCode != 0:
    echo res.output
  doAssert res.exitCode == 0, "compile failed for " & sourcePath

var shimReady = false
var shimPath: string
proc ensureShim(): string =
  if not shimReady:
    let repoRoot = getCurrentDir()
    let tools = prepareMonitorTools(repoRoot,
      repoRoot / "build" / "test-monitor-t17level1", "t17level1-monitor")
    shimPath = tools.shim
    shimReady = true
  shimPath

proc captureKillBeforeFlush(fixtureBin, killerBin, pidFile, settleFile,
    marker, outPath, depfilePath: string): MonitorDepFile =
  ## Starts the killer (a plain, unmonitored process `osproc.startProcess`
  ## never waits for) BEFORE calling `runMonitored`, so `runMonitored`
  ## itself stays on this test's own main thread, fully blocking, exactly
  ## as it is designed to be called. The killer polls for the fixture's
  ## pidfile and kills it from OUTSIDE once enough time has passed, which
  ## is what makes `runMonitored`'s own wait return (the process it was
  ## waiting for is simply gone) and merge the real fragments into the
  ## real depfile.
  putEnv("REPRO_MONITOR_SHIM_LIB", ensureShim())
  if fileExists(pidFile):
    removeFile(pidFile)
  let killer = startProcess(killerBin, args = @[pidFile],
    options = {poParentStreams})
  let monitored = runMonitored(FsSnoopRequest(
    command: @[fixtureBin, pidFile, settleFile, marker, outPath],
    depFilePath: depfilePath,
    env: @[("REPRO_MONITOR_DEP_SHM_DISABLE", "1")]))
  discard killer.waitForExit()
  killer.close()
  monitored.depFile

proc hasKillBeforeFlush(dep: MonitorDepFile): bool =
  for r in dep.records:
    if r.kind == mrEventLoss and "kill-before-flush" in r.detail:
      return true
  false

type
  Built = object
    result: ActionResult
    trace: string
    portable: seq[PortableMemoRecord]
    peer: seq[PeerOffer]

proc build(project, cacheRoot, capture: string): Built =
  var action = builtinAction(bakWriteText, "t-level1-canary",
    cwd = project,
    inputs = @[project / "marker.bin"],
    outputs = [project / "out" / "result.txt"],
    cacheable = true,
    actionCachePolicy = ffpChecksum,
    text = "built\n",
    governingLockIdentity = lockIdentityOutsideSolvedGraph())
  action.monitorDepfile = capture
  var config = defaultBuildEngineConfig(cacheRoot)
  config.maxParallelism = 1
  config.portableRoots = @[
    LogicalRoot(label: "project", path: project, kind: lrkTracked)]
  var portable: ref seq[PortableMemoRecord]
  new(portable)
  var peer: ref seq[PeerOffer]
  new(peer)
  config.portableMemoPublisher = proc (roots: seq[LogicalRoot];
      record: PortableMemoRecord; withOutputs: bool): string {.gcsafe.} =
    {.cast(gcsafe).}:
      portable[].add(record)
    ""
  config.peerCacheActionPublisher = proc (query: PeerCacheActionQuery;
      record: ActionResultRecord; cas: var CasStore) {.gcsafe, closure.} =
    {.cast(gcsafe).}:
      peer[].add(PeerOffer(level: query.evidenceLevel))
  let run = runBuild(graph(@[action], newSeq[BuildPool]()), config)
  require run.results.len == 1
  checkpoint run.results[0].reason
  require run.results[0].status in {asSucceeded, asCacheHit, asUpToDate}
  result.result = run.results[0]
  for event in run.trace:
    result.trace.add(event.event & ": " & event.detail & "\n")
  result.portable = portable[]
  result.peer = peer[]

proc refusals(trace, event: string): seq[string] =
  for line in trace.splitLines():
    if line.startsWith(event & ": "):
      result.add(line)

proc newProject(name: string): string =
  result = TmpDir / name / "proj"
  createDir(result / "out")
  writeFile(result / "settle.bin", "a throwaway file whose open+close " &
    "settles the start-up batch before the real read\n")
  writeFile(result / "marker.bin", "the input a kill-before-flush read " &
    "batch for this fixture never finishes naming\n")

when defined(windows):
  suite "windows: a kill-before-flush read is Level 1 and does not publish":

    setup:
      if dirExists(TmpDir):
        removeDir(extendedPath(TmpDir))
      createDir(TmpDir)

    test "the canary: a process killed from outside is Level 1, and withheld":
      let fixtureSrc = TmpDir / "fixture.c"
      let fixtureBin = TmpDir / "fixture.exe"
      writeFile(fixtureSrc, FixtureSource)
      compileProgram(fixtureSrc, fixtureBin)
      let killerSrc = TmpDir / "killer.c"
      let killerBin = TmpDir / "killer.exe"
      writeFile(killerSrc, KillerSource)
      compileProgram(killerSrc, killerBin)

      let project = newProject("producer")

      # The real capture: the fixture reads `marker.bin`, is killed from
      # outside before io-mon's fragment writer flushes that read, and the
      # merged depfile names the loss.
      let capture = captureKillBeforeFlush(fixtureBin, killerBin,
        project / "fixture.pid", project / "settle.bin",
        project / "marker.bin", project / "fixture-out.bin",
        project / "capture.iomon")
      checkpoint "completeness=" & $capture.completeness
      checkpoint "records=" & $capture.records.len
      for r in capture.records:
        checkpoint "  kind=" & $r.kind & " path=" & r.path &
          " detail=" & r.detail
      checkpoint "the fixture's own capture must show a kill-before-flush " &
        "loss, or the canary did not reproduce the race it is meant to prove"
      require hasKillBeforeFlush(capture)

      let sharedCache = TmpDir / "cache"
      let live = build(project, sharedCache, project / "capture.iomon")
      checkpoint live.trace

      # (1) The evidence really is Level 1 (known-scope loss).
      check "known-scope loss" in live.result.evidence.diagnostics.join("\n")

      # (2) Withheld locally: no record is stored for this execution, and
      # the withholding is a named trace event, not a silent drop.
      check refusals(live.trace, "cache-skip-monitor-loss").len == 1
      check "monitor-loss" in live.result.cachePublishSkipReason

      # (3) Offered to NEITHER cross-host publisher: no
      # "portable-memo-published" trace event on the producer, and the
      # recording closures above received nothing.
      check refusals(live.trace, "portable-memo-published").len == 0
      check live.portable.len == 0
      check live.peer.len == 0

      # (4) A separately rooted consumer -- another project directory,
      # sharing only the action-cache root a portable hit would be served
      # from, under the SAME real kill-before-flush evidence -- does not
      # substitute a result for it: nothing was published to substitute, so
      # the consumer launches (re-runs) the action for itself too.
      let consumerProject = newProject("consumer")
      let consumerCapture = captureKillBeforeFlush(fixtureBin, killerBin,
        consumerProject / "fixture.pid",
        consumerProject / "settle.bin", consumerProject / "marker.bin",
        consumerProject / "fixture-out.bin",
        consumerProject / "capture.iomon")
      require hasKillBeforeFlush(consumerCapture)
      let warm = build(consumerProject, sharedCache,
        consumerProject / "capture.iomon")
      checkpoint warm.trace
      check warm.result.cacheDecision notin {cdHit}
      check warm.portable.len == 0
      check warm.peer.len == 0

else:
  suite "windows: a kill-before-flush read is Level 1 and does not publish":
    test "the canary's fixture and killer are Win32 programs":
      echo "[platform N/A] the fixture and killer use <windows.h>"
      skip("platform N/A: the fixture and killer use <windows.h>")
