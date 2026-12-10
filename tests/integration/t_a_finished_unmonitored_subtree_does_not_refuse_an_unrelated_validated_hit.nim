## A finished unmonitored subtree in one action does not refuse another,
## unrelated action's validated cache hit.
##
## WHY. An exec the monitor cannot follow (a statically linked image, a
## hardened image, a tool with no drop-in) is an unknown-scope loss for the
## action that ran it: that action's own record is rightly withheld. But the
## engine also sets a session-wide bit that turns every LATER lookup in the
## build into a miss, so one routine unmonitorable tool turns caching off for
## every edge after it. Every hit is already re-validated against the
## filesystem (its path set is re-checked before it is served), so once the
## unmonitored subtree has ended, nothing it could have done is hidden from
## an unrelated edge's re-check. The property here is that such an edge is
## still served.
##
## This is the cost side of a documented trade-off: the current
## specification keeps Level 2 session-wide on purpose, because the
## unobserved image could have written any path on the host. If that
## trade-off stands, this case documents what it costs; it is red until an
## action-scoped rung exists.
##
## THE GRAPH. Built here: a small dynamic launcher and a static image (no
## PT_INTERP, so the preload shim cannot follow it).
## * `unmonitored` (not cacheable, so it runs in every build) runs the
##   launcher, which forks, execs its argument and waits for it, then writes
##   its declared output. In the hostile build the argument is the static
##   image; in the control it is the launcher itself (a dynamic image the
##   shim follows).
## * `gate` (not cacheable) is independent of `unmonitored` and listed after
##   it, so at parallelism 1 it runs once `unmonitored` has been reaped.
## * `bystander` (cacheable) depends only on `gate` and reads only its own
##   seed. Build 1 warms it.
## Build 2, on the same cache:
## * HOSTILE: precondition, `unmonitored` succeeds and its capture is graded
##   unknown-scope (the static exec). Property: `bystander` is served.
## * CONTROL: the dynamic child loses nothing, and `bystander` is served.
##   So the fixture does reuse records; a red hostile case is the loss's.
##
## MOCK POLICY. None. The monitor (hosted in the engine), the shim, the
## processes, the exec, the capture, the evidence fold, the scheduler and the
## action cache are all the production ones. Linux only: the static image
## is the Linux way to get an exec the shim cannot follow.

import std/[os, osproc, strutils, unittest]

from repro_test_support import prepareMonitorTools, testCaseScratchSlug

import repro_build_engine
from repro_core/dependency_gathering import automaticMonitorGatheringPolicy
import repro_hash
import repro_local_store

const LauncherSource = """
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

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
  if (argc > 1 && strcmp(argv[1], "noop") == 0) return 0;
  if (argc < 3 || strcmp(argv[1], "spawn") != 0) return 9;
  pid_t pid = fork();
  if (pid == 0) {
    if (strcmp(argv[2], "self") == 0)
      execl(argv[0], argv[0], "noop", (char *)NULL);
    else
      execl(argv[2], argv[2], (char *)NULL);
    _exit(5);
  }
  if (pid < 0) return 6;
  int status;
  waitpid(pid, &status, 0);
  if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) return 10;
  FILE *out = fopen("out/unmonitored.txt", "w");
  if (!out) return 4;
  fputs("declared output\n", out);
  fclose(out);
  return 0;
}
"""

const StaticSource = """
void _start(void) {
#if defined(__x86_64__)
  __asm__ volatile("mov $60, %eax\n\txor %edi, %edi\n\tsyscall");
#elif defined(__aarch64__)
  __asm__ volatile("mov x8, #93\n\tmov x0, #0\n\tsvc #0");
#endif
  for (;;) {}
}
"""

when defined(linux):
  let TmpDir = absolutePath("build/test-tmp/t_a_finished_unmonitored_" &
    "subtree_does_not_refuse_an_unrelated_validated_hit-" &
    testCaseScratchSlug())
  const ReuseDecisions = {cdHit, cdHybridCutoff}

  proc fingerprintForPayload(payload: string): ContentDigest =
    casDigest(payload.toOpenArrayByte(0, payload.high),
              domain = hdActionFingerprint)

  proc cc(args: openArray[string]) =
    let (output, code) = execCmdEx(quoteShellCommand(
      @[getEnv("CC", "cc")] & @args))
    checkpoint(output)
    doAssert code == 0, "cc failed: " & output

  proc buildImages() =
    writeFile(TmpDir / "launcher.c", LauncherSource)
    writeFile(TmpDir / "static.c", StaticSource)
    cc(["-O1", TmpDir / "launcher.c", "-o", TmpDir / "launcher"])
    cc(["-nostdlib", "-static", "-no-pie", TmpDir / "static.c", "-o",
      TmpDir / "static-tool"])

  proc project(name: string): string =
    result = TmpDir / name / "proj"
    createDir(result / "out")
    copyFileWithPermissions(TmpDir / "launcher", result / "launcher")
    copyFileWithPermissions(TmpDir / "static-tool", result / "static-tool")
    writeFile(result / "gate-seed.txt", "gate input\n")
    writeFile(result / "bystander-seed.txt", "bystander input\n")

  proc unmonitoredEdge(p, child: string): BuildAction =
    action("unmonitored", @[p / "launcher", "spawn", child],
      cwd = p,
      inputs = @["launcher", "static-tool"],
      outputs = ["out/unmonitored.txt"],
      cacheable = false,
      dependencyPolicy = automaticMonitorGatheringPolicy(),
      governingLockIdentity = lockIdentityOutsideSolvedGraph())

  proc gateEdge(p: string): BuildAction =
    action("gate", @[p / "launcher", "copy", "gate-seed.txt", "out/gate.txt"],
      cwd = p,
      inputs = @["launcher", "gate-seed.txt"],
      outputs = ["out/gate.txt"],
      cacheable = false,
      dependencyPolicy = automaticMonitorGatheringPolicy(),
      governingLockIdentity = lockIdentityOutsideSolvedGraph())

  proc bystanderEdge(p: string): BuildAction =
    action("bystander", @[p / "launcher", "copy", "bystander-seed.txt",
        "out/bystander.txt"],
      cwd = p,
      deps = ["gate"],
      inputs = @["launcher", "bystander-seed.txt"],
      outputs = ["out/bystander.txt"],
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

  proc build(p, cacheRoot, child: string): BuildRunResult =
    let tools = prepareMonitorTools(getCurrentDir(),
      getCurrentDir() / "build" / "test-unmonitored-subtree", "unmonitored")
    putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
    var config = defaultBuildEngineConfig(cacheRoot)
    config.actionCacheRoot = cacheRoot
    config.runQuotaCliPath = tools.monitorCliPath
    config.monitorCliPath = tools.monitorCliPath
    config.monitorCliArgs = tools.monitorCliArgs
    config.bypassRunQuota = true
    config.maxParallelism = 1
    result = runBuild(graph([unmonitoredEdge(p, child), gateEdge(p),
      bystanderEdge(p)]), config)
    var text = ""
    for event in result.trace:
      text.add($event & "\n")
    checkpoint(text)

  proc diagnosticsOf(r: ActionResult): string =
    for d in r.evidence.diagnostics:
      result.add(d & "\n")

  suite "a finished unmonitored subtree does not refuse an unrelated hit":
    setup:
      if dirExists(TmpDir):
        removeDir(TmpDir)
      createDir(TmpDir)
      buildImages()

    test "an unrelated edge is served after a static exec has ended":
      let p = project("hostile")
      let cache = TmpDir / "hostile-cache"
      let first = build(p, cache, "self")
      require first.byId("unmonitored").status == asSucceeded
      require first.byId("bystander").status == asSucceeded

      let second = build(p, cache, p / "static-tool")
      let unmonitored = second.byId("unmonitored")
      let diagnostics = unmonitored.diagnosticsOf
      checkpoint("unmonitored diagnostics:\n" & diagnostics)
      checkpoint("unmonitored stderr: " & unmonitored.stderr)
      # Precondition: the static exec ran, ended, and was graded Level 2.
      require unmonitored.status == asSucceeded
      require "unknown-scope loss" in diagnostics
      require second.byId("gate").status == asSucceeded

      let bystander = second.byId("bystander")
      checkpoint("bystander decision=" & $bystander.cacheDecision &
        " reason=" & bystander.cacheMissReason)
      check bystander.cacheDecision in ReuseDecisions
      check bystander.cacheMissReason != "monitor-loss-session-disabled"
      check not bystander.launched

    test "control: with a followed child, the same edge is served":
      let p = project("control")
      let cache = TmpDir / "control-cache"
      let first = build(p, cache, "self")
      require first.byId("unmonitored").status == asSucceeded
      require first.byId("bystander").status == asSucceeded

      let second = build(p, cache, "self")
      let unmonitored = second.byId("unmonitored")
      checkpoint("unmonitored diagnostics:\n" & unmonitored.diagnosticsOf)
      check unmonitored.status == asSucceeded
      check "scope loss" notin unmonitored.diagnosticsOf
      let bystander = second.byId("bystander")
      checkpoint("bystander decision=" & $bystander.cacheDecision &
        " reason=" & bystander.cacheMissReason)
      check bystander.cacheDecision in ReuseDecisions
      check not bystander.launched
else:
  suite "a finished unmonitored subtree does not refuse an unrelated hit":
    test "the static-image trigger is Linux's":
      echo "[platform N/A] a statically linked image is the Linux way to " &
        "run an exec the preload shim cannot follow"
      skip()
