## A canonical work key whose engine died stays held while the action that
## engine left running still writes the key's work tree.
##
## The key's lock is a `flock` that no process of the action
## holds, so an engine killed with SIGKILL frees it while its action keeps
## running in a process group of its own. A second build of the same key used
## to take the lock at once, empty the tree under the orphan and run its own
## action there, so the two builds' writers interleaved in one tree.
##
## Each case runs the real `runBuild` in real child processes (this binary,
## re-executed in the `build` role), with a canonical work key under a private
## `REPRO_EXEC_ROOT`. Build A's action writes `a-first` into the tree, signals
## readiness and waits for a go file; then it writes `a-second` and delivers
## the whole tree to its declared output. The parent kills build A's engine
## process only (as `timeout` or the OOM killer would), starts build B of the
## same key, whose action writes `b-first` and `b-second` and delivers the tree,
## and requires:
##
## * while A's orphaned action lives, B does not run its action, and A's tree
##   is not emptied under it;
## * B traces the wait, naming the running process tree;
## * once the orphan exits, B empties the tree and runs, and B delivers B's
##   files alone: A's second marker, written after B started, is not in it.
##
## A second suite checks the record on every launch configuration a build
## can choose: the record must name the process group the action's own
## processes run in, never the engine's. Under a reachable RunQuota daemon
## and the engine's default configuration (which would take the RunQuota
## helper route, where the helper starts the action in a group the engine
## never learns), the action runs inline instead. With io-mon hosting
## `where-supported` (where the engine would host the monitor and leave the
## action in its own group), it keeps the wrapper. With hosting `required`
## it is refused rather than run unrecorded.
##
## The CONTROL sends SIGTERM instead. The engine catches it and cancels, which
## stops the action's whole process group, so nothing is orphaned and B runs
## at once without waiting. The orphan case's vacuity guard checks that A's
## action really survived the SIGKILL.
##
## MOCK POLICY -- NO MOCKS ARE USED IN THIS FILE. The scheduler, the RunQuota
## launch paths and the host's RunQuota daemon, the io monitor, the canonical
## work root, `/bin/sh`, the signals and the process table are all real. The
## inline-route case is skipped, with the reason, when no RunQuota daemon is
## reachable. POSIX only: on Windows the engine's launches
## put the tree in a kill-on-close Job Object, and there are no such signals.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[algorithm, os, osproc, strutils, tempfiles, times, unittest]

when defined(posix):
  import std/posix

  import std/options

  import repro_build_engine
  import repro_core
  import repro_core/canonical_work_dir
  import repro_runquota
  from repro_test_support import prepareMonitorTools,
    useGraphBuiltMonitorShim
  import repro_test_support/reasoned_skip

  const
    RoleFlag = "--canonical-orphan-role="
    RootFlag = "--root="
    TagFlag = "--tag="
    KeyFlag = "--key="
    WaitForReadySec = 120.0
      ## The child compiles nothing; it only has to start one action. Wide,
      ## so a loaded shared host does not turn slowness into a failure.
    WaitForExitSec = 120.0
    HeldWindowMs = 3000
      ## How long B must keep from running while the orphan lives. Without
      ## the fix B runs within milliseconds of starting.

  proc execRoot(root: string): string = root / "exec-root"
  proc checkout(root, tag: string): string = root / ("checkout-" & tag)

  proc actionScript(root, tag: string): string =
    ## Writes `<tag>-first` into the canonical tree, says it is ready, waits
    ## for `<tag>-go`, writes `<tag>-second`, then delivers the whole tree.
    let w = "\"$" & CanonicalWorkDirEnv & "\""
    let dest = quoteShell(checkout(root, tag) / "out" / "tree")
    "set -e\n" &
    ": \"${" & CanonicalWorkDirEnv & ":?no canonical tree}\"\n" &
    "echo " & tag & " > " & w & "/" & tag & "-first\n" &
    "echo $$ > " & quoteShell(root / (tag & "-action.pid")) & ".tmp\n" &
    "mv " & quoteShell(root / (tag & "-action.pid")) & ".tmp " &
      quoteShell(root / (tag & "-action.pid")) & "\n" &
    "while [ ! -e " & quoteShell(root / (tag & "-go")) & " ]; do " &
      "sleep 0.05; done\n" &
    "echo " & tag & " > " & w & "/" & tag & "-second\n" &
    "rm -rf " & dest & "; mkdir -p " & dest & "; cp -R " & w & "/. " &
      dest & "/\n"

  proc runBuildRole(root, tag, key: string) =
    ## The child: one keyed action through the real scheduler. Writes its
    ## result and trace to `<root>/<tag>-result` when the build returns.
    for sig in [SIGTERM, SIGHUP]:
      discard signal(sig, SIG_DFL)
    putEnv(ExecRootOverrideEnv, execRoot(root))
    let work = checkout(root, tag)
    createDir(work / "out")
    var config = defaultBuildEngineConfig(root / ("cache-" & tag))
    config.bypassRunQuota = true
    config.maxParallelism = 1'u32
    var a = action("keyed/" & tag,
      ["/bin/sh", "-c", actionScript(root, tag)],
      cwd = work,
      outputs = ["out/tree"],
      # A depfile selects the legacy gathering policy, so the action needs
      # no live io monitor (as in `t_an_interrupted_build_stops_its_running_actions`).
      depfile = "out/keyed.dep",
      cacheable = false,
      governingLockIdentity = lockIdentityOutsideSolvedGraph())
    a.canonicalWorkKey = key
    var text = ""
    try:
      let r = runBuild(graph([a]), config)
      text.add("status\t" & (if r.results.len == 1: $r.results[0].status
        else: "no result") & "\n")
      if r.results.len == 1:
        text.add("stderr\t" & r.results[0].stderr.replace("\n", " ") & "\n")
      for event in r.trace:
        text.add("trace\t" & event.event & "\t" &
          event.detail.replace("\n", " ") & "\n")
    except CatchableError as err:
      text.add("raised\t" & err.msg.replace("\n", " ") & "\n")
    writeFile(root / (tag & "-result.tmp"), text)
    moveFile(root / (tag & "-result.tmp"), root / (tag & "-result"))
    quit(0)

  proc isAlive(pid: Pid): bool =
    ## Running: not gone, and not a zombie waiting for its parent.
    if kill(pid, 0) != 0:
      return false
    let stat = "/proc/" & $pid & "/stat"
    if fileExists(stat):
      let text = try: readFile(stat) except IOError: ""
      let close = text.rfind(')')
      if close >= 0 and close + 2 < text.len and text[close + 2] == 'Z':
        return false
    true

  proc waitUntil(deadlineSec: float; cond: proc (): bool): bool =
    let deadline = epochTime() + deadlineSec
    while epochTime() < deadline:
      if cond():
        return true
      sleep(50)
    cond()

  proc startBuild(root, tag, key: string): Process =
    startProcess(getAppFilename(),
      args = [RoleFlag & "build", RootFlag & root, TagFlag & tag,
        KeyFlag & key],
      options = {poParentStreams})

  proc reap(p: Process; deadlineSec = WaitForExitSec): bool =
    ## Waits for the build process to exit; false when it did not.
    let pid = Pid(processID(p))
    let deadline = epochTime() + deadlineSec
    while epochTime() < deadline:
      var status: cint
      if waitpid(pid, status, WNOHANG) == pid:
        return true
      sleep(50)
    false

  type BuildReport = object
    status: string
    stderr: string
    trace: seq[(string, string)]

  proc readReport(root, tag: string): BuildReport =
    let path = root / (tag & "-result")
    if not fileExists(path):
      return BuildReport(status: "no report")
    for line in readFile(path).splitLines():
      let parts = line.split('\t')
      if parts.len >= 2 and parts[0] == "status":
        result.status = parts[1]
      elif parts.len >= 2 and parts[0] == "stderr":
        result.stderr = parts[1 .. ^1].join("\t")
      elif parts.len >= 2 and parts[0] == "raised":
        result.status = "raised: " & parts[1]
      elif parts.len >= 3 and parts[0] == "trace":
        result.trace.add((parts[1], parts[2 .. ^1].join("\t")))

  proc waitedOnTree(r: BuildReport): string =
    ## The detail of the trace's wait on the key's running tree, or "".
    for (event, detail) in r.trace:
      if event == "waiting" and "canonical work tree" in detail:
        return detail
    ""

  proc delivered(root, tag: string): seq[string] =
    let dir = checkout(root, tag) / "out" / "tree"
    if dirExists(dir):
      for kind, path in walkDir(dir):
        result.add(extractFilename(path))
    result.sort()

  type Stage = object
    root, key: string
    a: Process
    orphan: Pid

  proc startOrphanCandidate(name: string): Stage =
    ## Starts build A and waits until its action is running in the tree.
    result.root = createTempDir("repro-canonical-orphan-", "")
    result.key = name & "-" & $getCurrentProcessId()
    let root = result.root
    result.a = startBuild(root, "a", result.key)
    let ready = waitUntil(WaitForReadySec, proc (): bool =
      fileExists(root / "a-action.pid"))
    doAssert ready, "build A never started its action (root " & root & ")"
    result.orphan = Pid(parseInt(readFile(root / "a-action.pid").strip()))

  proc cleanup(s: Stage) =
    writeFile(s.root / "a-go", "")
    writeFile(s.root / "b-go", "")
    if s.orphan > 0 and isAlive(s.orphan):
      discard kill(Pid(-s.orphan), SIGKILL)
      discard kill(s.orphan, SIGKILL)
    removeDir(s.root)

  proc probeScript(work: string): string =
    ## Writes the action shell's own process group and pid and a copy of the
    ## key's process-tree record to `<work>/out/probe`. The engine writes the
    ## record just after the launch returns, which can be after the shell
    ## starts, so the shell waits for it (up to a minute) before copying it.
    let probe = quoteShell(work / "out" / "probe")
    "set -e\n" &
    ": \"${" & CanonicalWorkDirEnv & ":?no canonical tree}\"\n" &
    "rm -rf " & probe & "; mkdir -p " & probe & "\n" &
    "if [ -r /proc/$$/stat ]; then pg=$(cut -d' ' -f5 /proc/$$/stat); " &
      "else pg=$(ps -o pgid= -p $$ | tr -d ' '); fi\n" &
    "echo \"$pg\" > " & probe & "/pgid\n" &
    "echo $$ > " & probe & "/pid\n" &
    "rec=\"$" & CanonicalWorkDirEnv & "/../" & CanonicalWorkTreeRecordName &
      "\"\n" &
    "n=0; while [ ! -e \"$rec\" ] && [ $n -lt 1200 ]; do " &
      "sleep 0.05; n=$((n+1)); done\n" &
    "cp \"$rec\" " & probe & "/record\n"

  type Probe = object
    result: ActionResult
    actionGroup: int
    actionPid: int
      ## The action shell's own pid.
    record: Option[CanonicalWorkTreeIdentity]
    recordLeft: bool
      ## Whether the key still had a record after the build returned.

  proc runProbe(name: string; config: BuildEngineConfig;
                monitored: bool): Probe =
    ## Builds one keyed probe action in this process and reads back what it
    ## saw. `monitored` leaves the action to the io monitor (no depfile).
    let root = createTempDir("repro-canonical-route-" & name & "-", "")
    defer: removeDir(root)
    let saved = getEnv(ExecRootOverrideEnv)
    putEnv(ExecRootOverrideEnv, execRoot(root))
    defer:
      if saved.len > 0: putEnv(ExecRootOverrideEnv, saved)
      else: delEnv(ExecRootOverrideEnv)
    let work = root / "checkout"
    createDir(work / "out")
    var a =
      if monitored:
        action("keyed/" & name, ["/bin/sh", "-c", probeScript(work)],
          cwd = work, outputs = ["out/probe"], cacheable = false,
          governingLockIdentity = lockIdentityOutsideSolvedGraph())
      else:
        action("keyed/" & name, ["/bin/sh", "-c", probeScript(work)],
          cwd = work, outputs = ["out/probe"], depfile = "out/probe.dep",
          cacheable = false,
          governingLockIdentity = lockIdentityOutsideSolvedGraph())
    a.canonicalWorkKey = "t-route-" & name & "-" & $getCurrentProcessId()
    var c = config
    c.cacheRoot = root / "cache"
    c.maxParallelism = 1'u32
    let r = runBuild(graph([a]), c)
    doAssert r.results.len == 1
    result.result = r.results[0]
    let probe = work / "out" / "probe"
    if fileExists(probe / "pgid"):
      result.actionGroup = parseInt(readFile(probe / "pgid").strip())
    if fileExists(probe / "pid"):
      result.actionPid = parseInt(readFile(probe / "pid").strip())
    if fileExists(probe / "record"):
      result.record = decodeCanonicalWorkTree(readFile(probe / "record"))
    result.recordLeft = fileExists(execRoot(root) / a.canonicalWorkKey /
      CanonicalWorkTreeRecordName)

  proc checkRecordsOwnGroup(p: Probe) =
    checkpoint(p.result.stderr)
    check p.result.status == asSucceeded
    check p.record.isSome
    if p.record.isNone:
      return
    checkpoint("action group " & $p.actionGroup & ", record " &
      describeCanonicalWorkTree(p.record.get()) & ", engine group " &
      $int(getpgrp()))
    # Vacuity guard: the action really ran outside the engine's group, so
    # a record of the engine's group is distinguishable from a right one.
    check p.actionGroup > 0
    check p.actionGroup != int(getpgrp())
    check p.record.get().processGroup == p.actionGroup
    # The action's group ended with it, so the release removed the record.
    check not p.recordLeft

  proc hostedConfig(mode: MonitorHostingMode): BuildEngineConfig =
    ## The bypass launch path with a monitor driver wired: the combination
    ## the engine can host io-mon on.
    let tools = prepareMonitorTools(getCurrentDir(),
      getCurrentDir() / "build" / "test-canonical-route", "canonical-route")
    # Pins the graph-built monitor shim in the environment when none is set,
    # so the hosted and wrapped runs use the shim the test edge declares.
    useGraphBuiltMonitorShim(getCurrentDir())
    result = defaultBuildEngineConfig("unused")
    result.runQuotaCliPath = tools.monitorCliPath
    result.monitorCliPath = tools.monitorCliPath
    result.monitorCliArgs = tools.monitorCliArgs
    result.bypassRunQuota = true
    result.monitorHosting = mode

  let role = block:
    var r = ""
    for i in 1 .. paramCount():
      if paramStr(i).startsWith(RoleFlag):
        r = paramStr(i)[RoleFlag.len .. ^1]
    r

  if role == "build":
    var root, tag, key = ""
    for i in 1 .. paramCount():
      let a = paramStr(i)
      if a.startsWith(RootFlag): root = a[RootFlag.len .. ^1]
      elif a.startsWith(TagFlag): tag = a[TagFlag.len .. ^1]
      elif a.startsWith(KeyFlag): key = a[KeyFlag.len .. ^1]
    runBuildRole(root, tag, key)

  suite "a canonical work key whose engine died waits for its orphan":

    test "SIGKILL: the next build waits for the orphan, then runs alone":
      var s = startOrphanCandidate("t-orphan")
      defer: cleanup(s)
      let root = s.root
      let tree = execRoot(root) / s.key / "work"
      # Kill build A's engine process only; its action runs in a process
      # group of its own and survives.
      check kill(Pid(processID(s.a)), SIGKILL) == 0
      check reap(s.a)
      # Vacuity guard: the orphan really is running and writing the tree.
      require isAlive(s.orphan)
      check fileExists(tree / "a-first")
      # Build B needs no go signal: if it may run, it runs at once.
      writeFile(root / "b-go", "")
      let b = startBuild(root, "b", s.key)
      sleep(HeldWindowMs)
      checkpoint("b's action pid file present: " &
        $fileExists(root / "b-action.pid"))
      check not fileExists(root / "b-action.pid")   # B has not run
      check not fileExists(root / "b-result")       # nor finished
      check fileExists(tree / "a-first")            # nor emptied the tree
      check isAlive(s.orphan)
      # The orphan finishes: it writes its second marker and exits.
      writeFile(root / "a-go", "")
      let orphan = s.orphan
      check waitUntil(WaitForExitSec, proc (): bool = not isAlive(orphan))
      check reap(b)
      let report = readReport(root, "b")
      checkpoint("B: " & report.status & " " & report.stderr)
      check report.status == $asSucceeded
      let waited = report.waitedOnTree()
      checkpoint("B waited: " & waited)
      check "still running" in waited
      check ("process group " & $s.orphan) in waited
      # B's outputs are B's alone: A's second marker is not in them.
      check delivered(root, "b") == @["b-first", "b-second"]
      # A delivered what it wrote, so the orphan really did write after B
      # had started.
      check delivered(root, "a") == @["a-first", "a-second"]
      # B saw its action end and released the key: no record is left.
      check not fileExists(execRoot(root) / s.key / CanonicalWorkTreeRecordName)

    test "control: SIGTERM cancels the tree, and the next build runs at once":
      var s = startOrphanCandidate("t-cancel")
      defer: cleanup(s)
      let root = s.root
      check kill(Pid(processID(s.a)), SIGTERM) == 0
      check reap(s.a)
      let orphan = s.orphan
      check waitUntil(30.0, proc (): bool = not isAlive(orphan))
      writeFile(root / "b-go", "")
      let b = startBuild(root, "b", s.key)
      check reap(b)
      let report = readReport(root, "b")
      checkpoint("B: " & report.status & " " & report.stderr)
      check report.status == $asSucceeded
      check report.waitedOnTree() == ""
      check delivered(root, "b") == @["b-first", "b-second"]
      check not fileExists(execRoot(root) / s.key / CanonicalWorkTreeRecordName)

  suite "a canonical-key action's record names its own process group":

    test "under RunQuota it runs inline, never through the helper":
      let probe = probeRunQuotaEndpoint()
      if probe.kind != refNone:
        skip("no RunQuota daemon is reachable (" & $probe.kind & ": " &
          probe.detail & "), so no leased launch route can be taken")
      else:
        # The engine's default configuration: neither inline RunQuota nor
        # the bypass, which is the RunQuota helper route for any other
        # action.
        # The helper is wired, so the helper route is really available to
        # the engine and the action would run there if it were allowed to.
        var config = defaultBuildEngineConfig("unused")
        config.runQuotaCliPath = prepareMonitorTools(getCurrentDir(),
          getCurrentDir() / "build" / "test-canonical-route",
          "canonical-route").monitorCliPath
        let p = runProbe("leased", config, monitored = false)
        checkpoint("backend " & p.result.runQuotaBackend & ", lease " &
          $p.result.leaseId)
        checkRecordsOwnGroup(p)
        # Leased, so not the bypass; and the engine started the action shell
        # itself (it is the recorded root, leading its own group), which the
        # helper route never does: there the root is the helper process.
        check p.result.leaseId != 0'u64
        if p.record.isSome:
          check p.record.get().rootPid == p.actionPid
        check p.actionGroup == p.actionPid

    test "with io-mon hosting where-supported, the wrapper is kept":
      let p = runProbe("hosted", hostedConfig(mhmWhereSupported),
        monitored = true)
      check p.result.runQuotaBackend == "runquota-bypass"
      checkRecordsOwnGroup(p)

    test "with io-mon hosting required, the action is refused":
      let p = runProbe("required", hostedConfig(mhmRequired),
        monitored = true)
      checkpoint(p.result.stderr)
      check p.result.status == asFailed
      check "refusing to host the io monitor" in p.result.stderr
      check "canonical work key" in p.result.stderr
      check p.actionGroup == 0       # the action never ran
      check p.record.isNone
      check not p.recordLeft

else:
  import repro_test_support/reasoned_skip
  suite "a canonical work key whose engine died waits for its orphan":
    test "POSIX only":
      skip("POSIX signals and process groups only; on Windows the engine's " &
        "launches end the tree with a kill-on-close Job Object")
