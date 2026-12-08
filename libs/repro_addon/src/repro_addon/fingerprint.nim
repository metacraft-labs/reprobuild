## The base fingerprint of a distribution-managed host.
##
## Add-on mode's central promise is "do no harm": bootstrapping the add-on,
## applying generations and uninstalling it leaves the base exactly as it
## was, apart from an enumerated list of exceptions. That promise is only
## testable if "the base" is something a program can record and compare.
## This module records it.
##
## A fingerprint is a sorted set of ``(component, key, value)`` records.
## Each component is one observable aspect of the host:
##
## ==================  ====================================================
## ``dpkg-status``     one record per installed package (``name:arch``),
##                     valued by version and dpkg status
## ``etc``             one record per inode under ``/etc``: type, mode,
##                     owner and the SHA-256 of a file's bytes or a link's
##                     target. Modification times are deliberately not
##                     recorded: they change on every rewrite of identical
##                     bytes and say nothing about the base's behaviour.
## ``unit-files``      every unit file systemd knows, valued by its
##                     enablement state (``list-unit-files``)
## ``active-units``    every loaded unit whose ActiveState is ``active`` or
##                     ``failed``
## ``accounts``        ``/etc/passwd`` and ``/etc/group`` entries, parsed
## ``sysctl``          every readable value under ``/proc/sys``
## ``mounts``          ``/proc/self/mountinfo``, keyed by mount point
## ``diversions``      ``/var/lib/dpkg/diversions``
## ``listeners``       listening TCP and bound, unconnected UDP sockets
## ``addon-roots``     whether the add-on's own roots (``/repro``,
##                     ``/var/lib/repro``) exist, and what they are
## ``nftables``        the names of the host's nftables tables
## ``pacman-local``    (Arch) one record per installed package of pacman's
##                     local database: its version and the SHA-256 of its
##                     ``files`` entry (``%FILES%``, ``%BACKUP%`` with the
##                     packaged MD5s); it replaces ``dpkg-status`` and
##                     ``diversions``, which an Arch base does not have
## ``btrfs-subvolumes`` (btrfs roots) path, id and parent id of every
##                     subvolume, less the snapper snapshots the add-on did
##                     not create
## ``omarchy-hooks``   (Omarchy) every inode under the ``omarchyAccount``'s
##                     ``~/.config/omarchy/hooks``, recorded as ``etc`` is
## ==================  ====================================================
##
## The Arch components are spec ReproOS-Add-On-Mode §12.2 *On Arch*.
##
## *Determinism.* The same host in the same state produces byte-identical
## output: records are sorted bytewise, the text is locale-independent, and
## the few values the kernel or systemd change on their own between two
## reads (entropy counters, a per-read random UUID, the dentry cache size,
## on-demand mounts, …) are excluded by an explicit, enumerated list below,
## each entry with its reason. Nothing is excluded by pattern guesswork: a
## volatile value that is not on the list makes two baseline fingerprints
## differ, which the gates check first, so an incomplete list is a loud
## test-bed failure rather than a silently weakened comparison.
##
## *Read-only.* Collecting a fingerprint writes nothing: it reads files and
## ``/proc``, and runs ``systemctl list-unit-files`` / ``list-units``, both
## of which only query PID 1.

import std/[algorithm, os, posix, sets, strutils, tables]

import nimcrypto/[hash, sha2]

import ./host_exec
import ./nft_tables
import ./linux_fs
import ./omarchy
import ./pacman_db
import ./snapper_userdata
import ./mutations

type
  FingerprintComponent* = enum
    fcDpkgStatus = "dpkg-status"
    fcEtc = "etc"
    fcUnitFiles = "unit-files"
    fcActiveUnits = "active-units"
    fcAccounts = "accounts"
    fcSysctl = "sysctl"
    fcMounts = "mounts"
    fcDiversions = "diversions"
    fcListeners = "listeners"
    fcAddonRoots = "addon-roots"
    fcNftables = "nftables"
      ## The NAMES of the host's nftables tables (``<family> <name>`` ->
      ## ``table``), never their rules: what the add-on's egress observer
      ## adds and uninstall removes. A host whose ruleset cannot be listed
      ## records why, once, so two reads still compare equal.
    fcPacmanLocal = "pacman-local"
      ## Arch: ``<name>`` -> ``<version> files-sha256:<hex>`` per package of
      ## ``/var/lib/pacman/local``.
    fcBtrfsSubvolumes = "btrfs-subvolumes"
      ## btrfs roots: ``<path>`` -> ``id <id> parent <id>`` from ``btrfs
      ## subvolume list -a /`` (read as root), less the snapper snapshots
      ## whose userdata carries no ``repro-addon`` key (§13 decision 100).
    fcOmarchyHooks = "omarchy-hooks"
      ## Omarchy: every inode under the account's hook directory.

  FingerprintRecord* = object
    component*: FingerprintComponent
    key*: string
    value*: string

  Fingerprint* = object
    ## Sorted by ``(component, key)``; keys are unique per component.
    records*: seq[FingerprintRecord]
    exclusionsDigest*: string
      ## The digest of the exclusion set the collector applied
      ## (``exclusionSetDigest``), written as the file's second header line
      ## (``# exclusions sha256:<digest>``; spec §13 decision 205). "" for
      ## a file written before the line existed (a v1 file without it),
      ## which stays readable.

  DiffOp* = enum
    doAdded = "+"
    doRemoved = "-"
    doChanged = "~"

  DiffEntry* = object
    op*: DiffOp
    component*: FingerprintComponent
    key*: string
    before*: string       ## "" for an added record
    after*: string        ## "" for a removed record

  Expectation* = object
    ## One record the caller expects in a diff (a ledger-derived delta).
    ## ``value`` is matched against the record's ``after`` value (for
    ## ``doAdded`` / ``doChanged``) or ``before`` (for ``doRemoved``);
    ## ``"*"`` matches any value. An ``optional`` expectation is one the
    ## diff MAY carry: it is never missing, and its ``key`` may be a glob
    ## (``net.ipv4.conf.*.forwarding``), so a side effect whose exact keys
    ## the add-on cannot enumerate (the kernel propagating a forwarding
    ## switch to every interface) is accounted for without being invented.
    op*: DiffOp
    component*: FingerprintComponent
    key*: string
    value*: string
    optional*: bool
    pathSuffix*: bool
      ## Not optional, and ``key`` names the last segments of a path whose
      ## leading part the expecter cannot know (``repro`` for ``/repro``'s
      ## subvolume, listed as ``repro`` on a root that is the top-level
      ## subvolume and as ``@/repro`` under Omarchy's ``@``): exactly one
      ## diff entry whose key is ``key`` or ends in ``/<key>`` must match,
      ## with the expected op and value.

  ExceptionRule* = object
    ## An enumerated, permitted difference: ``component`` plus a key glob
    ## (``*`` matches any run of characters, ``?`` one character).
    component*: FingerprintComponent
    keyGlob*: string

  FingerprintError* = object of CatchableError

  CollectOptions* = object
    ## ``root`` is prepended to every FILE the collector reads, so the
    ## file-backed components can be exercised against a fixture tree.
    ## The live components (units, sysctl, mounts, listeners) describe the
    ## running kernel and PID 1 and are collected only when ``live`` is
    ## true.
    root*: string
    live*: bool
    omarchyAccount*: string
      ## The account whose ``~/.config/omarchy/hooks`` the ``omarchy-hooks``
      ## component records (its home read from ``<root>/etc/passwd``); ""
      ## records none. The account is the profile's ``omarchyAccount``.

const
  FingerprintHeader* = "# repro-addon-fingerprint v1"
  ExclusionsHeaderPrefix* = "# exclusions sha256:"
    ## The second header line: the SHA-256 of the canonical text of every
    ## exclusion list the collector applied (``exclusionSetText``). Two
    ## fingerprints compare record by record only when it is the same
    ## (spec §13 decision 205); ``fingerprint diff`` refuses otherwise.

  AddonRootPaths* = ["/repro", "/var/lib/repro", "/run/repro"]
    ## The add-on's own roots outside ``/etc`` (``/etc/repro`` is covered
    ## by the ``etc`` component).

  VolatileSysctlKeys* = [
    # Each of these changes between two reads on an idle host; none is
    # configuration. They are the only sysctl values excluded.
    "kernel.random.uuid",            # a fresh random UUID on every read
    "kernel.random.boot_id",         # differs per boot by definition
    "net.ipv4.tcp_fastopen_key",     # a random key the kernel draws at
                                     # every boot (measured: differs across
                                     # every reboot of the A5 reset gate)
    "vm.user_reserve_kbytes",        # sized from the free memory at boot
                                     # (mm/util.c init_user_reserve), so it
                                     # moves with what booting allocated
    "kernel.random.entropy_avail",   # entropy pool fill level
    "kernel.ns_last_pid",            # last PID allocated
    "kernel.pty.nr",                 # number of open ptys (each SSH session)
    "kernel.perf_event_max_sample_rate", # lowered by the kernel itself when
                                     # perf interrupts run long
    "fs.dentry-state",               # dentry cache occupancy
    "fs.inode-nr",                   # inode cache occupancy
    "fs.inode-state",                # inode cache occupancy
    "fs.file-nr",                    # open file handles
    "fs.aio-nr",                     # in-flight AIO requests
    "net.netfilter.nf_conntrack_count", # live connection-tracking entries
    "fs.quota.allocated_dquots", "fs.quota.cache_hits", "fs.quota.drops",
    "fs.quota.free_dquots", "fs.quota.lookups", "fs.quota.reads",
    "fs.quota.syncs", "fs.quota.writes", # quota statistics counters
  ]

  MemoryDerivedSysctlFields* = [
    # Fields the kernel sizes from the memory it finds free at boot
    # (https://docs.kernel.org/networking/ip-sysctl.html): ``tcp_mem`` and
    # ``udp_mem`` are "calculated at boot time from amount of available
    # memory"; the maximum of ``tcp_rmem`` and ``tcp_wmem`` (their third
    # field) defaults to a value "depending on RAM size". So they move with
    # the guest's memory and, where the kernel's cap is above what that
    # memory gives (Ubuntu 26.04's kernel), between two boots of the same
    # host: measured 2026-11-27 on a stock ubuntu-26.04 guest, no add-on,
    # ``tcp_rmem``'s maximum 14894464 at one boot and 14894496 at the next.
    # Only these fields are dropped (1-based; empty: the whole value); a
    # change to any other field still counts. The cost: a profile that
    # changes only these fields is not seen by the fingerprint.
    (key: "net.ipv4.tcp_rmem", fields: @[3]),
    (key: "net.ipv4.tcp_wmem", fields: @[3]),
    (key: "net.ipv4.tcp_mem", fields: newSeq[int]()),
    (key: "net.ipv4.udp_mem", fields: newSeq[int]()),
    # The default maximum number of threads, sized from the total RAM
    # pages at boot (kernel/fork.c ``set_max_threads``;
    # https://docs.kernel.org/admin-guide/sysctl/kernel.html#threads-max).
    # Measured 2026-11-27 on ubuntu-24.04: 15437 before a bootstrap, 15436
    # after the uninstall, a boot later.
    (key: "kernel.threads-max", fields: newSeq[int]()),
    # Every other value a stock base sizes from its memory at boot, found by
    # comparing a full `sysctl -a` of each base of the matrix (debian-12,
    # debian-13, ubuntu-24.04, ubuntu-26.04; no add-on) at 2 and 4 GiB on
    # 2026-11-29: each of these moved with the memory. The kernel documents
    # them as sized from memory: fs.epoll.max_user_watches ("4% of the
    # available low memory", admin-guide/sysctl/fs.html), the inotify and
    # fanotify limits (scaled to RAM since Linux 5.11 and 6.x;
    # fs/notify/inotify/inotify_user.c, fs/notify/fanotify/fanotify_user.c),
    # the user-namespace limits (max_threads / 2, kernel/ucount.c),
    # vm.min_free_kbytes (admin-guide/sysctl/vm.html), and the TCP/UDP hash
    # and queue sizes (networking/ip-sysctl.html). A change between two
    # boots of one host at the same memory is rarer for these than for the
    # tcp_rmem maximum or threads-max, but a memory change moves them all.
    (key: "fs.epoll.max_user_watches", fields: newSeq[int]()),
    (key: "fs.fanotify.max_user_marks", fields: newSeq[int]()),
    (key: "fs.inotify.max_user_watches", fields: newSeq[int]()),
    (key: "user.max_fanotify_marks", fields: newSeq[int]()),
    (key: "user.max_inotify_watches", fields: newSeq[int]()),
    (key: "user.max_cgroup_namespaces", fields: newSeq[int]()),
    (key: "user.max_ipc_namespaces", fields: newSeq[int]()),
    (key: "user.max_mnt_namespaces", fields: newSeq[int]()),
    (key: "user.max_net_namespaces", fields: newSeq[int]()),
    (key: "user.max_pid_namespaces", fields: newSeq[int]()),
    (key: "user.max_time_namespaces", fields: newSeq[int]()),
    (key: "user.max_user_namespaces", fields: newSeq[int]()),
    (key: "user.max_uts_namespaces", fields: newSeq[int]()),
    (key: "vm.min_free_kbytes", fields: newSeq[int]()),
    (key: "net.ipv4.tcp_ehash_entries", fields: newSeq[int]()),
    (key: "net.ipv4.tcp_max_orphans", fields: newSeq[int]()),
    (key: "net.ipv4.tcp_max_syn_backlog", fields: newSeq[int]()),
    (key: "net.ipv4.tcp_max_tw_buckets", fields: newSeq[int]()),
    (key: "net.ipv4.udp_hash_entries", fields: newSeq[int]()),
  ]

  VolatileSysctlPrefixes* = [
    # ``/proc/sys/fs/binfmt_misc`` is an automount point: reading below it
    # mounts binfmt_misc, which would make the fingerprint change the
    # mount table it records.
    "fs.binfmt_misc",
    # The ZFS SPL allocator's live counters (kmem slab usage). They appear
    # wherever the kernel has the zfs module loaded -- inside a container on
    # a ZFS-backed host, for one -- and move with every allocation.
    "kernel.spl.kmem",
  ]

  VolatileMountPrefixes* = [
    # Per-login and per-service runtime mounts. Each SSH session gets
    # ``/run/user/<uid>``; each service started with credentials gets
    # ``/run/credentials/<unit>``. Neither is base configuration.
    "/run/user/", "/run/credentials/",
    # An automount trigger that becomes a real mount on first access.
    "/proc/sys/fs/binfmt_misc",
  ]

  VolatileUnitSuffixes* = [".scope", ".slice", ".device"]
    ## Runtime-only unit types: sessions, cgroup slices and udev devices
    ## come and go with logins and hardware, not with configuration.

  VolatileActiveUnits* = [
    # Started on demand (socket or D-Bus activation) and exiting by
    # themselves once idle, so whether one is active depends only on how
    # long ago something last asked it a question. Their unit-file state is
    # still recorded; only their ActiveState is not. A unit missing from
    # this list shows up as a determinism-guard failure, never as a
    # silently weaker comparison.
    "systemd-fsckd.service",       # fsck progress multiplexer (socket)
    "systemd-hostnamed.service",   # hostnamectl backend (D-Bus, idle exit)
    "systemd-timedated.service",   # timedatectl backend (D-Bus, idle exit)
    "systemd-localed.service",     # localectl backend (D-Bus, idle exit)
    "packagekit.service",          # PackageKit (Ubuntu; D-Bus, exits after
                                   # five idle minutes)
    "snapd.service",               # snapd (Ubuntu; socket-activated, exits
                                   # when idle -- measured: active at one
                                   # fingerprint and gone at the next, ten
                                   # minutes later, in the A5 reset gate)
    "fwupd.service",               # firmware updater (Ubuntu; D-Bus
                                   # activated by fwupd-refresh and
                                   # GNOME/PackageKit clients, exits when
                                   # idle -- measured: active at one
                                   # fingerprint and not at the other, in
                                   # the A5 reset gate on ubuntu-24.04)
  ]

  VolatileUnitPrefixes* = [
    # Per-login units created by logind for every session, including the
    # SSH sessions the test bed itself opens.
    "user@", "user-runtime-dir@",
    # Mount units for the volatile mount points above.
    "run-user-", "run-credentials-",
    "proc-sys-fs-binfmt_misc",
  ]


# ---------------------------------------------------------------------------
# Escaping: one record per line, three tab-separated fields.
# ---------------------------------------------------------------------------

proc escapeField*(s: string): string =
  ## Make ``s`` safe as one tab-separated field on one line. Only the
  ## three characters that would break the framing are escaped.
  for c in s:
    case c
    of '\\': result.add("\\\\")
    of '\t': result.add("\\t")
    of '\n': result.add("\\n")
    of '\r': result.add("\\r")
    else: result.add(c)

proc unescapeField*(s: string): string =
  var i = 0
  while i < s.len:
    if s[i] == '\\' and i + 1 < s.len:
      case s[i + 1]
      of '\\': result.add('\\')
      of 't': result.add('\t')
      of 'n': result.add('\n')
      of 'r': result.add('\r')
      else:
        raise newException(FingerprintError,
          "invalid escape '\\" & s[i + 1] & "' in fingerprint field")
      i += 2
    else:
      result.add(s[i])
      inc i

proc componentFromString*(s: string): FingerprintComponent =
  for c in FingerprintComponent:
    if $c == s:
      return c
  raise newException(FingerprintError, "unknown fingerprint component: " & s)

# ---------------------------------------------------------------------------
# Building a fingerprint.
# ---------------------------------------------------------------------------

proc cmpRecord(a, b: FingerprintRecord): int =
  result = cmp(ord(a.component), ord(b.component))
  if result == 0:
    result = cmp(a.key, b.key)

proc add*(fp: var Fingerprint; component: FingerprintComponent;
          key, value: string) =
  fp.records.add(FingerprintRecord(component: component, key: key,
                                   value: value))

proc normalise*(fp: var Fingerprint) =
  ## Sort, and refuse duplicate keys: a duplicate means a parser produced
  ## an ambiguous key, which would make the diff depend on record order.
  fp.records.sort(cmpRecord)
  for i in 1 ..< fp.records.len:
    if fp.records[i].component == fp.records[i - 1].component and
        fp.records[i].key == fp.records[i - 1].key:
      raise newException(FingerprintError,
        "duplicate fingerprint key " & $fp.records[i].component & " " &
        fp.records[i].key)

proc isDigestHex(s: string): bool =
  s.len == 64 and s.allCharsInSet({'0' .. '9', 'a' .. 'f'})

proc render*(fp: Fingerprint): string =
  ## The canonical text form. Byte-identical for equal fingerprints. A
  ## fingerprint that records its exclusion set carries it as the second
  ## header line.
  result = FingerprintHeader & "\n"
  if fp.exclusionsDigest.len > 0:
    result.add(ExclusionsHeaderPrefix & fp.exclusionsDigest & "\n")
  for r in fp.records:
    result.add($r.component)
    result.add('\t')
    result.add(escapeField(r.key))
    result.add('\t')
    result.add(escapeField(r.value))
    result.add('\n')

proc parseFingerprint*(text: string): Fingerprint =
  ## Inverse of ``render``. Strict: a wrong header, a malformed line or a
  ## duplicate key is an error, never a silently dropped record.
  let lines = text.splitLines()
  if lines.len == 0 or lines[0] != FingerprintHeader:
    raise newException(FingerprintError,
      "not a repro-addon fingerprint (expected header '" &
      FingerprintHeader & "')")
  var first = 1
  if lines.len > 1 and lines[1].startsWith("# exclusions"):
    # The exclusion-set line (decision 205). A v1 file written before it
    # existed has none and is read as before.
    let d = if lines[1].startsWith(ExclusionsHeaderPrefix):
              lines[1][ExclusionsHeaderPrefix.len .. ^1] else: ""
    if not isDigestHex(d):
      raise newException(FingerprintError,
        "malformed fingerprint line 2: expected '" & ExclusionsHeaderPrefix &
        "<64 hex digits>'")
    result.exclusionsDigest = d
    first = 2
  for i in first ..< lines.len:
    let line = lines[i]
    if line.len == 0:
      continue
    let parts = line.split('\t')
    if parts.len != 3:
      raise newException(FingerprintError,
        "malformed fingerprint line " & $(i + 1) & ": expected 3 fields")
    result.add(componentFromString(parts[0]), unescapeField(parts[1]),
               unescapeField(parts[2]))
  result.normalise()

proc sha256Hex*(data: string): string =
  toLowerAscii($sha256.digest(data))

proc sha256OfFile*(path: string): string =
  ## Streamed, so a large file under /etc does not have to fit in memory.
  var ctx: sha256
  ctx.init()
  var f: File
  if not open(f, path, fmRead):
    raise newException(IOError, "cannot open " & path)
  try:
    var buf = newString(65536)
    while true:
      let n = f.readBuffer(addr buf[0], buf.len)
      if n <= 0: break
      ctx.update(cast[ptr byte](addr buf[0]), uint(n))
  finally:
    f.close()
  result = toLowerAscii($ctx.finish())
  ctx.clear()

# ---------------------------------------------------------------------------
# Pure parsers (unit-tested against captured fixtures).
# ---------------------------------------------------------------------------

proc parseDpkgStatus*(text: string): seq[tuple[key, value: string]] =
  ## One entry per stanza of ``/var/lib/dpkg/status``: key
  ## ``<Package>:<Architecture>``, value ``<Version> <Status>``. A stanza
  ## without a Package field is malformed and raises.
  var pkg, arch, version, status = ""
  var inStanza = false
  proc flush(res: var seq[tuple[key, value: string]]) =
    if not inStanza: return
    if pkg.len == 0:
      raise newException(FingerprintError,
        "dpkg status stanza without a Package field")
    res.add((key: pkg & ":" & (if arch.len > 0: arch else: "-"),
             value: (if version.len > 0: version else: "-") & " " & status))
    pkg = ""; arch = ""; version = ""; status = ""
    inStanza = false
  for line in text.splitLines():
    if line.strip().len == 0:
      flush(result)
      continue
    inStanza = true
    if line[0] in {' ', '\t'}:
      continue                      # continuation of a multi-line field
    let colon = line.find(':')
    if colon <= 0: continue
    let field = line[0 ..< colon]
    let value = line[colon + 1 .. ^1].strip()
    case field
    of "Package": pkg = value
    of "Architecture": arch = value
    of "Version": version = value
    of "Status": status = value
    else: discard
  flush(result)

proc parseDiversions*(text: string): seq[tuple[key, value: string]] =
  ## ``/var/lib/dpkg/diversions`` is a sequence of line triples:
  ## original path, diverted-to path, diverting package (``:`` for a
  ## local diversion).
  let lines = text.splitLines()
  var ls: seq[string]
  for l in lines:
    if l.len > 0: ls.add(l)
  if ls.len mod 3 != 0:
    raise newException(FingerprintError,
      "dpkg diversions file has " & $ls.len &
      " non-empty lines, not a multiple of 3")
  var i = 0
  while i < ls.len:
    result.add((key: ls[i], value: ls[i + 1] & " " & ls[i + 2]))
    i += 3

proc parsePasswd*(text: string): seq[tuple[key, value: string]] =
  ## ``/etc/passwd``: key ``user:<name>``, value
  ## ``<uid>:<gid>:<gecos>:<home>:<shell>``. The password field is not
  ## recorded (it is ``x`` on every shadow-using host).
  for line in text.splitLines():
    if line.len == 0 or line[0] == '#': continue
    let f = line.split(':')
    if f.len < 7:
      raise newException(FingerprintError, "malformed passwd line: " & line)
    result.add((key: "user:" & f[0],
                value: f[2] & ":" & f[3] & ":" & f[4] & ":" & f[5] & ":" & f[6]))

proc parseGroup*(text: string): seq[tuple[key, value: string]] =
  ## ``/etc/group``: key ``group:<name>``, value ``<gid>:<members>``.
  for line in text.splitLines():
    if line.len == 0 or line[0] == '#': continue
    let f = line.split(':')
    if f.len < 4:
      raise newException(FingerprintError, "malformed group line: " & line)
    result.add((key: "group:" & f[0], value: f[2] & ":" & f[3]))

proc unescapeMountField(s: string): string =
  ## mountinfo escapes space, tab, newline and backslash as ``\ooo``.
  var i = 0
  while i < s.len:
    if s[i] == '\\' and i + 3 < s.len and s[i + 1] in {'0'..'7'}:
      try:
        result.add(char(parseOctInt(s[i + 1 .. i + 3])))
        i += 4
        continue
      except ValueError:
        discard
    result.add(s[i])
    inc i

proc isVolatileMount*(mountPoint: string): bool =
  for p in VolatileMountPrefixes:
    if mountPoint == p.strip(leading = false, chars = {'/'}) or
        mountPoint.startsWith(p):
      return true
  false

proc tmpfsHalfRamSizeOption*(memTotalKb, pageSize: int): string =
  ## The ``size=`` a tmpfs mounted with ``size=50%`` shows when the kernel
  ## prints it: ``ceil(pages / 2)`` pages, in KiB. The kernel prints
  ## ``size=`` only when the mount's block limit differs from the default,
  ## ``totalram_pages() / 2`` rounded DOWN (Linux ``mm/shmem.c``,
  ## ``shmem_default_max_blocks`` and ``shmem_show_options``), while
  ## ``size=50%`` rounds UP (``DIV_ROUND_UP`` in ``shmem_parse_one``). So
  ## the same mount reads ``rw,nr_inodes=...`` when the boot's page count is
  ## even and ``rw,size=<half>k,nr_inodes=...`` when it is odd -- and that
  ## count varies by a page from one boot to the next (Debian 13's
  ## ``tmp.mount`` is ``size=50%%``. On debian-13-amd64, at reprobuild
  ## 77b01874e6, the kernel's ``Memory:`` line read 1992428K on one boot
  ## and 1992432K on the next boot of the same image; ``MemTotal`` was
  ## 2021552 kB on both, and ``/tmp`` printed no ``size=``. The
  ## ``size=1010776k`` two earlier runs recorded is ceil(505387 / 2) pages:
  ## what a ``MemTotal`` one page under 2021552 kB prints, derived from
  ## the kernel code, not seen in ``/proc/meminfo``.) "" when the page
  ## count is even (nothing is printed then).
  let pages = memTotalKb * 1024 div pageSize
  if pages mod 2 == 0: return ""
  "size=" & $(((pages + 1) div 2) * (pageSize div 1024)) & "k"

const DefaultSizedMounts* = [
  # The memory-backed mounts the base gets with a size it did not choose:
  # each mount point with the mount unit systemd names it by
  # (systemd.mount(5): the unit name is the escaped path). Their ``size=``
  # and ``nr_inodes=`` are defaults computed from the RAM pages the kernel
  # counts when the mount is made, which is neither ``MemTotal`` nor the
  # same from one boot to the next:
  # - ``/dev``: the kernel's devtmpfs, mounted before init with the tmpfs
  #   defaults, half of the pages counted at that point (mm/shmem.c,
  #   ``shmem_default_max_blocks`` and ``shmem_default_max_inodes``);
  # - ``/run``, ``/dev/shm``, ``/run/lock``: mounted by systemd itself or
  #   by the initramfs, with a percentage of RAM or the tmpfs defaults
  #   (systemd ``src/shared/mount-setup.c``, ``TMPFS_LIMITS_*``;
  #   initramfs-tools ``init``, ``RUNSIZE``);
  # - ``/tmp``: the distribution's ``tmp.mount`` (``size=50%`` on Debian
  #   13; https://www.freedesktop.org/software/systemd/man/latest/tmp.mount.html).
  # Measured: ubuntu-26.04-amd64's ``/run`` read ``size=401904k`` before a
  # bootstrap and ``size=401908k`` a boot later at the same memory
  # (reprobuild d091870843), as its ``MemTotal`` moved from 2009520 to
  # 2009528 kB between two boots of a stock guest.
  ("/dev", "dev.mount"), ("/run", "run.mount"), ("/dev/shm", "dev-shm.mount"),
  ("/run/lock", "run-lock.mount"), ("/tmp", "tmp.mount")]

const OperatorUnitDirs* = ["/etc/systemd/system", "/run/systemd/system"]
  ## Where a host's administrator configures a unit (systemd.unit(5),
  ## "System Unit Search Path"): a unit file there replaces the
  ## distribution's, a ``<unit>.d`` drop-in there amends it. The vendor
  ## directories (``/usr/lib/systemd/system``, ``/lib/systemd/system``)
  ## hold the distribution's defaults, which is what ``DefaultSizedMounts``
  ## drops; an fstab line is read from ``/etc/fstab`` itself
  ## (``fstabMounts``), not from the generator's output.

proc fstabMounts*(fstab, mountPoint: string): bool =
  ## Whether an ``/etc/fstab`` text has an entry for ``mountPoint``
  ## (fstab(5): the second field is the mount point; ``#`` starts a
  ## comment).
  for line in fstab.splitLines():
    let l = line.strip()
    if l.len == 0 or l.startsWith("#"): continue
    let f = l.splitWhitespace()
    if f.len >= 2 and f[1] == mountPoint: return true
  false

proc cmdlineMounts*(cmdline, mountPoint: string): bool =
  ## Whether a kernel command line asks systemd for a mount at
  ## ``mountPoint`` (``systemd.mount-extra=WHAT:WHERE[:TYPE[:OPTIONS]]``,
  ## systemd-fstab-generator(8)). The kernel takes no option for
  ## devtmpfs's size (``devtmpfs.mount=`` only says whether it mounts
  ## ``/dev``), so there is nothing else to read there.
  for tok in cmdline.splitWhitespace():
    const Key = "systemd.mount-extra="
    if not tok.startsWith(Key): continue
    let f = tok[Key.len .. ^1].split(':')
    if f.len >= 2 and f[1] == mountPoint: return true
  false

proc mountConfigured*(mountPoint, unit: string; root = ""): bool =
  ## Whether the host's administrator configures the mount at
  ## ``mountPoint``: an ``/etc/fstab`` entry, a ``systemd.mount-extra=``
  ## on the kernel command line, or ``unit`` or a ``unit.d`` drop-in in
  ## ``OperatorUnitDirs``. Unreadable counts as configured, so nothing is
  ## dropped on a guess.
  for d in OperatorUnitDirs:
    for p in [root & d / unit, root & d / unit & ".d"]:
      if fileExists(p) or dirExists(p) or symlinkExists(p):
        return true
  try:
    if fstabMounts(readFile(root & "/etc/fstab"), mountPoint): return true
  except IOError, OSError:
    if fileExists(root & "/etc/fstab"): return true
  try:
    result = cmdlineMounts(readFile(root & "/proc/cmdline"), mountPoint)
  except IOError, OSError:
    result = true

proc unconfiguredDefaultMounts*(root = ""): seq[string] =
  ## The mount points of ``DefaultSizedMounts`` the host does not
  ## configure (``mountConfigured``): the ones whose limits are defaults.
  for (mp, unit) in DefaultSizedMounts:
    if not mountConfigured(mp, unit, root): result.add(mp)

proc withoutDefaultLimits*(superOpts: string): string =
  ## ``superOpts`` without ``size=`` and ``nr_inodes=``: the record of a
  ## memory-backed mount whose limits are defaults the host did not set.
  var kept: seq[string]
  for o in superOpts.split(','):
    if not (o.startsWith("size=") or o.startsWith("nr_inodes=")): kept.add(o)
  kept.join(",")

proc parseMountinfo*(text: string; memTotalKb = 0; pageSize = 4096;
                     defaultLimits: openArray[string] = []):
    seq[tuple[key, value: string]] =
  ## ``/proc/self/mountinfo``. Key: the mount point, with ``#<n>`` appended
  ## to the second and later mounts stacked on the same point (in table
  ## order, which is mount order). Value: filesystem type, source, the
  ## per-mount options and the superblock options. Mount and parent ids are
  ## left out: they are allocation order, not configuration.
  ##
  ## With ``memTotalKb``, a tmpfs's ``size=`` that is exactly the rendering
  ## of a 50%-of-RAM limit on an odd page count (``tmpfsHalfRamSizeOption``)
  ## is dropped: it is the same limit the kernel prints nothing for on an
  ## even count, so the record does not change with the boot's page-count
  ## parity. Every other ``size=`` is kept, except on a mount point in
  ## ``defaultLimits`` (``unconfiguredDefaultMounts``): there ``size=`` and
  ## ``nr_inodes=`` are defaults computed from memory, and both are
  ## dropped (``withoutDefaultLimits``).
  var seen = initCountTable[string]()
  for line in text.splitLines():
    if line.len == 0: continue
    let sep = line.find(" - ")
    if sep < 0:
      raise newException(FingerprintError, "malformed mountinfo line: " & line)
    let pre = line[0 ..< sep].splitWhitespace()
    let post = line[sep + 3 .. ^1].splitWhitespace()
    if pre.len < 6 or post.len < 3:
      raise newException(FingerprintError, "malformed mountinfo line: " & line)
    let mountPoint = unescapeMountField(pre[4])
    if isVolatileMount(mountPoint):
      continue
    let mountOpts = pre[5]
    let fstype = post[0]
    let source = unescapeMountField(post[1])
    var superOpts = post[2]
    if fstype in ["tmpfs", "devtmpfs"] and mountPoint in defaultLimits:
      superOpts = withoutDefaultLimits(superOpts)
    if fstype == "tmpfs" and memTotalKb > 0:
      let half = tmpfsHalfRamSizeOption(memTotalKb, pageSize)
      if half.len > 0:
        var kept: seq[string]
        for o in superOpts.split(','):
          if o != half: kept.add(o)
        superOpts = kept.join(",")
    seen.inc(mountPoint)
    let n = seen[mountPoint]
    let key = if n == 1: mountPoint else: mountPoint & "#" & $n
    result.add((key: key,
                value: fstype & " " & source & " " & mountOpts & " " & superOpts))

proc hexToAddress(hex: string; v6: bool): string =
  ## ``/proc/net/{tcp,udp}{,6}`` addresses are hex in host byte order,
  ## 32-bit word by 32-bit word. Every architecture in the add-on's base
  ## matrix (amd64, arm64, armhf) is little-endian, which ``wordBytes``
  ## assumes.
  proc wordBytes(w: string): array[4, int] =
    # little-endian host: the word's bytes appear reversed
    let v = parseHexInt(w)
    [v and 0xFF, (v shr 8) and 0xFF, (v shr 16) and 0xFF, (v shr 24) and 0xFF]
  if not v6:
    let b = wordBytes(hex)
    return $b[0] & "." & $b[1] & "." & $b[2] & "." & $b[3]
  var bytes: seq[int]
  for i in 0 ..< 4:
    let b = wordBytes(hex[i * 8 ..< i * 8 + 8])
    for x in b: bytes.add(x)
  var groups: seq[string]
  for i in 0 ..< 8:
    groups.add(toHex(bytes[2 * i] * 256 + bytes[2 * i + 1], 4).toLowerAscii())
  "[" & groups.join(":") & "]"

proc parseProcNet*(text, proto: string;
                   ephemeralLo = 0, ephemeralHi = 0): seq[tuple[key, value: string]] =
  ## Listening sockets from one ``/proc/net/<proto>`` table. TCP: state
  ## ``0A`` (LISTEN). UDP: state ``07`` with a zero remote address, i.e.
  ## bound and unconnected -- a server socket, not an in-flight query --
  ## except one bound inside the kernel's ephemeral range
  ## ``[ephemeralLo, ephemeralHi]`` (``net.ipv4.ip_local_port_range``): a
  ## resolver or DHCP client that bound an unconnected UDP socket to a
  ## port the kernel chose is a transient client, and the port it got is
  ## what makes two reads differ. A server listens on a port it chose.
  ## Key ``<proto> <addr>:<port>``; repeated binds (SO_REUSEPORT) are
  ## counted in the value.
  let v6 = proto.endsWith("6")
  var counts = initCountTable[string]()
  var order: seq[string]
  var first = true
  for line in text.splitLines():
    if first:
      first = false
      continue
    let f = line.splitWhitespace()
    if f.len < 4: continue
    let local = f[1].split(':')
    let remote = f[2].split(':')
    let state = f[3]
    if local.len != 2 or remote.len != 2: continue
    let port = parseHexInt(local[1])
    let listening =
      if proto.startsWith("tcp"): state == "0A"
      else: state == "07" and remote[1] == "0000" and
            remote[0].allCharsInSet({'0'}) and
            not (ephemeralHi > 0 and port >= ephemeralLo and port <= ephemeralHi)
    if not listening: continue
    let key = proto & " " & hexToAddress(local[0], v6) & ":" & $port
    if key notin counts: order.add(key)
    counts.inc(key)
  for k in order:
    result.add((key: k, value: "x" & $counts[k]))

proc isVolatileUnit*(name: string): bool =
  for s in VolatileUnitSuffixes:
    if name.endsWith(s): return true
  for p in VolatileUnitPrefixes:
    if name.startsWith(p): return true
  false

proc parseListUnitFiles*(text: string): seq[tuple[key, value: string]] =
  ## ``systemctl list-unit-files --no-legend --no-pager --full``:
  ## ``<unit> <state> [<preset>]``.
  for line in text.splitLines():
    let f = line.splitWhitespace()
    if f.len < 2: continue
    if isVolatileUnit(f[0]): continue
    result.add((key: f[0], value: f[1]))

proc parseListUnits*(text: string): seq[tuple[key, value: string]] =
  ## ``systemctl list-units --all --plain --no-legend --no-pager --full``:
  ## ``<unit> <load> <active> <sub> <description…>``. Only units that are
  ## ``active`` or ``failed`` are recorded: inactive units are loaded and
  ## unloaded by systemd's garbage collector as they are referenced, and
  ## transitional states (``activating`` / ``deactivating``) are by
  ## definition between two observations.
  for line in text.splitLines():
    var l = line.strip()
    # Failed units are prefixed with a marker in some systemd versions.
    if l.startsWith("●") : l = l["●".len .. ^1].strip()
    if l.startsWith("*"): l = l[1 .. ^1].strip()
    let f = l.splitWhitespace()
    if f.len < 4: continue
    if isVolatileUnit(f[0]) or f[0] in VolatileActiveUnits: continue
    if f[2] in ["active", "failed"]:
      result.add((key: f[0], value: f[2]))

proc isMemoryDerivedSysctl*(key: string): bool =
  ## Whether ``MemoryDerivedSysctlFields`` names ``key``.
  for m in MemoryDerivedSysctlFields:
    if m.key == key: return true
  false

proc withoutMemoryDerived*(key, value: string): tuple[keep: bool, value: string] =
  ## ``value`` (whitespace-normalised) with the fields
  ## ``MemoryDerivedSysctlFields`` names for ``key`` replaced by ``-``;
  ## ``keep`` is false when the whole value is memory-derived.
  for m in MemoryDerivedSysctlFields:
    if m.key != key: continue
    if m.fields.len == 0: return (false, "")
    var f = value.splitWhitespace()
    for i in m.fields:
      if i >= 1 and i <= f.len: f[i - 1] = "-"
    return (true, f.join(" "))
  (true, value)

proc isVolatileSysctl*(key: string): bool =
  if key in VolatileSysctlKeys: return true
  for p in VolatileSysctlPrefixes:
    if key == p or key.startsWith(p & "."): return true
  false

# ---------------------------------------------------------------------------
# The exclusion set (spec §12.2; §13 decision 205).
# ---------------------------------------------------------------------------

type
  ExclusionSet* = object
    ## Every list the collector excludes or normalises a record by, as data,
    ## so a fingerprint can name the set that produced it (its digest) and
    ## ``fingerprint diff --normalise-exclusions`` can re-apply a set to a
    ## fingerprint that was collected under another one.
    sysctlKeys*: seq[string]          ## ``VolatileSysctlKeys``
    sysctlPrefixes*: seq[string]      ## ``VolatileSysctlPrefixes``
    memoryDerived*: seq[tuple[key: string; fields: seq[int]]]
      ## ``MemoryDerivedSysctlFields``
    mountPrefixes*: seq[string]       ## ``VolatileMountPrefixes``
    defaultSizedMounts*: seq[string]  ## ``DefaultSizedMounts``' mount points
    unitSuffixes*: seq[string]        ## ``VolatileUnitSuffixes``
    activeUnits*: seq[string]         ## ``VolatileActiveUnits``
    unitPrefixes*: seq[string]        ## ``VolatileUnitPrefixes``
    rules*: seq[string]
      ## The value-level normalisations that are code rather than a list,
      ## by name (``ExclusionRules``). Renaming or changing one changes the
      ## digest; a set that names a rule this build does not know cannot be
      ## re-applied.

const ExclusionRules* = [
  # A tmpfs ``size=`` equal to the half-RAM rendering of an odd page count
  # is dropped (``tmpfsHalfRamSizeOption``).
  "tmpfs-half-ram-size-v1",
  # An unconnected UDP socket bound inside the ephemeral port range is not a
  # listener (``parseProcNet``).
  "udp-ephemeral-unconnected-v1",
  # ``size=`` and ``nr_inodes=`` of a ``DefaultSizedMounts`` mount the host
  # does not configure are dropped (``withoutDefaultLimits``).
  "default-sized-mount-limits-v1",
  # A snapper snapshot the add-on did not create (no ``repro-addon``
  # userdata) is not a ``btrfs-subvolumes`` record
  # (``foreignSnapperSnapshotIds``, §13 decision 100). Not re-applied: a
  # fingerprint does not record snapper's userdata.
  "foreign-snapper-snapshots-v1"]

proc currentExclusionSet*(): ExclusionSet =
  ## The set this build's collector applies.
  for k in VolatileSysctlKeys: result.sysctlKeys.add(k)
  for p in VolatileSysctlPrefixes: result.sysctlPrefixes.add(p)
  for m in MemoryDerivedSysctlFields:
    result.memoryDerived.add((key: m.key, fields: m.fields))
  for p in VolatileMountPrefixes: result.mountPrefixes.add(p)
  for (mp, _) in DefaultSizedMounts: result.defaultSizedMounts.add(mp)
  for s in VolatileUnitSuffixes: result.unitSuffixes.add(s)
  for u in VolatileActiveUnits: result.activeUnits.add(u)
  for p in VolatileUnitPrefixes: result.unitPrefixes.add(p)
  for r in ExclusionRules: result.rules.add(r)

proc exclusionSetText*(s: ExclusionSet): string =
  ## The canonical text the digest covers: one ``<list>\t<entry>`` line per
  ## entry, each list's entries sorted and deduplicated, the lists in a
  ## fixed order. Independent of the order the source declares them in.
  result = "# repro-addon-fingerprint exclusions v1\n"
  proc section(res: var string; name: string; entries: seq[string]) =
    var e = entries
    e.sort()
    var last = ""
    for i, x in e:
      if i > 0 and x == last: continue
      res.add(name & "\t" & escapeField(x) & "\n")
      last = x
  when mutated("exclusion-digest-omits-sysctl-keys"):
    # FALSIFYING MUTATION: the digest does not cover the volatile sysctl
    # keys, so adding one (as c869cb6dd3 did) leaves it unchanged.
    discard
  else:
    section(result, "sysctl-key", s.sysctlKeys)
  section(result, "sysctl-prefix", s.sysctlPrefixes)
  var md: seq[string]
  for m in s.memoryDerived:
    var fs = m.fields
    fs.sort()
    var f: seq[string]
    for i in fs: f.add($i)
    md.add(m.key & "\t" & (if f.len == 0: "*" else: f.join(",")))
  section(result, "sysctl-memory-derived", md)
  section(result, "mount-prefix", s.mountPrefixes)
  section(result, "default-sized-mount", s.defaultSizedMounts)
  section(result, "unit-suffix", s.unitSuffixes)
  section(result, "active-unit", s.activeUnits)
  section(result, "unit-prefix", s.unitPrefixes)
  section(result, "rule", s.rules)

proc exclusionSetDigest*(s: ExclusionSet): string =
  sha256Hex(exclusionSetText(s))

proc currentExclusionsDigest*(): string =
  ## The digest a fingerprint this build collects carries on line 2.
  exclusionSetDigest(currentExclusionSet())

const
  ExclusionSetDigestPin* =
    "33e1ee0cff629b5aa2685bb12a4766f47a6fca2ba822d3e680b593740d6e1915"
    ## The digest of ``currentExclusionSet()``, pinned so that a change to any
    ## list fails ``t_addon_fingerprint_exclusion_digest`` until it is
    ## recorded: the change moves this pin, appends the set it replaces to
    ## ``PreviousExclusionSets`` (its ``exclusionSetText``), and adds the
    ## entry to spec §12.2 in the same commit. Fingerprints the earlier set
    ## produced then stay comparable under ``--normalise-exclusions``.
  PreviousExclusionSets*: seq[string] = @[]
    ## The canonical text of every earlier set that recorded a digest (none
    ## yet: decision 205's is the first).

proc parseExclusionSetText*(text: string): ExclusionSet =
  ## Inverse of ``exclusionSetText``.
  let lines = text.splitLines()
  if lines.len == 0 or lines[0] != "# repro-addon-fingerprint exclusions v1":
    raise newException(FingerprintError, "not an exclusion-set text")
  for i in 1 ..< lines.len:
    if lines[i].len == 0: continue
    let f = lines[i].split('\t')
    if f.len < 2:
      raise newException(FingerprintError, "malformed exclusion-set line " &
        $(i + 1))
    let v = unescapeField(f[1])
    case f[0]
    of "sysctl-key": result.sysctlKeys.add(v)
    of "sysctl-prefix": result.sysctlPrefixes.add(v)
    of "sysctl-memory-derived":
      # ``<key>\t<fields>``, escaped as one field by ``exclusionSetText``.
      let kv = v.split('\t')
      if kv.len != 2:
        raise newException(FingerprintError, "malformed exclusion-set line " &
          $(i + 1))
      var fields: seq[int]
      if kv[1] != "*":
        for x in kv[1].split(','): fields.add(parseInt(x))
      result.memoryDerived.add((key: kv[0], fields: fields))
    of "mount-prefix": result.mountPrefixes.add(v)
    of "default-sized-mount": result.defaultSizedMounts.add(v)
    of "unit-suffix": result.unitSuffixes.add(v)
    of "active-unit": result.activeUnits.add(v)
    of "unit-prefix": result.unitPrefixes.add(v)
    of "rule": result.rules.add(v)
    else:
      raise newException(FingerprintError, "unknown exclusion list " & f[0])

proc knownExclusionSet*(digest: string): tuple[known: bool; set: ExclusionSet] =
  ## The exclusion set a digest names, when this build knows it: its own,
  ## or one of ``PreviousExclusionSets``. A file without the line
  ## (``digest`` empty) was written before decision 205. No entry has ever
  ## been removed from the lists (``git log -p`` of this file), so this
  ## build's set is taken as the union of the two; the value rules that
  ## cannot be re-applied after the fact are reported separately
  ## (``normaliseExclusionSets``). Any other digest is unknown.
  let cur = currentExclusionSet()
  if digest.len == 0 or digest == exclusionSetDigest(cur):
    return (true, cur)
  for t in PreviousExclusionSets:
    if sha256Hex(t) == digest:
      return (true, parseExclusionSetText(t))
  (false, ExclusionSet())

proc unionOf*(a, b: ExclusionSet): ExclusionSet =
  ## Every entry of either set; a memory-derived key both name drops the
  ## union of their fields (a whole-value drop wins).
  result = a
  for x in b.sysctlKeys:
    if x notin result.sysctlKeys: result.sysctlKeys.add(x)
  for x in b.sysctlPrefixes:
    if x notin result.sysctlPrefixes: result.sysctlPrefixes.add(x)
  for m in b.memoryDerived:
    var found = false
    for i in 0 ..< result.memoryDerived.len:
      if result.memoryDerived[i].key != m.key: continue
      found = true
      if result.memoryDerived[i].fields.len == 0 or m.fields.len == 0:
        result.memoryDerived[i].fields = @[]
      else:
        for f in m.fields:
          if f notin result.memoryDerived[i].fields:
            result.memoryDerived[i].fields.add(f)
    if not found: result.memoryDerived.add(m)
  for x in b.mountPrefixes:
    if x notin result.mountPrefixes: result.mountPrefixes.add(x)
  for x in b.defaultSizedMounts:
    if x notin result.defaultSizedMounts: result.defaultSizedMounts.add(x)
  for x in b.unitSuffixes:
    if x notin result.unitSuffixes: result.unitSuffixes.add(x)
  for x in b.activeUnits:
    if x notin result.activeUnits: result.activeUnits.add(x)
  for x in b.unitPrefixes:
    if x notin result.unitPrefixes: result.unitPrefixes.add(x)
  for x in b.rules:
    if x notin result.rules: result.rules.add(x)

type
  ExcludedRecord* = object
    ## One record ``applyExclusionSet`` dropped (``after`` empty) or
    ## normalised (``after`` the value it now has).
    record*: FingerprintRecord
    after*: string

proc mountPointOfKey(key: string): string =
  ## A ``mounts`` key without the ``#<n>`` of a stacked mount.
  let h = key.rfind('#')
  if h > 0 and h + 1 < key.len and key[h + 1 .. ^1].allCharsInSet({'0' .. '9'}):
    key[0 ..< h]
  else: key

proc excludedValue(s: ExclusionSet; r: FingerprintRecord):
    tuple[keep: bool; value: string] =
  ## What ``s`` makes of ``r``: dropped, kept as it is, or kept with a value
  ## the set normalises (memory-derived fields). The
  ## same predicates the collector applies, read from ``s`` instead of the
  ## constants.
  result = (true, r.value)
  case r.component
  of fcSysctl:
    if r.key in s.sysctlKeys: return (false, "")
    for p in s.sysctlPrefixes:
      if r.key == p or r.key.startsWith(p & "."): return (false, "")
    for m in s.memoryDerived:
      if m.key != r.key: continue
      if m.fields.len == 0: return (false, "")
      var f = r.value.splitWhitespace()
      for i in m.fields:
        if i >= 1 and i <= f.len: f[i - 1] = "-"
      return (true, f.join(" "))
  of fcMounts:
    let mp = mountPointOfKey(r.key)
    for p in s.mountPrefixes:
      if mp == p.strip(leading = false, chars = {'/'}) or mp.startsWith(p):
        return (false, "")
  of fcUnitFiles, fcActiveUnits:
    for x in s.unitSuffixes:
      if r.key.endsWith(x): return (false, "")
    for x in s.unitPrefixes:
      if r.key.startsWith(x): return (false, "")
    if r.component == fcActiveUnits and r.key in s.activeUnits:
      return (false, "")
  else: discard

proc applyExclusionSet*(fp: Fingerprint; s: ExclusionSet):
    tuple[fp: Fingerprint; excluded: seq[ExcludedRecord]] =
  ## ``fp`` with ``s`` applied to every record, and each record that set
  ## dropped or changed. The result carries ``s``'s digest.
  result.fp.exclusionsDigest = exclusionSetDigest(s)
  # The ephemeral-UDP rule, from the side's own record of the range.
  var ephLo, ephHi = 0
  if "udp-ephemeral-unconnected-v1" in s.rules:
    for r in fp.records:
      if r.component == fcSysctl and r.key == "net.ipv4.ip_local_port_range":
        let f = r.value.splitWhitespace()
        if f.len == 2:
          try:
            ephLo = parseInt(f[0])
            ephHi = parseInt(f[1])
          except ValueError: discard
  for r in fp.records:
    if ephHi > 0 and r.component == fcListeners and
        (r.key.startsWith("udp ") or r.key.startsWith("udp6 ")):
      let c = r.key.rfind(':')
      var port = -1
      try: port = parseInt(r.key[c + 1 .. ^1])
      except ValueError: discard
      if port >= ephLo and port <= ephHi:
        result.excluded.add(ExcludedRecord(record: r))
        continue
    let (keep, value) = excludedValue(s, r)
    if not keep:
      result.excluded.add(ExcludedRecord(record: r))
    else:
      if value != r.value:
        result.excluded.add(ExcludedRecord(record: r, after: value))
      result.fp.records.add(FingerprintRecord(component: r.component,
                                              key: r.key, value: value))

type
  NormalisedPair* = object
    ## Two fingerprints made comparable (``normaliseExclusionSets``).
    before*, after*: Fingerprint
    excludedBefore*, excludedAfter*: seq[ExcludedRecord]
    unionDigest*: string
    notes*: seq[string]
      ## What the normalisation could not do, for the operator.

proc limitsOf(value: string): tuple[ok: bool; head, opts: string] =
  ## A tmpfs/devtmpfs ``mounts`` value split before its superblock options.
  let sp = value.find(' ')
  let last = value.rfind(' ')
  if sp > 0 and last > sp and value[0 ..< sp] in ["tmpfs", "devtmpfs"]:
    (true, value[0 .. last], value[last + 1 .. ^1])
  else: (false, "", "")

proc hasLimits(opts: string): bool =
  for o in opts.split(','):
    if o.startsWith("size=") or o.startsWith("nr_inodes="): return true
  false

proc digestLabel*(d: string): string =
  if d.len == 0: "missing (a v1 file without line 2)" else: "sha256:" & d

proc exclusionDigestRefusal*(before, after: Fingerprint): string =
  ## Why the two cannot be compared record by record, or "": both name the
  ## same exclusion set (spec §13 decision 205). A missing line on either
  ## side refuses too, since nothing then says which set produced that side.
  if before.exclusionsDigest.len > 0 and
      before.exclusionsDigest == after.exclusionsDigest:
    return ""
  when mutated("fingerprint-diff-ignores-exclusions"):
    return ""
  "the two fingerprints were collected under different or unrecorded " &
    "exclusion sets (before: " & digestLabel(before.exclusionsDigest) &
    "; after: " & digestLabel(after.exclusionsDigest) & "); a record one " &
    "side excludes would read as a host change, or hide one. Pass " &
    "--normalise-exclusions to apply the union of both sets to both sides"

proc normaliseExclusionSets*(before, after: Fingerprint): NormalisedPair =
  ## Apply the union of both sides' exclusion sets to both sides. Raises
  ## ``FingerprintError`` when a side names a set this build does not know:
  ## its lists cannot be re-applied, so no union can be formed.
  let a = knownExclusionSet(before.exclusionsDigest)
  let b = knownExclusionSet(after.exclusionsDigest)
  for (side, k, d) in [("before", a.known, before.exclusionsDigest),
                       ("after", b.known, after.exclusionsDigest)]:
    if not k:
      raise newException(FingerprintError, "the " & side & " fingerprint " &
        "names the exclusion set sha256:" & d & ", which this build does " &
        "not carry (it knows sha256:" & currentExclusionsDigest() & "); " &
        "compare the two with the build that collected it")
  var u = unionOf(a.set, b.set)
  when mutated("normalise-exclusions-one-side"):
    # FALSIFYING MUTATION: only the before side's own set is applied, and
    # only to the before side.
    u = a.set
  result.unionDigest = exclusionSetDigest(u)
  let x = applyExclusionSet(before, u)
  result.before = x.fp
  result.excludedBefore = x.excluded
  when mutated("normalise-exclusions-one-side"):
    result.after = after
  else:
    let y = applyExclusionSet(after, u)
    result.after = y.fp
    result.excludedAfter = y.excluded
    # The default limits of a memory-backed mount the host does not
    # configure (``DefaultSizedMounts``): the collector's condition is the
    # host's configuration, which a fingerprint does not record. Where both
    # sides record limits, both collectors judged the mount configured, and
    # the limits are compared as they are. Where exactly one side records
    # them, one collector dropped them: they are dropped from both, and
    # reported.
    if "default-sized-mount-limits-v1" in u.rules:
      var ai = initTable[string, int]()
      for i, r in result.before.records:
        if r.component == fcMounts: ai[r.key] = i
      for j, r in result.after.records:
        if r.component != fcMounts or r.key notin ai: continue
        if mountPointOfKey(r.key) notin u.defaultSizedMounts: continue
        let i = ai[r.key]
        let a = limitsOf(result.before.records[i].value)
        let b = limitsOf(r.value)
        if not a.ok or not b.ok or hasLimits(a.opts) == hasLimits(b.opts):
          continue
        let na = a.head & withoutDefaultLimits(a.opts)
        let nb = b.head & withoutDefaultLimits(b.opts)
        if na != result.before.records[i].value:
          result.excludedBefore.add(ExcludedRecord(
            record: result.before.records[i], after: na))
          result.before.records[i].value = na
        if nb != r.value:
          result.excludedAfter.add(ExcludedRecord(record: r, after: nb))
          result.after.records[j].value = nb
  if before.exclusionsDigest.len == 0 or after.exclusionsDigest.len == 0:
    result.notes.add("a file without line 2 may predate the value rule " &
      "tmpfs-half-ram-size-v1 (2026-11-05), which cannot be re-applied: a " &
      "fingerprint records no MemTotal. A tmpfs size= that differs only by " &
      "that rendering stays in the diff")

proc renderExcluded*(side: string; xs: seq[ExcludedRecord]): string =
  ## One line per record the normalisation dropped or changed.
  for x in xs:
    if x.after.len == 0:
      result.add("excluded " & side & ": " & $x.record.component & "\t" &
                 escapeField(x.record.key) & "\t" &
                 escapeField(x.record.value) & "\n")
    else:
      result.add("normalised " & side & ": " & $x.record.component & "\t" &
                 escapeField(x.record.key) & "\t" &
                 escapeField(x.record.value) & " => " & escapeField(x.after) &
                 "\n")

# ---------------------------------------------------------------------------
# Collection.
# ---------------------------------------------------------------------------

proc rootPath(opts: CollectOptions; path: string): string =
  if opts.root.len == 0 or opts.root == "/": path
  else: opts.root & path

proc modeString(m: Mode): string =
  toOct(int(m) and 0o7777, 4)

proc etcEntryValue*(path: string): string =
  ## ``<type> <mode> <uid>:<gid> <payload>``: ``f`` files carry
  ## ``sha256:<hex>``, ``l`` links their target, ``d`` directories and
  ## other inode types nothing.
  var st: Stat
  if lstat(path.cstring, st) != 0:
    raise newException(OSError, "lstat failed: " & path)
  let owner = $st.st_uid & ":" & $st.st_gid
  if S_ISLNK(st.st_mode):
    "l " & modeString(st.st_mode) & " " & owner & " -> " & expandSymlink(path)
  elif S_ISDIR(st.st_mode):
    "d " & modeString(st.st_mode) & " " & owner
  elif S_ISREG(st.st_mode):
    "f " & modeString(st.st_mode) & " " & owner & " sha256:" & sha256OfFile(path)
  else:
    "o " & modeString(st.st_mode) & " " & owner

proc collectEtc(fp: var Fingerprint; opts: CollectOptions) =
  let etc = rootPath(opts, "/etc")
  if not dirExists(etc):
    raise newException(FingerprintError, "no /etc at " & etc)
  fp.add(fcEtc, "/etc", etcEntryValue(etc))
  # walkDirRec does not follow directory symlinks with this filter: a
  # symlink to a directory is recorded as a link, never descended.
  for path in walkDirRec(etc, yieldFilter = {pcFile, pcLinkToFile, pcDir,
                                             pcLinkToDir},
                         followFilter = {pcDir}, relative = true,
                         skipSpecial = false):
    let abs = etc / path
    fp.add(fcEtc, "/etc/" & path, etcEntryValue(abs))

proc collectFileComponent(fp: var Fingerprint; comp: FingerprintComponent;
                          entries: seq[tuple[key, value: string]]) =
  for e in entries:
    fp.add(comp, e.key, e.value)

proc collectSysctl(fp: var Fingerprint) =
  ## Walk ``/proc/sys``; record every value root can read. Unreadable
  ## entries (write-only knobs, ``stable_secret`` before it is set) are
  ## skipped, as are the enumerated volatile keys.
  proc walk(fp: var Fingerprint; dir, keyPrefix: string) =
    var entries: seq[(PathComponent, string)]
    for kind, path in walkDir(dir, relative = true):
      entries.add((kind, path))
    entries.sort(proc(a, b: (PathComponent, string)): int = cmp(a[1], b[1]))
    for (kind, name) in entries:
      let key = if keyPrefix.len == 0: name else: keyPrefix & "." & name
      if isVolatileSysctl(key): continue
      let abs = dir / name
      if kind == pcDir:
        walk(fp, abs, key)
      elif kind == pcFile:
        var st: Stat
        if stat(abs.cstring, st) != 0: continue
        if (int(st.st_mode) and 0o400) == 0: continue
        var value = ""
        try:
          value = readFile(abs)
        except IOError, OSError:
          continue
        let kept = withoutMemoryDerived(key, value.splitWhitespace().join(" "))
        if kept.keep: fp.add(fcSysctl, key, kept.value)
  walk(fp, "/proc/sys", "")

proc collectUnits(fp: var Fingerprint) =
  let files = runSystemctl(["list-unit-files", "--no-legend", "--no-pager",
                            "--full"])
  if files.exitCode != 0:
    raise newException(FingerprintError,
      "systemctl list-unit-files failed: " & files.output.strip())
  for e in parseListUnitFiles(files.output):
    fp.add(fcUnitFiles, e.key, e.value)
  let units = runSystemctl(["list-units", "--all", "--plain", "--no-legend",
                            "--no-pager", "--full"])
  if units.exitCode != 0:
    raise newException(FingerprintError,
      "systemctl list-units failed: " & units.output.strip())
  for e in parseListUnits(units.output):
    fp.add(fcActiveUnits, e.key, e.value)

proc addonRootValue*(path: string): string =
  ## The ``addon-roots`` record value of ``path``: ``absent``, or the
  ## directory's kind, mode and owner. Bootstrap records it for a root it
  ## takes over (spec §6.1), so the ledger's base value is the fingerprint's.
  var st: Stat
  if lstat(path.cstring, st) != 0:
    return "absent"
  if S_ISDIR(st.st_mode):
    var kind = "dir"
    if isBtrfs(path):
      # Inode 256 is the root of a btrfs subvolume.
      kind = if isBtrfsSubvolume(path): "btrfs-subvolume" else: "btrfs-dir"
    return kind & " " & modeString(st.st_mode) & " " & $st.st_uid & ":" &
           $st.st_gid
  "other " & modeString(st.st_mode)

proc collectPacmanLocal(fp: var Fingerprint; opts: CollectOptions) =
  ## ``pacman-local`` (spec §12.2): every package of the local database by
  ## name, valued by its version and the digest of its ``files`` entry. A
  ## package directory without a readable name or files list raises: a
  ## component that silently lost a package would compare equal to anything.
  let root = if opts.root.len == 0: "/" else: opts.root
  for p in pacmanInstalledPackages(root):
    if p.name.len == 0 or not fileExists(p.dir / "files"):
      raise newException(FingerprintError, "pacman database entry " & p.dir &
        " has no desc, no %NAME% or no files list")
    fp.add(fcPacmanLocal, p.name, p.version & " files-sha256:" &
           sha256OfFile(p.dir / "files"))

proc parseBtrfsSubvolumeList*(text: string):
    seq[tuple[id, parent: string; path: string]] =
  ## ``btrfs subvolume list -a <mnt>``: ``ID <id> gen <gen> top level
  ## <parent> path <path>``; with ``-a`` a path outside the mounted
  ## subvolume is prefixed ``<FS_TREE>/``, which is dropped so the path is
  ## the subvolume's path from the filesystem's top. ``gen`` changes with
  ## every transaction and is not recorded.
  ## https://btrfs.readthedocs.io/en/latest/btrfs-subvolume.html
  for line in text.splitLines():
    let f = line.splitWhitespace()
    if f.len == 0 or f[0] != "ID": continue
    var id, parent = ""
    var i = 0
    while i < f.len:
      if f[i] == "ID" and i + 1 < f.len: id = f[i + 1]
      elif f[i] == "level" and i > 0 and f[i - 1] == "top" and i + 1 < f.len:
        parent = f[i + 1]
      inc i
    let at = line.find(" path ")
    if id.len == 0 or parent.len == 0 or at < 0:
      raise newException(FingerprintError,
        "unreadable btrfs subvolume list line: " & line)
    var path = line[at + " path ".len .. ^1]
    const top = "<FS_TREE>/"
    if path.startsWith(top): path = path[top.len .. ^1]
    result.add((id: id, parent: parent, path: path))

proc btrfsTool(): string =
  resolveHostTool(["/usr/bin/btrfs", "/usr/sbin/btrfs", "/sbin/btrfs",
                   "/bin/btrfs"])

proc foreignSnapperSnapshotIds(exe: string): seq[string] =
  ## The subvolume ids of the snapper snapshots the add-on did not create:
  ## under every snapper configuration's ``<SUBVOLUME>/.snapshots/<n>/``,
  ## a ``snapshot`` whose ``info.xml`` has no ``repro-addon`` userdata
  ## (spec §12.2; §13 decision 100). They are left out so the base can keep
  ## taking its own snapshots (Omarchy's pre-update ones) under a do-no-harm
  ## comparison; the add-on's own stay recorded.
  let dir = "/etc/snapper/configs"
  if not dirExists(dir): return
  for kind, cfg in walkDir(dir):
    if kind notin {pcFile, pcLinkToFile}: continue
    var sub = ""
    for raw in readFile(cfg).splitLines():
      let l = raw.strip()
      if l.startsWith("SUBVOLUME="):
        sub = l["SUBVOLUME=".len .. ^1].strip(chars = {'"', '\'', ' '})
    if sub.len == 0: continue
    let snaps = sub / ".snapshots"
    if not dirExists(snaps): continue
    for k2, n in walkDir(snaps):
      if k2 != pcDir: continue
      let info = n / "info.xml"
      let snap = n / "snapshot"
      if not dirExists(snap): continue
      if fileExists(info) and snapperUserdataValue(readFile(info)).found:
        continue
      let r = runHostTool([exe, "inspect-internal", "rootid", snap],
                          timeoutSec = 30)
      if r.exitCode != 0:
        raise newException(FingerprintError, "btrfs inspect-internal " &
          "rootid " & snap & " failed: " & r.output.strip())
      result.add(r.output.strip())

proc collectBtrfsSubvolumes(fp: var Fingerprint) =
  ## ``btrfs-subvolumes`` (spec §12.2), on a btrfs root only, read as root.
  ## Unreadable (no ``btrfs`` tool, not root) raises: on a btrfs root the
  ## ``/repro`` subvolume is what this component sees, and a fingerprint
  ## without it would let an uninstall that left the store's subvolume
  ## behind compare clean.
  if not isBtrfs("/"): return
  let exe = btrfsTool()
  if exe.len == 0:
    raise newException(FingerprintError, "the root filesystem is btrfs but " &
      "no btrfs tool (btrfs-progs) is installed to list its subvolumes")
  let r = runHostTool([exe, "subvolume", "list", "-a", "/"], timeoutSec = 60)
  if r.exitCode != 0:
    raise newException(FingerprintError, "btrfs subvolume list -a / failed " &
      "(it needs root): " & r.output.strip())
  let skip = foreignSnapperSnapshotIds(exe)
  for s in parseBtrfsSubvolumeList(r.output):
    if s.id in skip: continue
    fp.add(fcBtrfsSubvolumes, s.path, "id " & s.id & " parent " & s.parent)

proc collectOmarchyHooks(fp: var Fingerprint; opts: CollectOptions) =
  ## ``omarchy-hooks`` (spec §12.2): every inode under the account's
  ## ``~/.config/omarchy/hooks``, the account's home read from the password
  ## file. A hook directory that is gone is recorded as ``absent``.
  var home = ""
  for (k, v) in parsePasswd(readFile(rootPath(opts, "/etc/passwd"))):
    if k == "user:" & opts.omarchyAccount:
      home = v.split(':')[3]
  if home.len == 0:
    raise newException(FingerprintError, "omarchy-hooks: account " &
      opts.omarchyAccount & " is not in " & rootPath(opts, "/etc/passwd"))
  let hooks = omarchyHooksDir(home)
  let abs = rootPath(opts, hooks)
  var st: Stat
  if lstat(abs.cstring, st) != 0:
    fp.add(fcOmarchyHooks, hooks, "absent")
    return
  fp.add(fcOmarchyHooks, hooks, etcEntryValue(abs))
  if not S_ISDIR(st.st_mode): return
  for path in walkDirRec(abs, yieldFilter = {pcFile, pcLinkToFile, pcDir,
                                             pcLinkToDir},
                         followFilter = {pcDir}, relative = true,
                         skipSpecial = false):
    fp.add(fcOmarchyHooks, hooks / path, etcEntryValue(abs / path))

const LiveComponents* = {fcUnitFiles, fcActiveUnits, fcSysctl, fcMounts,
                         fcNftables, fcListeners}
  ## The components read from the running system (``CollectOptions.live``)
  ## on every base.

proc liveComponentsFor*(archFamily: bool): set[FingerprintComponent] =
  ## The live components a fingerprint collects on a base: every one of
  ## ``LiveComponents`` on every base, and ``btrfs-subvolumes`` on an
  ## Arch-family base only (spec §12.2 *On Arch*). Only that one component
  ## depends on the family: limiting the others to Arch dropped the units,
  ## mounts and listeners of every Debian fingerprint once (reprobuild
  ## ``05ba6e76d7``, caught by the Debian byte-identity gate).
  result = LiveComponents
  if archFamily: result.incl fcBtrfsSubvolumes

proc collectFingerprint*(opts = CollectOptions(root: "/", live: true)):
    Fingerprint =
  ## Record the host. Raises ``FingerprintError`` when a source the
  ## fingerprint promises cannot be read -- a fingerprint with a silently
  ## missing component would compare equal to anything.
  collectEtc(result, opts)
  let status = rootPath(opts, "/var/lib/dpkg/status")
  if fileExists(status):
    collectFileComponent(result, fcDpkgStatus, parseDpkgStatus(readFile(status)))
  let diversions = rootPath(opts, "/var/lib/dpkg/diversions")
  if fileExists(diversions):
    collectFileComponent(result, fcDiversions,
                         parseDiversions(readFile(diversions)))
  let passwd = rootPath(opts, "/etc/passwd")
  if not fileExists(passwd):
    raise newException(FingerprintError, "no /etc/passwd at " & passwd)
  collectFileComponent(result, fcAccounts, parsePasswd(readFile(passwd)))
  let group = rootPath(opts, "/etc/group")
  if not fileExists(group):
    raise newException(FingerprintError, "no /etc/group at " & group)
  collectFileComponent(result, fcAccounts, parseGroup(readFile(group)))
  for p in AddonRootPaths:
    result.add(fcAddonRoots, p, addonRootValue(rootPath(opts, p)))
  if dirExists(rootPath(opts, PacmanLocalDir)):
    collectPacmanLocal(result, opts)
  if opts.omarchyAccount.len > 0:
    collectOmarchyHooks(result, opts)
  if opts.live:
    let live = liveComponentsFor(isArchFamilyRoot(rootPath(opts, "/")))
    if fcBtrfsSubvolumes in live:
      collectBtrfsSubvolumes(result)
    if fcUnitFiles in live or fcActiveUnits in live:
      collectUnits(result)
    if fcSysctl in live:
      collectSysctl(result)
    if fcMounts in live:
      var memTotalKb = 0
      try:
        for l in readFile("/proc/meminfo").splitLines():
          if l.startsWith("MemTotal:"):
            memTotalKb = parseInt(l.splitWhitespace()[1])
            break
      except CatchableError:
        discard                    # no normalisation without it
      collectFileComponent(result, fcMounts,
        parseMountinfo(readFile("/proc/self/mountinfo"), memTotalKb,
                       int(sysconf(SC_PAGESIZE)), unconfiguredDefaultMounts()))
    if fcNftables in live:
      let nft = listTableNames()
      if nft.ok:
        for t in nft.tables: result.add(fcNftables, t, "table")
      elif nftBinary().len > 0:
        result.add(fcNftables, "(unreadable)", nft.why)
    if fcListeners in live:
      var ephLo, ephHi = 0
      try:
        let r = readFile("/proc/sys/net/ipv4/ip_local_port_range").splitWhitespace()
        if r.len == 2:
          ephLo = parseInt(r[0]); ephHi = parseInt(r[1])
      except IOError, OSError, ValueError:
        discard
      for proto in ["tcp", "tcp6", "udp", "udp6"]:
        let p = "/proc/net/" & proto
        if fileExists(p):
          collectFileComponent(result, fcListeners,
                               parseProcNet(readFile(p), proto, ephLo, ephHi))
  result.exclusionsDigest = currentExclusionsDigest()
  result.normalise()

# ---------------------------------------------------------------------------
# Diff, exceptions and expectations.
# ---------------------------------------------------------------------------

proc diff*(before, after: Fingerprint): seq[DiffEntry] =
  ## Every record added, removed or changed, sorted by component and key.
  var a = initTable[(FingerprintComponent, string), string]()
  var b = initTable[(FingerprintComponent, string), string]()
  for r in before.records: a[(r.component, r.key)] = r.value
  for r in after.records: b[(r.component, r.key)] = r.value
  for r in before.records:
    let k = (r.component, r.key)
    if k notin b:
      result.add(DiffEntry(op: doRemoved, component: r.component, key: r.key,
                           before: r.value))
    elif b[k] != r.value:
      result.add(DiffEntry(op: doChanged, component: r.component, key: r.key,
                           before: r.value, after: b[k]))
  for r in after.records:
    if (r.component, r.key) notin a:
      result.add(DiffEntry(op: doAdded, component: r.component, key: r.key,
                           after: r.value))
  result.sort(proc(x, y: DiffEntry): int =
    result = cmp(ord(x.component), ord(y.component))
    if result == 0: result = cmp(x.key, y.key))

proc renderDiff*(entries: seq[DiffEntry]): string =
  for e in entries:
    case e.op
    of doAdded:
      result.add("+ " & $e.component & "\t" & escapeField(e.key) & "\t" &
                 escapeField(e.after) & "\n")
    of doRemoved:
      result.add("- " & $e.component & "\t" & escapeField(e.key) & "\t" &
                 escapeField(e.before) & "\n")
    of doChanged:
      result.add("~ " & $e.component & "\t" & escapeField(e.key) & "\t" &
                 escapeField(e.before) & " => " & escapeField(e.after) & "\n")

proc globMatch*(pattern, s: string): bool =
  ## ``*`` and ``?`` only; no character classes. Iterative with
  ## backtracking to the last star, so it is linear in practice.
  var p, i = 0
  var starP = -1
  var starI = 0
  while i < s.len:
    if p < pattern.len and (pattern[p] == '?' or pattern[p] == s[i]):
      inc p; inc i
    elif p < pattern.len and pattern[p] == '*':
      starP = p; starI = i; inc p
    elif starP >= 0:
      p = starP + 1; inc starI; i = starI
    else:
      return false
  while p < pattern.len and pattern[p] == '*': inc p
  p == pattern.len

proc parseExceptionRule*(spec: string): ExceptionRule =
  ## ``<component>:<key glob>``, e.g. ``accounts:user:systemd-*``.
  let colon = spec.find(':')
  if colon <= 0:
    raise newException(FingerprintError,
      "exception must be '<component>:<key glob>': " & spec)
  ExceptionRule(component: componentFromString(spec[0 ..< colon]),
                keyGlob: spec[colon + 1 .. ^1])

proc applyExceptions*(entries: seq[DiffEntry];
                      rules: openArray[ExceptionRule]): seq[DiffEntry] =
  ## Drop every entry an enumerated exception permits.
  for e in entries:
    var permitted = false
    for r in rules:
      if r.component == e.component and globMatch(r.keyGlob, e.key):
        permitted = true
        break
    if not permitted:
      result.add(e)

proc renderExpectation*(e: Expectation): string =
  ## ``<op>[?|/] <component>\t<key>\t<value>``; ``?`` marks an optional
  ## one, ``/`` a path-suffix one.
  $e.op & (if e.optional: "? " elif e.pathSuffix: "/ " else: " ") &
    $e.component & "\t" &
    escapeField(e.key) & "\t" & escapeField(e.value)

proc parseExpectations*(text: string): seq[Expectation] =
  ## One expectation per line: ``<op> <component>\t<key>\t<value>``.
  for raw in text.splitLines():
    if raw.len == 0 or raw.startsWith("#"): continue
    let optional = raw.len > 2 and raw[1] == '?'
    let pathSuffix = raw.len > 2 and raw[1] == '/'
    let head = if optional or pathSuffix: 3 else: 2
    if raw.len < head + 1 or raw[head - 1] != ' ':
      raise newException(FingerprintError, "malformed expectation: " & raw)
    let op = case raw[0]
      of '+': doAdded
      of '-': doRemoved
      of '~': doChanged
      else:
        raise newException(FingerprintError, "malformed expectation op: " & raw)
    let parts = raw[head .. ^1].split('\t')
    if parts.len != 3:
      raise newException(FingerprintError, "malformed expectation: " & raw)
    result.add(Expectation(op: op, component: componentFromString(parts[0]),
                           key: unescapeField(parts[1]),
                           value: unescapeField(parts[2]), optional: optional,
                           pathSuffix: pathSuffix))

type
  ExpectationReport* = object
    unexpected*: seq[DiffEntry]       ## in the diff, not expected
    missing*: seq[Expectation]        ## expected, not in the diff
    mismatched*: seq[tuple[expected: Expectation; actual: DiffEntry]]

proc ok*(r: ExpectationReport): bool =
  r.unexpected.len == 0 and r.missing.len == 0 and r.mismatched.len == 0

proc matchExpectations*(entries: seq[DiffEntry];
                        expected: seq[Expectation]): ExpectationReport =
  ## The diff must equal the expectation set exactly: every expected record
  ## present with the expected op and value, and nothing else.
  var byKey = initTable[(FingerprintComponent, string), DiffEntry]()
  for e in entries: byKey[(e.component, e.key)] = e
  var used = initHashSet[(FingerprintComponent, string)]()
  var optionals: seq[Expectation]
  for x in expected:
    if x.optional:
      optionals.add(x)        # matched against what is left, by glob
      continue
    if x.pathSuffix:
      # Exactly one entry of the component whose key ends at the segment.
      var hits: seq[DiffEntry]
      for e in entries:
        if e.component == x.component and (e.component, e.key) notin used and
            (e.key == x.key or e.key.endsWith("/" & x.key)):
          hits.add(e)
      if hits.len == 0:
        result.missing.add(x)
        continue
      let actual = hits[0]       # any further hit stays unexpected
      used.incl((actual.component, actual.key))
      let value = if x.op == doRemoved: actual.before else: actual.after
      if actual.op != x.op or (x.value != "*" and x.value != value):
        result.mismatched.add((expected: x, actual: actual))
      continue
    let k = (x.component, x.key)
    if k notin byKey:
      result.missing.add(x)
      continue
    let actual = byKey[k]
    used.incl(k)
    let value = if x.op == doRemoved: actual.before else: actual.after
    if actual.op != x.op or (x.value != "*" and x.value != value):
      result.mismatched.add((expected: x, actual: actual))
  for e in entries:
    if (e.component, e.key) in used: continue
    var accepted = false
    for x in optionals:
      let value = if x.op == doRemoved: e.before else: e.after
      if x.component == e.component and globMatch(x.key, e.key) and
          (x.op == e.op or x.value == "*") and
          (x.value == "*" or x.value == value):
        accepted = true
        break
    if not accepted:
      result.unexpected.add(e)

proc renderExpectationReport*(r: ExpectationReport): string =
  for e in r.unexpected:
    result.add("unexpected: " & renderDiff(@[e]))
  for x in r.missing:
    result.add("missing:    " & renderExpectation(x) & "\n")
  for m in r.mismatched:
    result.add("mismatched: expected " & renderExpectation(m.expected) &
               " got " & renderDiff(@[m.actual]))
