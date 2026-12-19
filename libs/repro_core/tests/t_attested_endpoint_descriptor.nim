## A monitored action keeps the attested RunQuota endpoint descriptor, and
## nothing else above 2.
##
## THE RULE. A sandbox creator runs the namespace's first process under
## `runquota endpoint attest --fd`, which leaves an `O_PATH` descriptor of the
## RunQuota socket FILE open (without `FD_CLOEXEC`) and names it in
## `RUNQUOTA_ENDPOINT_ATTESTED=fd=<n>;path=<pct-encoded path>;sockid=<dev>:<ino>`.
## A RunQuota client inside a build action connects through
## `/proc/self/fd/<n>`. The monitored action spawn marks every descriptor above
## 2 close-on-exec; it must exempt exactly that one descriptor, and only when
## the variable is well formed, the descriptor is above 2, `fstat` shows a
## socket and its `st_dev:st_ino` equal `sockid`. In every other case it keeps
## NOTHING extra -- a directory descriptor above all, since it would hand the
## action a view of the creator's file system.
##
## THE DESCRIPTOR MUST BE THE ATTESTED SOCKET FILE. A live socket (listening,
## accepted or connected) has the right type and a true `st_dev:st_ino` too, so
## the rule also requires that the descriptor was opened `O_PATH`, which the
## attesting verb always does; that is what keeps a launcher from passing on a
## channel of its own that a variable happens to name.
##
## NO MOCKS. Real Unix-domain sockets and `O_PATH` descriptors under a private
## temporary directory, and a real child started through the same spawn
## context the build engine uses (`beginMonitorSpawnContext` with the
## engine's `inheritedAttestedEndpoint()` allow-list). The child is this test
## binary re-executed: it reports which descriptors it holds and, inside a
## user namespace whose id map was never written (the unmapped case the
## attestation exists for), connects to the listening socket through the
## inherited descriptor.

import std/[os, osproc, strutils, tempfiles, unittest]
import repro_test_support/reasoned_skip

when defined(linux):
  import std/posix
  import repro_core/descriptor_inheritance
  import repro_core/monitor_spawn_stdio

  const ChildFlag = "--attested-endpoint-child="
    ## Re-runs this binary as the action: the value is `<kept fd>,<other fd>`.

  const
    OPath = cint(0o10000000)        ## Linux `O_PATH`
    ODirectory = cint(0o200000)     ## Linux `O_DIRECTORY`
    OCloexec = cint(0o2000000)      ## Linux `O_CLOEXEC`
    CloneNewUser = cint(0x10000000) ## Linux `CLONE_NEWUSER`

  proc unshareNs(flags: cint): cint {.importc: "unshare", header: "<sched.h>".}

  proc connectThrough(path: string): bool =
    ## A stream connection to the Unix-domain socket at `path`.
    let s = socket(AF_UNIX, SOCK_STREAM, 0)
    if cint(s) < 0:
      return false
    defer: discard close(cint(s))
    var address: Sockaddr_un
    address.sun_family = TSa_Family(AF_UNIX)
    if path.len >= address.sun_path.len:
      return false
    for i, c in path:
      address.sun_path[i] = c
    connect(s, cast[ptr SockAddr](addr address),
      SockLen(sizeof(Sockaddr_un))) == 0

  if paramCount() >= 1 and paramStr(1).startsWith(ChildFlag):
    # THE ACTION. Report, on stdout (the spawn context's capture), whether each
    # descriptor is open here and whether the kept one is a usable endpoint
    # from inside an unmapped user namespace.
    let parts = paramStr(1)[ChildFlag.len .. ^1].split(',')
    for part in parts:
      let fd = cint(parseInt(part))
      echo "fd ", fd, (if fcntl(fd, F_GETFD) >= 0: " open" else: " closed")
    let kept = parts[0]
    echo "unshare ", (if unshareNs(CloneNewUser) == 0: "ok" else: "failed")
    echo "connect ", (if connectThrough("/proc/self/fd/" & kept): "ok" else: "failed")
    quit(0)

  proc pctEncode(path: string): string =
    ## The grammar's `path`: every byte outside `A-Z a-z 0-9 . _ - /` as
    ## `%XX` with upper-case hex.
    for c in path:
      if c in {'A'..'Z', 'a'..'z', '0'..'9', '.', '_', '-', '/'}:
        result.add(c)
      else:
        result.add('%' & toHex(ord(c), 2))

  proc listenAt(path: string): cint =
    ## A listening Unix-domain socket at `path`, close-on-exec (the action
    ## must reach it only through the attested descriptor).
    let s = socket(AF_UNIX, SOCK_STREAM, 0)
    doAssert cint(s) >= 0
    discard fcntl(cint(s), F_SETFD, FD_CLOEXEC)
    var address: Sockaddr_un
    address.sun_family = TSa_Family(AF_UNIX)
    for i, c in path:
      address.sun_path[i] = c
    doAssert bindSocket(s, cast[ptr SockAddr](addr address),
      SockLen(sizeof(Sockaddr_un))) == 0, "bind " & path
    doAssert listen(s, 4) == 0
    cint(s)

  proc openPath(path: string; extra: cint = 0): cint =
    ## An `O_PATH` descriptor, inheritable, as the attest verb leaves it.
    result = posix.open(path.cstring, OPath or extra)
    doAssert result >= 0, "open O_PATH " & path

  proc sockid(fd: cint): string =
    var info: Stat
    doAssert fstat(fd, info) == 0
    $uint64(info.st_dev) & ":" & $uint64(info.st_ino)

  proc attestation(fd: cint; path: string; id: string): string =
    "fd=" & $fd & ";path=" & pctEncode(path) & ";sockid=" & id

  proc isCloseOnExec(fd: cint): bool =
    (fcntl(fd, F_GETFD) and FD_CLOEXEC) != 0

  type Fixture = object
    dir, socketPath: string
    listener, attested: cint

  proc makeFixture(): Fixture =
    result.dir = createTempDir("rq-attest-", "")
    result.socketPath = result.dir / "run quota.sock"  # a space: pct-encoded
    result.listener = listenAt(result.socketPath)
    result.attested = openPath(result.socketPath)

  proc close(fx: Fixture) =
    discard close(fx.listener)
    discard close(fx.attested)
    removeDir(fx.dir)

  proc runAction(fx: Fixture; kept, other: cint;
                 keep: openArray[cint]): string =
    ## The action, started through the engine's spawn context with `keep` as
    ## the launcher's allow-list; its captured stdout.
    let outPath = fx.dir / "action.out"
    let errPath = fx.dir / "action.err"
    var ctx = beginMonitorSpawnContext(outPath, errPath, keep)
    try:
      let p = startProcess(getAppFilename(),
        args = [ChildFlag & $kept & "," & $other],
        options = {poParentStreams})
      discard p.waitForExit()
      p.close()
    finally:
      endMonitorSpawnContext(ctx)
    readFile(outPath)

suite "the monitored action keeps the attested RunQuota endpoint descriptor":

  test "the attested socket reaches the action, which connects through it; a higher descriptor does not":
    when not defined(linux):
      skip("O_PATH descriptors, /proc/self/fd and user namespaces are Linux's; " &
        "the attestation's fd form exists only there")
    else:
      let fx = makeFixture()
      defer: fx.close()
      # Opened AFTER the attested one, so it has a higher number: a keep rule
      # that lets "the attested one and anything above it" through leaks it.
      let other = posix.open("/dev/null", O_RDONLY)
      defer: discard close(other)
      check other > fx.attested
      check not isCloseOnExec(fx.attested)
      check not isCloseOnExec(other)
      putEnv(AttestedEndpointEnvVar,
        attestation(fx.attested, fx.socketPath, sockid(fx.attested)))
      defer: delEnv(AttestedEndpointEnvVar)
      let keep = inheritedAttestedEndpoint()
      check keep == @[fx.attested]
      let report = runAction(fx, fx.attested, other, keep)
      checkpoint(report)
      check ("fd " & $fx.attested & " open") in report
      check ("fd " & $other & " closed") in report
      check "connect ok" in report
      if "unshare ok" notin report:
        skip("this host refuses unprivileged user namespaces (sysctl " &
          "user.max_user_namespaces or a hardened kernel), so the unmapped " &
          "case the attestation exists for cannot be entered here")
      # The keep path changes no flags: both are as they were.
      check not isCloseOnExec(fx.attested)
      check not isCloseOnExec(other)

  test "a directory descriptor named by the variable is never kept":
    when not defined(linux):
      skip("O_PATH descriptors are Linux's")
    else:
      let fx = makeFixture()
      defer: fx.close()
      let dirFd = openPath(fx.dir, ODirectory)
      defer: discard close(dirFd)
      # Everything else about the value is right: the path, and the
      # directory's own device and inode as `sockid`.
      let value = attestation(dirFd, fx.dir, sockid(dirFd))
      check attestedEndpointDescriptor(value) == -1
      putEnv(AttestedEndpointEnvVar, value)
      defer: delEnv(AttestedEndpointEnvVar)
      let keep = inheritedAttestedEndpoint()
      check keep.len == 0
      let report = runAction(fx, dirFd, fx.attested, keep)
      checkpoint(report)
      check ("fd " & $dirFd & " closed") in report
      check ("fd " & $fx.attested & " closed") in report

  test "a sockid that is not the descriptor's keeps nothing":
    when not defined(linux):
      skip("O_PATH descriptors are Linux's")
    else:
      let fx = makeFixture()
      defer: fx.close()
      var info: Stat
      doAssert fstat(fx.attested, info) == 0
      let wrong = $uint64(info.st_dev) & ":" & $(uint64(info.st_ino) + 1)
      check attestedEndpointDescriptor(
        attestation(fx.attested, fx.socketPath, wrong)) == -1
      let otherDev = $(uint64(info.st_dev) + 1) & ":" & $uint64(info.st_ino)
      check attestedEndpointDescriptor(
        attestation(fx.attested, fx.socketPath, otherDev)) == -1
      # Control: the right sockid keeps it.
      check attestedEndpointDescriptor(
        attestation(fx.attested, fx.socketPath, sockid(fx.attested))) ==
        fx.attested

  test "a value without sockid, or without path, keeps nothing":
    when not defined(linux):
      skip("O_PATH descriptors are Linux's")
    else:
      let fx = makeFixture()
      defer: fx.close()
      let path = pctEncode(fx.socketPath)
      check attestedEndpointDescriptor(
        "fd=" & $fx.attested & ";path=" & path) == -1
      check attestedEndpointDescriptor(
        "fd=" & $fx.attested & ";sockid=" & sockid(fx.attested)) == -1
      check attestedEndpointDescriptor(
        "path=" & path & ";sockid=" & sockid(fx.attested)) == -1

  test "a descriptor at or below 2 is refused, even when it is the attested socket":
    when not defined(linux):
      skip("O_PATH descriptors are Linux's")
    else:
      let fx = makeFixture()
      defer: fx.close()
      let id = sockid(fx.attested)
      # Make descriptor 2 REALLY be the attested socket, so only the number
      # rule can refuse it; stderr is put back afterwards.
      let savedErr = fcntl(cint(2), F_DUPFD_CLOEXEC, cint(3))
      doAssert savedErr >= 0
      doAssert dup2(fx.attested, cint(2)) == 2
      let atTwo = attestedEndpointDescriptor(
        "fd=2;path=" & pctEncode(fx.socketPath) & ";sockid=" & id)
      discard dup2(savedErr, cint(2))
      discard close(savedErr)
      check atTwo == -1
      check attestedEndpointDescriptor(
        "fd=0;path=" & pctEncode(fx.socketPath) & ";sockid=" & id) == -1

  test "a malformed value keeps nothing":
    when not defined(linux):
      skip("O_PATH descriptors are Linux's")
    else:
      let fx = makeFixture()
      defer: fx.close()
      let fd = $fx.attested
      let path = pctEncode(fx.socketPath)
      let id = sockid(fx.attested)
      let good = "fd=" & fd & ";path=" & path & ";sockid=" & id
      check attestedEndpointDescriptor(good) == fx.attested  # the control
      for bad in [
          "fd=" & fd & ";fd=" & fd & ";path=" & path & ";sockid=" & id,
          good & ";extra=1",
          "fd=+" & fd & ";path=" & path & ";sockid=" & id,
          "fd=0x" & fd & ";path=" & path & ";sockid=" & id,
          "fd=" & fd & ";path=" & path.replace("%20", "%2a") & ";sockid=" & id,
          "fd=" & fd & ";path=relative.sock;sockid=" & id,
          "fd=" & fd & ";path=" & path & ";sockid=" & id.replace(":", ""),
          "fd=" & fd & ";path=" & path & ";sockid=:" & id,
          good & ";",
          "",
        ]:
        checkpoint(bad)
        check attestedEndpointDescriptor(bad) == -1

  test "a closed descriptor keeps nothing":
    when not defined(linux):
      skip("O_PATH descriptors are Linux's")
    else:
      let fx = makeFixture()
      let value = attestation(fx.attested, fx.socketPath, sockid(fx.attested))
      let closedFd = fx.attested
      fx.close()
      check attestedEndpointDescriptor(value) == -1
      check fcntl(closedFd, F_GETFD) < 0

  test "a live socket with its true sockid keeps nothing: only an O_PATH socket file is the attestation":
    when not defined(linux):
      skip("O_PATH descriptors are Linux's")
    else:
      let fx = makeFixture()
      defer: fx.close()
      # The listening socket bound at the attested path: same file type, and
      # its own true device and inode, but a live channel, not O_PATH.
      check attestedEndpointDescriptor(
        attestation(fx.listener, fx.socketPath, sockid(fx.listener))) == -1
      var pair: array[2, cint]
      doAssert socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0
      defer:
        discard close(pair[0])
        discard close(pair[1])
      check attestedEndpointDescriptor(
        attestation(pair[0], fx.socketPath, sockid(pair[0]))) == -1
      # Control: the O_PATH descriptor of the same socket file is kept.
      check attestedEndpointDescriptor(
        attestation(fx.attested, fx.socketPath, sockid(fx.attested))) ==
        fx.attested

  test "a FIFO or a regular file opened O_PATH keeps nothing":
    when not defined(linux):
      skip("O_PATH descriptors are Linux's")
    else:
      let fx = makeFixture()
      defer: fx.close()
      let fifo = fx.dir / "endpoint.fifo"
      doAssert mkfifo(fifo.cstring, Mode(0o600)) == 0
      let fifoFd = openPath(fifo)
      defer: discard close(fifoFd)
      check attestedEndpointDescriptor(
        attestation(fifoFd, fifo, sockid(fifoFd))) == -1
      let regular = fx.dir / "endpoint.file"
      writeFile(regular, "x")
      let regularFd = openPath(regular)
      defer: discard close(regularFd)
      check attestedEndpointDescriptor(
        attestation(regularFd, regular, sockid(regularFd))) == -1

  test "an attested descriptor that is close-on-exec stays uninherited: the keep never clears the flag":
    when not defined(linux):
      skip("O_PATH descriptors are Linux's")
    else:
      let fx = makeFixture()
      defer: fx.close()
      let cloexecFd = openPath(fx.socketPath, OCloexec)
      defer: discard close(cloexecFd)
      check isCloseOnExec(cloexecFd)
      let other = posix.open("/dev/null", O_RDONLY)
      defer: discard close(other)
      putEnv(AttestedEndpointEnvVar,
        attestation(cloexecFd, fx.socketPath, sockid(cloexecFd)))
      defer: delEnv(AttestedEndpointEnvVar)
      let keep = inheritedAttestedEndpoint()
      check keep == @[cloexecFd]
      let report = runAction(fx, cloexecFd, other, keep)
      checkpoint(report)
      check ("fd " & $cloexecFd & " closed") in report
      check isCloseOnExec(cloexecFd)

  test "numbers are canonical decimals: whitespace, leading zeros and overflow keep nothing":
    when not defined(linux):
      skip("O_PATH descriptors are Linux's")
    else:
      let fx = makeFixture()
      defer: fx.close()
      let fd = $fx.attested
      let path = pctEncode(fx.socketPath)
      let id = sockid(fx.attested)
      let parts = id.split(':')
      for bad in [
          " fd=" & fd & ";path=" & path & ";sockid=" & id,
          "fd= " & fd & ";path=" & path & ";sockid=" & id,
          "fd=" & fd & " ;path=" & path & ";sockid=" & id,
          "fd=0" & fd & ";path=" & path & ";sockid=" & id,
          "fd=" & fd & ";path=" & path & ";sockid=0" & id,
          "fd=4294967299;path=" & path & ";sockid=" & id,
          "fd=" & fd & ";path=" & path & ";sockid=" & parts[0] &
            ":18446744073709551616",
          "fd=" & fd & ";path=" & path & ";sockid=" & parts[0] & ":" &
            parts[1] & ":0",
        ]:
        checkpoint(bad)
        check attestedEndpointDescriptor(bad) == -1

  test "a path that names no file keeps nothing":
    when not defined(linux):
      skip("O_PATH descriptors are Linux's")
    else:
      let fx = makeFixture()
      defer: fx.close()
      let fd = $fx.attested
      let id = sockid(fx.attested)
      for bad in ["/", "/run/", "/run/.", "/run/..", pctEncode(fx.dir) & "/"]:
        checkpoint(bad)
        check attestedEndpointDescriptor(
          "fd=" & fd & ";path=" & bad & ";sockid=" & id) == -1

  test "a socket file unlinked after the attestation is still the attested endpoint":
    when not defined(linux):
      skip("O_PATH descriptors are Linux's")
    else:
      # The descriptor, not the path, is what the client connects through;
      # removing the name does not make it a different object.
      let fx = makeFixture()
      defer: fx.close()
      let value = attestation(fx.attested, fx.socketPath, sockid(fx.attested))
      removeFile(fx.socketPath)
      check attestedEndpointDescriptor(value) == fx.attested
