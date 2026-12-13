## A covered host socket reached through a path whose resolution walks ".."
## is answered quietly every time, never refused and reported, however busy
## the host is.
##
## Sandbox-And-Monitoring.md, "Run-time enforcement of `netDenied` on Linux
## (SRE-M1)".
##
## THE CASE. A pathname unix socket this test binds BEFORE the build, so the
## cover makes it a non-socket in the action's view. The action reaches it as
## `<work>/sub/up/early.sock`, where `sub/up` is a symlink to `../real`. That is
## the shape of NixOS's `/var/run -> ../run`, through which glibc reaches
## nscd's socket. The action connects 20,000 times while a thread of this test
## renames files in a loop. Every attempt must get ECONNREFUSED and none may be
## reported, so the action succeeds and its reason names no `unix:`
## destination.
##
## Why it failed: the supervisor resolves a unix destination with
## `openat2(RESOLVE_IN_ROOT)`, which answers EAGAIN when a rename or mount
## anywhere on the host races a ".." step. That EAGAIN fell through to a
## reported refusal. Measured 2026-12-12 on high-mem-server: 1,457 EAGAIN in
## 2,000,000 resolutions of `var/run/nscd/socket`, and 0 in 2,000,000 of
## `run/nscd/socket`. On nixos-ci-bare-001 it intermittently failed
## t_e2e_repro_build_named_target with "connect to unix:/var/run/nscd/socket",
## and the report showed the cover had run (hidden=335, cover-failed=0).
##
## Falsifiable: with `decide_unix` not retrying openat2 on EAGAIN, the action
## fails, naming `unix:<work>/sub/up/early.sock` (observed 2026-12-12).
##
## NO MOCKS: the probe is this test's own executable; real sockets; the real
## engine and monitor.

import std/[atomics, os, posix, strutils, tempfiles, unittest]

import repro_build_engine
import repro_core
import repro_test_support
import repro_test_support/reasoned_skip

import ./rqe_cg5_plan_fixture
import ./sam_net_fixture

var churnStop: Atomic[bool]

type OpenHow = object
  flags, mode, resolve: uint64

proc rawSyscall(number: clong): clong {.importc: "syscall", varargs,
  header: "<unistd.h>".}

const
  SysOpenat2 = 437           ## the same number on x86_64 and aarch64
  ResolveInRoot = 0x10'u64

var
  oDirectory {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint
  oPath {.importc: "O_PATH", header: "<fcntl.h>".}: cint

proc eagainCount(root, rel: string; tries: int): int =
  ## How many of `tries` RESOLVE_IN_ROOT walks of `rel` under `root` answer
  ## EAGAIN: the race the supervisor's walk loses, measured directly.
  let dirfd = posix.open(root.cstring, O_RDONLY or oDirectory or O_CLOEXEC)
  if dirfd < 0: return 0
  var how = OpenHow(flags: uint64(O_CLOEXEC) or uint64(oPath),
                    resolve: ResolveInRoot)
  for i in 0 ..< tries:
    let fd = rawSyscall(SysOpenat2, dirfd, rel.cstring, addr how, sizeof(how))
    if fd >= 0: discard posix.close(cint(fd))
    elif errno == EAGAIN: inc result
  discard posix.close(dirfd)

proc churn(dir: string) {.thread.} =
  ## Renames in a loop until told to stop: each rename can make a concurrent
  ## RESOLVE_IN_ROOT walk over ".." answer EAGAIN.
  createDir(dir)
  let a = dir / "a"
  let b = dir / "b"
  writeFile(a, "")
  while not churnStop.load:
    try:
      moveFile(a, b)
      moveFile(b, a)
    except OSError:
      discard

when isMainModule:
  let params = commandLineParams()
  if params.len > 0 and params[0] == NetProbeVerb:
    netProbeMain(params[1 .. ^1])
    quit 0

suite "a covered socket through a dot-dot path is never refused":

  when defined(linux):
    test "test_sam_netdenied_covered_socket_through_dotdot_is_never_refused":
      let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
      # Short: a unix socket path must fit sun_path (108 bytes).
      let work = createTempDir("samdd-", "")
      defer: removeDir(work)
      createDir(work / "real")
      createDir(work / "sub")
      createSymlink(".." / "real", work / "sub" / "up")
      let early = work / "real" / "early.sock"
      let earlyFd = bindPassiveUnix(early)
      require int(earlyFd) >= 0
      let viaDotDot = work / "sub" / "up" / "early.sock"
      let probe = getAppFilename()

      # Positive control, outside the engine: the path reaches the socket.
      block control:
        let outFile = work / "control.txt"
        let ctl = runClosed([probe, NetProbeVerb, outFile, "unix=" & viaDotDot],
          work, [])
        checkpoint ctl.output
        check probeResults(outFile) == @[("unix", 0)]
        check drainPending(earlyFd) == 1

      let tools = prepareMonitorTools(repoRoot, work / "monitor", "samdd")
      putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
      let outFile = work / "probe.txt"
      let act = action("probe",
        @[probe, NetProbeVerb, outFile, "unixrepeat=20000:" & viaDotDot],
        cwd = work, outputs = [outFile], commandStatsId = "sam-net-dotdot",
        governingLockIdentity = lockIdentityOutsideSolvedGraph())
      churnStop.store(false)
      var churner: Thread[string]
      createThread(churner, churn, work / "churn")
      var run: BuildRunResult
      var ran = false
      try:
        # The stress control: the race this case is about must happen on
        # this host. Where it never does (too few CPUs for the churn and the
        # walk to overlap), the case would pass with or without the retry, so
        # it says so and skips rather than passing vacuously.
        let seen = eagainCount("/", viaDotDot[1 .. ^1], 200_000)
        checkpoint("EAGAIN in 200,000 direct walks: " & $seen)
        if seen == 0:
          skip("[host N/A] no EAGAIN in 200,000 RESOLVE_IN_ROOT walks under " &
            "rename churn; this host cannot make the race this case is about")
        else:
          run = runBuild(graph(@[act]), BuildEngineConfig(
            cacheRoot: work / "cache", runQuotaCliPath: tools.monitorCliPath,
            monitorCliPath: tools.monitorCliPath,
            monitorCliArgs: tools.monitorCliArgs, maxParallelism: 1'u32,
            stdoutLimit: 1024 * 1024, stderrLimit: 1024 * 1024,
            bypassRunQuota: true))
          ran = true
      finally:
        churnStop.store(true)
        joinThread(churner)
      if ran:
        require run.results.len == 1
        let r = run.results[0]
        checkpoint $r.status & " " & r.reason
        # Every one of the 20,000 attempts answered ECONNREFUSED and reached
        # nothing (a reported refusal answers ECONNREFUSED too, so these do not
        # tell the two apart) ...
        check probeResults(outFile) == @[("unixrepeat", 0)]
        check drainPending(earlyFd) == 0
        # ... and none was reported, which is what does: the action succeeded.
        check r.status == asSucceeded
        check "unix:" notin r.reason
