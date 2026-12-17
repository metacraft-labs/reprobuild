## An isolated network for the `test_sam_netfetch_*` tests (Sandbox-And-
## Monitoring.md, SRE-M2, with the SEC-865 amendments).
##
## The egress proxy dials only public addresses, never one of the host's own,
## and refuses an IP-literal destination, so a test cannot serve its origins
## on the host's loopback. Instead the test runs itself again inside a user,
## network and mount namespace of its own (``reexecIsolated``), where:
##
## * loopback is up, and a veth pair joins this namespace (192.0.2.1, the
##   "host" the supervisor dials from) to a sibling network namespace
##   (192.0.2.2) in which a helper process serves the test's HTTP origins
##   (``originMain``) -- an address that is public (TEST-NET-1, RFC 5737) and
##   not one of this namespace's own;
## * a private ``/etc/hosts`` and ``/etc/nsswitch.conf`` (``hosts: files``)
##   are bind-mounted, and the host's nscd socket covered, so the names the
##   test tracks resolve where it says:
##   ``a.test`` and ``b.test`` to the origins, and one name per non-public
##   range into that range.
##
## Everything else -- the engine, the monitor, the supervisor -- is the real
## one, unchanged; the namespaces are only the test's own network.
##
## NO MOCKS: real namespaces, sockets, resolver (files) and HTTP.

import std/[os, osproc, posix, strutils]

const
  IsolatedEnv* = "REPRO_TEST_SAM_NETNS"
  OriginVerb* = "fixture-netns-origin"
  HostSide* = "192.0.2.1"
  OriginSide* = "192.0.2.2"

proc cMount(source, target, fstype: cstring; flags: culong; data: pointer): cint
  {.importc: "mount", header: "<sys/mount.h>".}
const MsBind = 4096.culong

proc isolated*(): bool = getEnv(IsolatedEnv) == "1"

proc reexecIsolated*(args: openArray[string]): int =
  ## Run this test binary again, with ``args``, inside a new user, network
  ## and mount namespace (``unshare -r -n -m``); its exit status.
  let unshare = findExe("unshare")
  doAssert unshare.len > 0, "unshare is required"
  putEnv(IsolatedEnv, "1")
  defer: delEnv(IsolatedEnv)
  let p = startProcess(unshare,
    args = @["-r", "-n", "-m", "--propagation", "private", getAppFilename()] & @args,
    options = {poParentStreams})
  result = waitForExit(p)
  close(p)

proc run(cmd: openArray[string]) =
  let (output, code) = execCmdEx(quoteShellCommand(cmd))
  doAssert code == 0, cmd.join(" ") & ": " & output

proc bindOver(file, target: string) =
  if cMount(file.cstring, target.cstring, nil, MsBind, nil) != 0:
    raiseOSError(osLastError(), "bind-mount " & file & " over " & target)

proc setUpNetwork*(work: string; hosts: openArray[(string, string)];
                   originArgs: openArray[string]): Process =
  ## Inside the namespaces: loopback up, the private resolver files, and the
  ## origin helper in its sibling namespace over a veth pair. Returns the
  ## helper, which serves until it is killed.
  let ip = findExe("ip")
  doAssert ip.len > 0, "ip (iproute2) is required"
  run([ip, "link", "set", "lo", "up"])
  var hostsText = "127.0.0.1 localhost\n"
  for (name, address) in hosts:
    hostsText.add(address & " " & name & "\n")
  writeFile(work / "hosts", hostsText)
  writeFile(work / "nsswitch.conf", "hosts: files\n")
  bindOver(work / "hosts", "/etc/hosts")
  bindOver(work / "nsswitch.conf", "/etc/nsswitch.conf")
  # glibc asks nscd before it reads nsswitch.conf, and the host's nscd
  # answers from the host's files: cover its socket with a plain file, as
  # the confinement covers host sockets, so lookups here read the files
  # above.
  writeFile(work / "nscd-covered", "")
  for socketPath in ["/run/nscd/socket", "/var/run/nscd/socket"]:
    var st: Stat
    if lstat(socketPath.cstring, st) == 0 and S_ISSOCK(st.st_mode):
      bindOver(work / "nscd-covered", socketPath)
  # The origin helper enters a network namespace of its own and waits for
  # its end of the veth pair.
  result = startProcess(findExe("unshare"),
    args = @["-n", getAppFilename(), OriginVerb, work] & @originArgs,
    options = {poParentStreams})
  var pid = ""
  for _ in 0 ..< 500:
    if fileExists(work / "origin.pid"):
      pid = readFile(work / "origin.pid").strip()
      if pid.len > 0: break
    sleep(10)
  doAssert pid.len > 0, "the origin helper did not start"
  run([ip, "link", "add", "veth0", "type", "veth", "peer", "name", "veth1",
    "netns", pid])
  run([ip, "addr", "add", HostSide & "/24", "dev", "veth0"])
  run([ip, "link", "set", "veth0", "up"])
  for _ in 0 ..< 1000:
    if fileExists(work / "origin.ready"): return
    sleep(10)
  doAssert false, "the origin helper never became ready"

proc configureOriginSide*(work: string) =
  ## In the origin helper: publish its pid, wait for veth1, configure it.
  writeFile(work / "origin.pid.tmp", $getCurrentProcessId())
  moveFile(work / "origin.pid.tmp", work / "origin.pid")
  # Not /sys/class/net: sysfs shows the namespace of whoever mounted it.
  let ip = findExe("ip")
  for _ in 0 ..< 1000:
    if execCmdEx(quoteShellCommand([ip, "link", "show", "veth1"])).exitCode == 0:
      break
    sleep(10)
  run([ip, "link", "set", "lo", "up"])
  run([ip, "addr", "add", OriginSide & "/24", "dev", "veth1"])
  run([ip, "link", "set", "veth1", "up"])
