## A build action started by the ENGINE'S OWN monitored launcher inherits the
## attested RunQuota endpoint descriptor, and no other descriptor of the
## engine.
##
## A sandbox creator may attest the RunQuota endpoint: it leaves an `O_PATH`
## descriptor of the socket file open and names it in
## `RUNQUOTA_ENDPOINT_ATTESTED=fd=<n>;path=<path>;sockid=<dev>:<ino>`, so a
## RunQuota client inside a build action can connect through it. The engine
## marks every descriptor above 2 close-on-exec around an action's spawn; this
## case pins that it exempts exactly the attested one, through the real
## `repro build` -> scheduler -> monitored-action path. The library-level
## cases (`t_attested_endpoint_descriptor`, and the convention launcher in
## `test_attested_endpoint_through_io_mon`) cannot see a regression in the
## engine's own call site; this one does.
##
## NO MOCKS: a real listening socket and its `O_PATH` descriptor, a second
## inheritable descriptor of an unrelated file, a real `repro build` of a
## recipe whose `shell(...)` action looks for both through `/proc/self/fd`
## with shell builtins only, so it needs no tool beyond `sh`. `--daemon=off`
## keeps the build in this process tree, where the descriptor exists.
##
## WHICH LAUNCH PATH. `--no-runquota --monitor-hosting=required` makes the
## engine host io-mon itself and spawn the action as its own direct child
## (`beginMonitorSpawnContext`): the launcher this repository owns.
## `where-supported` is not enough for this action: a `shell(...)` action is
## network-confined, and a confined action keeps the `repro internal io
## monitor` wrapper, which is started through RunQuota's process backend. That
## backend closes every inherited descriptor above 2 between fork and exec, so
## on that path the descriptor reaches the action only once RunQuota's
## launcher keeps it -- RunQuota's change, not exercised here. (Under
## `required` the action runs hosted and its network confinement is reported
## unenforced, which does not matter to this case.)

import std/[os, osproc, sequtils, strutils, tempfiles, unittest]

import repro_test_support
import repro_test_support/reasoned_skip

when defined(linux):
  import std/posix

  const OPath = cint(0o10000000) ## Linux `O_PATH`

  proc q(value: string): string =
    "'" & value.replace("'", "'\\''") & "'"

  proc pctEncode(path: string): string =
    for c in path:
      if c in {'A'..'Z', 'a'..'z', '0'..'9', '.', '_', '-', '/'}:
        result.add(c)
      else:
        result.add('%' & toHex(ord(c), 2))

  proc writeProject(projectRoot: string; attested, other: cint) =
    ## The action writes `yes` to `kept.txt` when its descriptor `attested` is
    ## a socket, and `yes` to `other.txt` when it holds descriptor `other` at
    ## all; `no` otherwise. Descriptor numbers are inherited unchanged, so the
    ## test knows both; shell builtins only (`-S` follows the `/proc` link).
    createDir(projectRoot)
    let check = "if [ -S /proc/self/fd/" & $attested &
      " ]; then echo yes; else echo no; fi > kept.txt; " &
      "if [ -e /proc/self/fd/" & $other &
      " ]; then echo yes; else echo no; fi > other.txt"
    writeFile(projectRoot / "repro.nim",
      "import repro_project_dsl\n" &
      "import repro_dsl_stdlib/packages/sh\n\n" &
      "package attestedEndpoint:\n" &
      "  uses:\n" &
      "    \"sh\"\n\n" &
      "  build:\n" &
      "    let run = shell(\n" &
      "      command = \"" & check & "\",\n" &
      "      actionId = \"attested.run\",\n" &
      "      extraOutputs = @[\"kept.txt\", \"other.txt\"],\n" &
      "      cacheable = false)\n" &
      "    defaultTarget(run)\n")

suite "e2e_shell_action_keeps_the_attested_runquota_endpoint":
  test "the engine's monitored launcher passes the attested descriptor, and only it, to an action":
    when not defined(linux):
      skip("O_PATH descriptors and /proc/self/fd are Linux's")
    elif not isNixSupported:
      skip("the path-only e2e suite needs a Nix-provisioned sh")
    else:
      let tempRoot = createTempDir("repro-attested-e2e", "")
      defer: removeDir(tempRoot)
      let reproBin = requireHostBinary(reproBinaryPath())

      let socketPath = tempRoot / "rq.sock"
      let listener = socket(AF_UNIX, SOCK_STREAM, 0)
      doAssert cint(listener) >= 0
      discard fcntl(cint(listener), F_SETFD, FD_CLOEXEC)
      var address: Sockaddr_un
      address.sun_family = TSa_Family(AF_UNIX)
      for i, c in socketPath:
        address.sun_path[i] = c
      doAssert bindSocket(listener, cast[ptr SockAddr](addr address),
        SockLen(sizeof(Sockaddr_un))) == 0
      doAssert listen(listener, 4) == 0
      defer: discard close(cint(listener))
      # Inheritable, as the attesting verb leaves it.
      let attested = posix.open(socketPath.cstring, OPath)
      doAssert attested >= 0
      defer: discard close(attested)
      var info: Stat
      doAssert fstat(attested, info) == 0
      # An unrelated inheritable descriptor: the engine must not pass it on.
      let otherPath = tempRoot / "unrelated.marker"
      writeFile(otherPath, "x")
      let other = posix.open(otherPath.cstring, O_RDONLY)
      doAssert other >= 0
      defer: discard close(other)

      let projectRoot = tempRoot / "project"
      writeProject(projectRoot, attested, other)
      let attestation = "fd=" & $attested & ";path=" & pctEncode(socketPath) &
        ";sockid=" & $uint64(info.st_dev) & ":" & $uint64(info.st_ino)
      let command = "RUNQUOTA_ENDPOINT_ATTESTED=" & q(attestation) & " " &
        @[reproBin, "build", projectRoot, "--daemon=off", "--no-runquota",
          "--monitor-hosting=required", "--tool-provisioning=path",
          "--log=actions"].mapIt(q(it)).join(" ")
      let res = execCmdEx(command, workingDir = getCurrentDir())
      checkpoint(res.output)
      require res.exitCode == 0
      check readFile(projectRoot / "kept.txt").strip() == "yes"
      check readFile(projectRoot / "other.txt").strip() == "no"
