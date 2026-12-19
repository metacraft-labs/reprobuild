## A command started through a REAL monitored-action launcher keeps the
## attested RunQuota endpoint descriptor, and nothing else above 2.
##
## `t_attested_endpoint_descriptor` (repro_core) pins the rule and the spawn
## context with a plain child. This case runs the child the way a convention
## does: through `runMonitoredTool` (`observed_reads`), whose spawn is io-mon's
## in-process `startMonitor` inside `beginMonitorSpawnContext`. So it fails if
## that launcher stops handing `inheritedAttestedEndpoint()` to the spawn
## context, and if io-mon's own spawn ever starts closing descriptors above 2
## -- either would leave a strict RunQuota client in the command unable to
## lease.
##
## NO MOCKS: a real listening Unix-domain socket, the `O_PATH` descriptor the
## attesting verb would leave open, and a real monitored child (this test
## binary, re-executed), which reports its descriptors and, from inside a user
## namespace whose id map was never written, connects through
## `/proc/self/fd/<n>`.

import std/[os, strutils, tempfiles, unittest]
import repro_test_support/reasoned_skip

when defined(linux):
  import std/posix
  import repro_core/descriptor_inheritance
  import repro_standard_provider/conventions/observed_reads

  const ChildFlag = "--attested-through-io-mon-child="
  const
    OPath = cint(0o10000000)        ## Linux `O_PATH`
    CloneNewUser = cint(0x10000000) ## Linux `CLONE_NEWUSER`

  proc unshareNs(flags: cint): cint {.importc: "unshare", header: "<sched.h>".}

  proc unixAddress(path: string): Sockaddr_un =
    result.sun_family = TSa_Family(AF_UNIX)
    doAssert path.len < result.sun_path.len
    for i, c in path:
      result.sun_path[i] = c

  if paramCount() >= 1 and paramStr(1).startsWith(ChildFlag):
    let parts = paramStr(1)[ChildFlag.len .. ^1].split(',')
    for part in parts:
      let fd = cint(parseInt(part))
      echo "fd ", fd, (if fcntl(fd, F_GETFD) >= 0: " open" else: " closed")
    echo "unshare ", (if unshareNs(CloneNewUser) == 0: "ok" else: "failed")
    let s = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = unixAddress("/proc/self/fd/" & parts[0])
    let connected = cint(s) >= 0 and connect(s,
      cast[ptr SockAddr](addr address), SockLen(sizeof(Sockaddr_un))) == 0
    echo "connect ", (if connected: "ok" else: "failed")
    quit(0)

  proc pctEncode(path: string): string =
    for c in path:
      if c in {'A'..'Z', 'a'..'z', '0'..'9', '.', '_', '-', '/'}:
        result.add(c)
      else:
        result.add('%' & toHex(ord(c), 2))

suite "a monitored launcher passes the attested RunQuota endpoint on":

  test "through runMonitoredTool and io-mon's startMonitor, the command holds the attested descriptor and connects through it":
    when not defined(linux):
      skip("O_PATH descriptors, /proc/self/fd and user namespaces are Linux's")
    else:
      let dir = createTempDir("rq-attest-iomon-", "")
      defer: removeDir(dir)
      let socketPath = dir / "rq.sock"
      let listener = socket(AF_UNIX, SOCK_STREAM, 0)
      doAssert cint(listener) >= 0
      discard fcntl(cint(listener), F_SETFD, FD_CLOEXEC)
      var address = unixAddress(socketPath)
      doAssert bindSocket(listener, cast[ptr SockAddr](addr address),
        SockLen(sizeof(Sockaddr_un))) == 0
      doAssert listen(listener, 4) == 0
      defer: discard close(cint(listener))
      let attested = posix.open(socketPath.cstring, OPath)
      doAssert attested >= 0
      defer: discard close(attested)
      let other = posix.open("/dev/null", O_RDONLY)
      defer: discard close(other)
      check other > attested
      var info: Stat
      doAssert fstat(attested, info) == 0
      putEnv(AttestedEndpointEnvVar, "fd=" & $attested & ";path=" &
        pctEncode(socketPath) & ";sockid=" & $uint64(info.st_dev) & ":" &
        $uint64(info.st_ino))
      defer: delEnv(AttestedEndpointEnvVar)
      var observed: ObservedReads
      let run = runMonitoredTool(
        @[getAppFilename(), ChildFlag & $attested & "," & $other],
        dir, dir / "scratch", "attested", "attested endpoint child", observed)
      checkpoint("exit " & $run.exitCode & "\nstdout:\n" & run.stdout &
        "\nstderr:\n" & run.stderr)
      check run.exitCode == 0
      check ("fd " & $attested & " open") in run.stdout
      check ("fd " & $other & " closed") in run.stdout
      check "connect ok" in run.stdout
      if "unshare ok" notin run.stdout:
        skip("this host refuses unprivileged user namespaces, so the " &
          "unmapped case cannot be entered here")
