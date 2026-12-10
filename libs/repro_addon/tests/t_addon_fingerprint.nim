## Unit tests for the add-on base fingerprint: the parsers, the canonical
## text round trip, the diff, exceptions and exact ledger expectations.
##
## No mocks: the parsers are exercised on text captured from real Debian 13
## and Ubuntu 24.04 guests (the shapes ``systemctl`` and ``/proc`` really
## emit), and ``collectFingerprint`` runs against a real fixture directory
## tree in a temporary directory with ``live = false``, which reads only
## files. The live components (units, sysctl, mounts, listeners) are
## exercised end to end by the VM gates under ``tests/e2e/addon``; the
## memory-derived sysctl fields (``withoutMemoryDerived``) are a pure
## function tested here.

import std/[os, strutils, tempfiles, unittest]

import repro_addon/fingerprint

suite "fingerprint parsers":
  test "dpkg status stanzas become name:arch records":
    let text = """Package: base-files
Status: install ok installed
Priority: required
Architecture: amd64
Version: 13.8
Description: Debian base system miscellaneous files
 This package contains the basic filesystem hierarchy.

Package: jq
Status: install ok installed
Architecture: amd64
Version: 1.7.1-6
"""
    let r = parseDpkgStatus(text)
    check r.len == 2
    check r[0] == (key: "base-files:amd64", value: "13.8 install ok installed")
    check r[1].key == "jq:amd64"

  test "a stanza without Package is refused":
    expect FingerprintError:
      discard parseDpkgStatus("Status: install ok installed\nVersion: 1\n")

  test "diversions are line triples":
    let r = parseDiversions("/etc/issue.net\n/etc/issue.net.distrib\n:\n")
    check r == @[(key: "/etc/issue.net", value: "/etc/issue.net.distrib :")]
    expect FingerprintError:
      discard parseDiversions("/a\n/b\n")

  test "passwd and group drop the password field":
    check parsePasswd("root:x:0:0:root:/root:/bin/bash\n") ==
      @[(key: "user:root", value: "0:0:root:/root:/bin/bash")]
    check parseGroup("sudo:x:27:debian\n") ==
      @[(key: "group:sudo", value: "27:debian")]

  test "mountinfo drops ids and volatile mounts, numbers stacked mounts":
    let text = """22 1 254:1 / / rw,relatime shared:1 - ext4 /dev/vda1 rw,discard,errors=remount-ro
60 22 0:52 / /run/user/1000 rw,nosuid,nodev,relatime shared:300 - tmpfs tmpfs rw,size=200k
61 22 254:1 /repro/store /repro/store ro,relatime shared:1 - ext4 /dev/vda1 rw
62 61 254:1 /repro/store /repro/store rw,relatime shared:1 - ext4 /dev/vda1 rw
70 22 0:60 / /mnt/with\040space rw - tmpfs tmpfs rw
"""
    let r = parseMountinfo(text)
    check r.len == 4
    check r[0] == (key: "/", value: "ext4 /dev/vda1 rw,relatime rw,discard,errors=remount-ro")
    check r[1].key == "/repro/store"
    check r[2].key == "/repro/store#2"
    check r[3].key == "/mnt/with space"

  test "a 50%-of-RAM tmpfs reads the same on an odd and an even page count":
    # Debian 13's /tmp is size=50%: the kernel prints size= only when the
    # page count is odd (A11, the egress gate's G4 falsifier run).
    let odd = "30 22 0:40 / /tmp rw,nosuid,nodev shared:5 - tmpfs tmpfs " &
      "rw,size=1010776k,nr_inodes=1048576,inode64\n"
    let even = "30 22 0:40 / /tmp rw,nosuid,nodev shared:5 - tmpfs tmpfs " &
      "rw,nr_inodes=1048576,inode64\n"
    check parseMountinfo(odd, 2021548) == parseMountinfo(even, 2021552)
    check tmpfsHalfRamSizeOption(2021552, 4096) == ""
    check tmpfsHalfRamSizeOption(2021548, 4096) == "size=1010776k"
    # An explicit limit stays.
    let other = "30 22 0:40 / /tmp rw shared:5 - tmpfs tmpfs rw,size=512000k\n"
    check "size=512000k" in parseMountinfo(other, 2021548)[0].value
    check "size=1010776k" in parseMountinfo(odd)[0].value

  test "proc net tables keep listeners only":
    let tcp = """  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
   0: 00000000:0016 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 1 1 0000000000000000 100 0 0 10 0
   1: 0F02000A:0016 0202000A:C350 01 00000000:00000000 02:000A7B5E 00000000     0        0 2 4 0000000000000000 20 4 30 10 -1
   2: 3500007F:0035 00000000:0000 0A 00000000:00000000 00:00000000 00000000   991        0 3 1 0000000000000000 100 0 0 10 0
"""
    check parseProcNet(tcp, "tcp") ==
      @[(key: "tcp 0.0.0.0:22", value: "x1"), (key: "tcp 127.0.0.53:53", value: "x1")]
    let udp = """  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode ref pointer drops
  1: 0F02000A:0044 00000000:0000 07 00000000:00000000 00:00000000 00000000   998        0 1 2 0000000000000000 0
  2: 0F02000A:D1A3 0302000A:0035 01 00000000:00000000 00:00000000 00000000   991        0 1 2 0000000000000000 0
"""
    check parseProcNet(udp, "udp") == @[(key: "udp 10.0.2.15:68", value: "x1")]
    let tcp6 = """  sl  local_address                         remote_address                        st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
   0: 00000000000000000000000000000000:0016 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 1 1 0000000000000000 100 0 0 10 0
"""
    check parseProcNet(tcp6, "tcp6") ==
      @[(key: "tcp6 [0000:0000:0000:0000:0000:0000:0000:0000]:22", value: "x1")]

  test "systemctl tables drop runtime-only units and inactive ones":
    let files = """ssh.service                    enabled  enabled
session-3.scope                transient -
repro-addon.target             enabled  enabled
"""
    check parseListUnitFiles(files) ==
      @[(key: "ssh.service", value: "enabled"),
        (key: "repro-addon.target", value: "enabled")]
    let units = """ssh.service loaded active running OpenBSD Secure Shell server
apt-daily.service loaded inactive dead Daily apt download activities
user@0.service loaded active running User Manager for UID 0
broken.service loaded failed failed A broken service
● other.service loaded failed failed Another
session-4.scope loaded active running Session 4 of User root
"""
    check parseListUnits(units) ==
      @[(key: "ssh.service", value: "active"),
        (key: "broken.service", value: "failed"),
        (key: "other.service", value: "failed")]

  test "sysctl volatile list is exact, not a pattern":
    check isVolatileSysctl("kernel.random.uuid")
    check isVolatileSysctl("fs.binfmt_misc.status")
    check not isVolatileSysctl("kernel.random.poolsize")
    check not isVolatileSysctl("net.ipv4.ip_forward")
  test "memory-derived sysctl fields are dropped, the others kept":
    # The maximum of tcp_rmem/tcp_wmem and the whole of tcp_mem/udp_mem
    # follow the boot's free memory (MemoryDerivedSysctlFields).
    check withoutMemoryDerived("net.ipv4.tcp_rmem", "4096 131072 14894464") ==
      (true, "4096 131072 -")
    check withoutMemoryDerived("net.ipv4.tcp_rmem", "4096 131072 14894496") ==
      withoutMemoryDerived("net.ipv4.tcp_rmem", "4096 131072 14894464")
    # A change to a field that is not memory-derived still shows.
    check withoutMemoryDerived("net.ipv4.tcp_rmem", "8192 131072 1") !=
      withoutMemoryDerived("net.ipv4.tcp_rmem", "4096 131072 1")
    check withoutMemoryDerived("net.ipv4.tcp_wmem", "4096 16384 4194304") ==
      (true, "4096 16384 -")
    check not withoutMemoryDerived("net.ipv4.tcp_mem", "21816 29090 43632").keep
    check not withoutMemoryDerived("net.ipv4.udp_mem", "1 2 3").keep
    check withoutMemoryDerived("net.ipv4.ip_forward", "1") == (true, "1")
    check not withoutMemoryDerived("kernel.threads-max", "15437").keep
  test "every sysctl a stock base sizes from memory is dropped":
    # Measured 2026-11-29: on debian-12-amd64 (no add-on) each of these
    # differed between 2 GiB and 4 GiB of memory, e.g. kernel.threads-max
    # 15657 / 31243, fs.inotify.max_user_watches 15268 / 30467,
    # vm.min_free_kbytes 45056 / 67584, user.max_net_namespaces 7828 / 15621,
    # net.ipv4.tcp_mem "22692 30259 45384" / "45675 60903 91350"; and on
    # ubuntu-26.04 the tcp_rmem maximum moved between two boots at 2 GiB
    # (14894432, 14894496). The same keys moved on debian-13 and
    # ubuntu-24.04.
    for k in ["kernel.threads-max", "fs.inotify.max_user_watches",
              "fs.fanotify.max_user_marks", "fs.epoll.max_user_watches",
              "user.max_inotify_watches", "user.max_fanotify_marks",
              "user.max_net_namespaces", "user.max_user_namespaces",
              "vm.min_free_kbytes", "net.ipv4.tcp_mem", "net.ipv4.udp_mem",
              "net.ipv4.tcp_max_orphans", "net.ipv4.tcp_ehash_entries",
              "net.ipv4.udp_hash_entries", "net.ipv4.tcp_max_syn_backlog",
              "net.ipv4.tcp_max_tw_buckets"]:
      check isMemoryDerivedSysctl(k)
    check withoutMemoryDerived("net.ipv4.tcp_rmem", "4096 131072 14894432") ==
      withoutMemoryDerived("net.ipv4.tcp_rmem", "4096 131072 14894496")
    # A configuration value that did not move is still recorded.
    check not isMemoryDerivedSysctl("net.ipv4.ip_forward")
    check not isMemoryDerivedSysctl("kernel.pid_max")
  test "/dev's devtmpfs limits count only when the host configures them":
    # Measured 2026-11-29 on a stock debian-12-amd64 guest (no add-on, no
    # /etc/fstab entry for /dev, no dev.mount unit): size=1002092k,
    # nr_inodes=250523 with 2 GiB of memory and size=1999588k,
    # nr_inodes=499897 with 4 GiB; and 2026-11-27 on ubuntu-24.04,
    # size=987968k,nr_inodes=246992 and size=987964k,nr_inodes=246991 one
    # boot apart.
    let d2g = "22 30 0:5 / /dev rw,nosuid,relatime shared:2 - devtmpfs udev " &
              "rw,size=1002092k,nr_inodes=250523,mode=755,inode64"
    let d4g = d2g.replace("size=1002092k,nr_inodes=250523",
                          "size=1999588k,nr_inodes=499897")
    check parseMountinfo(d2g, defaultLimits = ["/dev"]) ==
      @[(key: "/dev", value: "devtmpfs udev rw,nosuid,relatime rw,mode=755,inode64")]
    check parseMountinfo(d2g, defaultLimits = ["/dev"]) ==
      parseMountinfo(d4g, defaultLimits = ["/dev"])
    check withoutDefaultLimits("rw,size=987968k,nr_inodes=246992,mode=755,inode64") ==
      withoutDefaultLimits("rw,size=987964k,nr_inodes=246991,mode=755,inode64")
    # Configured (an fstab line or a dev.mount unit): every option counts.
    check "size=1002092k" in parseMountinfo(d2g)[0].value
    check parseMountinfo(d2g) != parseMountinfo(d4g)
    # Only the named mount point is affected.
    let other = d2g.replace(" /dev ", " /mnt/d ")
    check "size=1002092k" in parseMountinfo(other, defaultLimits = ["/dev"])[0].value
  test "/run's tmpfs limits count only when the host configures them":
    # Measured on ubuntu-26.04-amd64 in the egress-observer gate at
    # reprobuild d091870843: /run read size=401904k before the bootstrap
    # and size=401908k a boot later, same memory (systemd mounts /run with
    # size=20%; MemTotal itself moved between 2009520 and 2009528 kB on two
    # boots of a stock guest).
    let r1 = "25 22 0:24 / /run rw,nosuid,nodev,noexec,relatime shared:5 - " &
             "tmpfs tmpfs rw,size=401904k,nr_inodes=819200,mode=755,inode64"
    let r2 = r1.replace("size=401904k", "size=401908k")
    check parseMountinfo(r1, 2009520, 4096, ["/run"]) ==
      parseMountinfo(r2, 2009528, 4096, ["/run"])
    check parseMountinfo(r1, defaultLimits = ["/run"])[0].value ==
      "tmpfs tmpfs rw,nosuid,nodev,noexec,relatime rw,mode=755,inode64"
    # A /run the host configures keeps its limits, and so their change.
    check parseMountinfo(r1) != parseMountinfo(r2)
    # A tmpfs elsewhere keeps an explicit size= whatever the list says.
    let elsewhere = r1.replace(" /run ", " /srv/cache ")
    check "size=401904k" in parseMountinfo(elsewhere, defaultLimits = ["/run"])[0].value
  test "the stock bases' /run, /dev/shm, /run/lock and /tmp limits, as measured":
    # Measured 2026-12-07 on stock guests (no add-on, no fstab entry, no
    # administrator's mount unit) at 2 GiB and 4 GiB of memory
    # (experiment probe, never landed; reprobuild a642e06105's test bed):
    # /run follows memory on every base; /tmp (Debian 13's and Ubuntu
    # 26.04's vendor tmp.mount, size=50%) prints its size only on an odd
    # page count; /run/lock is the vendor's fixed 5 MiB.
    proc ln(mp, opts: string): string =
      "25 22 0:24 / " & mp & " rw,nosuid,nodev shared:5 - tmpfs tmpfs " & opts
    let pairs = [
      ("/run", "rw,size=202704k,mode=755,inode64", "rw,size=402204k,mode=755,inode64"),         # debian-12
      ("/run", "rw,size=202156k,mode=755,inode64", "rw,size=401656k,mode=755,inode64"),         # debian-13
      ("/run", "rw,size=201484k,mode=755,inode64", "rw,size=400984k,mode=755,inode64"),         # ubuntu-24.04
      ("/run", "rw,size=401908k,nr_inodes=819200,mode=755,inode64",
               "rw,size=800908k,nr_inodes=819200,mode=755,inode64"),                            # ubuntu-26.04
      ("/tmp", "rw,nr_inodes=1048576,inode64",
               "rw,size=2008276k,nr_inodes=1048576,inode64"),                                   # debian-13
      ("/tmp", "rw,nr_inodes=1048576,inode64,usrquota",
               "rw,size=2002268k,nr_inodes=1048576,inode64,usrquota"),                          # ubuntu-26.04
      ("/dev/shm", "rw,inode64", "rw,inode64"),
      ("/run/lock", "rw,size=5120k,inode64", "rw,size=5120k,inode64")]
    let all = ["/dev", "/run", "/dev/shm", "/run/lock", "/tmp"]
    for (mp, at2, at4) in pairs:
      let a = parseMountinfo(ln(mp, at2), defaultLimits = all)
      let b = parseMountinfo(ln(mp, at4), defaultLimits = all)
      check a == b
      check "size=" notin a[0].value and "nr_inodes=" notin a[0].value
    # The same lines from a host that configures them keep what moved.
    check parseMountinfo(ln("/run", pairs[0][1])) != parseMountinfo(ln("/run", pairs[0][2]))
  test "every default-sized mount point is listed with its unit":
    var points: seq[string]
    for (mp, unit) in DefaultSizedMounts:
      points.add(mp)
      # systemd.mount(5): the unit is named after the escaped path.
      check unit == (if mp == "/": "-" else: mp[1 .. ^1].replace("/", "-")) & ".mount"
    check points == @["/dev", "/run", "/dev/shm", "/run/lock", "/tmp"]
  test "an fstab entry or a mount-extra for the point is recognised, a comment or another mount is not":
    check fstabMounts("devtmpfs /dev devtmpfs size=4m,mode=755 0 0\n", "/dev")
    check not fstabMounts("# devtmpfs /dev devtmpfs size=4m 0 0\n" &
                          "UUID=x / ext4 defaults 0 1\n", "/dev")
    check not fstabMounts("tmpfs /dev/shm tmpfs defaults 0 0\n", "/dev")
    check fstabMounts("tmpfs /dev/shm tmpfs defaults 0 0\n", "/dev/shm")
    check fstabMounts("tmpfs  /tmp  tmpfs  size=2g  0 0\n", "/tmp")
    check cmdlineMounts("BOOT_IMAGE=/vmlinuz ro systemd.mount-extra=tmpfs:/tmp:tmpfs:size=1g quiet", "/tmp")
    check not cmdlineMounts("ro systemd.mount-extra=tmpfs:/tmp:tmpfs:size=1g", "/run")
    check not cmdlineMounts("ro quiet devtmpfs.mount=1", "/dev")
  test "only an administrator's unit, drop-in, fstab line or command line configures a mount":
    let root = createTempDir("fp-mnt-", "")
    defer: removeDir(root)
    createDir(root / "etc")
    createDir(root / "proc")
    writeFile(root / "etc/fstab", "UUID=x / ext4 defaults 0 1\n")
    writeFile(root / "proc/cmdline", "ro quiet\n")
    check unconfiguredDefaultMounts(root) == @["/dev", "/run", "/dev/shm", "/run/lock", "/tmp"]
    # The distribution's own unit is the default, not configuration
    # (Debian 13 ships tmp.mount with size=50%).
    createDir(root / "usr/lib/systemd/system")
    writeFile(root / "usr/lib/systemd/system/tmp.mount", "[Mount]\nOptions=size=50%\n")
    check not mountConfigured("/tmp", "tmp.mount", root)
    # An administrator's drop-in, unit or fstab line is.
    createDir(root / "etc/systemd/system/dev.mount.d")
    check mountConfigured("/dev", "dev.mount", root)
    createDir(root / "run/systemd/system")
    writeFile(root / "run/systemd/system/run-lock.mount", "[Mount]\n")
    check mountConfigured("/run/lock", "run-lock.mount", root)
    writeFile(root / "etc/fstab", "UUID=x / ext4 defaults 0 1\ntmpfs /dev/shm tmpfs size=1g 0 0\n")
    writeFile(root / "proc/cmdline", "ro systemd.mount-extra=tmpfs:/tmp:tmpfs:size=1g\n")
    check unconfiguredDefaultMounts(root) == @["/run"]
    # Unreadable counts as configured: nothing is dropped on a guess.
    removeFile(root / "proc/cmdline")
    check mountConfigured("/run", "run.mount", root)

suite "canonical text, diff and expectations":
  proc sample(): Fingerprint =
    result.add(fcEtc, "/etc/b", "f 0644 0:0 sha256:bb")
    result.add(fcEtc, "/etc/a\tweird", "f 0644 0:0 sha256:aa")
    result.add(fcDpkgStatus, "jq:amd64", "1.7 install ok installed")
    result.normalise()

  test "render is sorted and round-trips through parse":
    let fp = sample()
    let text = fp.render()
    check text.startsWith(FingerprintHeader & "\n")
    check text.splitLines()[1].startsWith("dpkg-status")
    check parseFingerprint(text).render() == text

  test "duplicate keys are refused":
    var fp: Fingerprint
    fp.add(fcEtc, "/etc/x", "1")
    fp.add(fcEtc, "/etc/x", "2")
    expect FingerprintError:
      fp.normalise()

  test "diff reports added, removed and changed records":
    let a = sample()
    var b = sample()
    b.records[0].value = "1.8 install ok installed"     # changed
    b.records.delete(1)                                  # removed /etc/a…
    b.add(fcListeners, "tcp 0.0.0.0:8080", "x1")         # added
    b.normalise()
    let d = diff(a, b)
    check d.len == 3
    check d[0].op == doChanged and d[0].component == fcDpkgStatus
    check d[1].op == doRemoved and d[1].key == "/etc/a\tweird"
    check d[2].op == doAdded and d[2].component == fcListeners
    check diff(a, a).len == 0

  test "exceptions drop only what they name":
    var a, b: Fingerprint
    a.normalise()
    b.add(fcAccounts, "user:repro-svc", "999:999::/:/usr/sbin/nologin")
    b.add(fcAccounts, "user:intruder", "0:0::/:/bin/sh")
    b.normalise()
    let rest = applyExceptions(diff(a, b), [parseExceptionRule("accounts:user:repro-*")])
    check rest.len == 1 and rest[0].key == "user:intruder"
    expect FingerprintError:
      discard parseExceptionRule("no-colon")

  test "expectations must match the diff exactly":
    var a, b: Fingerprint
    a.normalise()
    b.add(fcEtc, "/etc/repro", "d 0755 0:0")
    b.add(fcMounts, "/repro/store", "ext4 /dev/vda1 ro rw")
    b.normalise()
    let d = diff(a, b)
    let exact = parseExpectations("+ etc\t/etc/repro\td 0755 0:0\n+ mounts\t/repro/store\t*\n")
    check matchExpectations(d, exact).ok
    let missingOne = parseExpectations("+ etc\t/etc/repro\td 0755 0:0\n")
    let r1 = matchExpectations(d, missingOne)
    check not r1.ok and r1.unexpected.len == 1
    let wrongValue = parseExpectations("+ etc\t/etc/repro\td 0700 0:0\n+ mounts\t/repro/store\t*\n")
    check matchExpectations(d, wrongValue).mismatched.len == 1
    let extra = parseExpectations("+ etc\t/etc/repro\td 0755 0:0\n+ mounts\t/repro/store\t*\n+ etc\t/etc/zz\t*\n")
    check matchExpectations(d, extra).missing.len == 1

  test "glob matching":
    check globMatch("user:repro-*", "user:repro-a")
    check not globMatch("user:repro-*", "user:other")
    check globMatch("*", "")
    check globMatch("a?c", "abc")

  test "every exclusion feeds the exclusion set the header names":
    let t = exclusionSetText()
    for k in VolatileSysctlKeys: check ("VolatileSysctlKeys\t" & k & "\n") in t
    for p in VolatileSysctlPrefixes:
      check ("VolatileSysctlPrefixes\t" & p & "\n") in t
    for p in VolatileMountPrefixes:
      check ("VolatileMountPrefixes\t" & p & "\n") in t
    for s in VolatileUnitSuffixes: check ("VolatileUnitSuffixes\t" & s & "\n") in t
    for u in VolatileActiveUnits: check ("VolatileActiveUnits\t" & u & "\n") in t
    for p in VolatileUnitPrefixes: check ("VolatileUnitPrefixes\t" & p & "\n") in t
    for m in MemoryDerivedSysctlFields:
      check ("MemoryDerivedSysctlFields\t" & m.key & " ") in t
    for (mp, unit) in DefaultSizedMounts:
      check ("DefaultSizedMounts\t" & mp & " " & unit & "\n") in t
    for d in OperatorUnitDirs: check ("OperatorUnitDirs\t" & d & "\n") in t
    for r in ExclusionRules: check ("ExclusionRules\t" & r & "\n") in t
    check "MemoryDerivedSysctlFields\tnet.ipv4.tcp_rmem 3\n" in t
    check "MemoryDerivedSysctlFields\tnet.ipv4.tcp_mem *\n" in t
    check ExclusionSetId == "sha256:" & sha256Hex(t)
    check FingerprintHeader ==
      "# repro-addon-fingerprint v2 exclusions=" & ExclusionSetId

suite "collection from a fixture tree":
  test "file-backed components, deterministic":
    let root = getTempDir() / ("t_addon_fp_" & $getCurrentProcessId())
    removeDir(root)
    createDir(root / "etc/sub")
    createDir(root / "var/lib/dpkg")
    writeFile(root / "etc/passwd", "root:x:0:0:root:/root:/bin/bash\n")
    writeFile(root / "etc/group", "root:x:0:\n")
    writeFile(root / "etc/sub/conf", "hello\n")
    createSymlink("sub/conf", root / "etc/link")
    writeFile(root / "var/lib/dpkg/status",
      "Package: a\nStatus: install ok installed\nArchitecture: all\nVersion: 1\n")
    defer: removeDir(root)
    let opts = CollectOptions(root: root, live: false)
    let one = collectFingerprint(opts).render()
    let two = collectFingerprint(opts).render()
    check one == two
    check "etc\t/etc/link\tl " in one
    check "-> sub/conf" in one
    check "sha256:5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03" in one
    check "dpkg-status\ta:all\t1 install ok installed" in one
    check "addon-roots\t/repro\tabsent" in one
    # A change is visible.
    writeFile(root / "etc/sub/conf", "changed\n")
    let three = collectFingerprint(opts)
    let d = diff(parseFingerprint(one), three)
    check d.len == 1 and d[0].key == "/etc/sub/conf" and d[0].op == doChanged
