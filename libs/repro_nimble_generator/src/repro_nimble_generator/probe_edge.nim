## The probe as a generator edge (NPC-AREQ8 step 3, threat model G6).
##
## For a `.nimble` the static reader cannot read, and only when the source
## set enables the probe, the generator runs `nimble dump --json` on it in
## the probe's sandbox (``probe``), in the version's own tree (its canonical
## archive, extracted into the probe's scratch: what the file `include`s,
## `import`s or reads is the version's), as a process edge of the build engine,
## so the engine runs it under the monitor (`monitoredAction`): the edge's
## process is `repro internal nimble-probe`, which starts the sandbox and
## writes the outcome; io-mon follows it, the sandbox and every process in
## it (``probe.monitorRoute``).
##
## * **Pinned tools.** The `nim` and `nimble` are the ones the source set
##   pins (`[[probe_tool]]`): realized prefixes the caller names, each
##   checked against the pin's digest (``toolTreeDigest``) before anything
##   runs, and run by their store paths; nothing comes from `PATH`.
## * **The edge's key** names the version's tree digest and the `.nimble`'s
##   bytes, the static reader's identity (the record keeps the static
##   reading and reads requirements through the reader's grammar), both
##   tools' versions and digests,
##   the sandbox's binary and identity (``ProbeSandboxIdentity``), the wall
##   clock limit and the platform, so a result is reused only for the same
##   probe (`generator.probeEdgeKey`).
## * **The verdict** (``probeVerdict``) reads the outcome and the monitor's
##   capture of the edge: a record the monitor shows reaching outside the
##   sandbox's view (a path the sandbox does not show, a connection), or
##   an entry package code left in the capture directory that no shim
##   writes (``sweepCaptureDir``), is
##   `probe_refused_access` whatever the probe printed; then the time limit
##   (`probe_timeout`), a failed `nimble dump` (`probe_error`), a dump the
##   reader does not take (`probe_bad_output`); otherwise the record the
##   dump gives (``probe_record.probedRecord``).

import std/[algorithm, json, os, posix, strutils]

import blake3
import io_mon

import repro_domain_types/nimble_index
import repro_nimble_fetch/archive_extract

import ./probe
import ./probe_record

const
  ProbeSandboxIdentity* = "nimble-probe-sandbox/1"
    ## the sandbox's own version (its command line, its view, the helper's
    ## outcome format): in every probe edge's key
  ProbeOutcomeSchema* = "reprobuild.nimble-probe-outcome.v1"
  ToolDigestDomain = "reprobuild.nimble-probe-tool.v1"
  MaxEvidenceLines* = 64
    ## the most refused accesses one probe's evidence keeps

type
  ProbeToolchain* = object
    ## What a generation needs to run the probe; the source set pins the
    ## tools, this says where this host realized them.
    nimPrefix*: string
      ## the realized prefix of the pinned `nim` (holds `bin/nim`)
    nimblePrefix*: string
      ## the realized prefix of the pinned `nimble` (holds `bin/nimble`)
    sandboxBin*: string ## bubblewrap, an absolute path
    helper*: string
      ## the `repro` the edge runs as `repro internal nimble-probe`
    monitorCliPath*: string
      ## the monitor driver the engine wraps the edge in (`repro`); the
      ## probe does not run without it
    monitorCliArgs*: seq[string]
    wallSeconds*: int ## <= 0: ``DefaultProbeWallSeconds``
    platform*: string
      ## the probe's platform pair as a solve names it (`<os>-<cpu>` in
      ## Nim's names, e.g. `linux-amd64`):
      ## the one platform its records hold on

  ProbeOutcomeFile* = object
    ## What `repro internal nimble-probe` writes.
    ok*: bool
    exitCode*: int
    timedOut*: bool
    dump*: string
    diagnostics*: string
    refusedToStart*: string
      ## the sandbox refused to start (a host socket in a bound path):
      ## not the package's doing, so the generation fails
    view*: seq[string]
      ## the sandbox's view (``probe.probeView``)
    outerPids*: seq[int]
      ## the helper's and the sandbox launcher's host pids, and the
      ## sandbox's own init (1): the processes that set the sandbox up and
      ## run no package code
    swept*: seq[string]
      ## what the helper took out of the monitor's capture directory once
      ## the sandbox had ended (``sweepCaptureDir``): entries no shim
      ## writes, which package code left there

  ProbeVerdict* = object
    record*: VersionRecord
      ## the probed record, or the static one with its failure flag
    failure*: RecordFlag ## one of ``ProbeFailureFlags`` when it failed
    failed*: bool
    evidence*: seq[string]
      ## the monitor's records of accesses outside the view, as
      ## `<kind> <path>` lines (at most ``MaxEvidenceLines``)
    detail*: string
      ## the probe's diagnostics or why its dump was refused

proc toolBin*(prefix, name: string): string = prefix / "bin" / name

proc toolTreeDigest*(prefix: string): string =
  ## `blake3:<hex>` of a realized tool's tree: BLAKE3, under a domain, of
  ## its sorted manifest, one line per entry -- `l <path> <target>` for a
  ## symbolic link (never followed), `x <path> <blake3>` for an executable
  ## file and `f <path> <blake3>` for another. A path is relative to the
  ## prefix, `/`-separated.
  if not dirExists(prefix):
    raise newException(IOError, "no realized tool at " & prefix)
  var lines: seq[string]
  var pending = @[""]
  while pending.len > 0:
    let rel = pending.pop()
    for kind, name in walkDir(prefix / rel, relative = true, checkDir = true):
      let r = if rel.len == 0: name else: rel & "/" & name
      let full = prefix / r
      case kind
      of pcLinkToFile, pcLinkToDir:
        lines.add "l " & r & " " & expandSymlink(full)
      of pcDir:
        pending.add r
      of pcFile:
        let info = getFileInfo(full, followSymlink = false)
        let h = initHasher()
        var f = open(full)
        try:
          var buf = newString(1 shl 16)
          while true:
            let n = f.readBuffer(addr buf[0], buf.len)
            if n <= 0: break
            h.update(addr buf[0], n)
          lines.add (if fpUserExec in info.permissions: "x " else: "f ") & r &
            " " & toHexLower(h.finalize())
        finally:
          f.close()
          h.close()
  lines.sort()
  "blake3:" & toHexLower(blake3.digest(ToolDigestDomain & "\0" &
    lines.join("\n")))

proc sandboxDigest*(sandboxBin: string): string =
  ## The sandbox binary's own bytes, for the probe edge's key.
  toHexLower(blake3.digest(readFile(sandboxBin)))

proc encodeOutcome*(o: ProbeOutcomeFile): string =
  $(%*{"schema": ProbeOutcomeSchema, "ok": o.ok, "exitCode": o.exitCode,
    "timedOut": o.timedOut, "dump": o.dump, "diagnostics": o.diagnostics,
    "refusedToStart": o.refusedToStart, "view": o.view,
    "outerPids": o.outerPids, "swept": o.swept})

proc decodeOutcome*(text: string): ProbeOutcomeFile =
  let j = parseJson(text)
  if j.kind != JObject or j{"schema"}.getStr != ProbeOutcomeSchema:
    raise newException(ValueError, "not a probe outcome")
  result.ok = j{"ok"}.getBool
  result.exitCode = j{"exitCode"}.getInt
  result.timedOut = j{"timedOut"}.getBool
  result.dump = j{"dump"}.getStr
  result.diagnostics = j{"diagnostics"}.getStr
  result.refusedToStart = j{"refusedToStart"}.getStr
  for v in j{"view"}.getElems: result.view.add v.getStr
  for p in j{"outerPids"}.getElems: result.outerPids.add p.getInt
  for p in j{"swept"}.getElems: result.swept.add p.getStr

proc sweepCaptureDir*(dir: string): seq[string] =
  ## Take out of the monitor's capture directory ``dir`` every entry that
  ## is neither a regular file nor a directory, and name each one
  ## (`<kind> <path>`). The directory is writable inside the probe's
  ## sandbox, so package code can leave there what no shim writes; the
  ## monitor driver reads every entry named like a fragment once the edge's
  ## process exits, and a FIFO would stall that read for ever. Called by
  ## the helper after the sandbox has ended. Walks by `lstat`, never
  ## through a link; at most ``MaxEvidenceLines`` entries are named, all
  ## are removed.
  when defined(posix):
    var pending = @[dir]
    while pending.len > 0:
      let d = pending.pop()
      var names: seq[string]
      for kind, name in walkDir(d, relative = true, checkDir = false):
        names.add name
      for name in names:
        let path = d / name
        var st: Stat
        if lstat(path.cstring, st) != 0: continue
        if S_ISDIR(st.st_mode):
          pending.add path
        elif not S_ISREG(st.st_mode):
          let kind = if S_ISFIFO(st.st_mode): "fifo"
                     elif S_ISLNK(st.st_mode): "symlink"
                     elif S_ISSOCK(st.st_mode): "socket"
                     else: "special file"
          if unlink(path.cstring) != 0:
            raise newException(ProbeError, "the probe's capture directory " &
              "holds a " & kind & " the helper cannot remove: " & path)
          if result.len < MaxEvidenceLines:
            result.add "capture-tamper " & kind & " " & path

proc runProbeHelper*(sandboxBin, nimBin, nimbleBin, nimbleFile, nimbleName,
                     scratch, outFile: string; wallSeconds: int;
                     archive = ""): int =
  ## `repro internal nimble-probe`: probe one `.nimble` (``nimbleFile``,
  ## named ``nimbleName`` in the sandbox) and write the outcome to
  ## ``outFile``. With ``archive`` (the version's canonical archive), the
  ## version's tree is extracted into the probe's package directory first,
  ## under the extraction rules a client applies (``extractArchive``), so
  ## the file is evaluated beside its own sources. 0 when the outcome was
  ## written, whatever it says.
  let cfg = ProbeConfig(sandboxBin: sandboxBin, nimBin: nimBin,
    nimbleBin: nimbleBin, wallSeconds: wallSeconds,
    scratchAt: ProbeScratchView)
  let route = monitorRoute()
  var o = ProbeOutcomeFile(outerPids: @[int(getpid()), 1])
  try:
    o.view = probeView(cfg, scratch, route)
    if archive.len > 0:
      createDir(scratch / "pkg")
      try:
        discard extractArchive(readFile(archive), scratch / "pkg",
          ExtractOptions(limits: DefaultExtractLimits))
      except CatchableError as e:
        raise newException(ProbeError, "the version's tree cannot be " &
          "extracted for the probe: " & e.msg)
    let r = runProbe(cfg, readFile(nimbleFile), nimbleName, scratch, route)
    if route.fragmentDir.len > 0:
      # The sandbox has ended (its PID namespace with it); on a timeout its
      # processes are being killed, so give them a moment to be gone.
      if r.timedOut: sleep(500)
      o.swept = sweepCaptureDir(route.fragmentDir)
    o.ok = r.ok
    o.exitCode = r.exitCode
    o.timedOut = r.timedOut
    o.dump = r.dump
    o.diagnostics = r.diagnostics
    if r.sandboxPid > 0: o.outerPids.add r.sandboxPid
  except ProbeError as e:
    o.refusedToStart = e.msg
  writeFile(outFile, encodeOutcome(o))
  0

proc refusedAccesses*(capture: MonitorDepFile; o: ProbeOutcomeFile):
    seq[string] =
  ## The monitor's records of the probe's processes reaching outside the
  ## sandbox's view: an access to a path ``probe.outsideView`` names, and
  ## any connection or connection attempt (the sandbox has no network).
  ## Records of the processes that set the sandbox up (``outerPids``) are
  ## not the package's. What the helper swept out of the capture
  ## directory (``ProbeOutcomeFile.swept``) comes first.
  var seen: seq[string]
  for line in o.swept:
    if line notin seen and seen.len < MaxEvidenceLines: seen.add line
  for r in capture.records:
    if int(r.osPid) in o.outerPids: continue
    var line = ""
    case r.kind
    of mrIpcConnect, mrConnectAttempt:
      line = "connect " & r.path
    of mrFileOpen, mrFileRead, mrFileWrite, mrPathProbe,
       mrDirectoryEnumerate, mrPathMutation, mrProcessExec:
      if outsideView(o.view, r.path):
        line = $r.kind & " " & r.path
    else: discard
    if line.len > 0 and line notin seen:
      seen.add line
      if seen.len >= MaxEvidenceLines: break
  seen

proc probeVerdict*(o: ProbeOutcomeFile; capture: MonitorDepFile;
                   staticRead: VersionRecord; platform: string): ProbeVerdict =
  ## The record a probe yields (see the module docstring for the order).
  result.evidence = refusedAccesses(capture, o)
  template fail(flag: RecordFlag; why: string) =
    result.failed = true
    result.failure = flag
    result.detail = why
    result.record = failedRecord(staticRead, flag)
  if result.evidence.len > 0:
    fail(flProbeRefusedAccess, "the probe's code reached outside its " &
      "sandbox: " & result.evidence.join("; "))
  elif o.timedOut:
    fail(flProbeTimeout, "the probe passed its time limit")
  elif not o.ok:
    fail(flProbeError, "nimble dump failed (exit " & $o.exitCode & "): " &
      o.diagnostics.strip())
  else:
    try:
      result.record = probedRecord(o.dump, staticRead, platform)
    except ProbeDumpError as e:
      fail(flProbeBadOutput, "the dump is refused: " & e.msg)
