## A confined step's attempt to reach the local name-service daemon (nscd)
## is denied and is not counted as network access, whether the host's nscd
## socket is there, missing, or replaced while the step runs. A real network
## connect from the same step is still refused and reported.
##
## Run-time enforcement of `netDenied` on Linux (SRE-M1), the decision for a
## unix destination.
##
## THE CASES. Each runs one confined step through `enterNetDeniedConfinement`,
## the entry every monitored step takes (a provider compile, an interface
## extraction, a compile edge). The step is a bash loop that starts `Lookups`
## bash processes with `SHELL` unset, each expanding `~root`: bash looks the
## user up at start-up and the expansion looks `root` up, and glibc asks nscd
## first, connecting to `/var/run/nscd/socket`. The step itself exits 0.
##
## To make the host's state a parameter of the case, the step runs in a user
## and mount namespace of this test where the directory `/var/run` resolves
## to is a fresh tmpfs. A helper process of this test, in the host's network
## namespace, plays nscd there:
##
## * `restart`: it binds `/var/run/nscd/socket` before the step starts, then,
##   once the step has started, unlinks it and binds a new one, as an nscd
##   restart does. The new socket is one no cover hides. Before the fix the
##   supervisor read it as a host socket created after the step started and
##   refused and reported every connect, so the step failed (exit code 0)
##   with `connect to unix:/var/run/nscd/socket by .../bash`.
## * `absent`: no nscd at all, the shape of a host that runs none, while the
##   helper renames files in a loop. Before the bounded EAGAIN retry, and in
##   any decision that walks the missing name, a rename racing the walk's
##   `..` step (`/var/run -> ../run`) turned the missing name into a
##   refusal, so a host with no nscd failed steps intermittently.
## * `covered`: bound before the step and never replaced.
##
## Each requires: the step exits 0, the report is `enforced` and names no
## nscd path, the step's failure reason is empty, and the helper accepted
## no connection (the lookups reached no daemon, so a hosts lookup cannot
## become a side channel).
##
## The negative control runs the `restart` step and then, in the same step,
## connects to a TCP listener of the host on 127.0.0.1 and to a pathname unix
## socket the host bound after the step started, outside the step's
## directory. Both are refused and reported, and they are the only refusals.
##
## The positive control runs the `restart` step unconfined, in the same
## namespace: the helper accepts at least `Lookups` connections, so the loop
## does reach an nscd when one is reachable and the confined cases are not
## green because nothing tried.
##
## Falsifiable, one mutant per property (each observed red):
## * the nscd attempt reported again: `restart` fails, naming the nscd path;
## * the nscd connect let through: `restart` reports the helper accepted
##   connections;
## * the name rule removed and the EAGAIN retry cut to one try (the engine
##   before that retry): `absent` fails, naming the nscd path;
## * every pathname unix socket answered unreported: the negative control
##   finds no refusal for the late unix socket.
##
## NO MOCKS: real sockets, the real supervisor and filter, real bash and
## glibc.

import std/[os, posix, strutils, tempfiles, unittest]

import repro_build_engine/net_confine
import repro_test_support/reasoned_skip

const
  Lookups = 40
    ## bash processes the step starts; each makes at least one connect.
  MarkVerb = "fixture-nss-mark"
  WaitVerb = "fixture-nss-wait"
  ConnectVerb = "fixture-nss-connect"
  NscdPath = "/var/run/nscd/socket"
    ## glibc's `_PATH_NSCDSOCKET`, the name its NSS client connects to.

type FakeMode = enum
  fmRestart, fmAbsent, fmCovered

var
  cloneNewUser {.importc: "CLONE_NEWUSER", header: "<sched.h>".}: cint
  cloneNewNs {.importc: "CLONE_NEWNS", header: "<sched.h>".}: cint
  msRec {.importc: "MS_REC", header: "<sys/mount.h>".}: culong
  msPrivate {.importc: "MS_PRIVATE", header: "<sys/mount.h>".}: culong
  prSetPdeathsig {.importc: "PR_SET_PDEATHSIG", header: "<sys/prctl.h>".}: cint

proc unshare(flags: cint): cint {.importc, header: "<sched.h>".}
proc rename(oldpath, newpath: cstring): cint {.importc, header: "<stdio.h>".}
proc mount(source, target, fstype: cstring; flags: culong; data: pointer): cint
  {.importc, header: "<sys/mount.h>".}
proc prctl(option: cint; arg2: culong): cint {.importc, varargs,
  header: "<sys/prctl.h>".}

proc sockaddrUn(path: string): Sockaddr_un =
  result.sun_family = TSa_Family(AF_UNIX)
  for i, c in path:
    if i >= result.sun_path.len - 1: break
    result.sun_path[i] = c

proc bindUnix(path: string): SocketHandle =
  ## A listening, non-blocking pathname unix socket; -1 when it cannot be
  ## bound.
  result = socket(AF_UNIX, SOCK_STREAM, 0)
  var a = sockaddrUn(path)
  discard posix.unlink(path.cstring)
  if bindSocket(result, cast[ptr SockAddr](addr a), SockLen(sizeof(a))) != 0 or
      listen(result, 128) != 0:
    discard posix.close(result)
    return SocketHandle(-1)
  discard fcntl(result, F_SETFL, fcntl(result, F_GETFL) or O_NONBLOCK)

proc bindTcpLoopback(): tuple[fd: SocketHandle, port: int] =
  ## A listening socket on 127.0.0.1 of the host's namespace, never served.
  result.fd = socket(AF_INET, SOCK_STREAM, 0)
  var a: Sockaddr_in
  a.sin_family = TSa_Family(AF_INET)
  a.sin_addr.s_addr = htonl(0x7f000001'u32)
  var len = SockLen(sizeof(a))
  if bindSocket(result.fd, cast[ptr SockAddr](addr a), len) != 0 or
      listen(result.fd, 16) != 0 or
      getsockname(result.fd, cast[ptr SockAddr](addr a), addr len) != 0:
    discard posix.close(result.fd)
    result.fd = SocketHandle(-1)
    return
  discard fcntl(result.fd, F_SETFL, fcntl(result.fd, F_GETFL) or O_NONBLOCK)
  result.port = int(ntohs(a.sin_port))

proc drainPending(fd: SocketHandle): int =
  ## Connections waiting in `fd`'s backlog (each accepted and closed).
  while true:
    let c = accept(fd, nil, nil)
    if int(c) < 0: break
    inc result
    discard posix.close(c)

proc waitFor(path: string; limitMs = 30_000) =
  var waited = 0
  while not fileExists(path) and waited < limitMs:
    sleep(5)
    waited += 5

proc connectAttempt(spec: string): int =
  ## `unix=<path>` or `tcp=<a.b.c.d:port>`: the errno of one connect, 0 when
  ## it connected.
  if spec.startsWith("unix="):
    var a = sockaddrUn(spec[5 .. ^1])
    let s = socket(AF_UNIX, SOCK_STREAM, 0)
    result = if connect(s, cast[ptr SockAddr](addr a), SockLen(sizeof(a))) == 0: 0
             else: int(errno)
    discard posix.close(s)
  else:
    let hostPort = spec[4 .. ^1]
    let colon = hostPort.rfind(':')
    var a: Sockaddr_in
    a.sin_family = TSa_Family(AF_INET)
    a.sin_port = htons(uint16(parseInt(hostPort[colon + 1 .. ^1])))
    discard inet_pton(AF_INET, hostPort[0 ..< colon].cstring, addr a.sin_addr)
    let s = socket(AF_INET, SOCK_STREAM, 0)
    result = if connect(s, cast[ptr SockAddr](addr a), SockLen(sizeof(a))) == 0: 0
             else: int(errno)
    discard posix.close(s)

when isMainModule:
  # The step's helper verbs: this test's own executable, reached by path.
  let params = commandLineParams()
  if params.len >= 2 and params[0] == MarkVerb:
    writeFile(params[1], "")
    quit 0
  if params.len >= 2 and params[0] == WaitVerb:
    waitFor(params[1])
    quit 0
  if params.len >= 2 and params[0] == ConnectVerb:
    var lines: seq[string] = @[]
    for spec in params[2 .. ^1]:
      lines.add(spec & " " & $connectAttempt(spec))
    writeFile(params[1], lines.join("\n") & "\n")
    quit 0

const StepScript = """
"$1" fixture-nss-mark "$2/started" || exit 2
"$1" fixture-nss-wait "$2/bound" || exit 2
i=0
while [ "$i" -lt "$3" ]; do
  (unset SHELL; exec "$BASH" -c 'x=~root') || exit 3
  i=$((i + 1))
done
shift 3
if [ "$#" -gt 0 ]; then
  exe=$1; shift
  "$exe" fixture-nss-connect "$@" || exit 4
fi
exit 0
"""

proc fakeNscd(mode: FakeMode; work, lateUnix: string) =
  ## The helper process: plays nscd at `/var/run/nscd/socket` in this mount
  ## namespace, from the host's network namespace. Writes how many
  ## connections it accepted to `<work>/accepted` after each one. Dies with
  ## its parent (the supervisor, or the unconfined step).
  discard prctl(prSetPdeathsig, culong(SIGKILL))
  var fd = SocketHandle(-1)
  if mode in {fmRestart, fmCovered}:
    fd = bindUnix(NscdPath)
    if int(fd) < 0: exitnow(1)
  writeFile(work / "fake-ready", "")
  waitFor(work / "started")
  if mode == fmRestart:
    # An nscd restart: the old socket goes, a new one is bound at the name.
    discard posix.close(fd)
    fd = bindUnix(NscdPath)
    if int(fd) < 0: exitnow(1)
  var late = SocketHandle(-1)
  if lateUnix.len > 0:
    late = bindUnix(lateUnix)
  writeFile(work / "bound", "")
  var accepted = 0
  writeFile(work / "accepted", "0")
  if mode == fmAbsent:
    # Renames in a loop while the step runs. A walk of /var/run/nscd/socket
    # crosses `..` where /var/run is a relative symlink, and a rename on the
    # host can make the supervisor's RESOLVE_IN_ROOT walk of it answer
    # EAGAIN: a decision that looks the missing name up is then refused
    # some of the time. The name-service decision looks nothing up.
    let churn = work / "churn"
    createDir(churn)
    writeFile(churn / "a", "")
    while true:
      discard rename(cstring(churn / "a"), cstring(churn / "b"))
      discard rename(cstring(churn / "b"), cstring(churn / "a"))
  while true:
    if int(fd) >= 0:
      let c = accept(fd, nil, nil)
      if int(c) >= 0:
        inc accepted
        discard posix.close(c)
        writeFile(work / "accepted", $accepted)
        continue
    sleep(2)

proc writeMap(name, text: string): bool =
  try:
    writeFile("/proc/self/" & name, text)
    true
  except IOError, OSError:
    false

type StepRun = object
  setupFailed: string   ## why the namespace could not be set up, or ""
  exitCode: int
  report: NetDeniedReport
  accepted: int         ## connections the fake nscd accepted

proc runStep(mode: FakeMode; confined: bool; work, runDir, bashPath: string;
             extra: openArray[string] = []; lateUnix = ""): StepRun =
  ## Forks; the child enters a user and mount namespace of its own, puts a
  ## tmpfs on `runDir`, starts the fake nscd, and runs the step (confined
  ## or not). Returns the step's exit code and what the supervisor reported.
  let reportPath = work / "report.txt"
  let setupNote = work / "setup-failed"
  for f in ["started", "bound", "accepted", "fake-ready", "report.txt",
            "setup-failed"]:
    removeFile(work / f)
  var argv = @[bashPath, "-c", StepScript, "step", getAppFilename(), work,
               $Lookups]
  if extra.len > 0:
    argv.add(getAppFilename())
    argv.add(work / "connects.txt")
    for e in extra: argv.add(e)
  let cargv = allocCStringArray(argv)
  defer: deallocCStringArray(cargv)
  let uid = getuid()
  let gid = getgid()
  let pid = fork()
  if pid == 0:
    proc fail(what: string) =
      try: writeFile(setupNote, what & ": " & $strerror(errno))
      except IOError: discard
      exitnow(120)
    if unshare(cloneNewUser or cloneNewNs) != 0: fail("unshare(user, mount)")
    if not writeMap("setgroups", "deny"): fail("setgroups")
    if not writeMap("uid_map", $uid & " " & $uid & " 1\n"): fail("uid_map")
    if not writeMap("gid_map", $gid & " " & $gid & " 1\n"): fail("gid_map")
    if mount(nil, "/", nil, msRec or msPrivate, nil) != 0: fail("make-rprivate")
    if mount("tmpfs", runDir.cstring, "tmpfs", 0, nil) != 0: fail("tmpfs on " & runDir)
    try: createDir(runDir / "nscd")
    except OSError: fail("mkdir nscd")
    let helper = fork()
    if helper == 0:
      fakeNscd(mode, work, lateUnix)
      exitnow(0)
    waitFor(work / "fake-ready")
    if confined:
      let entered = enterNetDeniedConfinement(reportPath, [])
      if entered.entry == nceNoReport: fail("no report: " & entered.note)
    discard execv(bashPath.cstring, cargv)
    exitnow(127)
  var status: cint
  while waitpid(pid, status, 0) < 0 and errno == EINTR: discard
  result.exitCode = if WIFEXITED(status): int(WEXITSTATUS(status)) else: -1
  if fileExists(setupNote):
    result.setupFailed = readFile(setupNote)
    return
  result.report = readNetDeniedReport(reportPath)
  result.accepted =
    try: parseInt(readFile(work / "accepted").strip())
    except CatchableError: -1

proc nscdRefusals(r: NetDeniedReport): seq[string] =
  for x in r.refusals:
    if "nscd" in x.destination: result.add(x.destination & " by " & x.executable)

proc describe(run: StepRun): string =
  "exit=" & $run.exitCode & " report=" & $run.report.kind & " " &
    run.report.cause & " accepted=" & $run.accepted & " reason=" &
    netDeniedFailureReason(run.report, [])

proc workRoot(runDir: string): string =
  ## A temporary directory outside `runDir`, which the step's namespace
  ## covers with a tmpfs (TMPDIR can point under /run/user).
  var base = getTempDir()
  if base.startsWith(runDir & "/") or base == runDir: base = "/tmp"
  createTempDir("samns-", "", base)

suite "the name-service socket is denied, not counted as network access":

  when defined(linux):
    let runDir =
      try: expandFilename("/var/run")
      except OSError: ""
    let bashPath =
      try:
        let found = findExe("bash")
        if found.len > 0: expandFilename(found) else: ""
      except OSError: ""
    let hostNA =
      if runDir.len == 0 or bashPath.len == 0:
        "[host N/A] no /var/run or no bash on PATH"
      elif bashPath.startsWith(runDir & "/") or
          getAppFilename().startsWith(runDir & "/"):
        "[host N/A] bash or this test lives under " & runDir &
          ", which the step's namespace covers with a tmpfs"
      else: ""

    proc confinementNA(run: StepRun): string =
      ## Why this host cannot run the case confined, or "".
      if run.setupFailed.len > 0:
        "[host N/A] no unprivileged user and mount namespace: " & run.setupFailed
      elif run.report.kind == ndrUnenforced:
        "[host N/A] the confinement is unavailable here: " & run.report.cause
      else: ""

    template checkLookupsAnsweredQuietly(run: StepRun) =
      # Enforcement ran from start to end (anti-vacuity) ...
      require run.report.kind == ndrEnforced
      # ... the step's own exit decides, nothing was reported for nscd, and
      # no lookup reached the daemon.
      check run.exitCode == 0
      check nscdRefusals(run.report).len == 0
      check netDeniedFailureReason(run.report, []) == ""
      check run.accepted == 0

    test "test_sam_netdenied_name_service_positive_control_lookups_reach_nscd_unconfined":
      if hostNA.len > 0:
        skip(hostNA)
      else:
        let work = workRoot(runDir)
        defer: removeDir(work)
        let run = runStep(fmRestart, confined = false, work, runDir, bashPath)
        checkpoint describe(run)
        if run.setupFailed.len > 0:
          skip(confinementNA(run))
        else:
          check run.exitCode == 0
          # Every bash process asked the (restarted) nscd at least once.
          check run.accepted >= Lookups

    template quietCase(mode: FakeMode) =
      if hostNA.len > 0:
        skip(hostNA)
      else:
        let work = workRoot(runDir)
        defer: removeDir(work)
        let run = runStep(mode, confined = true, work, runDir, bashPath)
        checkpoint describe(run)
        let na = confinementNA(run)
        if na.len > 0:
          skip(na)
        else:
          checkLookupsAnsweredQuietly(run)

    test "test_sam_netdenied_name_service_socket_replaced_during_the_step_is_not_reported":
      quietCase(fmRestart)

    test "test_sam_netdenied_name_service_socket_absent_is_not_reported":
      quietCase(fmAbsent)

    test "test_sam_netdenied_name_service_socket_covered_is_not_reported":
      quietCase(fmCovered)

    test "test_sam_netdenied_name_service_negative_control_real_connects_still_refused":
      if hostNA.len > 0:
        skip(hostNA)
      else:
        let work = workRoot(runDir)
        defer: removeDir(work)
        # Outside the step's directory (the step runs in this test's cwd and
        # writes to `work`).
        let lateDir = createTempDir("samnl-", "", parentDir(work))
        defer: removeDir(lateDir)
        let lateUnix = lateDir / "late.sock"
        let tcp = bindTcpLoopback()
        require int(tcp.fd) >= 0
        defer: discard posix.close(tcp.fd)
        let tcpDest = "127.0.0.1:" & $tcp.port
        let run = runStep(fmRestart, confined = true, work, runDir, bashPath,
          extra = ["tcp=" & tcpDest, "unix=" & lateUnix], lateUnix = lateUnix)
        checkpoint describe(run)
        let na = confinementNA(run)
        if na.len > 0:
          skip(na)
        else:
          require run.report.kind == ndrEnforced
          checkpoint readFile(work / "connects.txt")
          check run.exitCode == 0
          check run.accepted == 0
          check drainPending(tcp.fd) == 0
          var dests: seq[string] = @[]
          for r in run.report.refusals:
            dests.add(r.destination)
          # The real connects, and nothing else, are refused and reported ...
          check dests == @[tcpDest, "unix:" & lateUnix]
          # ... so the step fails, for them.
          let reason = netDeniedFailureReason(run.report, [])
          check ("unix:" & lateUnix) in reason
          check tcpDest in reason
          check "nscd" notin reason
