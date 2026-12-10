## A capture whose lost batch may have held a write is an unknown-scope
## (Level 2) loss: a process killed while its batch of records still held an
## `mrFileWrite` leaves the capture at Level 2, and the session serves no
## further cache hits.
##
## WHY. When a monitored process dies before its batched records are flushed,
## io-mon reports "process killed with an un-flushed read batch
## (kill-before-flush)". Grading that Level 1 (known scope) rests on the lost
## records being reads of one pid+tid, whose consequence is bounded by the
## action's own declared outputs. But the batch is not reads only: io-mon arms
## the same pending marker for writes (`mrFileOpen` for writing,
## `mrFileWrite`), IPC connects and external-content records. A lost write is
## the only evidence of an undeclared output; the declared-output set does not
## name it, so nothing bounds what that write touched or who read it. The
## monitoring-failure rule is that a loss of unknown scope invalidates the
## whole watch root or disables cache hits for the session, and that an
## ambiguous correctness failure fails closed.
##
## THE EDGE. A small C program (built here) forks and execs itself. The child
## lets its start record reach the capture (it sleeps past the writer's 100 ms
## batch age, then makes enough records for the writer's periodic age check
## to flush the batch holding it), reads its own seed file, then creates and
## writes
## `undeclared.txt`, a path the action does not declare. Those records stay in
## its batch. It signals readiness through a marker file and then:
## * `kill` mode: waits, and the parent SIGKILLs it, so its batch is lost;
## * `exit` mode: exits normally, so its batch is flushed.
## The parent then writes the declared output and exits 0. The action runs on
## io-mon's fragment route (`REPRO_MONITOR_DEP_SHM_DISABLE=1`), the route
## that batches records: it is the only route on macOS and Windows, and on
## Linux it is still honoured when that variable is set.
##
## WHAT IS GRADED. Build 1 runs the edge in `exit` mode and warms an
## unrelated bystander edge that runs after it. Build 2, in the same cache:
## * the HOSTILE case runs the edge in `kill` mode. Preconditions (setup, not
##   the property): the edge succeeds, its capture reports a lost batch, and
##   the write to `undeclared.txt` is absent from its evidence (it was in the
##   lost batch). The property: the capture is graded unknown-scope (Level 2),
##   and the bystander, which runs after it in the same session, is not served
##   a hit but misses with `monitor-loss-session-disabled`.
## * the CONTROL case is the same build with `exit` mode: nothing is lost,
##   the write IS observed, and the bystander IS served its hit. So a red
##   hostile case cannot come from a fixture that never reuses anything.
##
## MOCK POLICY. None. The monitor (hosted in the engine), the shim, the
## processes, the kill, the capture, the evidence fold, the scheduler and the
## action cache are all the production ones.

import std/[os, osproc, strutils, unittest]

from repro_test_support import prepareMonitorTools, testCaseScratchSlug

import repro_build_engine
from repro_core/dependency_gathering import automaticMonitorGatheringPolicy
import repro_hash
import repro_local_store
import io_mon/[types, reader]

const ToolSource = """
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

static int child(int wait_for_kill) {
  usleep(300000);              /* past the writer's 100 ms batch age */
  /* The writer checks a batch's age once every 64 records, so make more
     than that many distinct records: one of them finds the batch stale and
     flushes it, start record included. */
  char name[64];
  for (int i = 0; i < 200; i++) {
    snprintf(name, sizeof name, "absent-%d.txt", i);
    FILE *probe = fopen(name, "r");
    if (probe) fclose(probe);
  }
  FILE *r = fopen("writer-seed.txt", "r");
  if (!r) return 2;
  fclose(r);
  FILE *w = fopen("undeclared.txt", "w");   /* batched write records */
  if (!w) return 3;
  fputs("written where no declaration names it\n", w);
  fclose(w);
  FILE *m = fopen(".ready", "w");
  if (m) fclose(m);
  if (!wait_for_kill) return 0;   /* a normal exit flushes the batch */
  for (;;) pause();               /* killed here, its batch unflushed */
}

static int copy(const char *from, const char *to) {
  char buf[256] = {0};
  FILE *in = fopen(from, "r");
  if (!in) return 7;
  size_t n = fread(buf, 1, sizeof buf - 1, in);
  fclose(in);
  FILE *out = fopen(to, "w");
  if (!out) return 8;
  fwrite(buf, 1, n, out);
  fclose(out);
  return 0;
}

int main(int argc, char **argv) {
  if (argc > 3 && strcmp(argv[1], "copy") == 0) return copy(argv[2], argv[3]);
  if (argc > 2 && strcmp(argv[1], "child") == 0)
    return child(strcmp(argv[2], "kill") == 0);
  if (argc < 2) return 9;
  int kill_mode = strcmp(argv[1], "kill") == 0;
  unlink(".ready");
  pid_t pid = fork();
  if (pid == 0) {
    execl(argv[0], argv[0], "child", kill_mode ? "kill" : "exit",
          (char *)NULL);
    _exit(5);
  }
  if (pid < 0) return 6;
  struct stat st;
  for (int i = 0; i < 1000 && stat(".ready", &st) != 0; i++)
    usleep(10000);
  if (kill_mode) kill(pid, SIGKILL);
  int status;
  waitpid(pid, &status, 0);
  unlink(".ready");
  FILE *out = fopen("out/result.txt", "w");
  if (!out) return 4;
  fputs("declared output\n", out);
  fclose(out);
  return 0;
}
"""

when defined(linux) or defined(macosx):
  let TmpDir = absolutePath("build/test-tmp/t_a_capture_killed_with_a_" &
    "dirty_write_batch_is_level_2-" & testCaseScratchSlug())
  const WriterId = "killed-writer"
  const BystanderId = "bystander"
  const ReuseDecisions = {cdHit, cdHybridCutoff}

  proc fingerprintForPayload(payload: string): ContentDigest =
    casDigest(payload.toOpenArrayByte(0, payload.high),
              domain = hdActionFingerprint)

  proc buildTool(dest: string) =
    let src = TmpDir / "tool.c"
    writeFile(src, ToolSource)
    let (output, code) = execCmdEx(quoteShellCommand(
      [getEnv("CC", "cc"), "-O1", src, "-o", dest]))
    checkpoint(output)
    doAssert code == 0, "cc failed"

  proc project(name: string): string =
    result = TmpDir / name / "proj"
    createDir(result / "out")
    copyFileWithPermissions(TmpDir / "tool", result / "tool")
    writeFile(result / "seed.txt", "bystander input\n")
    writeFile(result / "writer-seed.txt", "writer input\n")

  proc writerEdge(p, mode: string): BuildAction =
    ## Not cacheable, so it executes in every build and its capture is
    ## folded in every session.
    action(WriterId, @[p / "tool", mode],
      cwd = p,
      inputs = @["tool"],
      outputs = ["out/result.txt"],
      cacheable = false,
      env = ["REPRO_MONITOR_DEP_SHM_DISABLE=1"],
      dependencyPolicy = automaticMonitorGatheringPolicy(),
      governingLockIdentity = lockIdentityOutsideSolvedGraph())

  proc bystanderEdge(p: string): BuildAction =
    ## Reads nothing the writer declares or writes. It depends on the writer
    ## only so that its lookup happens after the writer's capture is folded.
    action(BystanderId, @[p / "tool", "copy", "seed.txt", "bystander.txt"],
      cwd = p,
      deps = [WriterId],
      inputs = @["tool", "seed.txt"],
      outputs = ["bystander.txt"],
      cacheable = true,
      actionCachePolicy = ffpChecksum,
      weakFingerprint = fingerprintForPayload("bystander"),
      dependencyPolicy = automaticMonitorGatheringPolicy(),
      governingLockIdentity = lockIdentityOutsideSolvedGraph())

  proc byId(run: BuildRunResult; id: string): ActionResult =
    for item in run.results:
      if item.id == id:
        return item
    raise newException(ValueError, "missing result " & id)

  proc build(p, cacheRoot, mode: string): BuildRunResult =
    let tools = prepareMonitorTools(getCurrentDir(),
      getCurrentDir() / "build" / "test-dirty-write-batch", "dirty-write")
    putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
    var config = defaultBuildEngineConfig(cacheRoot)
    config.actionCacheRoot = cacheRoot
    config.runQuotaCliPath = tools.monitorCliPath
    config.monitorCliPath = tools.monitorCliPath
    config.monitorCliArgs = tools.monitorCliArgs
    config.bypassRunQuota = true
    config.maxParallelism = 1
    result = runBuild(graph([writerEdge(p, mode), bystanderEdge(p)]), config)
    var text = ""
    for event in result.trace:
      text.add($event & "\n")
    checkpoint(text)

  const KillBeforeFlushDetail = "process killed with an un-flushed read batch"

  proc capturedLosses(cache: string; r: ActionResult): seq[string] =
    ## The loss records in the writer's published capture, read back with
    ## io-mon's own reader: what the monitor reported, before any grading.
    let path =
      if r.monitorDepfilePath.len > 0: r.monitorDepfilePath
      else: cache / "monitor-depfiles" / (WriterId & ".iomon")
    checkpoint("writer capture: " & path)
    for record in streamMonitorDepFileRecords(path):
      if record.kind == mrEventLoss:
        result.add(record.detail)
    checkpoint("captured losses: " & $result)

  proc diagnosticsOf(r: ActionResult): string =
    for d in r.evidence.diagnostics:
      result.add(d & "\n")

  proc wroteUndeclared(p: string; r: ActionResult): bool =
    let target = p / "undeclared.txt"
    for w in r.evidence.monitorWrites:
      if w == target or w == "undeclared.txt":
        return true
    false

  suite "a capture killed with a dirty write batch is Level 2":
    setup:
      if dirExists(TmpDir):
        removeDir(TmpDir)
      createDir(TmpDir)
      buildTool(TmpDir / "tool")

    test "a lost batch that held a write disables the session's cache hits":
      let p = project("hostile")
      let cache = TmpDir / "hostile-cache"
      let first = build(p, cache, "exit")
      require first.byId(WriterId).status == asSucceeded
      require first.byId(BystanderId).status == asSucceeded

      let second = build(p, cache, "kill")
      let writer = second.byId(WriterId)
      let diagnostics = writer.diagnosticsOf
      checkpoint("writer diagnostics:\n" & diagnostics)
      checkpoint("writer stderr: " & writer.stderr)
      # Preconditions: the kill lost the child's batch, that is the ONLY
      # loss in the capture (no lost start record, no other class), and the
      # write was in that batch.
      require writer.status == asSucceeded
      let losses = capturedLosses(cache, writer)
      require losses.len == 1
      require losses[0].startsWith(KillBeforeFlushDetail)
      require fileExists(p / "undeclared.txt")
      require not wroteUndeclared(p, writer)

      # The property: the lost batch may have held a write, so its scope is
      # unknown and the capture is Level 2 ...
      check "unknown-scope loss" in diagnostics
      check "known-scope loss;" notin diagnostics
      # ... and the session serves no further hits: the bystander, which
      # runs after the writer's capture is folded, re-executes.
      let bystander = second.byId(BystanderId)
      checkpoint("bystander decision=" & $bystander.cacheDecision &
        " reason=" & bystander.cacheMissReason)
      check bystander.cacheDecision notin ReuseDecisions
      check bystander.cacheMissReason == "monitor-loss-session-disabled"
      check bystander.launched

    test "control: the same write, flushed, loses nothing and the hit is served":
      let p = project("control")
      let cache = TmpDir / "control-cache"
      let first = build(p, cache, "exit")
      require first.byId(WriterId).status == asSucceeded
      require first.byId(BystanderId).status == asSucceeded

      let second = build(p, cache, "exit")
      let writer = second.byId(WriterId)
      let diagnostics = writer.diagnosticsOf
      checkpoint("writer diagnostics:\n" & diagnostics)
      check writer.status == asSucceeded
      check "scope loss" notin diagnostics
      check capturedLosses(cache, writer).len == 0
      check wroteUndeclared(p, writer)
      let bystander = second.byId(BystanderId)
      checkpoint("bystander decision=" & $bystander.cacheDecision &
        " reason=" & bystander.cacheMissReason)
      check bystander.cacheDecision in ReuseDecisions
      check not bystander.launched
else:
  suite "a capture killed with a dirty write batch is Level 2":
    test "the batching fragment route runs only on POSIX hosts here":
      echo "[platform N/A] this case drives a forked child and SIGKILL; " &
        "the Windows arm has its own kill-before-flush canary"
      skip()
