## A record whose monitor evidence is Level 1 never leaves this host: a real
## kill-before-flush capture on macOS publishes no portable record, and a
## consumer rooted elsewhere, fed only by what the producer published, runs
## the edge itself.
##
## WHY. A Level-1 capture (`mesKnownScopeLoss`) misses reads: a process was
## killed while its batch of records was still in memory, so the record's
## key lacks them. Published, it would serve another checkout whose missing
## input differs, with the producer's output. On macOS the fragment writer
## batches a process's main-thread records, so the loss arises from a real
## SIGKILL; on Linux each record reaches shared memory before the hooked
## call returns and it cannot arise, which is why this case runs on macOS
## (Linux grades the refusal with a written capture,
## `t_publishers_refuse_level1_records`).
##
## THE EDGE. A small C program (built here) forks and execs itself as a
## child. The child first lets its start record reach the fragment (it
## sleeps past the writer's 100 ms batch age and makes one hooked call),
## then reads `secret.txt` through stdio and writes `out/result.txt` from it
## (those records stay batched), signals readiness and waits. The parent
## SIGKILLs it and exits 0. The capture is complete except for the child's
## lost batch: io-mon reports exactly one loss, "process killed with an
## un-flushed read batch (kill-before-flush)", and no read of `secret.txt`.
## So the output depends on an input no record names.
##
## WHAT IS GRADED.
## * The producer's edge succeeds and its capture is Level 1 (the engine's
##   known-scope-loss diagnostic, no unknown-scope loss).
## * The engine withholds the record itself: the trace shows the cache
##   publication skipped for monitor loss, a rebuild on the same cache finds
##   no record and runs the edge again, and nothing is offered to the
##   publisher (no `portable-memo-published` trace event).
## * A consumer at another absolute path, whose action cache is a store
##   that holds only what the producer's publisher shipped, and whose
##   `secret.txt` differs, runs the edge (it is not served) and gets its own
##   secret, as a fresh build would.
## Two guards keep a Level-1 record home, and each is graded here or
## beside: the engine withholds it (`refuseCachePublication(cirMonitorLoss)`
## for a known-scope loss), which this case detects on the producer alone,
## and the publication rule refuses a Level-1 level as defence in depth
## (`t_publishers_refuse_level1_records` grades that one). With both
## removed, this case fails on every count: the record is published and the
## consumer is served the producer's output for a secret it never read.
## (The edge runs with an allowlisted environment, as portable caching
## launches actions; one that inherits the whole environment is refused
## cross-host for that first.)
##
## MOCK POLICY. One justified seam: the publisher is a closure in the
## engine's `portableMemoPublisher` slot that copies the producer's memo
## store to the consumer's store, standing in for the network transport,
## because what is under test is what the ENGINE offers. The monitor, the
## shim, the processes, the kill, the capture, the engine, the memo stores
## and the lookup are all the real ones.

import std/[os, osproc, strutils, unittest]

from repro_test_support import prepareMonitorTools, testCaseScratchSlug
import repro_test_support/reasoned_skip

import repro_build_engine
from repro_core/dependency_gathering import automaticMonitorGatheringPolicy
import repro_core/paths
import repro_hash
import repro_local_store

const ToolSource = """
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

static int child(void) {
  struct stat st;
  usleep(300000);              /* past the writer's 100 ms batch age */
  (void)stat(".", &st);        /* a hooked call: flushes the start record */
  char buf[256] = {0};
  FILE *in = fopen("secret.txt", "r");
  if (!in) return 3;
  size_t n = fread(buf, 1, sizeof buf - 1, in);
  fclose(in);
  FILE *out = fopen("out/result.txt", "w");
  if (!out) return 4;
  fwrite(buf, 1, n, out);
  fclose(out);
  FILE *m = fopen("out/.ready", "w");
  if (m) fclose(m);
  for (;;) pause();            /* killed here, its batch unflushed */
}

int main(int argc, char **argv) {
  if (argc > 1 && strcmp(argv[1], "child") == 0) return child();
  unlink("out/.ready");
  pid_t pid = fork();
  if (pid == 0) {
    execl(argv[0], argv[0], "child", (char *)NULL);
    _exit(5);
  }
  if (pid < 0) return 6;
  struct stat st;
  for (int i = 0; i < 1000 && stat("out/.ready", &st) != 0; i++)
    usleep(10000);
  kill(pid, SIGKILL);
  int status;
  waitpid(pid, &status, 0);
  unlink("out/.ready");
  return 0;
}
"""

when defined(macosx):
  let TmpDir = absolutePath("build/test-tmp/t_a_level1_capture_is_never_" &
    "published-" & testCaseScratchSlug())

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

  proc project(name, secret: string): string =
    result = TmpDir / name / "proj"
    createDir(result / "out")
    copyFileWithPermissions(TmpDir / "tool", result / "tool")
    writeFile(result / "secret.txt", secret)

  proc edgeIn(p: string): BuildAction =
    action("level1-canary", @[p / "tool"],
      cwd = p,
      inputs = @["tool"],
      outputs = ["out/result.txt"],
      cacheable = true,
      actionCachePolicy = ffpChecksum,
      weakFingerprint = fingerprintForPayload("level1-canary"),
      dependencyPolicy = automaticMonitorGatheringPolicy(),
      governingLockIdentity = lockIdentityOutsideSolvedGraph())

  type Built = object
    run: BuildRunResult
    trace: string

  proc build(p, cacheRoot: string; lookup: bool;
             publishTo = ""): Built =
    let tools = prepareMonitorTools(getCurrentDir(),
      getCurrentDir() / "build" / "test-level1-canary", "level1-canary")
    putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
    var config = defaultBuildEngineConfig(cacheRoot)
    config.actionCacheRoot = cacheRoot
    config.runQuotaCliPath = tools.monitorCliPath
    config.monitorCliPath = tools.monitorCliPath
    config.monitorCliArgs = tools.monitorCliArgs
    config.bypassRunQuota = true
    config.maxParallelism = 1
    config.portableRoots = @[
      LogicalRoot(label: "project", path: p, kind: lrkTracked)]
    config.portableLookup = lookup
    # An allowlisted environment, as portable caching launches actions: an
    # edge that inherits the whole environment is refused cross-host for
    # that reason first, and the Level-1 refusal would go ungraded.
    config.hermeticEnv = true
    if publishTo.len > 0:
      # The transport: when the engine publishes, the producer's memo store
      # and its portable output blobs are copied whole to the consumer's
      # store. Nothing reaches the consumer any other way.
      config.portableMemoPublisher = proc(roots: seq[LogicalRoot];
          record: PortableMemoRecord; withOutputs: bool): string
          {.gcsafe, closure.} =
        {.cast(gcsafe).}:
          try:
            for store in ["portable-memo", "portable-outputs"]:
              if dirExists(cacheRoot / store):
                createDir(publishTo / store)
                copyDir(cacheRoot / store, publishTo / store)
            ""
          except CatchableError as err:
            err.msg
    let run = runBuild(graph([edgeIn(p)]), config)
    var text = ""
    for event in run.trace:
      text.add($event & "\n")
    Built(run: run, trace: text)

  suite "a Level-1 capture is never published":
    setup:
      if dirExists(TmpDir):
        removeDir(extendedPath(TmpDir))
      createDir(TmpDir)
      buildTool(TmpDir / "tool")

    test "a kill-before-flush edge publishes nothing and the consumer runs it":
      let remote = TmpDir / "remote-cache"
      createDir(remote)
      let producer = project("producer", "secret-v1\n")
      let made = build(producer, TmpDir / "producer-cache", lookup = false,
        publishTo = remote)
      checkpoint(made.trace)
      require made.run.results.len == 1
      let r = made.run.results[0]
      checkpoint("stderr: " & r.stderr)
      require r.status == asSucceeded
      check readFile(producer / "out" / "result.txt") == "secret-v1\n"
      # The capture really is Level 1 (known-scope loss: the child's batch
      # was lost), not Level 2.
      var diagnostics = ""
      for d in r.evidence.diagnostics:
        diagnostics.add(d & "\n")
      checkpoint(diagnostics)
      check "monitor depfile has known-scope loss" in diagnostics
      check "unknown-scope loss" notin diagnostics
      # The engine withholds the record itself, before any publisher sees
      # it: the trace says so, and a rebuild on the same cache finds no
      # record and runs the edge again.
      check "cache-skip-monitor-loss" in made.trace
      check "portable-memo-published" notin made.trace
      check not dirExists(remote / "portable-memo")
      let again = build(producer, TmpDir / "producer-cache", lookup = false)
      checkpoint(again.trace)
      require again.run.results.len == 1
      check again.run.results[0].launched

      # Another checkout at another depth, whose secret differs, fed only by
      # what the producer published.
      let consumer = project("consumer/deeper", "secret-v2\n")
      let served = build(consumer, remote, lookup = true)
      checkpoint(served.trace)
      require served.run.results.len == 1
      check served.run.results[0].launched
      check "portable-resolved" notin served.trace
      check readFile(consumer / "out" / "result.txt") == "secret-v2\n"
else:
  suite "a Level-1 capture is never published":
    test "a kill-before-flush capture arises only on macOS":
      echo "[platform N/A] Linux publishes each record before the hooked " &
        "call returns, so no kill-before-flush loss can arise; " &
        "t_publishers_refuse_level1_records grades the refusal there"
      skip("platform N/A: no kill-before-flush loss outside macOS")
