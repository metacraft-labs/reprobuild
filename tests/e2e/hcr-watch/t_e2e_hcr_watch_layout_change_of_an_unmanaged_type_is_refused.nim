## Gate `e2e_hcr_watch_layout_change_of_an_unmanaged_type_is_refused`.
##
## PROPERTY PROTECTED. A running program holds instances of `struct S` laid out
## by the header it was built with. Code recompiled against a header that
## changes that layout reads those instances at the new offsets. So a reload
## that changes the layout of a type is refused by default, with
## `IncompatibleChange` naming the type, and the running code is left alone.
## The one exception is a type the program registered as managed
## (`rb_hcr_register_managed_type`), whose instances the program migrates
## itself; only the in-process agent knows which types those are.
##
## The work is therefore split, and this gate holds both halves to it through
## the production commands, `repro watch --hcr` (inference mode) and
## `repro hcr coordinate`:
##
## - the COORDINATOR measures which types changed layout, by comparing the
##   debug info of the baseline object (the one the running image was built
##   from) with the rebuilt object, and sends that set as the request's
##   `changedTypes`;
## - the AGENT refuses a request that names an unmanaged type, before anything
##   is loaded.
##
## Before this gate the coordinator measured nothing. Both commands sent
## `changedTypes: []` for every patch they built, the agent's check passed
## because there was nothing to check, and the layout-changing patch was
## applied: the target below then returned 133 instead of 122 (watch) or 33
## instead of 22 (coordinate).
##
## THE PROVOCATION. `int get_b(struct S *s) { return s->b; }` is the only
## function of its translation unit and carries no relocation, so nothing else
## on the patch path refuses it. The target holds
## `struct S instances[2] = {{11, 22}, {33, 44}}` and keeps calling
## `get_b(&instances[0])`. The edit inserts `int pad;` before `a`, so the
## recompiled `get_b` reads `b` at offset 8, which in the target's memory is
## `instances[1].a`. Applied, the value the target sees changes to a number that
## is not `b`; refused, it stays. Only the header is edited: the rebuild comes
## from the build's own record that the compile read it.
##
## THE CONTROL. The watch session first applies a body-only edit of `get_b`
## (`s->b + 100`). It must be applied (the target's value becomes 122) and must
## carry no `changedTypes`. That shows that the target, the agent and the wire
## really patch, so the refusal that follows is about the layout and nothing
## else, and that the measurement reports no layout change where there is none.
##
## THE SAME TYPE, DECLARED `typedef struct { ... } S;`. The struct has no tag,
## so its debug info names it only through the typedef. The measurement must
## follow the typedef to the struct, or it sees no type called `S` and the
## layout change goes unreported.
##
## A MANAGED TYPE. A second target registers `S` as managed and migrates its
## instance in its after-reload callback: `{a, b}` becomes `{pad, a, b}`, in
## place, whenever a reload reports `S` growing from 8 to 12 bytes. The header
## edit is then accepted, and the migrated instance still answers 22. A body
## edit follows. The program now holds `S` as the header edit laid it out, so
## that patch must carry no `changedTypes`. Compared with the object the
## program was built from instead, it reports the same change again, the
## callback migrates the migrated instance a second time, and `get_b` returns
## 111 instead of 122.
##
## AN OBJECT WITHOUT DEBUG INFORMATION. Built with `-g0`, the objects describe
## no types, so the header edit cannot be measured. `repro hcr coordinate`
## refuses it rather than sending it with no `changedTypes`, the running code
## is left alone, and `hcr-type-layout.json` records why: a refused patch is
## never sent, so no patch bundle records it.
##
## `allowed_mocks: none`. The coordinators are the graph-built `repro` binary
## rebuilding a real project with the real gcc. The target is an ordinary
## program built with the real patchable profile from the project's own
## sources, linking the production agent translation unit. The socket and the
## wire are real.
##
## Linux x86_64 only: the target is built and patched with the Linux ELF
## provider's profile. Every other host skips with a reason.

import std/[json, monotimes, os, osproc, strutils, tempfiles, times, unittest]
import repro_test_support/reasoned_skip
import repro_test_support/watch_log

when defined(linux) and defined(amd64):
  import repro_hcr_agent
  import repro_project_dsl
  from repro_test_support import requireBinary, monitorShimPath
  from repro_test_support/process_fixtures import shortSocketDirAtProcessExit

  const
    ProjectFile = """
import repro_dsl_stdlib

package hcrLayoutChange:
  uses:
    "gcc >=1"

  build:
    let buildDir = fs.ensureDir(actionId = "build-dir", path = "build")
    let rawObj = gcc(
      source = "src/patchable.c",
      output = "build/patchable.raw.o",
      debug3 = true,
      compileOnly = true,
      after = @[buildDir])
    let obj = hcr.prepareObject(
      input = "build/patchable.raw.o",
      output = "build/patchable.o",
      after = @[rawObj])
    target("patchable-object", [obj])
    defaultBuildAction(obj)
"""

    OldHeader = "struct S { int a; int b; };\n"
    ## `pad` goes BEFORE the field `get_b` reads, so `b` moves from 4 to 8 and
    ## the size from 8 to 12.
    NewHeader = "struct S { int pad; int a; int b; };\n"

    OldSource = "#include \"s.h\"\n\nint get_b(struct S *s) { return s->b; }\n"

    ## The same type and the same edit, with an untagged struct named only by
    ## its typedef.
    OldTypedefHeader = "typedef struct { int a; int b; } S;\n"
    NewTypedefHeader = "typedef struct { int pad; int a; int b; } S;\n"
    OldTypedefSource = "#include \"s.h\"\n\nint get_b(S *s) { return s->b; }\n"
    BodyEditSource =
      "#include \"s.h\"\n\nint get_b(struct S *s) { return s->b + 100; }\n"

    PatchFunction = "get_b"
    PatchTarget = "patchable-object"

    TargetSource = """
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#include "repro_hcr_agent.h"
#include "s.h"

/* `LAYOUT_TYPE` is how the header spells the type: `struct S`, or `S` when it
 * declares `typedef struct { ... } S;`. The build defines it. */
int get_b(LAYOUT_TYPE *s);

/* A volatile pointer keeps every call a real call into the function the agent
 * patches: nothing about `get_b` may be folded into this loop. */
static int (*volatile call_get_b)(LAYOUT_TYPE *) = get_b;

/* Laid out by the header this program was built with. Two adjacent instances,
 * so that code reading `b` at the offset a changed header gives it (8) reads
 * instances[1].a: a value no correct `get_b` returns. */
LAYOUT_TYPE instances[2] = {{11, 22}, {33, 44}};

/* The after-reload callback of a target that manages a type. It prints the
 * changed types the reload carried, and migrates instances[0] from {a, b} to
 * {pad, a, b}, in place, when the reload says S grew from 8 to 12 bytes: the
 * layout the reloaded `get_b` reads. Told twice, it migrates twice. */
static void after_reload(const RbHcrReloadInfo *info, void *user_data) {
  int *raw = (int *)instances;
  uint32_t i;
  (void)user_data;
  printf("reload types=");
  for (i = 0; i < info->changed_types_count; ++i) {
    printf("%s%s:%u:%u", i == 0 ? "" : ",", info->changed_types[i].type_name,
           (unsigned)info->changed_types[i].old_size,
           (unsigned)info->changed_types[i].new_size);
  }
  printf(" swapped=%d\n", info->code_swapped);
  fflush(stdout);
  if (!info->code_swapped) {
    return;
  }
  for (i = 0; i < info->changed_types_count; ++i) {
    if (strcmp(info->changed_types[i].type_name, "S") == 0 &&
        info->changed_types[i].old_size == 8 &&
        info->changed_types[i].new_size == 12) {
      int a = raw[0];
      int b = raw[1];
      raw[0] = 0;
      raw[1] = a;
      raw[2] = b;
    }
  }
}

#define LAYOUT_TARGET_MAX_POLLS 1200000L /* 1 ms apart: about 20 minutes */

int main(int argc, char **argv) {
  repro_hcr_agent_symbol symbols[1];
  const char *stop_path;
  long polls;
  int last_value = -1;
  int managed = 0;
  uint64_t last_dispatch = 0;

  if (argc != 2 && argc != 3) {
    fprintf(stderr, "usage: %s STOP-FILE [MANAGED-TYPE]\n", argv[0]);
    return 2;
  }
  stop_path = argv[1];
  if (argc == 3) {
    /* The agent accepts a layout change of a managed type, and only in
     * synchronized mode: the reload, callbacks included, then runs on this
     * thread inside rb_hcr_apply_reload(), between two calls of get_b. It
     * keeps the name's pointer, and argv outlives every reload. */
    rb_hcr_register_managed_type(argv[2]);
    repro_hcr_agent_set_synchronized_mode(1);
    rb_hcr_after_reload(after_reload, NULL);
    managed = 1;
  }
  symbols[0].name = "get_b";
  symbols[0].address = (void *)get_b;
  if (repro_hcr_agent_start_polling_from_env(
          repro_hcr_agent_default_support_profile(), symbols, 1) != 0) {
    fprintf(stderr, "layout target: the HCR agent did not start\n");
    return 3;
  }
  for (polls = 0; polls < LAYOUT_TARGET_MAX_POLLS; ++polls) {
    int value;
    uint64_t dispatch;
    (void)repro_hcr_agent_poll_nonblocking();
    if (managed && rb_hcr_wants_reload()) {
      rb_hcr_apply_reload();
    }
    /* One line per APPLIED patch: the agent publishes a new dispatch address
     * each time it swaps code in, and never for a refused request. */
    dispatch = repro_hcr_rb_last_dispatch_address();
    if (dispatch != last_dispatch) {
      printf("dispatch=0x%llx\n", (unsigned long long)dispatch);
      last_dispatch = dispatch;
    }
    value = call_get_b(&instances[0]);
    if (value != last_value) {
      printf("get_b=%d\n", value);
      last_value = value;
    }
    fflush(stdout);
    if (access(stop_path, F_OK) == 0) {
      printf("stopped get_b=%d\n", value);
      fflush(stdout);
      return 0;
    }
    usleep(1000);
  }
  fprintf(stderr, "layout target: never told to stop\n");
  return 4;
}
"""

    RefusalLine =
      "IncompatibleChange: unmanaged layout-changed types: S"
      ## The agent's refusal, verbatim: it names the type the coordinator
      ## measured, and `S` is not registered as managed.

  proc q(value: string): string = quoteShell(value)

  proc shellCommand(argv: openArray[string]): string =
    var parts: seq[string] = @[]
    for arg in argv:
      parts.add q(arg)
    parts.join(" ")

  proc runOrFail(command, cwd: string): string =
    let res = execCmdEx(command, workingDir = cwd)
    if res.exitCode != 0:
      raise newException(IOError,
        "command failed (exit " & $res.exitCode & "): " & command & "\n" &
        res.output)
    res.output

  proc readText(path: string): string =
    if fileExists(path): readFile(path) else: ""

  proc pathExists(path: string): bool =
    ## Whether anything is at `path`. `fileExists` answers false for a socket.
    try:
      discard getFileInfo(path, followSymlink = false)
      true
    except OSError:
      false

  proc waitUntil(done: proc (): bool {.closure.}; timeoutMs: int;
                 what, transcript: proc (): string {.closure.}) =
    let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
    while getMonoTime() < deadline:
      if done():
        return
      sleep(50)
    if done():
      return
    raise newException(IOError, "timed out after " & $(timeoutMs div 1000) &
      " s waiting for " & what() & "\n" & transcript())

  proc waitForLogCount(logPath, needle: string; count: int; context: string;
                       timeoutMs: int; process: Process) =
    ## `waitForLogContains`, for the N-th occurrence of a line a long-running
    ## `repro watch` prints once per cycle.
    let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
    while getMonoTime() < deadline:
      if readText(logPath).count(needle) >= count:
        return
      if not process.running():
        if readText(logPath).count(needle) >= count:
          return
        raise newException(IOError, "repro exited (code " &
          $process.peekExitCode() & ") before " & context & ": " & needle &
          "\n" & readText(logPath))
      sleep(50)
    raise newException(IOError, "timed out after " & $(timeoutMs div 1000) &
      " s waiting for " & context & ": " & needle & "\n" & readText(logPath))

  proc waitForExitCode(process: Process; timeoutMs: int;
                       context, logPath: string): int =
    let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
    while process.running() and getMonoTime() < deadline:
      sleep(50)
    if process.running():
      raise newException(IOError, "timed out after " & $(timeoutMs div 1000) &
        " s waiting for " & context & " to exit\n" & readText(logPath))
    process.peekExitCode()

  proc writeFixtureProject(projectRoot: string; header = OldHeader;
                           source = OldSource; debugInfo = true) =
    ## Without `debugInfo` the object is compiled with `-g0`.
    createDir(projectRoot / "src")
    createDir(projectRoot / "build")
    writeFile(projectRoot / "reprobuild.nim",
      if debugInfo: ProjectFile
      else: ProjectFile.replace("debug3 = true", "noDebugInfo = true"))
    writeFile(projectRoot / "src" / "s.h", header)
    writeFile(projectRoot / "src" / "patchable.c", source)

  proc buildLayoutTarget(repoRoot, projectRoot, binDir: string;
                         typeSpelling = "struct S"): string =
    ## The target, built from the project's OWN `src/patchable.c` and `src/s.h`
    ## as they are before any edit, with the patchable profile and the
    ## production agent translation unit. Its `get_b` is the function the
    ## coordinator later cuts a patch for, out of the same source.
    let compileFlags = patchableCompileFlags(ReproHcr())
    let linkFlags = patchableLinkFlags(ReproHcr())
    # A profile that emitted nothing would build a target with no patchable
    # entry, and every arm would measure that refusal instead.
    doAssert "-fpatchable-function-entry=16,0" in compileFlags
    doAssert "-Wl,--build-id=sha1" in linkFlags
    createDir(binDir)
    let mainPath = binDir / "layout_target.c"
    writeFile(mainPath, TargetSource)
    result = binDir / "layout_target"
    let args = @["gcc", "-O2", "-g"] & @compileFlags &
      @["-fcf-protection=full",
        "-DLAYOUT_TYPE=" & typeSpelling,
        "-I", projectRoot / "src",
        "-I", repoRoot / "libs" / "repro_hcr_agent" / "c",
        "-o", result,
        mainPath,
        projectRoot / "src" / "patchable.c",
        repoRoot / "libs" / "repro_hcr_agent" / "c" / "repro_hcr_agent.c"] &
      @linkFlags &
      # An unwinder for the agent's `.eh_frame` registration, as in any
      # program that links one; without it the reload still applies but
      # reports a degraded registration, which is not this gate's subject.
      @["-Wl,--no-as-needed", "-lgcc_s", "-Wl,--as-needed", "-lpthread"]
    discard runOrFail(shellCommand(args), repoRoot)
    doAssert fileExists(result)

  proc startTarget(target, socketPath, stopFile, targetLog, cwd: string;
                   managedType = ""): Process =
    ## `exec`, so the handle is the target itself and `terminate` reaches it.
    ## A `managedType` is registered as managed by the target.
    var argv = @["env", ReproHcrAgentSocketEnv & "=" & socketPath, target,
      stopFile]
    if managedType.len > 0:
      argv.add managedType
    let command = "exec " & shellCommand(argv) & " > " & q(targetLog) &
      " 2>&1"
    startProcess("/bin/sh", args = ["-c", command], workingDir = cwd,
      options = {poUsePath})

  type TargetRecord = object
    values: seq[int]          ## every distinct value `get_b` returned, in order
    dispatches: seq[string]   ## one per patch the agent applied
    reloads: seq[string]      ## `types=... swapped=N`, per after-reload call
    stoppedValue: int         ## the value at the moment it was told to stop
    stopped: bool

  proc targetRecord(targetLog: string): TargetRecord =
    for raw in readText(targetLog).splitLines():
      let line = raw.strip()
      if line.startsWith("get_b="):
        result.values.add parseInt(line["get_b=".len .. ^1])
      elif line.startsWith("dispatch="):
        result.dispatches.add line["dispatch=".len .. ^1]
      elif line.startsWith("reload "):
        result.reloads.add line["reload ".len .. ^1]
      elif line.startsWith("stopped get_b="):
        result.stopped = true
        result.stoppedValue = parseInt(line["stopped get_b=".len .. ^1])

  proc waitForTargetValue(targetLog: string; value: int; context: string;
                          timeoutMs: int) =
    waitUntil(proc (): bool = value in targetRecord(targetLog).values,
      timeoutMs,
      proc (): string = "the target to return " & $value & " (" & context &
        ")",
      proc (): string = "--- target output ---\n" & readText(targetLog))

  proc stopTarget(process: Process; stopFile, targetLog: string): int =
    writeFile(stopFile, "")
    waitForExitCode(process, 60_000, "the target", targetLog)

  proc lastPatchRequest(artifacts: string): JsonNode =
    ## The last patch request the coordinator put on the wire, as its own
    ## transcript of the session records it.
    let transcript = parseFile(artifacts / "agent-protocol-transcript.json")
    result = newJNull()
    for entry in transcript["messages"]:
      if entry["kind"].getStr() == "patchRequest":
        result = entry["message"]["patch"]
    doAssert result.kind == JObject,
      "the transcript holds no patch request:\n" & pretty(transcript)

  proc expectedLayoutChange(): JsonNode =
    %*[{"typeName": "S", "oldSize": 8, "newSize": 12}]

  proc startHcrWatch(repoRoot, reproBin, shim, projectRoot, socketPath,
                     artifacts, logPath: string; maxCycles: int): Process =
    ## `repro watch --hcr` in inference mode, for `maxCycles` cycles: the
    ## baseline, then one per edit.
    let command = "exec " & shellCommand([
      "env",
      "REPRO_MONITOR_SHIM_LIB=" & shim,
      reproBin, "watch", projectRoot & "#" & PatchTarget,
      "--tool-provisioning=path",
      "--max-cycles=" & $maxCycles,
      "--debounce-ms=50",
      "--hcr-agent-socket=" & socketPath,
      "--hcr-artifacts=" & artifacts
    ]) & " > " & q(logPath) & " 2>&1"
    startProcess("/bin/sh", args = ["-c", command], workingDir = repoRoot,
      options = {poUsePath})

  suite "e2e_hcr_watch_layout_change_of_an_unmanaged_type_is_refused":
    test "repro watch --hcr applies a body edit and refuses a layout change of an unmanaged type":
      let repoRoot = getCurrentDir()
      let reproBin = requireBinary(
        repoRoot / "build" / "bin" / addFileExt("repro", ExeExt),
        "reprobuild.apps.repro")
      let shim = requireBinary(monitorShimPath(repoRoot),
        "reprobuild.test_fixtures.monitor_shim")
      # Canonical: the watch reports the paths it observed canonicalised.
      let tempRoot = expandFilename(createTempDir("repro-hcr-layout-", ""))
      defer: removeDir(tempRoot)
      let projectRoot = tempRoot / "project"
      let artifacts = projectRoot / ".repro" / "hcr"
      let logPath = tempRoot / "repro-watch.log"
      let targetLog = tempRoot / "target.log"
      let stopFile = tempRoot / "target.stop"
      let socketPath = shortSocketDirAtProcessExit("hcrl-") / "agent.sock"
      writeFixtureProject(projectRoot)
      let target = buildLayoutTarget(repoRoot, projectRoot, tempRoot / "bin")

      # Three cycles: the baseline, the body-only edit, the header edit.
      let command = "exec " & shellCommand([
        "env",
        "REPRO_MONITOR_SHIM_LIB=" & shim,
        reproBin, "watch", projectRoot & "#" & PatchTarget,
        "--tool-provisioning=path",
        "--max-cycles=3",
        "--debounce-ms=50",
        "--hcr-agent-socket=" & socketPath,
        "--hcr-artifacts=" & artifacts
      ]) & " > " & q(logPath) & " 2>&1"
      let watch = startProcess("/bin/sh", args = ["-c", command],
        workingDir = repoRoot, options = {poUsePath})
      defer:
        if watch.running():
          watch.terminate()
        watch.close()

      waitForLogContains(logPath, "repro watch: hcr waiting for agent socket=",
        "HCR baseline", timeoutMs = WatchBaselineBudgetMs, watch = watch)
      let targetProcess = startTarget(target, socketPath, stopFile, targetLog,
        tempRoot)
      defer:
        if targetProcess.running():
          targetProcess.terminate()
        targetProcess.close()
      waitForLogContains(logPath, "repro watch: hcr agent connected",
        "the target's agent", timeoutMs = 120_000, watch = watch)
      waitForLogCount(logPath, "repro watch: watching paths=", 1,
        "the watch subscription", 120_000, watch)
      waitForTargetValue(targetLog, 22, "before any edit", 60_000)

      # ---- THE CONTROL: a body-only edit is applied and names no type.
      writeFile(projectRoot / "src" / "patchable.c", BodyEditSource)
      waitForLogCount(logPath, "repro watch: watching paths=", 2,
        "the cycle of the body-only edit", 600_000, watch)
      let controlLog = readFile(logPath)
      checkpoint("repro watch log after the body-only edit:\n" & controlLog)
      require controlLog.contains(
        "repro watch: hcr patch applied patchId=repro-watch-hcr-patch-0001")
      waitForTargetValue(targetLog, 122, "after the body-only edit", 60_000)
      let controlRequest = lastPatchRequest(artifacts)
      check controlRequest["changedFunctions"] == %*[PatchFunction]
      check controlRequest["changedTypes"] == newJArray()

      # ---- THE PROVOCATION: the header inserts a field before `b`.
      writeFile(projectRoot / "src" / "s.h", NewHeader)
      let watchCode = waitForExitCode(watch, 600_000, "repro watch", logPath)
      let targetCode = stopTarget(targetProcess, stopFile, targetLog)
      let log = readFile(logPath)
      let record = targetRecord(targetLog)
      checkpoint("repro watch log:\n" & log)
      checkpoint("target output:\n" & readText(targetLog))
      check watchCode == 0
      check targetCode == 0
      check log.count("repro watch: hcr inferred changed function=" &
        PatchFunction) == 2

      # The coordinator measured the layout change and named it on the wire.
      let request = lastPatchRequest(artifacts)
      check request["changedFunctions"] == %*[PatchFunction]
      check request["changedTypes"] == expectedLayoutChange()

      # The agent refused it by name, and the watch said so.
      check not log.contains(
        "repro watch: hcr patch applied patchId=repro-watch-hcr-patch-0002")
      check log.contains("repro watch: hcr patch failed target=default " &
        "error=HCR watch patch failed: " & RefusalLine &
        " (falling back to rebuilds)")
      let report = parseFile(artifacts / "hcr-coordinator-report.json")
      check report{"patchFailed", "message"}.getStr() == RefusalLine

      # And the running code was left alone: one applied patch (the control),
      # and `get_b` still returns `b` + 100 for the instance it was built for.
      check record.dispatches.len == 1
      check record.values == @[22, 122]
      check record.stopped
      check record.stoppedValue == 122

    test "repro hcr coordinate refuses a layout change of an unmanaged type":
      let repoRoot = getCurrentDir()
      let reproBin = requireBinary(
        repoRoot / "build" / "bin" / addFileExt("repro", ExeExt),
        "reprobuild.apps.repro")
      let shim = requireBinary(monitorShimPath(repoRoot),
        "reprobuild.test_fixtures.monitor_shim")
      let tempRoot = expandFilename(createTempDir("repro-hcr-layout-", ""))
      defer: removeDir(tempRoot)
      let projectRoot = tempRoot / "project"
      let artifacts = tempRoot / "artifacts"
      let coordinatorLog = tempRoot / "repro-hcr-coordinate.log"
      let targetLog = tempRoot / "target.log"
      let stopFile = tempRoot / "target.stop"
      let socketPath = shortSocketDirAtProcessExit("hcrc-") / "agent.sock"
      writeFixtureProject(projectRoot)

      # `repro hcr coordinate` patches against the object already on disk, so
      # the project is built once first, the way the watch's baseline cycle
      # does it.
      discard runOrFail(shellCommand(["env",
        "REPRO_MONITOR_SHIM_LIB=" & shim,
        reproBin, "build", projectRoot & "#" & PatchTarget,
        "--tool-provisioning=path"]), projectRoot)
      let target = buildLayoutTarget(repoRoot, projectRoot, tempRoot / "bin")

      let driver = tempRoot / "edit-header.sh"
      writeFile(driver, "#!/bin/sh\nset -eu\nprintf '%s\\n' " &
        q(NewHeader.strip()) & " > \"$1/src/s.h\"\n")
      setFilePermissions(driver, {fpUserRead, fpUserWrite, fpUserExec})

      let command = "exec " & shellCommand([
        "env",
        "REPRO_MONITOR_SHIM_LIB=" & shim,
        reproBin, "hcr", "coordinate",
        "--project", projectRoot,
        "--target", PatchTarget,
        "--socket", socketPath,
        "--source-edit-driver", driver,
        "--artifacts", artifacts,
        "--patch-function", PatchFunction
      ]) & " > " & q(coordinatorLog) & " 2>&1"
      let coordinator = startProcess("/bin/sh", args = ["-c", command],
        workingDir = repoRoot, options = {poUsePath})
      defer:
        if coordinator.running():
          coordinator.terminate()
        coordinator.close()
      waitUntil(proc (): bool = pathExists(socketPath) or
                  not coordinator.running(),
        120_000,
        proc (): string = "repro hcr coordinate to listen on " & socketPath,
        proc (): string = readText(coordinatorLog))
      checkpoint("repro hcr coordinate output before the target started:\n" &
        readText(coordinatorLog))
      require coordinator.running()

      let targetProcess = startTarget(target, socketPath, stopFile, targetLog,
        tempRoot)
      defer:
        if targetProcess.running():
          targetProcess.terminate()
        targetProcess.close()
      waitForTargetValue(targetLog, 22, "before the edit", 60_000)

      let coordinatorCode = waitForExitCode(coordinator, 600_000,
        "repro hcr coordinate", coordinatorLog)
      let targetCode = stopTarget(targetProcess, stopFile, targetLog)
      let output = readText(coordinatorLog)
      let record = targetRecord(targetLog)
      checkpoint("repro hcr coordinate output:\n" & output)
      checkpoint("target output:\n" & readText(targetLog))
      check targetCode == 0
      check readFile(projectRoot / "src" / "s.h") == NewHeader

      let request = lastPatchRequest(artifacts)
      check request["changedFunctions"] == %*[PatchFunction]
      check request["changedTypes"] == expectedLayoutChange()

      check coordinatorCode == 1
      check output.contains("repro hcr coordinate: agent patch failed: " &
        RefusalLine)
      let report = parseFile(artifacts / "hcr-coordinator-report.json")
      check report{"patchFailed", "message"}.getStr() == RefusalLine

      check record.dispatches.len == 0
      check record.values == @[22]
      check record.stopped
      check record.stoppedValue == 22

    test "repro watch --hcr refuses a layout change of an unmanaged type declared through a typedef":
      let repoRoot = getCurrentDir()
      let reproBin = requireBinary(
        repoRoot / "build" / "bin" / addFileExt("repro", ExeExt),
        "reprobuild.apps.repro")
      let shim = requireBinary(monitorShimPath(repoRoot),
        "reprobuild.test_fixtures.monitor_shim")
      let tempRoot = expandFilename(createTempDir("repro-hcr-layout-", ""))
      defer: removeDir(tempRoot)
      let projectRoot = tempRoot / "project"
      let artifacts = projectRoot / ".repro" / "hcr"
      let logPath = tempRoot / "repro-watch.log"
      let targetLog = tempRoot / "target.log"
      let stopFile = tempRoot / "target.stop"
      let socketPath = shortSocketDirAtProcessExit("hcrt-") / "agent.sock"
      writeFixtureProject(projectRoot, OldTypedefHeader, OldTypedefSource)
      let target = buildLayoutTarget(repoRoot, projectRoot, tempRoot / "bin",
        typeSpelling = "S")

      # Two cycles: the baseline, the header edit.
      let watch = startHcrWatch(repoRoot, reproBin, shim, projectRoot,
        socketPath, artifacts, logPath, maxCycles = 2)
      defer:
        if watch.running():
          watch.terminate()
        watch.close()
      waitForLogContains(logPath, "repro watch: hcr waiting for agent socket=",
        "HCR baseline", timeoutMs = WatchBaselineBudgetMs, watch = watch)
      let targetProcess = startTarget(target, socketPath, stopFile, targetLog,
        tempRoot)
      defer:
        if targetProcess.running():
          targetProcess.terminate()
        targetProcess.close()
      waitForLogContains(logPath, "repro watch: hcr agent connected",
        "the target's agent", timeoutMs = 120_000, watch = watch)
      waitForLogCount(logPath, "repro watch: watching paths=", 1,
        "the watch subscription", 120_000, watch)
      waitForTargetValue(targetLog, 22, "before any edit", 60_000)

      writeFile(projectRoot / "src" / "s.h", NewTypedefHeader)
      let watchCode = waitForExitCode(watch, 600_000, "repro watch", logPath)
      let targetCode = stopTarget(targetProcess, stopFile, targetLog)
      let log = readFile(logPath)
      let record = targetRecord(targetLog)
      checkpoint("repro watch log:\n" & log)
      checkpoint("target output:\n" & readText(targetLog))
      check watchCode == 0
      check targetCode == 0
      check log.count("repro watch: hcr inferred changed function=" &
        PatchFunction) == 1

      # Measured through the typedef, named on the wire, refused by name.
      let request = lastPatchRequest(artifacts)
      check request["changedFunctions"] == %*[PatchFunction]
      check request["changedTypes"] == expectedLayoutChange()
      check not log.contains(
        "repro watch: hcr patch applied patchId=repro-watch-hcr-patch-0001")
      check log.contains("repro watch: hcr patch failed target=default " &
        "error=HCR watch patch failed: " & RefusalLine &
        " (falling back to rebuilds)")
      let recordPath = artifacts / "hcr-type-layout.json"
      check fileExists(recordPath)
      if fileExists(recordPath):
        let measured = parseFile(recordPath)
        check measured["outcome"].getStr() == "measured"
        check measured["changedTypes"] == expectedLayoutChange()

      check record.dispatches.len == 0
      check record.values == @[22]
      check record.stopped
      check record.stoppedValue == 22

    test "repro watch --hcr compares the patch after an applied layout change of a managed type with the layout the program holds":
      let repoRoot = getCurrentDir()
      let reproBin = requireBinary(
        repoRoot / "build" / "bin" / addFileExt("repro", ExeExt),
        "reprobuild.apps.repro")
      let shim = requireBinary(monitorShimPath(repoRoot),
        "reprobuild.test_fixtures.monitor_shim")
      let tempRoot = expandFilename(createTempDir("repro-hcr-layout-", ""))
      defer: removeDir(tempRoot)
      let projectRoot = tempRoot / "project"
      let artifacts = projectRoot / ".repro" / "hcr"
      let logPath = tempRoot / "repro-watch.log"
      let targetLog = tempRoot / "target.log"
      let stopFile = tempRoot / "target.stop"
      let socketPath = shortSocketDirAtProcessExit("hcrm-") / "agent.sock"
      writeFixtureProject(projectRoot)
      let target = buildLayoutTarget(repoRoot, projectRoot, tempRoot / "bin")

      # Three cycles: the baseline, the header edit, a body edit.
      let watch = startHcrWatch(repoRoot, reproBin, shim, projectRoot,
        socketPath, artifacts, logPath, maxCycles = 3)
      defer:
        if watch.running():
          watch.terminate()
        watch.close()
      waitForLogContains(logPath, "repro watch: hcr waiting for agent socket=",
        "HCR baseline", timeoutMs = WatchBaselineBudgetMs, watch = watch)
      let targetProcess = startTarget(target, socketPath, stopFile, targetLog,
        tempRoot, managedType = "S")
      defer:
        if targetProcess.running():
          targetProcess.terminate()
        targetProcess.close()
      waitForLogContains(logPath, "repro watch: hcr agent connected",
        "the target's agent", timeoutMs = 120_000, watch = watch)
      waitForLogCount(logPath, "repro watch: watching paths=", 1,
        "the watch subscription", 120_000, watch)
      waitForTargetValue(targetLog, 22, "before any edit", 60_000)

      # ---- The layout change of a managed type: applied, and the target
      # migrates its instance, so the reloaded `get_b` still returns `b`.
      writeFile(projectRoot / "src" / "s.h", NewHeader)
      waitForLogCount(logPath, "repro watch: watching paths=", 2,
        "the cycle of the header edit", 600_000, watch)
      let layoutLog = readFile(logPath)
      checkpoint("repro watch log after the header edit:\n" & layoutLog)
      require layoutLog.contains(
        "repro watch: hcr patch applied patchId=repro-watch-hcr-patch-0001")
      waitUntil(proc (): bool = targetRecord(targetLog).reloads.len >= 1,
        60_000,
        proc (): string = "the target's after-reload callback",
        proc (): string = "--- target output ---\n" & readText(targetLog))
      check lastPatchRequest(artifacts)["changedTypes"] ==
        expectedLayoutChange()

      # ---- A body edit. The program holds S as the header edit laid it out.
      writeFile(projectRoot / "src" / "patchable.c", BodyEditSource)
      let watchCode = waitForExitCode(watch, 600_000, "repro watch", logPath)
      let targetCode = stopTarget(targetProcess, stopFile, targetLog)
      let log = readFile(logPath)
      let record = targetRecord(targetLog)
      checkpoint("repro watch log:\n" & log)
      checkpoint("target output:\n" & readText(targetLog))
      check watchCode == 0
      check targetCode == 0
      check log.contains(
        "repro watch: hcr patch applied patchId=repro-watch-hcr-patch-0002")

      # Nothing about S changed since the last applied patch, and the request
      # says so: no reload migrates the instance a second time.
      let request = lastPatchRequest(artifacts)
      check request["changedFunctions"] == %*[PatchFunction]
      check request["changedTypes"] == newJArray()
      check record.reloads == @["types=S:8:12 swapped=1", "types= swapped=1"]
      check record.dispatches.len == 2
      check record.values == @[22, 122]
      check record.stopped
      check record.stoppedValue == 122

      # The measurement compared the body edit with the patch object of the
      # header edit, the layouts the program held.
      let recordPath = artifacts / "hcr-type-layout.json"
      check fileExists(recordPath)
      if fileExists(recordPath):
        let measured = parseFile(recordPath)
        check measured["outcome"].getStr() == "measured"
        check measured["baselineObject"].getStr().extractFilename ==
          PatchFunction & "-generation1.o"
        check measured["patchObject"].getStr().extractFilename ==
          PatchFunction & "-generation2.o"
        check measured["changedTypes"] == newJArray()

    test "repro hcr coordinate refuses a patch whose layouts it cannot measure, and records why":
      let repoRoot = getCurrentDir()
      let reproBin = requireBinary(
        repoRoot / "build" / "bin" / addFileExt("repro", ExeExt),
        "reprobuild.apps.repro")
      let shim = requireBinary(monitorShimPath(repoRoot),
        "reprobuild.test_fixtures.monitor_shim")
      let tempRoot = expandFilename(createTempDir("repro-hcr-layout-", ""))
      defer: removeDir(tempRoot)
      let projectRoot = tempRoot / "project"
      let artifacts = tempRoot / "artifacts"
      let coordinatorLog = tempRoot / "repro-hcr-coordinate.log"
      let targetLog = tempRoot / "target.log"
      let stopFile = tempRoot / "target.stop"
      let socketPath = shortSocketDirAtProcessExit("hcru-") / "agent.sock"
      writeFixtureProject(projectRoot, debugInfo = false)
      check readFile(projectRoot / "reprobuild.nim").contains(
        "noDebugInfo = true")

      discard runOrFail(shellCommand(["env",
        "REPRO_MONITOR_SHIM_LIB=" & shim,
        reproBin, "build", projectRoot & "#" & PatchTarget,
        "--tool-provisioning=path"]), projectRoot)
      let target = buildLayoutTarget(repoRoot, projectRoot, tempRoot / "bin")

      let driver = tempRoot / "edit-header.sh"
      writeFile(driver, "#!/bin/sh\nset -eu\nprintf '%s\\n' " &
        q(NewHeader.strip()) & " > \"$1/src/s.h\"\n")
      setFilePermissions(driver, {fpUserRead, fpUserWrite, fpUserExec})

      let command = "exec " & shellCommand([
        "env",
        "REPRO_MONITOR_SHIM_LIB=" & shim,
        reproBin, "hcr", "coordinate",
        "--project", projectRoot,
        "--target", PatchTarget,
        "--socket", socketPath,
        "--source-edit-driver", driver,
        "--artifacts", artifacts,
        "--patch-function", PatchFunction
      ]) & " > " & q(coordinatorLog) & " 2>&1"
      let coordinator = startProcess("/bin/sh", args = ["-c", command],
        workingDir = repoRoot, options = {poUsePath})
      defer:
        if coordinator.running():
          coordinator.terminate()
        coordinator.close()
      waitUntil(proc (): bool = pathExists(socketPath) or
                  not coordinator.running(),
        120_000,
        proc (): string = "repro hcr coordinate to listen on " & socketPath,
        proc (): string = readText(coordinatorLog))
      checkpoint("repro hcr coordinate output before the target started:\n" &
        readText(coordinatorLog))
      require coordinator.running()

      let targetProcess = startTarget(target, socketPath, stopFile, targetLog,
        tempRoot)
      defer:
        if targetProcess.running():
          targetProcess.terminate()
        targetProcess.close()
      waitForTargetValue(targetLog, 22, "before the edit", 60_000)

      let coordinatorCode = waitForExitCode(coordinator, 600_000,
        "repro hcr coordinate", coordinatorLog)
      let targetCode = stopTarget(targetProcess, stopFile, targetLog)
      let output = readText(coordinatorLog)
      let record = targetRecord(targetLog)
      checkpoint("repro hcr coordinate output:\n" & output)
      checkpoint("target output:\n" & readText(targetLog))
      check targetCode == 0
      check readFile(projectRoot / "src" / "s.h") == NewHeader

      # Refused before anything was sent: no request crossed the wire.
      let baselineObject = artifacts / "patchable-generation0.o"
      let refusal = "hcr patch refused: the baseline object " &
        baselineObject & " carries no debug information"
      check coordinatorCode == 1
      check output.contains("repro hcr: error: " & refusal)
      check not fileExists(artifacts / "agent-protocol-transcript.json")
      check not fileExists(artifacts / "patch-bundle-metadata.json")

      # The record says what could not be measured, and why.
      let recordPath = artifacts / "hcr-type-layout.json"
      check fileExists(recordPath)
      if fileExists(recordPath):
        let measured = parseFile(recordPath)
        check measured["outcome"].getStr() == "unmeasured"
        check measured["baselineObject"].getStr() == baselineObject
        check measured["patchObject"].getStr() ==
          artifacts / "patchable-generation1.o"
        check measured["refusal"].getStr().startsWith(refusal)
        check measured["dwarfToolIdentity"].getStr().len > 0

      check record.dispatches.len == 0
      check record.values == @[22]
      check record.stopped
      check record.stoppedValue == 22

else:
  suite "e2e_hcr_watch_layout_change_of_an_unmanaged_type_is_refused":
    test "the layout-change refusal gate needs the Linux x86_64 HCR provider":
      skip("host is not Linux x86_64: the target is built and patched with " &
        "the Linux ELF provider's profile")
