## Execution leases — Distributed-Execution M7 (deployment-security-architecture.md
## CONF-5, CONF-1, FLOW-3, DET-1, DET-2).
##
## A remote goal runs in an EXECUTION LEASE: a fresh directory under the
## worker's lease root (`<leaseRoot>/<leaseId>/{wt,tmp,home}`) and a process
## confined to it — never in the daemon's own process, user or home. The
## worktree-pool leases M1 adds are the enumerated writable set; nothing
## else is writable.
##
## THREE LAYERS, each switchable on its own so a test can remove exactly one
## and observe the one breach it stops (`LeaseLayer`). Production runs every
## layer the host supports (`availableLeaseLayers`): all three in the
## hardened profile (or no worker role); in the trusted profile on Linux the
## namespace layer always, Landlock and the floor when the host has them.
## The daemon and the CLI expose no knob:
##
## | layer       | Linux (`c/repro_lease_linux.c`)                     | macOS (Seatbelt)                                  | without it        |
## |-------------|-----------------------------------------------------|---------------------------------------------------|-------------------|
## | namespace   | user+mount+net+pid+ipc+uts namespaces; a NEW ROOT   | `file-read*`/`file-write*` denied beneath the     | reads a neighbour |
## |             | with only the read roots, the closure and this      | lease root and daemon state, own lease re-allowed |                   |
## |             | lease; every writable mount noexec; private /tmp    |                                                   |                   |
## | landlock    | writes only beneath the lease; reads only beneath   | `file-write*` denied except the lease; file       | writes outside    |
## |             | the read roots and the lease root; exec only        | content read only beneath the read roots and the  |                   |
## |             | beneath the closure and declared output dirs        | lease root; `process-exec*` only from the closure |                   |
## | floor       | a subordinate uid PER LEASE SLOT (newuidmap) +      | `network-outbound` to unix sockets denied;        | reaches the daemon|
## |             | derived seccomp allow-list, only AF_INET/AF_INET6/  | signals and process-info on others denied         |                   |
## |             | AF_UNIX sockets; a connect/send to a unix socket    |                                                   |                   |
## |             | that EXISTS in the lease's view refused + reported  |                                                   |                   |
## |             | (a pathname socket is not scoped by the network     |                                                   |                   |
## |             | namespace); one that reaches nothing fails with the |                                                   |                   |
## |             | kernel's error, unreported (G38)                    |                                                   |                   |
##
## Windows (trusted profile only): the action runs in a Job Object
## (kill-on-close, the whole process tree), with only its own stdio handles
## inherited, AS THE DAEMON'S OWN USER (no separate build user or restricted
## token yet — an M2 deliverable). That is lifecycle, not a boundary (the
## research behind the trust profiles: job objects give lifecycle and limits
## only): the filesystem and the network are unconfined and `hidePaths` is
## not enforced, so a goal can read the worker's host key. The isolation
## level `windows-job` recorded in every execution record says so. The hardened profile refuses macOS and Windows workers until a
## VM-grade boundary exists for them (M8 deliverable).
##
## ISOLATION LEVEL: every outcome names what confined it
## (`linux-namespace`, `macos-seatbelt`, `windows-job`; a test that removed
## a layer gets `linux-partial[...]`), and the receiver records it in the
## goal's execution record.
##
## EGRESS (FLOW-3) is not a layer: it is always on. Deny-by-default; each
## allow-listed destination is reachable only through a forwarder the
## supervisor runs outside the lease, so the allow-list lives below the
## daemon and no recipe can widen it. On Linux the lease has its own network
## namespace with loopback only (no route anywhere) and the supervisor also
## refuses and reports any connect/send naming another destination. On macOS
## Seatbelt allows only the forwarders' loopback ports and the kernel reports
## every denial to the unified log, tagged with the lease id, which the
## supervisor collects (`log stream`). That report channel is LOSSY: it is
## shared with every sandboxed process on the host, and under report load
## the kernel's reports are dropped before they reach the log (measured
## 2026-10-27; threat model G8, G41). The denial itself always holds; a
## macOS lease's reports are best-effort, which the trusted profile accepts
## (the hardened profile refuses macOS workers). The loss-free path is M8's
## VM boundary, where the guest's network is a host-side attachment the
## supervisor reads in process.
##
## A forwarded connection is TCP end to end on both platforms: what arrives
## is forwarded at once (no buffering for a fuller read), an EOF in one
## direction is passed on as a half-close while the other keeps flowing,
## and the sockets are closed once both directions finished or either
## failed — so a request/response or interactive protocol works through it,
## and a lease closing early cannot crash the supervisor
## (`startEgressForwarder`; Linux: `c/repro_lease_linux.c`, `pump`).
##
## DETECTION (DET-1, DET-2): every denied egress attempt, every exec outside
## the closure, every syscall the floor refuses, every file access the
## filesystem layer refuses, and every connect/send to a unix socket that
## exists in the lease's view comes back as a `LeaseReport` — handed to
## `onReport` AS IT HAPPENS and collected in `LeaseOutcome.reports`. (Code
## loaded from a written file WITHOUT an execve of its own is not detected:
## the noexec writable mounts stop it — executable mappings are not
## intercepted.) The receiver records each report in the goal's execution
## record and the local detection log in both profiles, and in the HARDENED
## profile also forwards it to the evidence sink at once (threat model
## G21); a trusted worker has no sink.
##
## THE CLOSURE (DET-1, the CONF-2 compensating control; threat model G25)
## is computed, not assumed: `computeLeaseClosure` takes the Nix store
## closure (`nix-store -qR`) of the system profile (NixOS), of every store
## path on the daemon's `PATH`, and of the daemon's own executable — plus
## the base system's executable directories on a host that is not NixOS —
## instead of all of `/nix/store`.
##
## RESOURCES (threat model G31): the daemon never reads more of a lease's
## stdout, stderr or report than it keeps (`MaxCapturedOutput`, read from
## the END of the file), and on Linux a lease runs under process and
## file-size limits, and in a cgroup of its own with memory and process
## limits when the worker's cgroup is delegated (`leaseCgroupFor`).
##
## macOS has no namespace or Landlock equivalent stronger than Seatbelt and
## no unprivileged way to run the lease as another user; that is a recorded
## deviation in `Distributed-Execution-Threat-Model.md` (exit condition: a
## VM-grade boundary through Virtualization.framework, or a dedicated lease
## user provisioned by M6). The Seatbelt namespace group hides the lease
## root and the daemon state, which contain the lease's own directory; it
## re-allows the METADATA (never the listing or content) of exactly the
## lease's ancestors, so `mkdir -p` from the root and `stat`/`realpath` of
## its own path work inside the lease as they do in the Linux new root.

import std/[algorithm, asyncdispatch, asyncnet, json, nativesockets, net, os,
            osproc, streams, strtabs, strutils, tables, times]
when defined(posix):
  import std/posix

import repro_core/ambient_execution
import repro_core/host_nix_calls
import repro_core/seatbelt_network
when defined(posix):
  import repro_core/descriptor_inheritance

# Every process this module starts is a fixed SYSTEM binary named by
# absolute path (`/bin/sh`, `/usr/bin/sandbox-exec`, `/usr/bin/log`) or the
# setuid id-mapping helpers (`newuidmap` / `newgidmap`, resolved on PATH
# because distributions install them in different places). None is chosen
# by a caller or a recipe; the action itself runs only through them, under
# confinement. Hence the explicit `uncontrolled*` wrappers.

type
  LeaseLayer* = enum
    llNamespace = "namespace"
    llLandlock = "landlock"
    llFloor = "floor"

  EgressDestination* = object
    name*: string
      ## Exposed to the action as `REPRO_LEASE_EGRESS_<NAME>=host:port`.
    host*: string
      ## The real destination (an IPv4 literal; DNS is not available inside
      ## a lease — FLOW-3 "including DNS").
    port*: int

  LeaseSpec* = object
    leaseId*: string
    leaseRoot*: string
      ## Parent of every lease on this worker.
    leaseDir*: string
      ## This lease: `<leaseRoot>/<leaseId>`.
    metaDir*: string
      ## Supervisor output (status, reports, stdout, stderr); OUTSIDE the
      ## lease root, so the lease never sees or edits it.
    cwd*: string
    argv*: seq[string]
      ## `argv[0]` must be absolute (no PATH search inside a lease).
    env*: seq[(string, string)]
      ## The complete environment (nothing is inherited from the daemon).
    readRoots*: seq[string]
      ## Toolchain / system roots the action may read.
    closureRoots*: seq[string]
      ## Where executables may come from (DET-1's known closure).
    outputDirs*: seq[string]
      ## Declared output directories inside the worktree: writable (as part
      ## of the lease) and executable (a test runs what the build produced).
    extraWritable*: seq[string]
      ## Writable roots OTHER than the lease (Linux: bound read-write and
      ## noexec in the new root; Landlock write rules). Used only by tests
      ## of the floor layer; a production goal's only writable tree is its
      ## lease.
    hidePaths*: seq[string]
      ## The daemon's state directory and anything else no lease may see.
    egress*: seq[EgressDestination]
    layers*: set[LeaseLayer]
    timeoutMs*: int
    cgroupPath*: string
      ## Linux: a cgroup directory (already created, limits written) the
      ## whole lease is placed in; empty = none.
    nprocLimit*: int
      ## Linux floor: RLIMIT_NPROC of the lease user (0 = the default).
    fsizeLimit*: int64
      ## Linux floor: RLIMIT_FSIZE (0 = the default).
    slot*: int
      ## Linux floor: the lease slot (0-based). Each concurrent lease runs
      ## as its own subordinate uid/gid — the first of the user's range plus
      ## the slot — so two leases never share a uid.
    inputsDir*: string
      ## The materialized input artifacts — the content-addressed outputs of
      ## the goal node's declared input nodes — inside the lease (never in
      ## the worktree); "" = none. The action reads and EXECUTES them but
      ## cannot change them: Linux binds the directory read-only without
      ## noexec over the noexec lease; macOS denies writes beneath it. Its
      ## path is exposed to the action as `REPRO_LEASE_INPUTS`.
    siblingsDir*: string
      ## Distributed-Execution M1: the snapshot's `repro develop` siblings,
      ## each materialized and verified under `<siblingsDir>/<name>` (the
      ## directory name is `repro_workspace_snapshot.siblingDirName` of its
      ## repository id) inside the lease, never in the worktree; "" = none.
      ## Exposed exactly like the input artifacts — read-only and executable
      ## (Linux binds it read-only without noexec; macOS denies writes
      ## beneath it) — as `REPRO_DEVELOP_SIBLINGS`.
    memfdNoexec*: bool
      ## HARDENED: the `vm.memfd_noexec = 2` policy (a memfd_create without
      ## MFD_NOEXEC_SEAL is refused and reported), enforced by the lease's
      ## seccomp filter on a kernel that supports it (Linux 6.3+).

  LeaseReport* = object
    kind*: string
      ## `egress-denied`, `exec-outside-closure`, `fs-denied`,
      ## `syscall-denied`, `reports-suppressed` (a flood summarized).
    detail*: string
    syscall*: string
    pid*: int
    count*: int
      ## For `reports-suppressed`: how many were folded.

  ReportSink* = proc(report: LeaseReport) {.gcsafe, closure.}

  LeaseOutcome* = object
    started*: bool
    exitCode*: int
    signal*: int
    timedOut*: bool
    error*: string
      ## Set when the lease could not be set up (then nothing ran).
    stdout*: string
    stderr*: string
    reports*: seq[LeaseReport]
    egressEnv*: seq[(string, string)]
    isolation*: string
      ## What confined the action: `linux-namespace`, `macos-seatbelt`,
      ## `windows-job` (or `linux-partial[...]` when a test removed a layer).

  LeaseHandle* = ref object
    ## A running lease, for a worker that stops while it runs
    ## (`cancelLease`). Linux only: the other backends ignore it.
    pid*: int
      ## The lease supervisor while it runs; 0 before it is spawned and
      ## once it has been reaped.
    cancelled*: bool

const
  DefaultLeaseLayers* = {llNamespace, llLandlock, llFloor}
  MaxCapturedOutput* = 1024 * 1024
    ## The most of a lease's stdout or stderr the daemon ever reads (the
    ## END of it — the useful part of a failing build).
  MaxLeaseReports* = 10_000
    ## Report lines kept per lease; the supervisor already folds floods.
  DefaultLeaseNprocLimit* = 4_096
  DefaultLeaseFsizeLimit* = 16'i64 * 1024 * 1024 * 1024

when defined(linux):
  {.compile: "../../c/repro_lease_linux.c".}
  proc c_repro_lease_memfd_noexec_supported(): cint {.importc:
    "repro_lease_memfd_noexec_supported".}

proc memfdNoexecSupported*(): bool =
  ## Whether the hardened memfd policy can be enforced here (Linux 6.3+).
  when defined(linux):
    c_repro_lease_memfd_noexec_supported() != 0
  else:
    false

proc isolationLevelOf*(spec: LeaseSpec): string =
  ## The isolation level a lease under `spec` runs at on this platform —
  ## exactly the layers that confined it. Linux: `linux-namespace` (the new
  ## root, noexec writable mounts, the namespaces) plus `+landlock` and
  ## `+floor` when those layers ran, plus `+memfd-noexec` when the hardened
  ## memfd policy was enforced — e.g. `linux-namespace+landlock+floor` vs
  ## `linux-namespace` on a trusted worker without Landlock or a
  ## subordinate uid range. A lease without the namespace layer (only a
  ## test removes it) is `linux-partial[...]`.
  when defined(linux):
    if llNamespace notin spec.layers:
      var names: seq[string] = @[]
      for l in spec.layers: names.add($l)
      return "linux-partial[" & names.join(",") & "]"
    result = "linux-namespace"
    if llLandlock in spec.layers: result.add("+landlock")
    if llFloor in spec.layers: result.add("+floor")
    if spec.memfdNoexec and memfdNoexecSupported(): result.add("+memfd-noexec")
  elif defined(macosx): "macos-seatbelt"
  elif defined(windows): "windows-job"
  else: "none"

type
  IsolationLevel* = object
    ## A parsed isolation level: its base (`linux-namespace`,
    ## `macos-seatbelt`, `windows-job`) and the SET of layers added to it
    ## (`landlock`, `floor`, `memfd-noexec`) — duplicates collapse.
    base*: string
    layers*: seq[string]
      ## Sorted, unique.
    known*: bool
      ## False for an unknown base, a `linux-partial[...]` lease, or an
      ## empty string.

const
  LinuxIsolationLayers* = ["landlock", "floor", "memfd-noexec"]
    ## The layers a `linux-namespace` level may name.

proc baseRank(base: string): int =
  ## How much a base confines on its own: `windows-job` (lifecycle only —
  ## no filesystem or network confinement) < `macos-seatbelt` <
  ## `linux-namespace` (a new root of only the closure and the lease).
  case base
  of "linux-namespace": 3
  of "macos-seatbelt": 2
  of "windows-job": 1
  else: 0

proc parseIsolationLevel*(level: string): IsolationLevel =
  let parts = level.split('+')
  result.base = parts[0]
  result.known = baseRank(result.base) > 0
  for part in parts[1 .. ^1]:
    if result.base != "linux-namespace" or part notin LinuxIsolationLayers:
      result.known = false
    if part notin result.layers:
      result.layers.add(part)
  result.layers.sort()

proc isolationSatisfies*(achieved, required: string): bool =
  ## Whether a result confined at `achieved` meets a requester's minimum
  ## `required` (`RequesterGoalContext.minIsolation`; empty = any). A SET
  ## comparison, not a count: the achieved base must confine at least as
  ## much as the required one (`windows-job` < `macos-seatbelt` <
  ## `linux-namespace`), and every layer the requirement names must have
  ## RUN — so `linux-namespace+floor+memfd-noexec` does not satisfy
  ## `linux-namespace+landlock` however many layers it has. An unknown or
  ## partial level satisfies nothing, and an unknown requirement is
  ## satisfied by nothing (fail closed).
  if required.len == 0:
    return true
  let a = parseIsolationLevel(achieved)
  let r = parseIsolationLevel(required)
  if not a.known or not r.known:
    return false
  if baseRank(a.base) < baseRank(r.base):
    return false
  for layer in r.layers:
    if layer notin a.layers:
      return false
  true

proc egressVarName*(name: string): string =
  result = "REPRO_LEASE_EGRESS_"
  for ch in name:
    result.add(if ch.isAlphaNumeric: ch.toUpperAscii else: '_')

proc readCapped*(path: string; cap = MaxCapturedOutput): string =
  ## At most the last `cap` bytes of `path`, never more in memory: a lease
  ## that writes gigabytes to stdout costs the daemon `cap` bytes (threat
  ## model G31; the whole file used to be read before it was capped).
  var f: File
  if not open(f, path, fmRead):
    return ""
  defer: f.close()
  let size = f.getFileSize()
  if size <= 0:
    return ""
  let take = int(min(size, int64(cap)))
  f.setFilePos(size - take)
  result = newString(take)
  let got = f.readBuffer(addr result[0], take)
  result.setLen(got)

proc parseReportLine*(line: string): tuple[ok: bool; report: LeaseReport] =
  if line.strip.len == 0:
    return
  try:
    let j = parseJson(line)
    var r = LeaseReport(kind: j{"kind"}.getStr, syscall: j{"syscall"}.getStr,
      pid: j{"pid"}.getInt, count: j{"count"}.getInt)
    for key in ["destination", "exe", "path", "detail"]:
      if j.hasKey(key): r.detail = j[key].getStr
    return (true, r)
  except CatchableError:
    return

type
  ReportTail = object
    ## Reads a supervisor's report file incrementally while the lease runs.
    path: string
    offset: int64
    partial: string

proc drainReports(t: var ReportTail; outcome: var LeaseOutcome;
                  onReport: ReportSink) =
  ## New complete lines since the last call, each parsed, kept and handed
  ## to `onReport` at once (threat model G21). Bounded per call.
  var f: File
  if not open(f, t.path, fmRead):
    return
  defer: f.close()
  let size = f.getFileSize()
  if size <= t.offset:
    return
  let take = int(min(size - t.offset, int64(4 * 1024 * 1024)))
  f.setFilePos(t.offset)
  var chunk = newString(take)
  let got = f.readBuffer(addr chunk[0], take)
  chunk.setLen(got)
  t.offset += int64(got)
  var text = t.partial & chunk
  let last = text.rfind('\n')
  if last < 0:
    t.partial = text
    return
  t.partial = text[last + 1 .. ^1]
  for line in text[0 ..< last].splitLines:
    let parsed = parseReportLine(line)
    if not parsed.ok:
      continue
    if outcome.reports.len < MaxLeaseReports:
      outcome.reports.add(parsed.report)
    if not onReport.isNil:
      try: onReport(parsed.report) except CatchableError: discard

proc prepareLeaseDirs*(spec: LeaseSpec) =
  for d in [spec.leaseDir, spec.leaseDir / "tmp", spec.leaseDir / "home",
            spec.metaDir]:
    createDir(d)
  for d in spec.outputDirs:
    createDir(d)

# ---------------------------------------------------------------------------
# Linux backend.
# ---------------------------------------------------------------------------

when defined(linux):
  proc c_repro_lease_spawn(buf: cstring; len: cint): cint {.importc:
    "repro_lease_spawn".}
  proc c_repro_lease_supported(): cint {.importc: "repro_lease_supported".}
  proc c_repro_lease_arch_supported(): cint {.importc:
    "repro_lease_arch_supported".}
  proc c_repro_lease_pidfd_supported(): cint {.importc:
    "repro_lease_pidfd_supported".}
  proc c_repro_lease_userns_supported(): cint {.importc:
    "repro_lease_userns_supported".}
  proc c_repro_lease_idmap_probe(newuidmap, newgidmap: cstring;
      uid, gid, subuid, subgid: clong; err: cstring; errcap: cint): cint
    {.importc: "repro_lease_idmap_probe".}

  proc subordinateIds*(): tuple[ok: bool; uid, gid, count: int] =
    ## The first subordinate uid/gid range of the current user
    ## (/etc/subuid, /etc/subgid): lease slot `k` runs as `uid + k`,
    ## `gid + k`; `count` bounds the slots.
    let user = getEnv("USER", getEnv("LOGNAME"))
    let uidStr = $getuid()
    proc firstOf(path: string): tuple[start, count: int] =
      result = (-1, 0)
      if not fileExists(path): return
      for line in readFile(path).splitLines:
        let f = line.split(':')
        if f.len == 3 and (f[0] == user or f[0] == uidStr):
          try: return (parseInt(f[1]), parseInt(f[2])) except ValueError: discard
    let u = firstOf("/etc/subuid")
    let g = firstOf("/etc/subgid")
    (u.start > 0 and g.start > 0, u.start, g.start, min(u.count, g.count))

  proc landlockAbi*(): int = int(c_repro_lease_supported())

  proc idMappingRefusal*(newuidmap, newgidmap: string): string =
    ## Why the floor's id mapping cannot be installed here, or "" when it
    ## can: the helpers are run on a throwaway user namespace with the
    ## mapping of lease slot 0 (`c/repro_lease_linux.c`
    ## `repro_lease_idmap_probe`), so the answer is what a floor lease would
    ## meet, not whether the helpers merely exist.
    let ids = subordinateIds()
    if not ids.ok:
      return "no subordinate uid/gid range for the lease user"
    var err = newString(512)
    let mapped = c_repro_lease_idmap_probe(newuidmap.cstring,
      newgidmap.cstring, clong(getuid()), clong(getgid()), clong(ids.uid),
      clong(ids.gid), err.cstring, cint(err.len))
    err.setLen(err.cstring.len)
    if mapped != 0: ""
    elif err.len > 0: err
    else: "the id-mapping helpers refused the map"

  proc kv(buf: var string; k, v: string) =
    buf.add(k); buf.add('\0'); buf.add(v); buf.add('\0')

  proc spawnLinux(spec: LeaseSpec; cleanup: bool;
                  outcome: var LeaseOutcome): int =
    let ids = subordinateIds()
    var buf = ""
    buf.kv("mode", if cleanup: "cleanup" else: "run")
    buf.kv("lease_id", spec.leaseId)
    buf.kv("lease_root", spec.leaseRoot)
    buf.kv("lease_dir", spec.leaseDir)
    buf.kv("cwd", spec.cwd)
    let tag = if cleanup: "cleanup-" else: ""
    buf.kv("status", spec.metaDir / (tag & "status"))
    buf.kv("stage", spec.metaDir / (tag & "root"))
    buf.kv("report", spec.metaDir / (tag & "report.jsonl"))
    buf.kv("stdout", spec.metaDir / "stdout")
    buf.kv("stderr", spec.metaDir / "stderr")
    for a in spec.argv: buf.kv("arg", a)
    var env = spec.env
    for i, d in spec.egress:
      let inner = "127.0.0." & $(10 + i) & ":" & $d.port
      env.add((egressVarName(d.name), inner))
      outcome.egressEnv.add((egressVarName(d.name), inner))
      buf.kv("dest", d.name & "|" & d.host & "|" & $d.port & "|127.0.0." &
        $(10 + i) & "|" & $d.port)
    if spec.inputsDir.len > 0:
      env.add(("REPRO_LEASE_INPUTS", spec.inputsDir))
    if spec.siblingsDir.len > 0:
      env.add(("REPRO_DEVELOP_SIBLINGS", spec.siblingsDir))
    for (k, v) in env: buf.kv("env", k & "=" & v)
    for r in spec.readRoots: buf.kv("read", r)
    for r in spec.closureRoots:
      buf.kv("exec", r)
      buf.kv("closure", r)
    for r in spec.outputDirs:
      buf.kv("exec", r)
      buf.kv("closure", r)
    if spec.inputsDir.len > 0 and not cleanup:
      buf.kv("exec", spec.inputsDir)
      buf.kv("closure", spec.inputsDir)
      buf.kv("input", spec.inputsDir)
    if spec.siblingsDir.len > 0 and not cleanup:
      buf.kv("exec", spec.siblingsDir)
      buf.kv("closure", spec.siblingsDir)
      buf.kv("input", spec.siblingsDir)
    if spec.memfdNoexec and memfdNoexecSupported():
      buf.kv("memfd_noexec", "1")
    buf.kv("write", spec.leaseDir)
    for r in spec.extraWritable: buf.kv("write", r)
    for h in spec.hidePaths: buf.kv("hide", h)
    buf.kv("layer_ns", if llNamespace in spec.layers: "1" else: "0")
    buf.kv("layer_landlock", if llLandlock in spec.layers: "1" else: "0")
    let floor = llFloor in spec.layers
    buf.kv("layer_floor", if floor: "1" else: "0")
    buf.kv("uid", $getuid())
    buf.kv("gid", $getgid())
    if floor:
      if not ids.ok:
        outcome.error = "the floor needs a subordinate uid/gid range " &
          "(/etc/subuid, /etc/subgid) for the lease user"
        return -1
      if spec.slot < 0 or spec.slot >= ids.count:
        outcome.error = "lease slot " & $spec.slot & " is outside the " &
          "subordinate id range (" & $ids.count & " ids)"
        return -1
      buf.kv("subuid", $(ids.uid + spec.slot))
      buf.kv("subgid", $(ids.gid + spec.slot))
    let nu = uncontrolledFindExe("newuidmap")
    let ng = uncontrolledFindExe("newgidmap")
    if nu.len > 0: buf.kv("newuidmap", nu)
    if ng.len > 0: buf.kv("newgidmap", ng)
    buf.kv("timeout_ms", $spec.timeoutMs)
    buf.kv("nproc_limit", $(if spec.nprocLimit > 0: spec.nprocLimit
                            else: DefaultLeaseNprocLimit))
    buf.kv("fsize_limit", $(if spec.fsizeLimit > 0: spec.fsizeLimit
                            else: DefaultLeaseFsizeLimit))
    if spec.cgroupPath.len > 0 and not cleanup:
      buf.kv("cgroup", spec.cgroupPath)
    let pid = c_repro_lease_spawn(buf.cstring, cint(buf.len))
    if pid == -ENOTSUP:
      # `c/repro_lease_linux.c` has no backend for this CPU (no derived
      # seccomp floor), and refuses every lease rather than run one
      # unconfined.
      outcome.error = "execution leases are not supported on this " &
        "architecture (" & hostCPU & "): no confinement backend"
      return -1
    if pid < 0:
      outcome.error = "lease launcher refused its configuration (errno " &
        $(-pid) & ")"
      return -1
    int(pid)


  proc readStatus(path: string; outcome: var LeaseOutcome) =
    if not fileExists(path):
      outcome.error = "the lease supervisor wrote no status"
      return
    for line in readFile(path).splitLines:
      let eq = line.find('=')
      if eq < 0: continue
      let (k, v) = (line[0 ..< eq], line[eq + 1 .. ^1])
      case k
      of "exit": outcome.exitCode = parseInt(v)
      of "signal": outcome.signal = parseInt(v)
      of "timedout": outcome.timedOut = v == "1"
      of "error": outcome.error = v
      else: discard

  proc runLeaseLinux(spec: LeaseSpec; onReport: ReportSink;
                     handle: LeaseHandle): Future[LeaseOutcome] {.async.} =
    var outcome = LeaseOutcome()
    prepareLeaseDirs(spec)
    let pid = spawnLinux(spec, cleanup = false, outcome)
    if pid < 0:
      return outcome
    if not handle.isNil:
      handle.pid = pid
    var tail = ReportTail(path: spec.metaDir / "report.jsonl")
    # Wait for the supervisor, forwarding its reports as they appear.
    var status: cint = 0
    while true:
      # `cancelLease` already reaped it: its pid may name another child now.
      if not handle.isNil and handle.cancelled: break
      let r = waitpid(Pid(pid), status, WNOHANG)
      drainReports(tail, outcome, onReport)
      if r == Pid(pid) or r < 0: break
      await sleepAsync(20)
    if not handle.isNil:
      handle.pid = 0
    drainReports(tail, outcome, onReport)
    readStatus(spec.metaDir / "status", outcome)
    outcome.started = outcome.error.len == 0
    outcome.isolation = isolationLevelOf(spec)
    outcome.stdout = readCapped(spec.metaDir / "stdout")
    outcome.stderr = readCapped(spec.metaDir / "stderr")
    return outcome

# ---------------------------------------------------------------------------
# macOS backend.
# ---------------------------------------------------------------------------

proc sbplString(s: string): string =
  ## An SBPL string literal (`repro_core/seatbelt_network`, shared with the
  ## engine's macOS `netDenied` profile).
  sbplQuote(s)

proc realOrSelf(p: string): string =
  ## Seatbelt matches resolved paths (`/tmp` is `/private/tmp` on macOS).
  try: expandFilename(p) except OSError: p

proc leaseAncestors*(leaseDir: string): seq[string] =
  ## Every proper ancestor of `leaseDir`, from the root down, normalized and
  ## without a trailing separator (`/a/b/c` -> `/`, `/a`, `/a/b`). The
  ## Seatbelt profile reveals exactly these directories' metadata.
  var leaf = leaseDir.normalizedPath
  while leaf.len > 1 and leaf.endsWith('/'): leaf.setLen(leaf.len - 1)
  for a in parentDirs(leaf, fromRoot = true, inclusive = false):
    var d = a.normalizedPath
    while d.len > 1 and d.endsWith('/'): d.setLen(d.len - 1)
    if d.len > 0 and d notin result: result.add(d)

proc seatbeltProfile*(spec: LeaseSpec; forwarderPorts: seq[int]): string =
  ## The SBPL for `spec`. Later rules take precedence over earlier ones, so
  ## each layer is a broad deny followed by its narrow re-allow, and the
  ## layers are ordered landlock, namespace, floor, egress.
  let tag = "(with message " & sbplString("repro-lease-" & spec.leaseId) & ")"
  let own = sbplString(realOrSelf(spec.leaseDir))
  # The action's own stdout/stderr files live in the supervisor's meta
  # directory (outside the lease root, often under hidden daemon state).
  # Tools look them up by path (clang does), so exactly those two files are
  # re-allowed; nothing else in the meta directory is.
  let stdio = " (literal " & sbplString(realOrSelf(spec.metaDir) / "stdout") &
    ") (literal " & sbplString(realOrSelf(spec.metaDir) / "stderr") & ")"
  var p = "(version 1)\n(allow default)\n"
  if llLandlock in spec.layers:
    p.add("; landlock layer: writes only to the lease; exec only from the closure\n")
    p.add("(deny file-write* " & tag & ")\n")
    p.add("(allow file-write* (subpath " & own & ")" & stdio &
      " (literal \"/dev/null\")" &
      " (literal \"/dev/zero\") (literal \"/dev/dtracehelper\")" &
      " (regex #\"^/dev/tty\"))\n")
    # Reads, as on Linux: file CONTENT only beneath the declared read and
    # tool roots, the lease root and this lease (metadata stays readable —
    # path resolution needs it, and it holds no content). The daemon's
    # state is therefore unreadable here even without the namespace group.
    p.add("(deny file-read-data " & tag & ")\n")
    var reads = " (subpath " & sbplString(realOrSelf(spec.leaseRoot)) & ")" &
      " (subpath " & own & ")" & stdio & " (subpath \"/dev\")" &
      # The root directory's own listing: shells and libc read it at start;
      # it names top-level directories and holds no content.
      " (literal \"/\")"
    for r in spec.readRoots & spec.closureRoots & spec.outputDirs:
      reads.add(" (subpath " & sbplString(realOrSelf(r)) & ")")
    for d in [spec.inputsDir, spec.siblingsDir]:
      if d.len > 0:
        reads.add(" (subpath " & sbplString(realOrSelf(d)) & ")")
    p.add("(allow file-read-data" & reads & ")\n")
    p.add("(deny process-exec* " & tag & ")\n")
    var execs = ""
    for r in spec.closureRoots & spec.outputDirs:
      execs.add(" (subpath " & sbplString(realOrSelf(r)) & ")")
    for d in [spec.inputsDir, spec.siblingsDir]:
      if d.len > 0:
        execs.add(" (subpath " & sbplString(realOrSelf(d)) & ")")
    if execs.len > 0:
      p.add("(allow process-exec*" & execs & ")\n")
  # The namespace group comes AFTER the landlock group and names
  # `file-read-data` explicitly: the landlock group re-allows content reads
  # beneath the whole lease root (as Linux Landlock does — on Linux the mount
  # namespace hides the neighbours independently of any rule), and Seatbelt
  # ranks a rule on the specific operation above one on `file-read*`.
  if llNamespace in spec.layers:
    p.add("; namespace layer: no other lease and no daemon state is visible\n")
    p.add("(deny file-read* file-read-data file-write* (subpath " &
      sbplString(realOrSelf(spec.leaseRoot)) & ") " & tag & ")\n")
    for h in spec.hidePaths:
      p.add("(deny file-read* file-read-data file-write* (subpath " &
        sbplString(realOrSelf(h)) & ") " & tag & ")\n")
    p.add("(allow file-read* file-read-data file-write* (subpath " & own & ")" & stdio &
      ")\n")
    # The lease's own ANCESTORS: the denies above cover `<leaseRoot>` and
    # the hidden daemon state, and the lease directory lies beneath both,
    # so without this `stat` and `realpath` of the lease's own ancestors
    # failed with EPERM. Nim's `createDir`, which confirms an EEXIST from
    # `mkdir` by `stat`ing the directory, stopped at the first hidden
    # ancestor (measured on macOS 26.5). Metadata ONLY, of exactly those
    # directories (`literal`, not `subpath`): it says that directories
    # the lease already knows from its own path exist. Their listings and
    # content stay denied, so no neighbour lease's name and no daemon file
    # is read — the Linux new root likewise holds these directories. The
    # metadata does show their entry counts and change times (how many
    # neighbour leases exist and when they come and go, and when the daemon
    # creates or renames a file in its state directory): a residual the
    # threat model records under C30/G8, trusted profile only.
    var ancestors = ""
    for a in leaseAncestors(realOrSelf(spec.leaseDir)):
      ancestors.add(" (literal " & sbplString(a) & ")")
    if ancestors.len > 0:
      p.add("(allow file-read-metadata" & ancestors & ")\n")
  if llLandlock in spec.layers:
    # Last word on writes beneath the input artifacts and the develop
    # siblings (they lie inside the lease, which the groups above
    # re-allow): read and execute only.
    for d in [spec.inputsDir, spec.siblingsDir]:
      if d.len > 0:
        p.add("; input artifacts / develop siblings: read and execute, never write\n")
        p.add("(deny file-write* (subpath " &
          sbplString(realOrSelf(d)) & ") " & tag & ")\n")
  if llFloor in spec.layers:
    p.add("; floor: no unix-socket peers (the daemon), no reach into other processes\n")
    p.add(seatbeltUnixSocketDeny(tag))
    p.add("(deny signal (target others) " & tag & ")\n")
    p.add("(deny process-info* (target others))\n")
    p.add("(allow process-info* (target self))\n")
  p.add("; egress: deny by default; only the supervisor's forwarders\n")
  # The network rules are the shared builder's, so the lease's and the
  # engine's macOS `netDenied` profile cannot drift (Sandbox-And-Monitoring,
  # SRE-M3 position M3-a); the forwarders are the lease's own re-allows.
  p.add(seatbeltIpEgressDeny(tag, forwarderPorts))
  p

when defined(posix):
  # The egress forwarder (macOS; Linux forwards in `c/repro_lease_linux.c`
  # with the same rules). One forwarded connection is two directions, each
  # pumped by its own task, and the connection is a TCP connection end to
  # end, half-close included:
  #
  # * a read returns whatever has arrived (unbuffered sockets) and it is
  #   sent on at once, so a request/response or interactive protocol never
  #   waits for a buffer to fill;
  # * when one direction reaches EOF, only the WRITE side of its peer is
  #   shut down (the EOF is passed on) and the other direction keeps
  #   flowing — a client that half-closes after its request still gets the
  #   response;
  # * a direction that fails shuts both sockets down, which ends the other
  #   direction's pending read instead of closing the socket under it;
  # * the sockets are closed once, by whichever direction finishes LAST, so
  #   no task ever reads or writes a closed socket (asyncnet asserts on that,
  #   and an AssertionDefect is not a CatchableError: it used to escape and
  #   kill the worker daemon).
  const EgressReadChunk = 16384

  type ForwardedConnection = ref object
    inner, outer: AsyncSocket
    directionsLeft: int

  proc shutdownSide(s: AsyncSocket; how: cint) =
    ## Never raises: the peer may already be gone (ENOTCONN), which is fine.
    discard posix.shutdown(s.getFd, how)

  proc directionFinished(c: ForwardedConnection) =
    dec c.directionsLeft
    if c.directionsLeft == 0:
      try: c.inner.close() except CatchableError: discard
      try: c.outer.close() except CatchableError: discard

  proc pumpDirection(c: ForwardedConnection; src, dst: AsyncSocket) {.async.} =
    var reachedEof = false
    try:
      while true:
        # No `SafeDisconn`: a reset or a send to a peer that is gone is a
        # failure of this direction, not a silent EOF or a silent drop.
        let data = await src.recv(EgressReadChunk, flags = {})
        if data.len == 0:
          reachedEof = true
          break
        await dst.send(data, flags = {})
    except CatchableError:
      discard
    if reachedEof:
      shutdownSide(dst, SHUT_WR)
    else:
      shutdownSide(src, SHUT_RDWR)
      shutdownSide(dst, SHUT_RDWR)
    directionFinished(c)

  proc forwardConnection(inner: AsyncSocket;
                         dest: EgressDestination) {.async.} =
    when defined(macosx):
      # An accepted socket does not inherit SO_NOSIGPIPE: a send to a lease
      # that went away must be an error here, not a SIGPIPE to the daemon.
      try: inner.getFd.setSockOptInt(SOL_SOCKET, SO_NOSIGPIPE, 1)
      except CatchableError: discard
    var outer: AsyncSocket
    try:
      # Inside the try: out of descriptors is a refused connection, not an
      # exception escaping `asyncCheck` into the daemon's dispatcher.
      outer = newAsyncSocket(buffered = false)
      await outer.connect(dest.host, Port(dest.port))
    except CatchableError:
      try: inner.close() except CatchableError: discard
      if outer != nil:
        try: outer.close() except CatchableError: discard
      return
    let c = ForwardedConnection(inner: inner, outer: outer, directionsLeft: 2)
    # Neither task raises (each catches every error and finishes through
    # `directionFinished`), so `asyncCheck` cannot take the daemon down.
    asyncCheck pumpDirection(c, inner, outer)
    asyncCheck pumpDirection(c, outer, inner)

  proc forwardLoop(listener: AsyncSocket; dest: EgressDestination;
                   running: ref bool) {.async.} =
    ## `listener` must be unbuffered (`newAsyncSocket(buffered = false)`):
    ## an accepted socket inherits it, and a buffered recv waits for a full
    ## chunk.
    while running[]:
      var inner: AsyncSocket
      try:
        inner = await listener.accept()
      except CatchableError:
        break
      if not running[]:
        try: inner.close() except CatchableError: discard
        break
      # Each connection dials on its own, so a slow destination does not
      # hold up the next accept.
      asyncCheck forwardConnection(inner, dest)

  proc startEgressForwarder*(dest: EgressDestination; running: ref bool):
      tuple[listener: AsyncSocket; port: int] =
    ## A forwarder for `dest` on an ephemeral loopback port, served on the
    ## current dispatcher until `running[]` is false and the listener is
    ## closed. Exported for `runLeaseSeatbelt` and its tests.
    let l = newAsyncSocket(buffered = false)
    l.setSockOpt(OptReuseAddr, true)
    l.bindAddr(Port(0), "127.0.0.1")
    l.listen()
    result = (l, int(getLocalAddr(l.getFd(), Domain.AF_INET)[1]))
    asyncCheck forwardLoop(l, dest, running)

proc parseSandboxLog(text, leaseId: string): seq[LeaseReport] =
  let marker = "repro-lease-" & leaseId
  for line in text.splitLines:
    if marker notin line: continue
    try:
      let msg = parseJson(line){"eventMessage"}.getStr
      # "Sandbox: <proc>(<pid>) deny(1) <operation> <target>\n<tag>"
      let first = msg.splitLines[0]
      let d = first.find("deny(")
      if d < 0: continue
      let rest = first[d .. ^1].splitWhitespace()
      if rest.len < 2: continue
      let op = rest[1]
      let target = if rest.len >= 3: rest[2 .. ^1].join(" ") else: ""
      var pid = 0
      let lp = first.find('(')
      let rp = first.find(')')
      if lp > 0 and rp > lp:
        try: pid = parseInt(first[lp + 1 ..< rp]) except ValueError: discard
      let kind =
        if op.startsWith("network-outbound"): "egress-denied"
        elif op.startsWith("process-exec"): "exec-outside-closure"
        else: "fs-denied"
      result.add(LeaseReport(kind: kind, detail: target, syscall: op, pid: pid))
    except CatchableError:
      discard

when defined(posix):
  proc readAvailable(fd: cint): string =
    ## Whatever the (non-blocking) descriptor holds now; never waits.
    var buf: array[16384, char]
    while true:
      let n = posix.read(fd, addr buf[0], buf.len)
      if n <= 0: break
      let old = result.len
      result.setLen(old + n)
      copyMem(addr result[old], addr buf[0], n)

when defined(posix):
  type
    LeaseProcess* = object
      ## The wrapper process of a macOS lease, started as the LEADER OF A
      ## PROCESS GROUP of its own (`pid == pgid`), so the whole lease can be
      ## signalled as one. `osproc` cannot do that (its spawn offers no
      ## `POSIX_SPAWN_SETPGROUP`), hence this small spawn of our own.
      pid*: Pid
      reaped: bool
      status: int

  proc exitCodeOf(status: cint): int =
    if WIFEXITED(status): int(WEXITSTATUS(status))
    elif WIFSIGNALED(status): 128 + int(WTERMSIG(status))
    else: int(status)

  proc running*(p: var LeaseProcess): bool =
    ## True until the wrapper has exited (reaping it when it has).
    if p.reaped: return false
    var st: cint
    let r = waitpid(p.pid, st, WNOHANG)
    if r == p.pid:
      p.reaped = true
      p.status = exitCodeOf(st)
      return false
    if r < 0:
      p.reaped = true
      p.status = -1
      return false
    true

  proc waitForExit*(p: var LeaseProcess): int =
    ## Blocks until the wrapper exits and returns its exit code (128+signal
    ## when a signal ended it).
    if not p.reaped:
      var st: cint
      while true:
        let r = waitpid(p.pid, st, 0)
        if r == p.pid:
          p.status = exitCodeOf(st)
          break
        if r < 0 and errno != EINTR:
          p.status = -1
          break
      p.reaped = true
    p.status

  proc parentLinks(): seq[(int, int)] =
    ## The (pid, ppid) pair of every process in the process table.
    ##
    ## Linux: read from `/proc/<pid>/stat` (proc(5)). `/bin/ps` is not
    ## there on every Linux host (NixOS has none), and a `ps` found on PATH
    ## would be whatever the daemon's environment happens to name. The
    ## second field, the command name, is in parentheses and may itself hold
    ## spaces and `)`, so the fields after it are counted from the LAST `)`:
    ## state, then ppid. A process that exits between the directory listing
    ## and the read is skipped (it has no descendants left to find).
    ##
    ## Elsewhere (macOS, where the Seatbelt backend runs): `/bin/ps`, a fixed
    ## system binary there, so no PATH lookup is involved. Returns nothing
    ## when the table cannot be read.
    result = newSeq[(int, int)]()
    when defined(linux):
      for kind, name in walkDir("/proc", relative = true):
        if kind != pcDir or name.len == 0 or not name[0].isDigit: continue
        var pid, ppid: int
        try:
          pid = parseInt(name)
          let stat = readFile("/proc" / name / "stat")
          let close = stat.rfind(')')
          if close < 0: continue
          let rest = stat.substr(close + 1).splitWhitespace
          if rest.len < 2: continue
          ppid = parseInt(rest[1])
        except ValueError, IOError, OSError:
          continue
        result.add((pid, ppid))
    else:
      let (text, code) = uncontrolledExecCmdEx("/bin/ps -A -o pid= -o ppid=")
      if code != 0: return
      for line in text.splitLines:
        let f = line.splitWhitespace
        if f.len != 2: continue
        try:
          result.add((parseInt(f[0]), parseInt(f[1])))
        except ValueError: discard

  proc descendantsOf*(root: Pid): seq[Pid] =
    ## Every live descendant of `root` (not `root` itself), found by walking
    ## the parent links of the process table (`parentLinks`). This finds
    ## what a process group cannot: a descendant that called
    ## `setsid`/`setpgid` and so left the group.
    var children: Table[int, seq[int]]
    # `newSeq[Pid]()`, never `@[]`, for an empty `seq[Pid]` (here and in
    # `killProcessTree`). Under ORC, Nim (2.2.8 upstream and the dev shell's
    # fork alike) types an empty `@[]` through a cache that does not tell
    # two `int32` aliases with different C names apart: once any module in
    # the build has made an empty `seq[cint]` from `@[]` (repro_core's
    # `descriptor_inheritance` does), the `@[]` here is emitted as that
    # `seq[cint]` and assigned to the `seq[Pid]` result. gcc 14+ rejects that
    # assignment (`-Wincompatible-pointer-types` is an error), so this module
    # stops compiling in any binary that reaches these procs. `newSeq` is
    # instantiated with the element type written out and is not affected.
    result = newSeq[Pid]()
    for (pid, ppid) in parentLinks():
      children.mgetOrPut(ppid, @[]).add(pid)
    var todo = @[int(root)]
    while todo.len > 0:
      let cur = todo.pop()
      for c in children.getOrDefault(cur):
        result.add(Pid(c))
        todo.add(c)

  proc killProcessTree*(p: LeaseProcess) =
    ## SIGKILLs the wrapper's whole process tree: its process group and every
    ## descendant, including those that left the group with `setsid`.
    ##
    ## The descendants are listed BEFORE anything dies, because killing a
    ## process reparents its children (to launchd on macOS, to init or a
    ## subreaper on Linux) and the parent links the walk follows are gone.
    ## They are SIGSTOPped as they are found (and the walk
    ## repeated until nothing new appears) so none can fork its way out of the
    ## snapshot while it is taken; SIGKILL ends a stopped process.
    var victims = newSeq[Pid]()  # not `@[]`: see `descendantsOf`
    for _ in 0 ..< 16:
      var fresh = false
      for d in descendantsOf(p.pid):
        if d notin victims:
          victims.add(d)
          discard posix.kill(d, SIGSTOP)
          fresh = true
      if not fresh: break
    discard posix.kill(-p.pid, SIGKILL)
    discard posix.kill(p.pid, SIGKILL)
    for d in victims:
      discard posix.kill(d, SIGKILL)

  proc startSeatbeltWrapper*(shell, sandboxExec, profilePath, stdoutPath,
                             stderrPath: string; argv: seq[string];
                             cwd: string; env: StringTableRef): LeaseProcess =
    ## Starts `argv` under `sandboxExec -f profilePath`, stdout/stderr to
    ## files, stdin from /dev/null, through `shell -c`, as the leader of a new
    ## process group (see `LeaseProcess`, `killProcessTree`). Exported for
    ## `runLeaseSeatbelt` and its tests (which substitute `shell` and a fake
    ## `sandboxExec`, since Seatbelt exists only on macOS).
    ##
    ## stdout/stderr go to files (a pipe the daemon does not drain while the
    ## action runs would stall it). The redirecting shell runs OUTSIDE the
    ## sandbox; `exec` replaces it with sandbox-exec, which applies the profile
    ## before the action's first instruction. The shell also does the `cd`,
    ## because `posix_spawn` has no portable working-directory action.
    ##
    ## No descriptor above stderr may reach the action: an inherited
    ## socket (a peer connection, the control socket, a listener) is a channel
    ## no Seatbelt network rule governs (review fix, 2026-10-19;
    ## `t_execution_lease_confinement`, `BREACH-fd`). That is enforced from
    ## THIS side, by marking them close-on-exec across the spawn
    ## (`repro_core/descriptor_inheritance`), not by a close loop in the shell:
    ## a POSIX shell's redirections name descriptors 0-9 only, and dash reads
    ## `exec 12>&-` as "exec the command 12", which kills the wrapper.
    ## `posix_spawn` creates no pipes of its own, so the child holds nothing
    ## but 0, 1 and 2, which the shell redirects before the exec.
    ##
    ## THE WINDOW IS PROCESS-WIDE (see `descriptor_inheritance`). It is held
    ## across the synchronous spawn only, with no `await` inside, and
    ## the lease backend runs on one dispatcher thread, so no other spawn of
    ## this process overlaps it.
    let script = "p=$1; o=$2; e=$3; x=$4; c=$5; shift 5; " &
      "cd \"$c\" || exit 126; " &
      "exec \"$x\" -f \"$p\" \"$@\" >\"$o\" 2>\"$e\" </dev/null"
    let args = @[shell, "-c", script, "sh", profilePath, stdoutPath,
                 stderrPath, sandboxExec, cwd] & argv
    var cargs = allocCStringArray(args)
    var envStrs: seq[string] = @[]
    for k, v in env.pairs: envStrs.add(k & "=" & v)
    var cenv = allocCStringArray(envStrs)
    defer:
      deallocCStringArray(cargs)
      deallocCStringArray(cenv)
    var attr: Tposix_spawnattr
    doAssert posix_spawnattr_init(attr) == 0
    defer: discard posix_spawnattr_destroy(attr)
    doAssert posix_spawnattr_setflags(attr, POSIX_SPAWN_SETPGROUP) == 0
    doAssert posix_spawnattr_setpgroup(attr, 0) == 0   # 0: a group of its own
    var actions: Tposix_spawn_file_actions
    doAssert posix_spawn_file_actions_init(actions) == 0
    defer: discard posix_spawn_file_actions_destroy(actions)
    let madeCloseOnExec = markInheritableDescriptorsCloseOnExec()
    var pid: Pid
    var rc: cint
    try:
      rc = posix_spawn(pid, shell.cstring, actions, attr, cargs, cenv)
    finally:
      restoreInheritableDescriptors(madeCloseOnExec)
    if rc != 0:
      raise newException(OSError, "cannot start " & shell & ": " &
        $strerror(rc))
    LeaseProcess(pid: pid)

when defined(posix):
 proc runLeaseSeatbelt(spec: LeaseSpec;
                      onReport: ReportSink): Future[LeaseOutcome] {.async.} =
   var outcome = LeaseOutcome()
   prepareLeaseDirs(spec)
   let running = new(bool)
   running[] = true
   var listeners: seq[AsyncSocket] = @[]
   var ports: seq[int] = @[]
   var env = spec.env
   for d in spec.egress:
     let (l, port) = startEgressForwarder(d, running)
     listeners.add(l)
     ports.add(port)
     env.add((egressVarName(d.name), "127.0.0.1:" & $port))
     outcome.egressEnv.add((egressVarName(d.name), "127.0.0.1:" & $port))
   let profilePath = spec.metaDir / "lease.sb"
   writeFile(profilePath, seatbeltProfile(spec, ports))
   # Collect the kernel's Seatbelt denials for this lease (tagged) before the
   # action starts, so none is missed.
   let logPath = spec.metaDir / "sandbox-log.ndjson"
   let logger = uncontrolledStartProcess("/usr/bin/log", args = ["stream", "--style",
     "ndjson", "--predicate", "sender == \"Sandbox\" AND eventMessage " &
     "CONTAINS \"repro-lease-" & spec.leaseId & "\""],
     options = {poStdErrToStdOut})
   let logOut = open(logPath, fmWrite)
   var ready = false
   let readyBy = epochTime() + 5.0
   var logBuf = ""
   while not ready and epochTime() < readyBy:
     var line = ""
     if not logger.outputStream.readLine(line): break
     logBuf.add(line & "\n")
     if "Filtering the log data" in line: ready = true
   # From here on the log is read WHILE the action runs and every denial is
   # handed on at once (threat model G21), from the raw, non-blocking pipe.
   let logFd = cint(logger.outputHandle)
   discard fcntl(logFd, F_SETFL, fcntl(logFd, F_GETFL) or O_NONBLOCK)
   var partial = ""
   proc takeLog(text: string) =
     if text.len == 0: return
     logBuf.add(text)
     let all = partial & text
     let last = all.rfind('\n')
     if last < 0:
       partial = all
       return
     partial = all[last + 1 .. ^1]
     for rep in parseSandboxLog(all[0 ..< last], spec.leaseId):
       if outcome.reports.len < MaxLeaseReports:
         outcome.reports.add(rep)
       if not onReport.isNil:
         try: onReport(rep) except CatchableError: discard
   if spec.inputsDir.len > 0:
     env.add(("REPRO_LEASE_INPUTS", spec.inputsDir))
   if spec.siblingsDir.len > 0:
     env.add(("REPRO_DEVELOP_SIBLINGS", spec.siblingsDir))
   var envTable = newStringTable(modeCaseSensitive)
   for (k, v) in env: envTable[k] = v
   var child = startSeatbeltWrapper("/bin/sh", "/usr/bin/sandbox-exec",
     profilePath, spec.metaDir / "stdout", spec.metaDir / "stderr",
     spec.argv, spec.cwd, envTable)
   var waitedMs = 0
   while child.running:
     await sleepAsync(20)
     takeLog(readAvailable(logFd))
     waitedMs += 20
     if spec.timeoutMs > 0 and waitedMs > spec.timeoutMs:
       # The whole tree, not just the top process: the action's compiler and
       # anything else it started must not outlive the lease (Linux kills the
       # PID namespace, Windows the Job Object).
       killProcessTree(child)
       outcome.timedOut = true
       break
   outcome.exitCode = child.waitForExit()
   outcome.stdout = readCapped(spec.metaDir / "stdout")
   outcome.stderr = readCapped(spec.metaDir / "stderr")
   running[] = false
   for l in listeners:
     try: l.close() except CatchableError: discard
   # Give the unified log time to deliver the last denials, then stop it.
   for _ in 0 ..< 75:
     await sleepAsync(20)
     takeLog(readAvailable(logFd))
   logger.terminate()
   discard logger.waitForExit()
   takeLog(readAvailable(logFd) & "\n")
   logger.close()
   logOut.write(logBuf)
   logOut.close()
   outcome.started = true
   outcome.isolation = isolationLevelOf(spec)
   return outcome

# ---------------------------------------------------------------------------
# Windows backend (trusted profile only): a Job Object.
# ---------------------------------------------------------------------------

when defined(windows):
  import std/winlean

  type
    JobBasicLimit {.pure.} = object
      perProcessUserTimeLimit: int64
      perJobUserTimeLimit: int64
      limitFlags: uint32
      minimumWorkingSetSize: uint
      maximumWorkingSetSize: uint
      activeProcessLimit: uint32
      affinity: uint
      priorityClass: uint32
      schedulingClass: uint32
    IoCounters {.pure.} = object
      a, b, c, d, e, f: uint64
    JobExtendedLimit {.pure.} = object
      basic: JobBasicLimit
      io: IoCounters
      processMemoryLimit: uint
      jobMemoryLimit: uint
      peakProcessMemoryUsed: uint
      peakJobMemoryUsed: uint
    StartupInfoExW {.pure.} = object
      si: STARTUPINFO
      attributeList: pointer

  const
    JobObjectExtendedLimitInformation = 9'i32
    JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x2000'u32
    JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION = 0x400'u32
    CREATE_SUSPENDED_FLAG = 0x4'i32
    CREATE_UNICODE_ENVIRONMENT_FLAG = 0x400'i32
    CREATE_NO_WINDOW_FLAG = 0x08000000'i32
    EXTENDED_STARTUPINFO_PRESENT_FLAG = 0x80000'i32
    PROC_THREAD_ATTRIBUTE_HANDLE_LIST = 0x20002'u
    HANDLE_FLAG_INHERIT = 0x1'i32

  proc CreateJobObjectW(attrs: pointer; name: WideCString): Handle
    {.stdcall, dynlib: "kernel32", importc.}
  proc SetInformationJobObject(job: Handle; cls: int32; info: pointer;
                               len: int32): WINBOOL
    {.stdcall, dynlib: "kernel32", importc.}
  proc AssignProcessToJobObject(job, process: Handle): WINBOOL
    {.stdcall, dynlib: "kernel32", importc.}
  proc TerminateJobObject(job: Handle; code: uint32): WINBOOL
    {.stdcall, dynlib: "kernel32", importc.}
  proc ResumeThreadW(thread: Handle): int32
    {.stdcall, dynlib: "kernel32", importc: "ResumeThread".}
  proc InitializeProcThreadAttributeList(list: pointer; count: int32;
      flags: int32; size: ptr uint): WINBOOL
    {.stdcall, dynlib: "kernel32", importc.}
  proc UpdateProcThreadAttribute(list: pointer; flags: int32; attr: uint;
      value: pointer; size: uint; prev: pointer; retSize: pointer): WINBOOL
    {.stdcall, dynlib: "kernel32", importc.}
  proc DeleteProcThreadAttributeList(list: pointer)
    {.stdcall, dynlib: "kernel32", importc.}
  proc SetHandleInformation(h: Handle; mask, flags: int32): WINBOOL
    {.stdcall, dynlib: "kernel32", importc.}
  proc CreateProcessExW(app: WideCString; cmd: WideCString;
      pattrs, tattrs: pointer; inherit: WINBOOL; flags: int32;
      env: pointer; cwd: WideCString; si: ptr StartupInfoExW;
      pi: var PROCESS_INFORMATION): WINBOOL
    {.stdcall, dynlib: "kernel32", importc: "CreateProcessW".}

  proc openForChild(path: string; write: bool): Handle =
    var sa = SECURITY_ATTRIBUTES(nLength: int32(sizeof(SECURITY_ATTRIBUTES)),
      lpSecurityDescriptor: nil, bInheritHandle: 1)
    if write:
      createFileW(newWideCString(path), GENERIC_WRITE, FILE_SHARE_READ,
        addr sa, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, 0)
    else:
      createFileW(newWideCString(path), GENERIC_READ, FILE_SHARE_READ or
        FILE_SHARE_WRITE, addr sa, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, 0)

  proc environmentBlock(env: seq[(string, string)]): seq[Utf16Char] =
    ## A sorted, double-NUL-terminated UTF-16 environment block holding
    ## exactly `env` (nothing is inherited from the daemon).
    var pairs = env
    pairs.sort(proc(a, b: (string, string)): int = cmpIgnoreCase(a[0], b[0]))
    for (k, v) in pairs:
      let w = newWideCString(k & "=" & v)
      for i in 0 ..< w.len: result.add(w[i])
      result.add(Utf16Char(0))
    result.add(Utf16Char(0))
    if pairs.len == 0: result.add(Utf16Char(0))

  proc runLeaseWindows(spec: LeaseSpec;
                       onReport: ReportSink): Future[LeaseOutcome] {.async.} =
    var outcome = LeaseOutcome(isolation: isolationLevelOf(spec))
    prepareLeaseDirs(spec)
    var env = spec.env
    for d in spec.egress:
      # No forwarder on Windows: the job object does not confine the
      # network (recorded by the isolation level); the action is told the
      # real destination it declared.
      env.add((egressVarName(d.name), d.host & ":" & $d.port))
      outcome.egressEnv.add((egressVarName(d.name), d.host & ":" & $d.port))
    if spec.inputsDir.len > 0:
      env.add(("REPRO_LEASE_INPUTS", spec.inputsDir))
    if spec.siblingsDir.len > 0:
      env.add(("REPRO_DEVELOP_SIBLINGS", spec.siblingsDir))
    let job = CreateJobObjectW(nil, nil)
    if job == 0:
      outcome.error = "CreateJobObject failed: " & $osLastError()
      return outcome
    defer: discard closeHandle(job)
    var limit = JobExtendedLimit()
    limit.basic.limitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE or
      JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION
    if SetInformationJobObject(job, JobObjectExtendedLimitInformation,
        addr limit, int32(sizeof(limit))) == 0:
      outcome.error = "SetInformationJobObject failed: " & $osLastError()
      return outcome
    let hIn = openForChild("NUL", write = false)
    let hOut = openForChild(spec.metaDir / "stdout", write = true)
    let hErr = openForChild(spec.metaDir / "stderr", write = true)
    defer:
      for h in [hIn, hOut, hErr]:
        if h != INVALID_HANDLE_VALUE: discard closeHandle(h)
    if hIn == INVALID_HANDLE_VALUE or hOut == INVALID_HANDLE_VALUE or
        hErr == INVALID_HANDLE_VALUE:
      outcome.error = "cannot open the lease's stdio files"
      return outcome
    # Only these three handles cross into the action (the BREACH-fd rule of
    # the POSIX backends): an explicit inheritance list.
    var handles = [hIn, hOut, hErr]
    var attrSize: uint = 0
    discard InitializeProcThreadAttributeList(nil, 1, 0, addr attrSize)
    var attrBuf = newSeq[byte](int(attrSize))
    if InitializeProcThreadAttributeList(addr attrBuf[0], 1, 0,
        addr attrSize) == 0:
      outcome.error = "InitializeProcThreadAttributeList failed"
      return outcome
    defer: DeleteProcThreadAttributeList(addr attrBuf[0])
    if UpdateProcThreadAttribute(addr attrBuf[0], 0,
        PROC_THREAD_ATTRIBUTE_HANDLE_LIST, addr handles[0],
        uint(sizeof(handles)), nil, nil) == 0:
      outcome.error = "UpdateProcThreadAttribute failed"
      return outcome
    var si = StartupInfoExW()
    si.si.cb = int32(sizeof(StartupInfoExW))
    si.si.dwFlags = STARTF_USESTDHANDLES
    si.si.hStdInput = hIn
    si.si.hStdOutput = hOut
    si.si.hStdError = hErr
    si.attributeList = addr attrBuf[0]
    var pi: PROCESS_INFORMATION
    var cmd = newWideCString(quoteShellCommand(spec.argv))
    var envBlock = environmentBlock(env)
    let flags = CREATE_SUSPENDED_FLAG or CREATE_UNICODE_ENVIRONMENT_FLAG or
      CREATE_NO_WINDOW_FLAG or EXTENDED_STARTUPINFO_PRESENT_FLAG
    if CreateProcessExW(newWideCString(spec.argv[0]), cmd, nil, nil, 1, flags,
        addr envBlock[0], newWideCString(spec.cwd), addr si, pi) == 0:
      outcome.error = "CreateProcess failed: " & $osLastError()
      return outcome
    defer:
      discard closeHandle(pi.hThread)
      discard closeHandle(pi.hProcess)
    # Into the job BEFORE the first instruction: every process it starts is
    # in the job too, and all of them die when the job is closed.
    if AssignProcessToJobObject(job, pi.hProcess) == 0:
      discard terminateProcess(pi.hProcess, 1)
      outcome.error = "AssignProcessToJobObject failed: " & $osLastError()
      return outcome
    discard ResumeThreadW(pi.hThread)
    outcome.started = true
    var waited = 0
    while waitForSingleObject(pi.hProcess, 0) == WAIT_TIMEOUT:
      await sleepAsync(20)
      waited += 20
      if spec.timeoutMs > 0 and waited > spec.timeoutMs:
        outcome.timedOut = true
        break
    # The whole tree goes, the timed-out case and the finished one alike
    # (a daemonized grandchild must not outlive the lease).
    discard TerminateJobObject(job, 1)
    discard waitForSingleObject(pi.hProcess, 5_000)
    var code: int32
    if getExitCodeProcess(pi.hProcess, code) != 0:
      outcome.exitCode = int(code)
    outcome.stdout = readCapped(spec.metaDir / "stdout")
    outcome.stderr = readCapped(spec.metaDir / "stderr")
    return outcome

# ---------------------------------------------------------------------------
# The closure (DET-1, threat model G25).
# ---------------------------------------------------------------------------

const NixStore = "/nix/store/"

proc nixStoreEntryOf*(path: string): string =
  ## `/nix/store/<hash>-<name>` for a path inside the store, else "".
  if not path.startsWith(NixStore):
    return ""
  let slash = path.find('/', NixStore.len)
  if slash < 0: path else: path[0 ..< slash]

proc nixClosureOf*(storePaths: seq[string]): tuple[ok: bool;
                                                    paths: seq[string];
                                                    reason: string] =
  ## `nix-store -qR` of `storePaths` (every store path they reference,
  ## transitively). A fixed system tool, named by the operator's PATH.
  if storePaths.len == 0:
    return (true, @[], "")
  # Not resolved through symlinks: `nix-store` is a link to the multi-call
  # `nix` binary, which picks its mode from the name it was invoked by.
  let nixStore = uncontrolledFindExe("nix-store", followSymlinks = false)
  if nixStore.len == 0:
    return (false, @[], "nix-store is not on PATH: the closure of " &
      storePaths[0] & " cannot be computed")
  # Bounded (`host_nix_calls`): `-qR` is a database query, cheap by
  # contract, and on a host whose store is below Nix's `min-free` or whose
  # GC lock another collection holds, an unbounded call would stall the
  # lease with no report. stderr is kept
  # apart so a Nix notice is never read as a closure member.
  let res =
    try:
      runHostNix(nixStore, @["-qR"] & storePaths, mergeStderr = false,
        overallLimit = DefaultCheapNixCallLimit)
    except OSError as e:
      return (false, @[], "cannot run " & nixStore & ": " & e.msg)
  if res.tripped != hnbNone:
    return (false, @[], "the closure of " & storePaths[0] &
      " cannot be computed: " & boundDiagnostic(res))
  if res.exitCode != 0:
    return (false, @[], "nix-store -qR failed: " &
      (res.errorOutput & res.output).strip())
  for line in res.output.splitLines:
    let p = line.strip()
    if p.startsWith(NixStore) and p notin result.paths:
      result.paths.add(p)
  result.ok = true

proc computeLeaseClosure*(pathDirs: seq[string]; selfExe: string;
                          baseRoots: seq[string]):
    tuple[ok: bool; roots: seq[string]; reason: string] =
  ## The executable closure a lease may run code from:
  ##
  ## * on NixOS, `nix-store -qR /run/current-system`;
  ## * plus the closure of every store path on `pathDirs` (the toolchain
  ##   the operator put on the daemon's PATH) and of the daemon's own
  ##   executable;
  ## * plus `baseRoots` (the base system's executable directories, on a
  ##   host whose system is not in the store).
  ##
  ## Never the whole of `/nix/store`: anything a lease builds or fetches
  ## into the store is outside its closure.
  var seeds: seq[string] = @[]
  if dirExists("/run/current-system"):
    let sys = try: expandFilename("/run/current-system") except OSError: ""
    if sys.startsWith(NixStore): seeds.add(nixStoreEntryOf(sys))
  for dir in pathDirs:
    let real = try: expandFilename(dir) except OSError: dir
    let entry = nixStoreEntryOf(real)
    if entry.len > 0 and entry notin seeds: seeds.add(entry)
  let exeReal = try: expandFilename(selfExe) except OSError: selfExe
  let exeEntry = nixStoreEntryOf(exeReal)
  if exeEntry.len > 0 and exeEntry notin seeds: seeds.add(exeEntry)
  let closure = nixClosureOf(seeds)
  if not closure.ok:
    return (false, @[], closure.reason)
  result.roots = baseRoots
  for p in closure.paths:
    if p notin result.roots: result.roots.add(p)
  result.ok = true

# ---------------------------------------------------------------------------
# Per-lease cgroups (threat model G31).
# ---------------------------------------------------------------------------

type
  LeaseCgroups* = object
    ## The worker's delegated cgroup v2 subtree, when it has one.
    available*: bool
    base*: string
    reason*: string
    memoryMax*: int64
    pidsMax*: int

const
  DefaultLeaseMemoryMax* = 8'i64 * 1024 * 1024 * 1024
  DefaultLeasePidsMax* = 4_096

proc writeSmall(path, text: string): bool =
  ## One write(2) of `text` to a cgroup control file, reporting whether the
  ## KERNEL accepted it. The kernel refuses a cgroup write in write(2) itself
  ## (EBUSY enabling a controller in a cgroup that has processes, EACCES or
  ## EINVAL moving a process); `writeFile` buffers the text and its `close`
  ## discards fclose's error, so it reported every refused write as done and
  ## a cgroup that is not delegated passed for one that is.
  when defined(linux):
    let fd = posix.open(path.cstring, O_WRONLY or O_CLOEXEC)
    if fd < 0:
      return false
    let n = posix.write(fd, text.cstring, text.len)
    let closed = posix.close(fd)
    n == text.len and closed == 0
  else:
    try:
      writeFile(path, text)
      true
    except CatchableError:
      false

proc prepareLeaseCgroups*(memoryMax = DefaultLeaseMemoryMax;
                          pidsMax = DefaultLeasePidsMax): LeaseCgroups =
  ## Linux: when the worker runs in a DELEGATED cgroup v2 subtree (a unit
  ## with `Delegate=yes`), moves the daemon into a `daemon` child and turns
  ## on the memory and pids controllers for lease children, so each lease
  ## gets its own memory and process limit and a lease that exhausts them
  ## does not take the daemon with it. Otherwise `available = false` with
  ## the reason; the floor's rlimits still apply.
  result.memoryMax = memoryMax
  result.pidsMax = pidsMax
  when defined(linux):
    var rel = ""
    try:
      for line in readFile("/proc/self/cgroup").splitLines:
        if line.startsWith("0::"):
          rel = line[3 .. ^1]
    except CatchableError:
      return LeaseCgroups(reason: "no /proc/self/cgroup")
    if rel.len == 0:
      return LeaseCgroups(reason: "not on the cgroup v2 unified hierarchy")
    var base = "/sys/fs/cgroup" & rel
    if base.endsWith("/daemon"):
      base = base.parentDir   # a restarted role: already moved
    if not fileExists(base / "cgroup.subtree_control"):
      return LeaseCgroups(reason: "cgroup " & base & " is not a v2 cgroup")
    let daemonDir = base / "daemon"
    try:
      createDir(daemonDir)
    except CatchableError:
      return LeaseCgroups(reason: "the worker's cgroup " & base &
        " is not delegated to it (Delegate=yes)")
    if not writeSmall(daemonDir / "cgroup.procs", $getCurrentProcessId()):
      return LeaseCgroups(reason: "cannot move the daemon into " & daemonDir)
    if not writeSmall(base / "cgroup.subtree_control", "+memory +pids"):
      return LeaseCgroups(reason: "cannot enable the memory and pids " &
        "controllers in " & base)
    result.available = true
    result.base = base
  else:
    result.reason = "cgroups are Linux-only"

proc leaseCgroupFor*(cg: LeaseCgroups; leaseId: string): tuple[ok: bool;
                                                                path: string] =
  ## A fresh cgroup for one lease with the limits written; ("" when none).
  if not cg.available:
    return (true, "")
  let path = cg.base / ("lease-" & leaseId)
  try:
    createDir(path)
  except CatchableError:
    return (false, "")
  if not writeSmall(path / "memory.max", $cg.memoryMax) or
      not writeSmall(path / "pids.max", $cg.pidsMax):
    # Not left behind, one empty cgroup per refused lease.
    when defined(linux):
      discard posix.rmdir(path.cstring)
    return (false, "")
  discard writeSmall(path / "memory.swap.max", "0")
  (true, path)

proc removeLeaseCgroup*(path: string) =
  ## A cgroup directory is removed with rmdir(2) (its files cannot be
  ## unlinked); it succeeds once every process in it has exited.
  when defined(linux):
    if path.len > 0:
      discard posix.rmdir(path.cstring)

# ---------------------------------------------------------------------------
# Entry points.
# ---------------------------------------------------------------------------

proc ensureLeaseTraversal*(leaseRoot, ownedTop: string):
    tuple[ok: bool; reason: string] =
  ## Under the Linux floor a lease runs as a SUBORDINATE uid, which must be
  ## able to traverse (search, not list) every ancestor of its own lease
  ## directory. For the directories from `leaseRoot` up to `ownedTop` (the
  ## worker's own state, created owner-only) the search bit for others is
  ## added — names stay unlistable and files keep their own modes, so the
  ## daemon's 0600 keys remain unreadable (and hidden by the namespace and
  ## Landlock layers besides). An ancestor ABOVE `ownedTop` that others
  ## cannot search is not ours to change: the worker role refuses to start
  ## and names it. A no-op off Linux.
  when defined(linux):
    let top = normalizedPath(absolutePath(ownedTop))
    var dir = normalizedPath(absolutePath(leaseRoot))
    var insideOwned = true
    while true:
      var st: Stat
      if stat(dir.cstring, st) != 0:
        return (false, "cannot stat " & dir)
      if insideOwned:
        if st.st_uid != getuid():
          return (false, dir & " is inside the worker state but not owned " &
            "by the worker user")
        if (st.st_mode.cint and S_IXOTH) == 0:
          if chmod(dir.cstring, Mode(st.st_mode.cint or S_IXOTH)) != 0:
            return (false, "cannot make " & dir & " searchable by the lease user")
      elif (st.st_mode.cint and S_IXOTH) == 0:
        return (false, dir & " is not searchable by other users, so the " &
          "floor's lease user cannot reach the lease root beneath it; place " &
          "the worker state under a searchable directory")
      if dir == top:
        insideOwned = false
      let parent = dir.parentDir
      if parent.len == 0 or parent == dir:
        break
      dir = parent
    (true, "")
  else:
    (true, "")

type
  LinuxLeaseHostProbe* = object
    ## What a Linux host offers the lease (`probeLinuxLeaseHost`). Separate
    ## from the decision (`decideLinuxLeaseLayers`) so a test can drive
    ## every combination, including the ones the test host does not have.
    noConfinementBackend*: bool
      ## `c/repro_lease_linux.c` has no backend for this CPU (its seccomp
      ## floor is derived for x86_64 and aarch64 only). Checked FIRST: on such
      ## a host every other probe answers "absent", which would otherwise be
      ## reported as a kernel without user namespaces -- the wrong cause, and
      ## a remedy (enable them) that cannot help.
    userNamespaces*: bool
    pidfdGetfd*: bool
    landlock*: bool
    subordinateIds*: bool
    idMappingTools*: bool
      ## newuidmap and newgidmap installed.
    idMappingRefusal*: string
      ## Empty when the helpers mapped a throwaway user namespace exactly as
      ## a floor lease maps its own (or were not tried); otherwise why they
      ## could not -- the helper's own refusal. Installed setuid helpers
      ## still refuse every map where real root is not mapped into the
      ## namespace the worker runs in, so being installed is not the same
      ## as working.

proc decideLinuxLeaseLayers*(probe: LinuxLeaseHostProbe; hardened: bool):
    tuple[ok: bool; layers: set[LeaseLayer]; reason: string] =
  ## The profile decision on a Linux host (see `availableLeaseLayers`):
  ## both profiles need the namespace layer and pidfd_getfd; TRUSTED runs
  ## Landlock and the floor when present and is never refused for lacking
  ## them; HARDENED refuses, naming every missing layer. A CPU the launcher
  ## has no backend for refuses both, before any kernel feature is judged.
  if probe.noConfinementBackend:
    return (false, {}, "execution leases are not supported on this " &
      "architecture (" & hostCPU & "): the lease launcher has no " &
      "confinement backend for it (its seccomp floor is derived for x86_64 " &
      "and aarch64), so no worker profile can run here")
  if not probe.userNamespaces:
    return (false, {}, "unprivileged user namespaces are unavailable: " &
      "the lease's new root cannot be built")
  if not probe.pidfdGetfd:
    return (false, {}, "pidfd_getfd(2) is unavailable (Linux 5.6 or " &
      "later): the lease supervisor could not take its seccomp listener")
  var layers = {llNamespace}
  var missing: seq[string] = @[]
  if probe.landlock:
    layers.incl(llLandlock)
  else:
    missing.add("Landlock is unavailable (enable the landlock LSM)")
  if not probe.subordinateIds:
    missing.add("the floor: no subordinate uid/gid range for the lease user")
  elif not probe.idMappingTools:
    missing.add("the floor: newuidmap/newgidmap are not installed")
  elif probe.idMappingRefusal.len > 0:
    missing.add("the floor: newuidmap/newgidmap cannot map the lease " &
      "user on this host (" & probe.idMappingRefusal & ")")
  else:
    layers.incl(llFloor)
  if hardened and missing.len > 0:
    return (false, layers, "the hardened profile requires Landlock and " &
      "the floor: " & missing.join("; "))
  (true, layers, missing.join("; "))

when defined(linux):
  proc probeLinuxLeaseHost*(): LinuxLeaseHostProbe =
    ## This host's answers for `decideLinuxLeaseLayers`.
    result.noConfinementBackend = c_repro_lease_arch_supported() == 0
    result.userNamespaces = c_repro_lease_userns_supported() != 0
    result.pidfdGetfd = c_repro_lease_pidfd_supported() != 0
    result.landlock = landlockAbi() >= 1
    result.subordinateIds = subordinateIds().ok
    let newuidmap = uncontrolledFindExe("newuidmap")
    let newgidmap = uncontrolledFindExe("newgidmap")
    result.idMappingTools = newuidmap.len > 0 and newgidmap.len > 0
    if result.subordinateIds and result.idMappingTools and
        result.userNamespaces and not result.noConfinementBackend:
      result.idMappingRefusal = idMappingRefusal(newuidmap, newgidmap)

proc availableLeaseLayers*(hardened = false):
    tuple[ok: bool; layers: set[LeaseLayer]; reason: string] =
  ## The lease layers this host can run, for a worker of the given profile.
  ## A worker that cannot confine a lease at all refuses the worker role
  ## rather than running goals unconfined (`ok = false`, the reason).
  ##
  ## Linux. Both profiles need the namespace layer (unprivileged user,
  ## mount, pid, net, ipc and uts namespaces: the new root of only the
  ## closure and the lease, every writable mount noexec) and pidfd_getfd(2)
  ## (Linux 5.6+: the supervisor takes the lease's seccomp listener, which
  ## carries the always-on egress/exec/filesystem detection).
  ##
  ## * TRUSTED: namespaces + noexec always; Landlock when the kernel has it
  ##   and the floor (a subordinate uid per slot + the derived seccomp
  ##   allow-list) when the user has a subordinate id range and
  ##   newuidmap/newgidmap map it: the helpers are run once on a throwaway
  ##   user namespace (`idMappingRefusal`), because installed helpers that
  ##   refuse every map would otherwise surface as a start failure in every
  ##   floor lease. A missing one is NOT a refusal: the lease runs
  ##   without it and its isolation level says what it got
  ##   (`linux-namespace+landlock+floor` vs `linux-namespace`).
  ## * HARDENED: Landlock and the floor are REQUIRED; without either the
  ##   role is refused.
  ##
  ## macOS and Windows (trusted only): Seatbelt under the build user; a
  ## Job Object. The hardened profile refuses both until a VM-grade lease
  ## boundary exists (M8 deliverable, threat model §3a).
  when defined(linux):
    decideLinuxLeaseLayers(probeLinuxLeaseHost(), hardened)
  elif defined(macosx):
    if hardened:
      (false, {}, "the hardened profile refuses macOS workers until a " &
        "VM-grade lease boundary exists (Seatbelt under the build user is " &
        "the trusted profile's isolation)")
    elif fileExists("/usr/bin/sandbox-exec"): (true, DefaultLeaseLayers, "")
    else: (false, {}, "sandbox-exec is unavailable")
  elif defined(windows):
    if hardened:
      (false, {}, "the hardened profile refuses Windows workers until a " &
        "VM-grade lease boundary exists (a job object is the trusted " &
        "profile's isolation)")
    else: (true, DefaultLeaseLayers, "")
  else:
    (false, {}, "no execution-lease confinement on this platform")

proc leaseConfinementAvailable*(hardened = false):
    tuple[ok: bool; reason: string] =
  ## Whether this host can confine a lease at all for a worker of the given
  ## profile (`availableLeaseLayers`). In the trusted profile on Linux a
  ## host without Landlock or a subordinate uid range still qualifies; its
  ## leases run at the weaker isolation level they record.
  let a = availableLeaseLayers(hardened)
  (a.ok, a.reason)

proc runLease*(spec: LeaseSpec; onReport: ReportSink = nil;
               handle: LeaseHandle = nil): Future[LeaseOutcome] {.async.} =
  ## Runs `spec.argv` confined as described in the module doc; every
  ## report goes to `onReport` as it happens. `handle`, when given, lets
  ## `cancelLease` end the lease while it runs.
  if spec.argv.len == 0 or not spec.argv[0].isAbsolute:
    return LeaseOutcome(error: "argv[0] must be an absolute path")
  when defined(linux):
    return await runLeaseLinux(spec, onReport, handle)
  elif defined(macosx):
    return await runLeaseSeatbelt(spec, onReport)
  elif defined(windows):
    return await runLeaseWindows(spec, onReport)
  else:
    return LeaseOutcome(error: "no execution-lease confinement on this platform")

proc cleanupLease*(spec: LeaseSpec): bool =
  ## Removes the lease directory. Under the Linux floor the lease's files
  ## belong to the subordinate user, so removal runs as that user's
  ## namespace root.
  when defined(linux):
    if llFloor in spec.layers:
      var outcome = LeaseOutcome()
      let pid = spawnLinux(spec, cleanup = true, outcome)
      if pid < 0: return false
      var status: cint
      discard waitpid(Pid(pid), status, 0)
  try:
    if dirExists(spec.leaseDir): removeDir(spec.leaseDir)
    true
  except OSError:
    false

proc cancelLease*(handle: LeaseHandle) =
  ## Ends a running lease at once, for a worker that is stopping: its
  ## `runLease` may never be resumed, and its directory can be removed
  ## (`cleanupLease`) only once nothing in the lease writes to it any more.
  ## On Linux the supervisor is killed and reaped here; every process below
  ## it dies with it (each sets PR_SET_PDEATHSIG, `c/repro_lease_linux.c`),
  ## and the lease's pid 1 takes its whole pid namespace along. A no-op
  ## elsewhere, and for a lease that has finished.
  if handle.isNil or handle.cancelled:
    return
  handle.cancelled = true
  when defined(linux):
    if handle.pid > 0:
      discard posix.kill(Pid(handle.pid), SIGKILL)
      var status: cint
      discard waitpid(Pid(handle.pid), status, 0)
      handle.pid = 0

proc leaseSlotOwning*(leaseDir: string): int =
  ## The lease slot whose subordinate uid owns files under `leaseDir`, for
  ## removing a lease no running worker knows of (`cleanupLease` must run
  ## as that slot's user); -1 when none does — every file is the daemon's
  ## own, so a plain removal will do — and always -1 off Linux.
  result = -1
  when defined(linux):
    let ids = subordinateIds()
    if not ids.ok:
      return
    let own = getuid()
    for path in walkDirRec(leaseDir, yieldFilter = {pcFile, pcDir,
        pcLinkToFile, pcLinkToDir}):
      var st: Stat
      if lstat(path.cstring, st) != 0 or st.st_uid == own:
        continue
      let slot = int(st.st_uid) - ids.uid
      if slot >= 0 and slot < ids.count:
        return slot
