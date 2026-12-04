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
##    group, the directory and its mode, and offers a new login and
##    `sg <group>`; the bare "Additional info:" form is gone.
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
##
## THE REFUSING ENDPOINTS ARE REAL. Case 1 uses a directory of the host whose
## mode grants search to its group only, owned by another user, with a group
## this process does not carry: `stat(2)` of a path inside it fails with
## `EACCES`, exactly as `/run/runquota/runquotad.sock` does for a process
## without `runquota`. A non-root test cannot create such a directory (it
## would own it, and the owner class applies), so the case is skipped with
## that reason on a host that has none; the other cases do not depend on it.
## Cases 2-4 bind a real Unix socket and `chmod 0` it, so `connect(2)` fails
## with a real `EACCES` while the listener is alive, under the host endpoint
## policy with `RUNQUOTA_ENDPOINT_OWNER_UID` / `RUNQUOTA_ENDPOINT_GROUP`
## naming this test's uid and gid (the arrangement of
## `t_refused_runquota_endpoint_warns_or_refuses`).
##
## NO MOCKS: the real CLI, a real daemon, real sockets and directories.
##
## The four assertions above are three test cases: 3 and 4 share one daemon.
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

when defined(linux) or defined(macosx):
  import std/[os, osproc, posix, strtabs, strutils, tempfiles, times,
    unittest]

  import repro_daemon_core
  import repro_test_support
  import repro_test_support/reasoned_skip

  const
    CommandTimeoutMs = 300_000
    BareAdditionalInfo = "Additional info:"
    NewLoginHint = "start a new login session"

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
        check NewLoginHint in run.output.toLowerAscii
        check ("sg " & found.group) in run.output
        check BareAdditionalInfo notin run.output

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

    test "a daemon whose own connect is refused declines; auto falls back":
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
      writeFile(project / "reprobuild.nim",
        "import repro_project_dsl\n\npackage refusedProbe:\n  discard\n")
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
      proc build(mode: string): CmdResult =
        runShell(shellCommand(@[publicReproBin(), "build", project,
          "--daemon=" & mode, "--tool-provisioning=path",
          "--action-cache-root=" & cacheRoot, "--progress=quiet",
          "--log=summary"], env), repoRoot, CommandTimeoutMs)

      let required = build("require")
      checkpoint "--daemon=require:\n" & required.output
      checkpoint "daemon log:\n" & daemonLog()
      check required.code != 0
      check "daemon-hosted build declined" in required.output
      check "daemon-hosted build failed" notin required.output
      check socket in required.output
      check "EACCES (Permission denied)" in required.output
      check NewLoginHint in required.output
      check BareAdditionalInfo notin required.output
      check "runquotaEndpoint=Refused" in daemonLog()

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

  try: removeDir(tempRoot) except OSError: discard
else:
  import std/unittest
  import repro_test_support/reasoned_skip

  suite "a refused RunQuota endpoint names the group and the remedy":
    test "lock refresh, a directory whose group this process lacks":
      skip("Unix-socket endpoints and POSIX groups are Linux/macOS facilities")
    test "lock refresh, a socket that refuses connect":
      skip("Unix-socket endpoints and POSIX groups are Linux/macOS facilities")
    test "a daemon whose own connect is refused declines; auto falls back":
      skip("Unix-socket endpoints and POSIX groups are Linux/macOS facilities")
