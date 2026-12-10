## ``os.hostname`` on Linux keeps ``/etc/hosts`` naming the hostname.
##
## Debian-family hosts (Raspberry Pi OS among them) map the machine's own
## name to ``127.0.1.1`` in ``/etc/hosts``. The driver set the new name
## with ``hostnamectl set-hostname`` and left that line naming the old
## one, so the new name no longer resolved and every ``sudo`` printed
## ``unable to resolve host <name>``. The resource now replaces the old
## name on the ``127.0.1.1`` line, or adds the line when the host maps
## its name nowhere, and its observation reports a host whose
## ``/etc/hosts`` does not name the hostname as drifted, so a host renamed
## before this fix converges on its next apply.
##
## *How.* The real driver (``applyPosixOsHostname`` /
## ``observePosixOsHostname``) runs in a forked child that enters a new
## user and mount namespace (where it is root over its own files only)
## and mounts a tmpfs over ``/etc``, so ``/etc/hosts`` is the real path
## and nothing on the host is touched.
##
## *Mocking.* ``hostnamectl`` and ``hostname`` are stand-ins first on
## ``PATH``: they keep the "current hostname" in a file, because setting
## the real one needs systemd-hostnamed. Everything the driver does to
## ``/etc/hosts`` is real.

import std/[os, posix, strutils, unittest]

import repro_elevation/errors
import repro_elevation/operations
import repro_elevation/posix_system_driver

when defined(linux):
  proc c_unshare(flags: cint): cint {.importc: "unshare", header: "<sched.h>".}
  proc c_mount(src, target, fstype: cstring; flags: culong;
               data: cstring): cint {.importc: "mount", header: "<sys/mount.h>".}

  const
    CloneNewUser = 0x1000_0000.cint
    CloneNewNs = 0x0002_0000.cint
    MsRec = 16384.culong
    MsPrivate = (1 shl 18).culong
    NamespacesUnavailable = 77
    Hosts = "/etc/hosts"

  let work = getTempDir() / ("repro-os-hostname-etc-hosts-" &
    $getCurrentProcessId())
  let stateFile = work / "current-hostname"
  let fakeBin = work / "bin"

  proc installFakeTools() =
    createDir(fakeBin)
    writeFile(fakeBin / "hostnamectl",
      "#!/bin/sh\n" &
      "[ \"$1\" = set-hostname ] || exit 2\n" &
      "printf '%s\\n' \"$2\" > " & quoteShell(stateFile) & "\n")
    writeFile(fakeBin / "hostname",
      "#!/bin/sh\ncat " & quoteShell(stateFile) & "\n")
    for tool in ["hostnamectl", "hostname"]:
      setFilePermissions(fakeBin / tool,
        {fpUserRead, fpUserWrite, fpUserExec, fpGroupRead, fpGroupExec,
         fpOthersRead, fpOthersExec})

  proc hostnameOp(name: string): PrivilegedOperation =
    PrivilegedOperation(kind: pokOsHostname, address: "os.hostname:" & name,
      hostnameName: name)

  proc fail(msg: string) {.noreturn.} =
    stderr.writeLine("namespace case failed: " & msg)
    exitnow(1)

  proc ensure(cond: bool; msg: string) =
    if not cond: fail(msg)

  proc enterThrowawayEtc() =
    ## Become root of a new user namespace and put a tmpfs over ``/etc``
    ## in a private mount namespace.
    let uid = getuid()
    let gid = getgid()
    if c_unshare(CloneNewUser or CloneNewNs) != 0:
      stderr.writeLine("unshare(CLONE_NEWUSER|CLONE_NEWNS): " &
        osErrorMsg(osLastError()))
      exitnow(NamespacesUnavailable)
    writeFile("/proc/self/setgroups", "deny")
    writeFile("/proc/self/uid_map", "0 " & $uid & " 1")
    writeFile("/proc/self/gid_map", "0 " & $gid & " 1")
    ensure c_mount(nil, "/", nil, MsRec or MsPrivate, nil) == 0, "make / private"
    ensure c_mount("tmpfs", "/etc", "tmpfs", 0, "mode=0755") == 0,
      "mount tmpfs on /etc: " & osErrorMsg(osLastError())
    putEnv("PATH", fakeBin & ":" & getEnv("PATH"))

  proc inThrowawayEtc(body: proc ()): int =
    ## Run ``body`` in a forked child over a fresh ``/etc``; its exit status.
    createDir(work)
    defer: removeDir(work)
    installFakeTools()
    let pid = fork()
    if pid == 0:
      try:
        enterThrowawayEtc()
        body()
      except CatchableError as e:
        fail($e.name & ": " & e.msg)
      exitnow(0)
    var status: cint
    discard waitpid(pid, status, 0)
    if WIFEXITED(status): int(WEXITSTATUS(status)) else: -1

  template etcCase(body: untyped): int =
    ## Run ``body`` as root over a throwaway ``/etc`` and return the
    ## child's exit status: 0 when every ``ensure`` held. On a kernel that
    ## refuses an unprivileged user namespace the enclosing test is
    ## skipped here, with the reason, and the status is
    ## ``NamespacesUnavailable``; the test then checks for either.
    let rc = inThrowawayEtc(proc () = body)
    if rc == NamespacesUnavailable:
      skip("this kernel refuses an unprivileged user namespace, so " &
           "the driver cannot be run as root over a throwaway /etc")
    rc

  proc setCurrentHostname(name: string) =
    writeFile(stateFile, name & "\n")

  proc mode(path: string): int =
    var st: Stat
    doAssert lstat(path.cstring, st) == 0, path
    int(st.st_mode) and 0o7777

  proc inode(path: string): Ino =
    var st: Stat
    doAssert lstat(path.cstring, st) == 0, path
    st.st_ino

  proc show(s: string): string = s.escape()

  const RaspberryPiOsHosts =
    "127.0.0.1\tlocalhost\n" &
    "::1\t\tlocalhost ip6-localhost ip6-loopback\n" &
    "ff02::1\t\tip6-allnodes\n" &
    "ff02::2\t\tip6-allrouters\n" &
    "\n" &
    "127.0.1.1\traspberrypi\n"

  suite "os.hostname keeps /etc/hosts naming the hostname (Linux)":
    test "a rename replaces the old name on the 127.0.1.1 line":
      let rc = etcCase:
        writeFile(Hosts, RaspberryPiOsHosts)
        setFilePermissions(Hosts, {fpUserRead, fpUserWrite, fpGroupRead,
                                   fpOthersRead})
        setCurrentHostname("raspberrypi")
        discard applyPosixOsHostname(hostnameOp("rpi2"))
        let want = RaspberryPiOsHosts.replace("127.0.1.1\traspberrypi",
                                              "127.0.1.1\trpi2")
        let got = readFile(Hosts)
        ensure got == want, "/etc/hosts is " & show(got)
        ensure mode(Hosts) == 0o644, "mode " & toOct(mode(Hosts), 4)
        for f in walkDir("/etc"):
          ensure f.path == Hosts, "left behind: " & f.path
      check rc in [0, NamespacesUnavailable]

    test "a host that maps its name nowhere gains a 127.0.1.1 line":
      let rc = etcCase:
        writeFile(Hosts, "127.0.0.1\tlocalhost\n::1\tlocalhost\n")
        setCurrentHostname("raspberrypi")
        discard applyPosixOsHostname(hostnameOp("rpi2"))
        let got = readFile(Hosts)
        ensure got == "127.0.0.1\tlocalhost\n127.0.1.1\trpi2\n" &
          "::1\tlocalhost\n", "/etc/hosts is " & show(got)
      check rc in [0, NamespacesUnavailable]

    test "a qualified alias keeps its domain, a comment stays":
      let rc = etcCase:
        writeFile(Hosts, "127.0.0.1 localhost\n" &
          "127.0.1.1\traspberrypi.lan raspberrypi # set by the installer\n")
        setCurrentHostname("raspberrypi")
        discard applyPosixOsHostname(hostnameOp("rpi2"))
        let got = readFile(Hosts)
        ensure got == "127.0.0.1 localhost\n" &
          "127.0.1.1\trpi2.lan rpi2 # set by the installer\n",
          "/etc/hosts is " & show(got)
      check rc in [0, NamespacesUnavailable]

    test "a host renamed before, with /etc/hosts stale, is drift and heals":
      let rc = etcCase:
        writeFile(Hosts, RaspberryPiOsHosts)
        setCurrentHostname("rpi2")
        let op = hostnameOp("rpi2")
        let desired = posixSystemDesiredDigestHex(op)
        ensure observePosixOsHostname(op).digestHex != desired,
          "a stale /etc/hosts was observed as converged"
        let post = applyPosixOsHostname(op)
        ensure post.digestHex == desired, "post-apply digest"
        ensure observePosixOsHostname(op).digestHex == desired,
          "the healed host is still observed as drifted"
        let got = readFile(Hosts)
        ensure "127.0.1.1\trpi2\n" in got and "raspberrypi" notin got,
          "/etc/hosts is " & show(got)
      check rc in [0, NamespacesUnavailable]

    test "a converged /etc/hosts is not rewritten":
      let rc = etcCase:
        let converged = RaspberryPiOsHosts.replace("raspberrypi", "rpi2")
        writeFile(Hosts, converged)
        setCurrentHostname("rpi2")
        let before = inode(Hosts)
        discard applyPosixOsHostname(hostnameOp("rpi2"))
        ensure readFile(Hosts) == converged, "content changed"
        ensure inode(Hosts) == before, "the file was replaced"
      check rc in [0, NamespacesUnavailable]

    test "a link as /etc/hosts is refused and its target is untouched":
      let rc = etcCase:
        let victim = work / "victim"
        writeFile(victim, RaspberryPiOsHosts)
        createSymlink(victim, Hosts)
        setCurrentHostname("raspberrypi")
        var why = ""
        try:
          discard applyPosixOsHostname(hostnameOp("rpi2"))
        except EProtocol as e:
          why = e.msg
        ensure "symbolic link" in why and Hosts in why,
          "not refused: " & show(why)
        ensure readFile(victim) == RaspberryPiOsHosts, "the target changed"
        ensure symlinkExists(Hosts), "the link went away"
      check rc in [0, NamespacesUnavailable]

    test "how other /etc/hosts shapes are rewritten, or left alone":
      # (file, current hostname, declared hostname, file after the apply)
      const cases = [
        # NixOS maps the hostname to 127.0.0.2, Arch to 127.0.0.1: left alone.
        ("127.0.0.1 localhost\n127.0.0.2 rpi2\n::1 localhost\n",
         "raspberrypi", "rpi2",
         "127.0.0.1 localhost\n127.0.0.2 rpi2\n::1 localhost\n"),
        ("127.0.0.1\tlocalhost rpi2.lan rpi2\n", "rpi2", "rpi2",
         "127.0.0.1\tlocalhost rpi2.lan rpi2\n"),
        # Names compare without case; the declared spelling is written.
        ("127.0.1.1\tRPI2\n", "raspberrypi", "rpi2", "127.0.1.1\tRPI2\n"),
        ("127.0.1.1 RaspberryPi\n", "raspberrypi", "Rpi2",
         "127.0.1.1 Rpi2\n"),
        # An empty file, or one without a final newline, gains the line.
        ("", "raspberrypi", "rpi2", "127.0.1.1\trpi2\n"),
        ("127.0.0.1 localhost", "raspberrypi", "rpi2",
         "127.0.0.1 localhost\n127.0.1.1\trpi2\n"),
        # A commented-out 127.0.1.1 line is not the host's line.
        ("#127.0.1.1 raspberrypi\n", "raspberrypi", "rpi2",
         "#127.0.1.1 raspberrypi\n127.0.1.1\trpi2\n")]
      let rc = etcCase:
        for (before, current, declared, after) in cases:
          writeFile(Hosts, before)
          setCurrentHostname(current)
          discard applyPosixOsHostname(hostnameOp(declared))
          let got = readFile(Hosts)
          ensure got == after, show(before) & " became " & show(got) &
            ", not " & show(after)
      check rc in [0, NamespacesUnavailable]
