## Run-time enforcement of `netDenied` on Linux: the monitor's entry into the
## confinement, and the engine's reading of its report.
##
## Sandbox-And-Monitoring.md, section "Run-time enforcement of `netDenied` on
## Linux (SRE-M1)". The mechanism is ``net_confine_linux.c``: the monitor
## process (``repro internal io monitor --net-denied-report=<file>``) forks;
## the parent supervises from the host's namespaces, the child enters a user,
## network and mount namespace of its own, covers the host's pathname sockets,
## and runs the monitor under a seccomp filter whose listener the parent
## answers. This module is the Nim side of both ends:
##
## * ``enterNetDeniedConfinement`` -- called by the monitor before anything
##   else;
## * ``readNetDeniedReport`` and ``netDeniedFailureReason`` -- called by the
##   engine once the action has finished.
##
## The report is a transient hand-over from the supervisor to the engine,
## written once and read once (its format is in the C file's header).
##
## A ``netFetch`` process action (Sandbox-And-Monitoring.md, "Run-time
## `netFetch` destinations as evidence (SRE-M2)") enters the same
## confinement with its tracked destinations
## (``--net-fetch-destination=<d>``, repeated): the supervisor then also
## serves the egress proxy (``net_egress_proxy_linux.c``) on
## ``127.0.0.1:NetFetchProxyPort`` inside the action's namespace, and the
## report carries a ``reached`` line for every request it granted.

import std/[options, os, strutils]

import io_mon/blessed_daemon
export blessed_daemon.BlessedDaemonEnvVar

const
  NetDeniedReportFlag* = "--net-denied-report="
    ## ``repro internal io monitor --net-denied-report=<file> ... -- <cmd>``:
    ## run ``<cmd>`` confined, and write the supervisor's report to
    ## ``<file>``. The engine's own role-process flag, taken off before
    ## io-mon's parser reads the rest (``takeMonitorPayloadEnv``).
  NetFetchDestinationFlag* = "--net-fetch-destination="
    ## ``repro internal io monitor --net-denied-report=<file>
    ## --net-fetch-destination=<d> ... -- <cmd>``: confine ``<cmd>`` as a
    ## ``netFetch`` action whose tracked destinations are the ``<d>``. The
    ## engine's own flag, as ``NetDeniedReportFlag`` is.
  NetFetchProxyPort* = 39017
    ## ``NEP_PORT`` of ``net_egress_proxy_linux.h``: the loopback port of the
    ## egress proxy inside a confined ``netFetch`` action's namespace. Fixed,
    ## so the action's environment does not vary between runs.
  NetDeniedReportHeader* = "reprobuild-net-denied v1"
  NetConfinementSupported* = defined(linux) and
    (defined(amd64) or defined(arm64))
    ## Where ``net_confine_linux.c`` has a filter. Elsewhere on Linux the
    ## monitor writes ``unenforced`` and runs unconfined.

when defined(linux):
  # The proxy matches with `net_destinations.c`, which that module compiles.
  import ./net_destinations
  {.compile: "../../c/net_http_head.c".}
  {.compile: "../../c/net_egress_proxy_linux.c".}
  {.compile: "../../c/net_confine_linux.c".}
  {.passL: "-pthread".}
  proc reproNetConfineEnter(reportPath: cstring; exemptPaths: cstringArray;
                            nExempt: cint; fetchDests: cstringArray;
                            nFetch: cint; errbuf: cstring; errcap: csize_t): cint
    {.importc: "repro_net_confine_enter", cdecl.}

proc netFetchProxyEnv*(): seq[(string, string)] =
  ## The environment that names the egress proxy to a confined ``netFetch``
  ## action's tools (curl, git and libcurl read these), with no exceptions.
  let proxy = "http://127.0.0.1:" & $NetFetchProxyPort
  @[("http_proxy", proxy), ("https_proxy", proxy), ("HTTP_PROXY", proxy),
    ("HTTPS_PROXY", proxy), ("ALL_PROXY", proxy), ("all_proxy", proxy),
    ("no_proxy", ""), ("NO_PROXY", "")]

type
  NetConfinementEntry* = enum
    nceConfined
      ## This process is the confined child: run the monitor.
    nceUnenforced
      ## The mechanism could not be set up; the report says why. Run the
      ## monitor unconfined.
    nceNoReport
      ## Not even the report could be opened (``note`` says why). Run the
      ## monitor unconfined; the engine finds no report and treats the
      ## action as unenforced.

proc blessedEndpointOf*(value: string): string =
  ## The blessed harness endpoint named by a ``REPRO_MONITOR_BLESSED_DAEMON``
  ## value, or "" when it names none (``parseBlessedDaemon``). Its socket is
  ## one the confinement leaves reachable.
  let parsed = parseBlessedDaemon(value)
  if parsed.blessed.isSome:
    result = parsed.blessed.get.endpoint

proc enterNetDeniedConfinement*(reportPath: string;
                                exemptSockets: openArray[string];
                                fetchDestinations: openArray[string] = []):
    tuple[entry: NetConfinementEntry, note: string] =
  ## Enter the confinement. Returns in the confined child, or in the
  ## original process when the mechanism is unavailable. The supervisor
  ## never returns: it exits with the child's status.
  ##
  ## ``exemptSockets`` are the pathname sockets the action may still reach,
  ## because neither talks to the network on its behalf: the blessed harness
  ## endpoint (``blessedEndpointOf``) and the RunQuota endpoint its clients
  ## resolve, through which a nested client takes a sub-lease of its
  ## action's grant.
  ##
  ## ``fetchDestinations``, non-empty for a ``netFetch`` action, are its
  ## tracked destinations: the supervisor serves the egress proxy and grants
  ## only what they grant.
  when defined(linux):
    var err = newString(512)
    var exempt: seq[string] = @[]
    for path in exemptSockets:
      if path.len > 0:
        exempt.add(path)
    let arr = allocCStringArray(exempt)
    defer: deallocCStringArray(arr)
    # Never freed: the supervisor's proxy reads it until the process exits
    # (the supervisor never returns here).
    let dests = allocCStringArray(fetchDestinations)
    let rc = reproNetConfineEnter(reportPath.cstring, arr, cint(exempt.len),
      dests, cint(fetchDestinations.len), err.cstring, csize_t(err.len))
    let note = $err.cstring
    case rc
    of 0: result = (nceConfined, "")
    of 1: result = (nceUnenforced, "")
    else: result = (nceNoReport, note)
  else:
    try:
      writeFile(reportPath, NetDeniedReportHeader & "\nunenforced\t" &
        "no network-confinement backend on this platform\n")
      result = (nceUnenforced, "")
    except CatchableError as err:
      result = (nceNoReport, err.msg)

type
  NetDeniedReportKind* = enum
    ndrMissing      ## no report at all
    ndrUnenforced   ## the supervisor could not confine; `cause` says why
    ndrIncomplete   ## a report that did not end (the supervisor died or a
                    ## write failed): its refusals cannot be trusted complete
    ndrEnforced     ## confined from start to end

  NetDeniedRefusal* = object
    ## One refused attempt, as the supervisor reported it.
    call*: string         ## connect, sendto, sendmsg, sendmmsg, compat
    destination*: string  ## `a.b.c.d:port`, `[v6]:port`, `unix:<path>`, ...
    pid*: int
    executable*: string
    objects*: seq[string] ## code objects mapped executable in that process

  NetDeniedReport* = object
    kind*: NetDeniedReportKind
    cause*: string
    refusals*: seq[NetDeniedRefusal]
    suppressed*: int      ## refusals beyond the report's line budget
    reached*: seq[string]
      ## The requests the egress proxy granted a ``netFetch`` action, as
      ## normalized URLs, each once, in first-reach order.
    reachedSuppressed*: int
      ## Distinct reached URLs beyond the report's budget (not listed).

proc parseNetDeniedReport*(text: string): NetDeniedReport =
  ## The report's lines (``net_confine_linux.c``). Anything that is not a
  ## well-formed report reads as ``ndrIncomplete`` -- never as enforced.
  let lines = text.splitLines()
  if lines.len == 0 or lines[0] != NetDeniedReportHeader:
    return NetDeniedReport(kind: ndrIncomplete,
      cause: "the network report has no header")
  var enforced, ended = false
  for i in 1 ..< lines.len:
    let line = lines[i]
    if line.len == 0:
      continue
    let fields = line.split('\t')
    case fields[0]
    of "unenforced":
      result.kind = ndrUnenforced
      result.cause = if fields.len > 1: fields[1] else: "unknown"
      return
    of "enforced":
      enforced = true
    of "refused":
      if fields.len >= 6:
        var r = NetDeniedRefusal(call: fields[1], destination: fields[2],
          executable: fields[4])
        try: r.pid = parseInt(fields[3])
        except ValueError: r.pid = 0
        if fields[5].len > 0:
          r.objects = fields[5].split('\x1f')
        result.refusals.add(r)
    of "reached":
      if fields.len > 1 and fields[1].len > 0:
        result.reached.add(fields[1])
    of "reached-suppressed":
      if fields.len > 1:
        try: result.reachedSuppressed = parseInt(fields[1])
        except ValueError: discard
    of "suppressed":
      if fields.len > 1:
        try: result.suppressed = parseInt(fields[1])
        except ValueError: discard
    of "end":
      ended = true
    else:
      discard
  if enforced and ended:
    result.kind = ndrEnforced
  else:
    result.kind = ndrIncomplete
    result.cause =
      if not enforced: "the network report never said the action was confined"
      else: "the network report did not end (the supervisor stopped early)"

proc readNetDeniedReport*(path: string): NetDeniedReport =
  ## Read and parse the report at ``path``; ``ndrMissing`` when there is
  ## none.
  if path.len == 0 or not fileExists(path):
    return NetDeniedReport(kind: ndrMissing,
      cause: "the monitor wrote no network report")
  try:
    result = parseNetDeniedReport(readFile(path))
  except CatchableError as err:
    result = NetDeniedReport(kind: ndrIncomplete,
      cause: "the network report cannot be read: " & err.msg)

proc netDeniedFailureReason*(report: NetDeniedReport;
                             declaredInputs: openArray[string];
                             tracked: openArray[string] = []): string =
  ## The build error of an action whose report holds refusals: each
  ## destination, the process that tried it, and -- among the code objects
  ## mapped in that process -- those that are declared inputs of the action
  ## (for a rustc edge, the proc-macro's dynamic library: the "crate" of
  ## Build-Engine-And-Scheduler RQE-CG5 item h). Empty when nothing was
  ## refused.
  ##
  ## ``tracked`` are a ``netFetch`` action's tracked destinations: its
  ## refusals are reaches outside them (Sandbox-And-Monitoring.md, SRE-M2),
  ## and the reason names the set.
  if report.refusals.len == 0:
    return ""
  var parts: seq[string] = @[]
  var seen: seq[string] = @[]
  for r in report.refusals:
    let key = r.call & " " & r.destination & " " & r.executable
    if key in seen:
      continue
    seen.add(key)
    var text =
      if r.call == "proxy": r.destination & " through the egress proxy"
      else: r.call & " to " & r.destination & " by " &
        (if r.executable.len > 0: r.executable else: "pid " & $r.pid)
    var named: seq[string] = @[]
    for o in r.objects:
      if o in declaredInputs and o notin named:
        named.add(o)
    if named.len > 0:
      text.add(" running code from " & named.join(", "))
    parts.add(text)
  result =
    if tracked.len > 0:
      "network access outside the step's tracked destinations (" &
        tracked.join(", ") & ") refused at run time: " & parts.join("; ")
    else:
      "network access refused at run time (the step declares no " &
        "network access): " & parts.join("; ")
  if report.suppressed > 0:
    result.add("; and " & $report.suppressed & " more attempt(s)")
