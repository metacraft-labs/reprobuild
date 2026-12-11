## `repro` says WHY the RunQuota endpoint refused it, naming the group and the
## remedy, on every path that reaches the endpoint; and the per-user daemon
## declines a build its own credentials cannot lease, so the caller builds.
##
## THE DEFECT. A session started before its user joined the `runquota`
## group does not carry the group, and the host endpoint (`/run/runquota`,
## 0750, socket 0660, both of that group) refuses it with `EACCES`. The build engine's bypass
## warning already classified that, but `repro`'s auto-start -- run by
## `repro lock refresh`, the pre-push gate and every build -- re-raised the
## OS error as it came:
##
##   repro lock refresh: failed to read inputs: could not read the solve of
##   ...: Permission denied
##   Additional info: /run/runquota/runquotad.sock
##
## naming neither the group, the socket's mode nor the new-login remedy. And
## a build routed to the per-user daemon failed with
## `daemon-hosted build failed: Permission denied` even when the CALLER
## carried the group, because the daemon's actions run with the daemon's
## supplementary groups, fixed when its service manager logged in.
##
## WHAT IS ASSERTED, through the real `build/bin/repro`:
##
## 1. `repro lock refresh` with an endpoint whose directory this process may
##    not search because it lacks the directory's group (a REAL group-only
##    directory of this host that this user is not in, found at run time;
##    `/run/keys`, `/var/lib/docker`, ... -- the issue's exact condition):
##    the refusal is classified (`EACCES (Permission denied)`), names that
##    group, the directory and its mode; the bare "Additional info:" form is
##    gone. A user the group database lists in the group (`id -nG`) is
##    offered a new login and `sg <group>`; any other user is told an
##    administrator must add it, and offered neither, since neither works
##    for a non-member. The member branch, which needs a session older than
##    the membership, is also checked on the hint formatter, beside the
##    real cases.
## 2. `repro lock refresh` with a socket that refuses `connect(2)` (mode 0):
##    the refusal is classified and carries the new-login hint.
## 3. A per-user daemon whose own `connect(2)` is refused, with
##    `--daemon=require`: the request is DECLINED (`daemon-hosted build
##    declined`, the classified reason, `runquota-endpoint`) instead of
##    failing with the bare error, and the daemon log records
##    `runquotaEndpoint=Refused`.
## 4. The same with `--daemon=auto`: the client falls back to its own
##    process (the daemon log records the decline; there is no
##    `daemon-hosted build failed`), whose own engine reports the classified
##    refusal and hint.
## 5. The same daemon hosts a `--daemon=require` build whose arguments
##    bypass RunQuota (`--no-runquota`, and `--dry-run`, which implies it):
##    such a build never connects, so it is not declined and succeeds.
##    Nor is a command line `repro build` rejects (`--bogus`, `--dry-urn`),
##    sent through the thin client, which routes it unparsed: the worker's
##    parse refuses it before anything could connect, so the daemon hosts
##    it and the refusal is the worker's usage error (exit 2, the parser's
##    text after the thin client's "\r"), with no decline in the log.
## 6. The decline's remedies are the DAEMON's (case 3's message, and the
##    formatter for the group readings a test cannot produce): the daemon
##    inherited its groups from the service manager that started it, which a
##    new login does not restart while the user lingers, so it offers
##    neither a new login nor `sg`, and names restarting that manager
##    (`systemctl restart user@<uid>.service` on Linux), `repro daemon stop`
##    for a daemon no manager started (this test's), and `--daemon=off`.
##    Measured 2026-12-05 on a fleet host: the caller carried `runquota`,
##    the daemon under a `systemd --user` older than the grant did not, and
##    the decline told the operator to start a new login session.
##
## THE REFUSING ENDPOINTS ARE REAL. Case 1 uses a directory of the host whose
## mode grants search to its group only, owned by another user, with a group
## this process does not carry: `stat(2)` of a path inside it fails with
## `EACCES`, exactly as `/run/runquota/runquotad.sock` does for a process
## without `runquota`. A non-root test cannot create such a directory (it
## would own it, and the owner class applies), so the case is skipped with
## that reason on a host that has none; the other cases do not depend on it.
## Cases 2-5 bind a real Unix socket and `chmod 0` it, so `connect(2)` fails
## with a real `EACCES` while the listener is alive, under the host endpoint
## policy with `RUNQUOTA_ENDPOINT_OWNER_UID` / `RUNQUOTA_ENDPOINT_GROUP`
## naming this test's uid and gid (the arrangement of
## `t_refused_runquota_endpoint_warns_or_refuses`).
##
## NO MOCKS: the real CLI, a real daemon, real sockets and directories.
##
## The six assertions above are three test cases (3-6 share one daemon),
## beside the formatter cases for the member branch of 1 and the group
## readings of 6.
##
## FALSIFYING MUTATIONS, measured 2026-12-04 on Linux (nixos-ci-bare-004),
## each with the apps rebuilt by `just build`:
##
## * unfixed tree (`ac03de720`): all three cases fail. Case 1 prints
##   `... could not read the solve of ...: Permission denied` and
##   `Additional info: <dir>/runquotad.sock`; case 2 prints `RunQuota
##   endpoint <path> (from RUNQUOTA_SOCKET) exists but cannot be used:
##   Permission denied; refusing per-user auto-start` with no hint; the
##   daemon case prints `daemon-hosted build failed: RunQuota endpoint ...
##   Permission denied ...` under both `--daemon=require` and `auto`, and the
##   daemon log has no `runquotaEndpoint=Refused`.
## * `ac03de720` plus this change, with `daemonRunQuotaEndpointDecline`
##   returning "" AND `runQuotaFailureHint` never naming the group (one
##   build; the two touch disjoint cases, case 2 passing shows neither leaks
##   into the other): case 1 fails (no "does not carry the group `<g>`", no
##   `sg <g>`), the daemon case fails (`daemon-hosted build failed`, no
##   decline, no `runquotaEndpoint=Refused`), case 2 passes.
## * The apps built from `d28c545ae`, whose daemon probed regardless of the
##   request's arguments: the daemon case fails on `--daemon=require
##   --no-runquota` (`daemon-hosted build declined`, one more
##   `runquotaEndpoint=Refused`). Its `--dry-run` request was already hosted,
##   because the engine exports `REPROBUILD_NO_RUNQUOTA=1` for a dry run
##   before it routes; the argument check covers a client that does not.
## * Measured 2026-12-05 on Linux (nixos-ci-bare-001), the apps built from
##   `d403543f4` (agents `867124128` plus a merge), whose decline reused the
##   caller's hint: the daemon case fails on 6 (`start a new login session`
##   offered, no `--daemon=off`, no `systemctl restart user@<uid>.service`);
##   cases 1, 2 and the caller's formatter case pass.
## * `runQuotaMissingGroupHint` ignoring `userIsMember` (always the member
##   wording; the formatter case compiles the library itself, so no app
##   rebuild): the formatter case fails (no "is not a member of it", `sg `
##   offered to a non-member); the other cases pass.

when defined(linux) or defined(macosx):
  import std/[os, osproc, posix, strtabs, strutils, tempfiles, times,
    unittest]

  import repro_daemon_core
  import repro_runquota
  import repro_test_support
  import repro_test_support/reasoned_skip

  const
    CommandTimeoutMs = 300_000
    BareAdditionalInfo = "Additional info:"
    NewLoginHint = "start a new login session"
    NotAMemberHint = "is not a member of it"
    DaemonOffRemedy = "--daemon=off"
    DaemonStopRemedy = "`repro daemon stop`"
    SgRemedy = "under `sg "

  let repoRoot = getCurrentDir()

  proc publicReproBin(): string =
    repoRoot / "build" / "bin" / addFileExt("repro", ExeExt)

  proc carriesGid(gid: Gid): bool =
    if getegid() == gid: return true
    let count = getgroups(0, nil)
    if count <= 0: return false
    var groups = newSeq[Gid](int(count))
    let got = getgroups(count, cast[ptr array[0..255, Gid]](addr groups[0]))
    for i in 0 ..< max(int(got), 0):
      if groups[i] == gid: return true

  proc groupOnlyDirectoryNotMine(): tuple[path, group: string] =
    ## A directory of this host that only its group may search, owned by
    ## another user, whose group this process does not carry; ("", "") when
    ## the host has none.
    for root in ["/run", "/var/lib", "/var", "/etc"]:
      if not dirExists(root): continue
      for kind, path in walkDir(root):
        if kind != pcDir: continue
        var info: Stat
        if lstat(path.cstring, info) != 0: continue
        let mode = int(info.st_mode) and 0o777
        if (mode and 0o010) == 0 or (mode and 0o001) != 0: continue
        if info.st_uid == geteuid() or carriesGid(info.st_gid): continue
        let entry = getgrgid(info.st_gid)
        if entry == nil or entry.gr_name == nil: continue
        # The premise, measured rather than assumed: a path inside really
        # cannot be inspected by this process.
        var inner: Stat
        if lstat(cstring(path / "runquotad.sock"), inner) == 0 or
            errno != EACCES:
          continue
        return (path, $entry.gr_name)

  proc userListedInGroup(group: string): bool =
    ## Whether the group database lists this user in `group`, read by
    ## `id(1)` (which asks `getgrouplist(3)`), not by the code under test.
    let user = execCmdEx("id -un")
    doAssert user.exitCode == 0, user.output
    let groups = execCmdEx("id -nG " & quoteShell(user.output.strip))
    doAssert groups.exitCode == 0, groups.output
    group in groups.output.splitWhitespace

  # A short base: a Unix socket path must fit `sun_path` (108 bytes).
  let tempRoot = createTempDir("rqgrp-", "", "/tmp")

  proc refusingSocket(name: string): string =
    ## A listening socket at mode 0000 in a 0750 directory of this uid and
    ## gid: `connect(2)` fails with EACCES while the listener is alive.
    let dir = tempRoot / name
    createDir(dir)
    doAssert chmod(dir.cstring, Mode(0o750)) == 0
    result = dir / "d.sock"
    let listener = posix.socket(AF_UNIX, SOCK_STREAM, 0)
    doAssert cint(listener) >= 0
    var address: Sockaddr_un
    address.sun_family = TSa_Family(AF_UNIX)
    doAssert result.len < address.sun_path.len, "socket path too long"
    copyMem(addr address.sun_path[0], result.cstring, result.len)
    doAssert bindSocket(listener, cast[ptr SockAddr](addr address),
      SockLen(sizeof(address))) == 0
    doAssert listen(listener, 16) == 0
    doAssert chmod(result.cstring, Mode(0)) == 0

  proc hostPolicyEnv(socket: string): seq[(string, string)] =
    @[("RUNQUOTA_SOCKET", socket),
      ("RUNQUOTA_ENDPOINT_OWNER_UID", $geteuid()),
      ("RUNQUOTA_ENDPOINT_GROUP", $getegid()),
      # The auto-start refuses an existing endpoint only when it has a
      # daemon it could otherwise start.
      ("RUNQUOTAD_BIN", requireRunQuotaDaemonBin(repoRoot))]

  proc writeProject(dir: string) =
    createDir(dir)
    writeFile(dir / "repro.nim",
      "import repro_project_dsl\n\npackage refusedProbe:\n  discard\n")

  proc writeBuildableProject(dir: string) =
    ## One non-cacheable action that writes a file, so a hosted build has
    ## something to run (the shape of the caller-cgroup daemon test's).
    createDir(dir)
    let script = "set -eu\nmkdir -p build\necho ok > build/ok.txt\n"
    writeFile(dir / "repro.nim",
      "import repro_project_dsl\n\n" &
      "package bypassProbe:\n" &
      "  uses:\n" &
      "    \"sh >=1\"\n\n" &
      "  executable shTool:\n" &
      "    name \"sh\"\n" &
      "    cli:\n" &
      "      subcmd \"-c\":\n" &
      "        pos args, seq[string], position = 0\n\n" &
      "    build:\n" &
      "      let action = buildAction(\"bypass-probe\",\n" &
      "        bypassProbe.executable(\"sh\").subcmd_2d_c(\n" &
      "          args = @[" & script.escape() & ", \"sh\"]),\n" &
      "        outputs = @[\"build/ok.txt\"],\n" &
      "        cacheable = false)\n" &
      "      defaultBuildAction(action)\n")

  proc lockRefresh(project: string; env: seq[(string, string)]): CmdResult =
    var overrides: seq[tuple[name, value: string]]
    for (k, v) in env: overrides.add((k, v))
    runShell(shellCommand(@[publicReproBin(), "lock", "refresh", project],
      overrides), repoRoot, CommandTimeoutMs)

  proc socketBound(path: string): bool =
    try:
      discard getFileInfo(path, followSymlink = false)
      true
    except CatchableError:
      false

  for key in ["RUNQUOTA_STRICT", "REPROBUILD_NO_RUNQUOTA",
              "RUNQUOTA_ENDPOINT_SCOPE", "RUNQUOTA_CLASS"]:
    delEnv(key)

  suite "a refused RunQuota endpoint names the group and the remedy":
    test "lock refresh, a directory whose group this process lacks":
      let found = groupOnlyDirectoryNotMine()
      if found.path.len == 0:
        skip("this host has no group-only directory owned by another user " &
          "with a group this user lacks, and a non-root test cannot make one")
      else:
        let project = tempRoot / "dirproj"
        writeProject(project)
        let socket = found.path / "runquotad.sock"
        let run = lockRefresh(project, hostPolicyEnv(socket))
        checkpoint run.output
        check run.code != 0
        check socket in run.output
        check "EACCES (Permission denied)" in run.output
        check ("does not carry the group `" & found.group & "`") in run.output
        check found.path in run.output
        check BareAdditionalInfo notin run.output
        if userListedInGroup(found.group):
          # Only this process's credentials lack the group.
          check NewLoginHint in run.output.toLowerAscii
          check ("sg " & found.group) in run.output
          check NotAMemberHint notin run.output
        else:
          # Neither a new session nor `sg` gives a non-member the group.
          check NotAMemberHint in run.output
          check ("An administrator must add the user to `" & found.group &
            "`") in run.output
          check ("sg " & found.group) notin run.output
          check NewLoginHint notin run.output.toLowerAscii

    test "the group hint offers a new session and sg to members only":
      # The member branch needs a process that lacks a group its user is
      # listed in, which only a session older than the membership has and a
      # test cannot make, so both branches are also checked on the formatter
      # the endpoint diagnostics call.
      let base = RunQuotaMissingGroup(found: true, gid: 4242,
        name: "runquota", path: "/run/runquota", mode: 0o750, user: "alice")
      var member = base
      member.userIsMember = true
      let memberHint = runQuotaMissingGroupHint(member)
      checkpoint memberHint
      check "`runquota` (gid 4242)" in memberHint
      check "/run/runquota (mode 0750)" in memberHint
      check NewLoginHint in memberHint.toLowerAscii
      check "sg runquota -c" in memberHint
      check NotAMemberHint notin memberHint
      let outsiderHint = runQuotaMissingGroupHint(base)
      checkpoint outsiderHint
      check "`runquota` (gid 4242)" in outsiderHint
      check "user `alice` " & NotAMemberHint in outsiderHint
      check "An administrator must add the user to `runquota`" in outsiderHint
      check "sg " notin outsiderHint

    test "the daemon's decline names the manager restart, not the caller's remedies":
      # The daemon's member branch, like the caller's, needs a process older
      # than the membership, so the three readings of its group are checked
      # on the formatter the decline calls; the daemon case below checks the
      # generic one end to end.
      let base = RunQuotaMissingGroup(found: true, gid: 4242,
        name: "runquota", path: "/run/runquota", mode: 0o750, user: "alice")
      var member = base
      member.userIsMember = true
      for (label, missing) in [("member", member), ("outsider", base),
                               ("unknown group", RunQuotaMissingGroup())]:
        let hint = runQuotaDaemonMissingGroupHint(missing, "build")
        checkpoint label & ": " & hint
        check "This repro-daemon" in hint
        check "changes the caller's groups, not the daemon's" in hint
        check NewLoginHint notin hint.toLowerAscii
        check SgRemedy notin hint
        check "--daemon=auto` runs the build in the caller's process" in hint
        check DaemonOffRemedy in hint
        check DaemonStopRemedy in hint
        when defined(linux):
          check ("systemctl restart user@" & $getuid() & ".service") in hint
      let memberHint = runQuotaDaemonMissingGroupHint(member, "watch")
      check "`runquota` (gid 4242) that /run/runquota (mode 0750)" in
        memberHint
      check "user `alice` is a member of it" in memberHint
      check "runs the watch in the caller's process" in memberHint
      let outsiderHint = runQuotaDaemonMissingGroupHint(base)
      check "user `alice` " & NotAMemberHint in outsiderHint
      check "An administrator must add the user to `runquota`" in outsiderHint

    test "lock refresh, a socket that refuses connect":
      doAssert geteuid() != 0, "root bypasses the socket's mode"
      let project = tempRoot / "sockproj"
      writeProject(project)
      let socket = refusingSocket("lock")
      let run = lockRefresh(project, hostPolicyEnv(socket))
      checkpoint run.output
      check run.code != 0
      check socket in run.output
      check "EACCES (Permission denied)" in run.output
      check NewLoginHint in run.output
      check BareAdditionalInfo notin run.output

    test "a daemon whose own connect is refused declines; auto falls back; a bypassing build is hosted":
      doAssert geteuid() != 0, "root bypasses the socket's mode"
      let socket = refusingSocket("daemon")
      let base = tempRoot / "daemon-case"
      let project = base / "project"
      let stateDir = base / "state"
      let logPath = stateDir / "logs" / "repro-daemon.log"
      let cacheRoot = base / "action-cache"
      createDir(stateDir)
      createDir(cacheRoot)
      writeProject(project)
      let endpoint = daemonSocketEndpoint("rqgrp-" & $getCurrentProcessId())
      var env = hostPolicyEnv(socket) & @[
        ("REPRO_DAEMON_ENDPOINT", endpoint),
        ("REPRO_DAEMON_STATE_DIR", stateDir),
        ("REPROBUILD_ACTION_CACHE_ROOT", cacheRoot),
        ("REPROBUILD_STORE_ROOT", base / "store")]
      var envTable = newStringTable(modeCaseSensitive)
      for key, value in envPairs():
        envTable[key] = value
      for (key, value) in env:
        envTable[key] = value
      try: removeFile(endpoint) except OSError: discard
      let daemon = startProcess(publicReproBin(),
        args = @["daemon", "serve", "--foreground", "--endpoint", endpoint,
          "--state-dir", stateDir, "--log", logPath],
        workingDir = repoRoot, env = envTable,
        options = {poStdErrToStdOut})
      defer:
        discard runShell(shellCommand(@[publicReproBin(), "daemon", "stop",
          "--endpoint", endpoint, "--state-dir", stateDir, "--log",
          logPath], env), repoRoot, timeoutMs = 60_000)
        let deadline = epochTime() + 20.0
        while daemon.running and epochTime() < deadline:
          sleep(50)
        if daemon.running:
          daemon.terminate()
        discard daemon.waitForExit()
        daemon.close()
        try: removeFile(endpoint) except OSError: discard
      let ready = epochTime() + 90.0
      while not queryUserDaemonStatus(endpoint).running and
          epochTime() < ready and daemon.running:
        sleep(50)
      require daemon.running
      let daemonLog = proc(): string =
        if fileExists(logPath): readFile(logPath) else: "(no daemon log)"
      proc build(mode: string; extra: seq[string] = @[];
                 target = project): CmdResult =
        runShell(shellCommand(@[publicReproBin(), "build", target,
          "--daemon=" & mode, "--tool-provisioning=path",
          "--action-cache-root=" & cacheRoot, "--progress=quiet",
          "--log=summary"] & extra, env), repoRoot, CommandTimeoutMs)

      let required = build("require")
      checkpoint "--daemon=require:\n" & required.output
      checkpoint "daemon log:\n" & daemonLog()
      check required.code != 0
      check "daemon-hosted build declined" in required.output
      check "daemon-hosted build failed" notin required.output
      check socket in required.output
      check "EACCES (Permission denied)" in required.output
      check BareAdditionalInfo notin required.output
      check "runquotaEndpoint=Refused" in daemonLog()
      # The session record keeps the decline: its state and message, not
      # the worker's generic "failed" written over them once the executor
      # returned. `repro daemon sessions` is how a session is inspected
      # afterwards, and "daemon-hosted build failed" says nothing of why.
      let sessions = runShell(shellCommand(@[publicReproBin(), "daemon",
        "sessions", "--endpoint", endpoint, "--state-dir", stateDir,
        "--log", logPath], env), repoRoot, timeoutMs = 60_000)
      checkpoint "daemon sessions:\n" & sessions.output
      check sessions.code == 0
      var buildLines: seq[string] = @[]
      for line in sessions.output.splitLines:
        if line.split('\t').len >= 4 and line.split('\t')[1] == "build":
          buildLines.add(line)
      require buildLines.len == 1
      let buildFields = buildLines[0].split('\t')
      check buildFields[2] == "unsupported"
      check buildFields[3] == "64"
      check "daemon-hosted build declined" in buildLines[0]
      check socket in buildLines[0]
      check "daemon-hosted build failed" notin buildLines[0]
      # The remedies are the DAEMON's, not the caller's: its groups come from
      # the service manager that started it, so a new login (which does not
      # restart a lingering manager) and `sg` on the caller cannot give it
      # the group. It names the manager restart and `--daemon=off`.
      check NewLoginHint notin required.output.toLowerAscii
      check SgRemedy notin required.output
      check DaemonOffRemedy in required.output
      # This daemon was started by `repro daemon serve`, not by a service
      # manager, so the stop-and-restart remedy is the one that applies here.
      check DaemonStopRemedy in required.output
      when defined(linux):
        check ("systemctl restart user@" & $getuid() & ".service") in
          required.output

      let declinesBefore = daemonLog().count("runquotaEndpoint=Refused")
      let automatic = build("auto")
      checkpoint "--daemon=auto:\n" & automatic.output
      checkpoint "daemon log:\n" & daemonLog()
      # The daemon declined again, and the client built in its own process,
      # whose own engine reported the refusal it shares with the daemon.
      check daemonLog().count("runquotaEndpoint=Refused") == declinesBefore + 1
      check "daemon-hosted build failed" notin automatic.output
      check automatic.code != 0
      check "EACCES (Permission denied)" in automatic.output
      check NewLoginHint in automatic.output
      check BareAdditionalInfo notin automatic.output

      # A request whose own arguments bypass RunQuota never connects, so the
      # daemon's refused credentials do not stand in its way: it is hosted,
      # not declined, even under `--daemon=require`. `--dry-run` implies the
      # bypass as `repro build` itself applies it.
      let bypassProject = base / "bypass-project"
      writeBuildableProject(bypassProject)
      for extra in [@["--no-runquota"], @["--dry-run"]]:
        let declines = daemonLog().count("runquotaEndpoint=Refused")
        let bypassing = build("require", extra, bypassProject)
        checkpoint "--daemon=require " & extra.join(" ") & ":\n" &
          bypassing.output
        checkpoint "daemon log:\n" & daemonLog()
        check bypassing.code == 0
        check "daemon-hosted build declined" notin bypassing.output
        check daemonLog().count("runquotaEndpoint=Refused") == declines
      # The `--no-runquota` build ran its action; the dry run ran none.
      check fileExists(bypassProject / "build" / "ok.txt")

      # 7. A command line `repro build` rejects never connects either: the
      # worker's own parse refuses it first. So it is hosted, not declined,
      # and the refusal is the worker's usage error. Sent through the THIN
      # client (`build/bin/repro` with no `--daemon`, quiet progress and
      # stderr on a pipe), which routes it unparsed. A decline would make
      # the thin client hand over to the engine, which refuses the same line
      # itself: the same message and exit code, so the daemon log's decline
      # count and the thin client's leading "\r" (its progress-line clear
      # before a daemon diagnostic) are what tell the two apart.
      for (extra, needle) in [
          ("--bogus", "error: unknown flag '--bogus' for 'repro build'"),
          ("--dry-urn", "tip: a similar flag exists: '--dry-run'")]:
        let declines = daemonLog().count("runquotaEndpoint=Refused")
        let accepted = daemonLog().count("build request accepted")
        let refused = runShell(shellCommand(@[publicReproBin(), "build",
          bypassProject, "--tool-provisioning=path",
          "--action-cache-root=" & cacheRoot, "--progress=quiet",
          "--log=summary", extra], env), repoRoot, CommandTimeoutMs)
        checkpoint extra & ":\n" & refused.output
        checkpoint "daemon log:\n" & daemonLog()
        check refused.code == 2
        check needle in refused.output
        check "Usage: repro build" in refused.output
        check "daemon-hosted build declined" notin refused.output
        check "daemon-hosted build failed" notin refused.output
        check daemonLog().count("build request accepted") == accepted + 1
        check daemonLog().count("runquotaEndpoint=Refused") == declines
        check refused.output.startsWith("\r" & "error: ")

  try: removeDir(tempRoot) except OSError: discard
else:
  import std/unittest
  import repro_test_support/reasoned_skip

  suite "a refused RunQuota endpoint names the group and the remedy":
    test "lock refresh, a directory whose group this process lacks":
      skip("Unix-socket endpoints and POSIX groups are Linux/macOS facilities")
    test "the group hint offers a new session and sg to members only":
      skip("Unix-socket endpoints and POSIX groups are Linux/macOS facilities")
    test "the daemon's decline names the manager restart, not the caller's remedies":
      skip("Unix-socket endpoints and POSIX groups are Linux/macOS facilities")
    test "lock refresh, a socket that refuses connect":
      skip("Unix-socket endpoints and POSIX groups are Linux/macOS facilities")
    test "a daemon whose own connect is refused declines; auto falls back; a bypassing build is hosted":
      skip("Unix-socket endpoints and POSIX groups are Linux/macOS facilities")
