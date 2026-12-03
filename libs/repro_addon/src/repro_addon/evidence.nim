## Evidence records of the add-on (spec §10.4, §10.5; threat model §9).
##
## Every apply, refusal, rollback, quarantine, re-assert result, apt-hook
## finding and deploy-agent tick produces ONE record, written in two forms
## before anything else is reported:
##
## * the LOCAL record: one JSON document under ``EvidenceDirPath``
##   (``/var/lib/repro/system/addon/evidence``, root-only), the operator's
##   view on the host and what the earlier gates read;
## * the OUTBOX entry: the same record as the Evidence sink receives it (a
##   ``repro_peer_cache`` ``EvidenceRecord``, already redacted), under
##   ``EvidenceOutboxPath``, written only on a host bootstrapped with a sink
##   (``EvidenceConfPath`` exists). The shipping unit
##   (``repro-addon-evidence.service``, ``evidence_ship``) is started by a
##   path unit the moment an entry lands there and deletes each entry once
##   the sink acknowledged it. The off-host copy is the record (DET-6, EVID-2);
##   the outbox is the queue for the seconds the sink is unreachable.
##
## Each record names the DETECTOR that produced it (``AddonDetector``, one
## per threat-model §9 detector), a CATEGORY -- ``detection`` for what an
## operator must look at, ``audit`` for what happened as planned,
## ``heartbeat`` for "this detector is alive" -- and a TRIGGER. Records that
## describe the add-on's state carry the signed generation attestation of
## the generation the host runs (``attestation``), never presented as host
## attestation.
##
## A record that cannot be written raises: an event the add-on promised to
## record must not pass silently. The journal line is best effort.
##
## Every outbox entry a root writer makes is numbered first, under the
## host's evidence counter, and the number signed with the record's digest
## (``evidence_seq``; spec §10.4 "The host's evidence sequence", threat
## model G57), so the sink's check sees a record the shipping unit dropped.

import std/[algorithm, json, os, strutils, times]

import repro_peer_cache/evidence_record

import ./attestation
import ./evidence_seq
import ./fingerprint
import ./generation0
import ./host_exec
import ./ledger
import ./mutations
import ./record_dir

export evidence_record.EvidenceCategory
export evidence_seq.EvidenceNumbering

const
  EvidenceDir* = EvidenceDirPath
    ## Root-only, beside the add-on's other state.
  EvidenceSchema* = "reprobuild.addon.evidence.v1"

type
  AddonDetector* = enum
    ## The detectors of threat model §9, by the name their records carry.
    edManifest = "addon-manifest"            ## DET-AO-1 manifest refusal
    edApplyRefusal = "addon-apply-refusal"   ## DET-AO-2 apply-side refusal
    edEgress = "addon-egress"                ## DET-AO-3 egress denial
    edReassert = "addon-reassert"            ## DET-AO-4 re-assert result
    edStore = "addon-store"                  ## DET-AO-5 store integrity
    edAptHook = "addon-apt-hook"             ## DET-AO-6 apt hook finding
    edRollback = "addon-rollback"            ## DET-AO-7 rollback, quarantine
    edAgentTick = "addon-agent-tick"         ## DET-AO-8 heartbeat; DET-AO-10 input
    edFreshness = "addon-freshness"          ## DET-AO-10 host half (aoStale)
    edApply = "addon-apply"                  ## what a switch activated (audit)
    edBootstrap = "addon-bootstrap"          ## the first record (spec §6.2)
    edContainment = "addon-containment"      ## an operator's containment and
                                             ## release (decision 51)
    edKeys = "addon-evidence-keys"           ## a hand-over of the evidence
                                             ## keys (decision 52)
    edShip = "addon-evidence-ship"           ## the shipping unit's heartbeat

  EvidenceSite* = object
    ## Where records go. ``defaultSite`` is the host's; tests point every
    ## path into a scratch directory.
    stateDir*: string        ## the add-on state directory (attestation input)
    dir*: string             ## local JSON records
    outbox*: string          ## sink-form entries
    confPath*: string        ## outbox entries are written only when it exists
    attestationKey*: string
    host*: string
    journal*: bool
    numbering*: EvidenceNumbering
      ## The host's evidence counter (``evidence_seq``); its ``dir`` ""
      ## numbers nothing: the egress check's site (its entries are
      ## numbered by the harvest, ``evidence_ship``), and a test that does
      ## not exercise the sequence.

  EvidenceEvent* = object
    detector*: AddonDetector
    category*: EvidenceCategory
    trigger*: string
    kind*: string            ## the local file's kind (``<time>-<kind>.json``)
    fields*: seq[(string, string)]
    payload*: string         ## captured bytes (EVID-1), redacted by trigger
    attest*: bool            ## carry the current generation's attestation
    attestGeneration*: string ## attest this generation instead of ``current``
    localData*: JsonNode     ## the local JSON's own typed values, when a
                             ## caller kept them (``writeEvidenceRecord``)
    offHostOnly*: bool
      ## No local JSON copy: a heartbeat (one per tick), which would only
      ## fill the disk locally. Written nowhere on a host without a sink.

proc readHostName(): string =
  try: readFile("/proc/sys/kernel/hostname").strip()
  except IOError, OSError: "localhost"

proc bootIdNow*(path = "/proc/sys/kernel/random/boot_id"): string =
  try: readFile(path).strip() except IOError, OSError: ""

proc hostNumbering*(): EvidenceNumbering =
  ## The host's evidence counter, as its root writers number with it.
  EvidenceNumbering(dir: EvidenceSeqDirPath,
    attestationKey: AttestationKeyPath,
    credentialCert: EvidenceCredentialCertPath,
    credentialKey: EvidenceCredentialKeyPath)

proc defaultSite*(stateDir = "/var/lib/repro/system"): EvidenceSite =
  EvidenceSite(stateDir: stateDir, dir: EvidenceDirPath,
    outbox: EvidenceOutboxPath, confPath: EvidenceConfPath,
    attestationKey: AttestationKeyPath, host: readHostName(), journal: true,
    numbering: hostNumbering())

proc shipsOffHost*(site: EvidenceSite): bool =
  ## Whether this host was bootstrapped with an Evidence sink.
  fileExists(site.confPath)

proc attestFields*(site: EvidenceSite; generation = ""):
    tuple[fields: seq[(string, string)]; error: string] =
  ## The signed attestation of ``generation`` (default: the current one) as
  ## record fields, or why there is none. A host without an attestation key
  ## (bootstrapped without a sink) attests nothing and says so.
  if not fileExists(site.attestationKey):
    return (@[], "no attestation key on this host")
  try:
    let a = currentAttestation(site.stateDir, site.host, generation)
    let s = signAttestation(a, site.attestationKey)
    result.fields = @[("attestation", s.statement),
                      ("attestationSignature", s.signature),
                      ("attestationKey", s.publicKey),
                      ("generation", a.generation)]
  except CatchableError as e:
    result.error = e.msg

proc outboxName(kind: string): string =
  ## Sortable by write time: nanoseconds since the epoch, zero padded, then
  ## the writer's pid (two writers in one nanosecond), then the kind.
  let t = getTime()
  let ns = t.toUnix() * 1_000_000_000 + int64(t.nanosecond)
  align($ns, 20, '0') & "-" & $getCurrentProcessId() & "-" & kind & ".evr"

proc toRecord*(e: EvidenceEvent; extra: seq[(string, string)]): EvidenceRecord =
  var fields = @[("kind", e.kind)] & e.fields & extra
  result = newEvidenceRecord(e.category, $e.detector, e.trigger, fields,
    cast[seq[byte]](e.payload), nowMs = int64(epochTime() * 1000))
  result.senderPid = int32(getCurrentProcessId())

proc outboxStaging*(outbox: string): string =
  ## Where an outbox entry is written before it is renamed into the outbox:
  ## beside it, on the same filesystem, so the outbox itself only ever holds
  ## complete entries (the path unit starts the shipping unit on a
  ## non-empty outbox; a torn temporary inside it would start it for
  ## nothing, A11 review finding 11).
  outbox.parentDir / ".outbox-staging"

proc writeOutboxEntry*(outbox, name, bytes: string) =
  ## A writer that cannot use the staging directory (a unit whose writable
  ## paths are the outbox alone: a rename between two bind mounts fails
  ## with EXDEV) writes its temporary inside the outbox as before; such a
  ## torn temporary is swept by the shipping run, under its bounded
  ## backoff (``evidence_ship``).
  ##
  ## The outbox is the shipping unit's dynamic user's (§13 decision 181):
  ## the entry goes in through descriptors that follow no link and is
  ## handed to that user (``record_dir.writeDelegatedEntry``).
  when mutated("outbox-written-by-path"):
    # FALSIFYING BUILD: round 22's writes by path, through the staging
    # directory's name, which the outbox's owner can replace with a link.
    let staging = outboxStaging(outbox)
    createDir(staging)
    writeFileAtomic(staging / name, bytes, 0o600)
    moveFile(staging / name, outbox / name)
  elif mutated("outbox-temporary-inside"):
    # FALSIFYING BUILD: the temporary inside the outbox, as before.
    writeDelegatedEntry(outbox, name, bytes)
  else:
    writeDelegatedEntry(outbox, name, bytes, staging = outboxStaging(outbox))

proc outboxHolds*(outbox, name: string): bool =
  ## Whether the entry ``name`` is in the outbox, looked up the way a root
  ## writer reaches it (``listDelegatedEntries``): whether a write that
  ## failed had already landed, so its number is kept (``evidence_seq``).
  for e in listDelegatedEntries(outbox):
    if e.name == name: return true
  false

proc writeNumberedEntry*(outbox, kind: string; rec: EvidenceRecord;
                         numbering: EvidenceNumbering; carryLast = false;
                         name = "") =
  ## A root writer's outbox entry: numbered first (``writeNumbered``), with
  ## the counter's lock held until the entry is renamed in, so numbers
  ## enter the outbox in order -- the name, which orders the outbox, is
  ## taken under the same lock. ``name`` "" names it ``outboxName(kind)``.
  var written = ""
  discard writeNumbered(numbering, rec, carryLast,
    put = proc (r: EvidenceRecord) =
      written = if name.len > 0: name else: outboxName(kind)
      writeOutboxEntry(outbox, written, cast[string](encodeEvidenceRecord(r))),
    landed = proc (): bool = written.len > 0 and outboxHolds(outbox, written))

proc recordEvidence*(e: EvidenceEvent; site = defaultSite()): string =
  ## Write one record (local JSON, then the outbox entry) and return the
  ## local record's path. Raises when either cannot be written.
  var e = e
  if e.offHostOnly and not shipsOffHost(site): return ""
  if e.kind.len == 0: e.kind = if e.trigger.len > 0: e.trigger else: $e.detector
  var extra: seq[(string, string)]
  var attestError = ""
  if e.attest:
    let a = attestFields(site, e.attestGeneration)
    extra = a.fields
    attestError = a.error
  extra.add(("host", site.host))
  if attestError.len > 0:
    # Why this record carries no attestation, for the off-host check (a
    # record written before the first generation committed has none).
    extra.add(("reason", "attestation: " & attestError))
  let t = getTime()
  var doc = %*{"schema": EvidenceSchema, "kind": e.kind,
               "detector": $e.detector, "category": $e.category,
               "trigger": e.trigger, "timeUnix": t.toUnix(),
               "time": t.utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")}
  for (k, v) in e.fields & extra: doc[k] = %v
  if not e.localData.isNil:
    for k, v in e.localData: doc[k] = v
  if attestError.len > 0: doc["attestationMissing"] = %attestError
  if e.payload.len > 0:
    doc["payloadSha256"] = %sha256Hex(e.payload)
    doc["payloadSize"] = %e.payload.len
  if not e.offHostOnly:
    createDir(site.dir)
    setFilePermissions(site.dir, {fpUserRead, fpUserWrite, fpUserExec})
    result = site.dir / (t.utc.format("yyyyMMdd'T'HHmmss") & "-" &
                         align($t.nanosecond, 9, '0') & "-" & e.kind & ".json")
    writeFileAtomic(result, pretty(doc) & "\n", 0o600)
  if shipsOffHost(site):
    # The outbox is the shipping unit's dynamic user's (§13 decision 181):
    # never made or chmodded by path here; the writer below makes it,
    # 0700, through its parent's descriptor when it is missing.
    # Numbered under the host's evidence counter before the shipping unit
    # can read it (spec §10.4 "The host's evidence sequence"). A deploy
    # agent's tick heartbeat also carries the last number assigned, its
    # own (the off-host check's DET-AO-11 reads it).
    let rec = redact(toRecord(e, extra))
    let tick = e.detector == edAgentTick and e.category == ecHeartbeat and
               not mutated("tick-without-seq-last")
    writeNumberedEntry(site.outbox, e.kind, rec, site.numbering,
                       carryLast = tick)
  if site.journal and not e.offHostOnly:
    # The journal line is best effort; the files above are the record.
    try:
      let exe = resolveHostTool([AptHookLoggerTool, "/bin/logger"])
      if exe.len > 0:
        var line = "repro-addon evidence " & $e.detector & " " & e.trigger
        for (k, v) in e.fields:
          if k != "attestation": line.add(" " & k & "=" & v.replace("\n", " "))
        discard runHostTool([exe, "-t", "repro-addon-evidence", "-p",
          (if e.category == ecDetection: "user.warning" else: "user.info"),
          line], timeoutSec = 5)
    except CatchableError:
      discard

proc detectorOfKind*(kind: string): AddonDetector =
  ## The detector of a record written through ``writeEvidenceRecord``.
  case kind
  of "stale-manifest": edFreshness
  of "failed-at-floor": edRollback
  of "compiled-profile-refused": edApplyRefusal
  else: edApplyRefusal

proc writeEvidenceRecord*(kind: string; data: JsonNode;
                          dir = EvidenceDir): string =
  ## A ``detection`` record of ``kind`` with ``data``'s keys as fields (the
  ## form the A8 records were written in). Raises when it cannot be written.
  var fields: seq[(string, string)]
  for k, v in data:
    fields.add((k, if v.kind == JString: v.getStr() else: $v))
  var site = defaultSite()
  site.dir = dir
  recordEvidence(EvidenceEvent(detector: detectorOfKind(kind),
    category: ecDetection, trigger: kind, kind: kind, fields: fields,
    attest: true, localData: data), site)

proc evidenceRecords*(kind: string; dir = EvidenceDir): seq[string] =
  ## The paths of every record of ``kind``, oldest first.
  if not dirExists(dir): return
  for f in walkFiles(dir / ("*-" & kind & ".json")): result.add(f)
  result.sort()

proc dpkgLastRun*(path: string): string =
  ## The time of dpkg's last ``startup`` line (``YYYY-MM-DD HH:MM:SS``,
  ## the host's local time), "" when it never ran or the log is unreadable.
  ## Read from the end, so a long log costs one bounded read.
  try:
    var f: File
    if not open(f, path, fmRead): return ""
    defer: f.close()
    let size = getFileSize(f)
    let start = max(0'i64, size - 256 * 1024)
    f.setFilePos(start)
    var tail = newString(int(size - start))
    if tail.len > 0: discard f.readBuffer(addr tail[0], tail.len)
    for line in tail.splitLines():
      let parts = line.splitWhitespace()
      if parts.len >= 3 and parts[2] == "startup":
        result = parts[0] & " " & parts[1]
  except CatchableError:
    discard

proc outboxEntries*(outbox = EvidenceOutboxPath): seq[string] =
  ## The outbox, oldest first: its regular ``.evr`` entries, listed through
  ## descriptors that follow no link (``listDelegatedEntries``), so the
  ## outbox's owner (the shipping unit's dynamic user, §13 decision 181)
  ## cannot make a root reader list another directory.
  when mutated("outbox-listed-by-path"):
    # FALSIFYING BUILD: listed by path, through a link the owner planted.
    if not dirExists(outbox): return
    for kind, p in walkDir(outbox):
      if kind == pcFile and p.endsWith(".evr"): result.add(p)
  else:
    for e in listDelegatedEntries(outbox):
      if e.regular and e.name.endsWith(".evr"): result.add(outbox / e.name)
  result.sort()
