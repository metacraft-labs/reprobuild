## Shipping the add-on's evidence off the host (spec §10.4; DET-5, DET-6,
## EVID-2; threat model G22, G34).
##
##   repro system addon evidence-ship
##       (``repro-addon-evidence.service``, started by its path unit the
##       moment a record lands in the outbox and by its timer.) Appends every
##       outbox entry to the Evidence sink, oldest first, then this unit's
##       own heartbeat; deletes each entry the sink acknowledged. Turns the
##       apt and ALPM hook WRAPPERs' own events (``verify-missing``,
##       ``verify-failed``, ``verify-timeout``: the shell around the
##       verification, which cannot write a record itself) into DET-AO-6
##       records first (spec §7.8: both hooks' logs, each from its own
##       cursor).
##   repro system addon evidence-credential-check
##       The host's own test of its sink credential (G34): an append must be
##       acknowledged, and a list, a read, an overwrite and a delete must each
##       go unanswered. Exit 0 only then.
##
## THE SINK is reprobuild's ``repro-evidence-sink`` (``repro_peer_cache/
## evidence``): append-only by vocabulary, tamper-evident by hash chain and
## signed checkpoints, and it stamps the sender's host id from the verified
## TLS credential, so a host cannot file records under another's name. The
## host's WRITE CREDENTIAL is a host CA of its own (``EvidenceStateDir``),
## generated at bootstrap; the sink accepts appends from the hosts whose CA
## is in its anchor directory -- per host, revocable one by one.
##
## WHAT THE HEARTBEAT SAYS (DET-5). Every run whose last heartbeat is older
## than half the interval sends one: the interval, the boot id (so the
## off-host check can require a re-assert record per boot), the number of
## entries still queued, and when dpkg last ran (so it can require an apt
## hook record after each dpkg run). Silence of this heartbeat is "the host
## stopped shipping", distinct from a heartbeat with nothing detected.
##
## A sink that is unreachable or does not know this host yet is not a unit
## failure: the entries stay queued, the run says so on stderr (the journal)
## and exits 0; the sink side sees the heartbeat stop. A configuration that
## cannot be read exits 2.

import std/[asyncdispatch, json, os, posix, strutils, sysrand, times]

import repro_core/file_lock
import repro_peer_cache/evidence as sinkEvidence
import repro_peer_cache/identity
import repro_peer_cache/pki
import repro_peer_cache/types

import ./apt_hook
import ./evidence
import ./evidence_seq
import ./generation0
import ./host_exec
import ./record_dir
import ./ledger
import ./mutations
import ./seams

type
  EvidenceConf* = object
    sinkEndpoint*: string     ## ``address:port``
    sinkHost*: string         ## the sink's host id, 64 hex
    heartbeatSec*: int
    tickSec*: int             ## 0: no deploy agent on this host

  ShipSite* = object
    ## Every path the shipping unit reads or writes; ``defaultShipSite`` is
    ## the host's, tests point it into a scratch directory.
    confPath*: string
    sinkCaPath*: string
    credentialCert*: string
    credentialKey*: string
    stateDir*: string         ## cursor, receipt, last heartbeat
    outbox*: string
    aptHookLog*: string
    alpmHookLog*: string
      ## The ALPM hook's event log (spec §7.8), harvested as the apt hook's
      ## is, from a cursor of its own; "" where nothing may read it.
    dpkgLog*: string
    bootIdPath*: string
    harvestStateDir*: string
      ## the hook log cursors' directory ("": stateDir)
    legacyOutbox*: string
      ## Where the outbox was before §13 decision 181 (``LegacyOutboxPath``),
      ## emptied into ``outbox`` by the privileged harvest; "" where nothing
      ## may read it.
    legacyStateDir*: string
      ## Where ``LegacyShipStateNames`` were before decision 181
      ## (``EvidenceStateDir``); "" as for ``legacyOutbox``.
    dropDir*: string
      ## The egress check's root drop directory (§13 decision 188), emptied
      ## into the outbox by the privileged harvest; "" where nothing may
      ## read it (the dynamic user's own view).
    confined*: bool
      ## The host's site as root sees it: a shipping run or credential
      ## check for it runs in the shipping unit's confinement, as its
      ## dynamic user (``runConfined``; §13 decision 181), never in the
      ## calling root process. Test sites are run in process.
    numbering*: EvidenceNumbering
      ## The host's evidence counter, with which the privileged harvest
      ## numbers what it puts into the outbox (the apt and ALPM hook
      ## wrappers' events, the egress check's drop entries, the earlier
      ## outbox's entries; spec §10.4 "The host's evidence sequence"). Its
      ## ``dir`` is "" in the shipping unit's own view: the dynamic user
      ## cannot reach the counter, and its own records carry no number.

  ShipResult* = object
    shipped*: int             ## outbox entries the sink acknowledged
    pending*: int             ## entries still queued
    heartbeat*: bool          ## a heartbeat was sent and acknowledged
    hookEvents*: int          ## wrapper events turned into records
    error*: string            ## why something stayed queued ("" if nothing)

  CredentialCheck* = object
    appended*: bool
    answered*: seq[(ForbiddenOperation, ProbeOutcome)]
      ## Per forbidden operation: answered (the credential can do more than
      ## append), refused (the sink recorded the refusal and said so), or
      ## undelivered (the attempt tells nothing; A11 review round 3)
    probeErrors*: seq[string]
      ## Why an undelivered attempt was not delivered.
    error*: string

  EvidenceConfError* = object of CatchableError

const
  ShipDrainTimeoutMs = ShipDrainTimeoutSec * 1000
  ShipDelayAlertMs* = 60_000'i64
    ## A record that waited longer than this to leave is a stall the
    ## off-host check alerts on (DET-AO-8 ``shipping-stalled``).
  HookWrapperKinds* = ["verify-missing", "verify-failed", "verify-timeout"]

proc defaultShipSite*(): ShipSite =
  ## The host's site as a root caller sees it (``confined``).
  ShipSite(confPath: EvidenceConfPath, sinkCaPath: EvidenceSinkCaPath,
    credentialCert: EvidenceCredentialCertPath,
    credentialKey: EvidenceCredentialKeyPath, stateDir: EvidenceShipStateDir,
    harvestStateDir: EvidenceStateDir, confined: true,
    outbox: EvidenceOutboxPath, aptHookLog: AptHookLogPath,
    alpmHookLog: AlpmHookLogPath,
    dpkgLog: "/var/log/dpkg.log", dropDir: EgressDropDir,
    legacyOutbox: LegacyOutboxPath, legacyStateDir: EvidenceStateDir,
    bootIdPath: "/proc/sys/kernel/random/boot_id",
    numbering: hostNumbering())

proc unitShipSite*(): ShipSite =
  ## The host's site as the shipping unit and its transient runs see it:
  ## the credential from ``$CREDENTIALS_DIRECTORY`` (``LoadCredential=``),
  ## the dynamic user's state directory, and no hook log, apt or ALPM (its
  ## privileged ``ExecStartPre=+`` step, or the root caller, harvests them).
  let creds = getEnv("CREDENTIALS_DIRECTORY")
  result = defaultShipSite()
  result.confined = false
  result.credentialCert = creds / EvidenceCredentialNames[0]
  result.credentialKey = creds / EvidenceCredentialNames[1]
  result.stateDir = EvidenceShipUnitStateDir
  result.outbox = EvidenceShipUnitStateDir / "outbox"
  result.aptHookLog = ""
  result.alpmHookLog = ""
  result.harvestStateDir = ""
  result.dropDir = ""
  result.legacyOutbox = ""
  result.legacyStateDir = ""
  result.numbering = EvidenceNumbering()

proc parseEvidenceConf*(text: string): EvidenceConf =
  ## ``key = value`` lines (``generation0.renderEvidenceConf``).
  for raw in text.splitLines():
    let line = raw.strip()
    if line.len == 0 or line[0] == '#': continue
    let eq = line.find('=')
    if eq <= 0:
      raise newException(EvidenceConfError, "not key = value: " & line)
    let (k, v) = (line[0 ..< eq].strip(), line[eq + 1 .. ^1].strip())
    try:
      case k
      of "sink": result.sinkEndpoint = v
      of "sink-host": result.sinkHost = v.toLowerAscii()
      of "heartbeat-interval": result.heartbeatSec = parseInt(v)
      of "tick-interval": result.tickSec = parseInt(v)
      else: discard
    except ValueError:
      raise newException(EvidenceConfError, "malformed " & k & ": " & v)
  if result.sinkEndpoint.len == 0:
    raise newException(EvidenceConfError, "no sink")
  if result.sinkHost.len != 64 or not result.sinkHost.allCharsInSet(HexDigits):
    raise newException(EvidenceConfError, "sink-host is not a 64-hex host id")
  if result.heartbeatSec <= 0:
    result.heartbeatSec = DefaultEvidenceHeartbeatSec

proc loadEvidenceConf*(path = EvidenceConfPath): EvidenceConf =
  try: parseEvidenceConf(readFile(path))
  except IOError, OSError:
    raise newException(EvidenceConfError, "cannot read " & path)

proc peerIdOfHex*(hex: string): PeerId =
  var raw: array[32, byte]
  if hex.len != 64 or not hex.allCharsInSet(HexDigits):
    raise newException(ValueError, "not a 64-hex host id: " & hex)
  for i in 0 ..< 32: raw[i] = byte(parseHexInt(hex[2 * i .. 2 * i + 1]))
  peerIdFromBytes(raw)

proc openAppender*(site: ShipSite; conf: EvidenceConf): EvidenceAppender =
  ## The appender, with this host's credential and the sink's CA alone. The
  ## credential is never created here: bootstrap made it, and a missing one
  ## is an error, not a reason to mint a new identity the sink does not
  ## know.
  if not (fileExists(site.credentialCert) and fileExists(site.credentialKey)):
    raise newException(EvidenceConfError, "no sink write credential at " &
      site.credentialCert)
  let identity = loadOrCreateHostIdentity(site.credentialCert,
                                          site.credentialKey)
  var leaf = mintLeaf(identity, lrDaemon)
  let provider = proc(): LeafCredential {.gcsafe, closure.} =
    {.cast(gcsafe).}:
      if leaf.needsRenewal: leaf = mintLeaf(identity, lrDaemon)
      leaf
  result = newEvidenceAppender(parseSinkEndpoint(conf.sinkEndpoint), provider,
    loadTrustAnchorFile(site.sinkCaPath),
    expectedSink = peerIdOfHex(conf.sinkHost))
  result.receiptPath = site.stateDir / "receipt"

proc bootId*(site: ShipSite): string =
  try: readFile(site.bootIdPath).strip() except IOError, OSError: ""

proc lastShipMs(site: ShipSite): int64 =
  try: parseBiggestInt(readFile(site.stateDir / "last-ship").strip())
  except CatchableError: 0'i64

proc lastHeartbeatMs(site: ShipSite): int64 =
  try: parseBiggestInt(readFile(site.stateDir / "last-heartbeat").strip())
  except CatchableError: 0'i64

proc writeOutboxRecord*(outbox: string; r: EvidenceRecord; kind: string;
                        numbering = EvidenceNumbering()) =
  ## An entry the shipping unit writes (it holds no attestation key, so
  ## these are unattested): the hook wrapper's events, written by its
  ## privileged first step, which numbers them with ``numbering`` (the
  ## host's counter); its own records about itself carry no number.
  writeNumberedEntry(outbox, kind, redact(r), numbering)

proc escapeControl*(s: string): string

type
  HarvestSource* = enum
    ## Where the privileged harvest takes a record from, which bounds what
    ## it may number (``harvestRefusal``), and the value of the
    ## ``evidenceSeqSource`` field it puts on the record it numbers.
    hsEgressCheck = "egress-check"
      ## The egress check's root drop directory (§13 decision 188).
    hsAptHookWrapper = "apt-hook-wrapper"
      ## The apt hook wrapper's ``verify-*`` lines, made into records by the
      ## harvest itself (``harvestHookWrapperEvents``).
    hsLegacyOutbox = "legacy-outbox"
      ## The outbox from before §13 decision 181 (``LegacyOutboxPath``).
    hsAlpmHookWrapper = "alpm-hook-wrapper"
      ## The ALPM hook wrapper's ``verify-*`` lines (spec §7.8), made into
      ## records by the harvest itself as the apt hook wrapper's are; each
      ## record's ``kind`` is ``alpm-hook-<trigger>``, as the ALPM
      ## verification's own detections are ``alpm-hook-<status>``.

proc alpmWrapperKind*(trigger: string): string =
  ## The ``kind`` of a record the harvest builds from an ALPM hook wrapper
  ## line whose event is ``trigger``: ``alpm-hook-<trigger>``, beside the
  ## ALPM verification's own ``alpm-hook-<status>`` detections
  ## (``apt_hook.runHookCli``). The apt hook wrapper's keep A10's ``kind``,
  ## the bare trigger. A ``kind``, not a field of its own: the record's
  ## fields are redacted to ``EvidenceFieldAllowList``, on the host and at
  ## the sink.
  $hkAlpm & "-hook-" & trigger

proc harvestRefusal*(source: HarvestSource; r: EvidenceRecord): string =
  ## Why the harvest must not number ``r`` taken from ``source``, or "".
  ##
  ## WHY. The number the harvest assigns is signed with the attestation key,
  ## which the egress check -- uid 0 with ``CAP_NET_ADMIN``, its records
  ## directory writable, and no attestation key by design -- cannot read. A
  ## harvest that signed whatever it found would lend that key to the
  ## egress check: a forged deploy-agent tick heartbeat (a ``floor`` of
  ## 2^64-1, an ``evidenceSeqLast`` of its choosing) would leave the host
  ## signed, and the sink would export it as the floor to recover. So each
  ## source is held to what its legitimate writer writes:
  ##
  ## * the egress check's drop directory: ``addon-egress`` detections and
  ##   heartbeats (``egress_observer.recordEgressCheck``), nothing else;
  ## * the apt hook wrapper's events: ``addon-apt-hook`` detections with
  ##   one of ``HookWrapperKinds`` as their trigger (the harvest builds
  ##   them itself, so this only restates what it builds);
  ## * the ALPM hook wrapper's events: the same, with ``kind``
  ##   ``alpm-hook-<trigger>`` (DET-AO-6 is the report-only hooks'
  ##   detector, the ALPM hook's included);
  ## * the earlier outbox: a record of any of the add-on's detectors. It is
  ##   inside the records directory the egress check may write, so its
  ##   content is no more trusted than the drop directory's; but the engine
  ##   units that keep the bootstrap engine (store verification, secrets,
  ##   the apt hook, an earlier full engine's agent) write every kind of
  ##   record there for the host's life, and refusing them would lose real
  ##   detections off the host. What keeps a forgery there from doing harm
  ##   is the rest: every harvested record carries ``evidenceSeqSource``,
  ##   inside its signed digest, and is never taken as a floor
  ##   (``floor_record.floorCarrierRefusal``); and none may carry a field of
  ##   the sequence itself.
  ##
  ## And from every source: a record that already carries an
  ## ``evidenceSeq*`` field. None of these writers numbers (the egress check
  ## cannot, the earlier engine did not), so such a field is a forgery --
  ## an ``evidenceSeqLast`` the harvest would sign, or a number it would
  ## leave in place.
  when mutated("harvest-numbers-any-detector"):
    # FALSIFYING BUILD: the harvest numbers whatever it finds.
    return ""
  let f = carriesSeqFields(r)
  if f.len > 0:
    return "it carries " & f & ", which no writer of the " & $source &
      " numbers"
  case source
  of hsEgressCheck:
    if r.detector != $edEgress or r.category notin {ecDetection, ecHeartbeat}:
      return "a " & r.detector & " " & $r.category & " record; the egress " &
        "check writes " & $edEgress & " detections and heartbeats only"
  of hsAptHookWrapper, hsAlpmHookWrapper:
    let hook = if source == hsAptHookWrapper: "apt" else: "ALPM"
    if r.detector != $edAptHook or r.category != ecDetection or
        r.trigger notin HookWrapperKinds:
      return "a " & r.detector & " " & $r.category & " " & r.trigger &
        " record; the " & hook & " hook wrapper's events are " & $edAptHook &
        " detections " & HookWrapperKinds.join(", ")
    if source == hsAlpmHookWrapper and
        r.field("kind") != alpmWrapperKind(r.trigger):
      return "a record of kind '" & r.field("kind") & "'; the ALPM hook " &
        "wrapper's " & r.trigger & " events are of kind " &
        alpmWrapperKind(r.trigger)
  of hsLegacyOutbox:
    var known = false
    for d in AddonDetector:
      if r.detector == $d: known = true
    if not known:
      return "a record of detector " & r.detector & ", none of the add-on's"
  ""

proc harvestKind(r: EvidenceRecord): string =
  ## The kind in a harvested entry's outbox name: its trigger (or detector),
  ## reduced to letters, digits and dashes and bounded, since the writer of
  ## the source chose it.
  for c in (if r.trigger.len > 0: r.trigger else: r.detector):
    if c in {'a'..'z', 'A'..'Z', '0'..'9', '-'}: result.add(c)
    if result.len >= 48: break
  if result.len == 0: result = "harvested"

proc takeNumbered(outbox: string; e: DropEntry; numbering: EvidenceNumbering;
                  source: HarvestSource) =
  ## A root-written entry moved into the outbox by the privileged harvest
  ## (the egress check's drop entries, the earlier outbox's), numbered on
  ## the way (spec §10.4 "The host's evidence sequence"): the egress check
  ## cannot number its own, and an engine from before the sequence did not.
  ##
  ## Only what ``source``'s writer may write is numbered
  ## (``harvestRefusal``); anything else raises ``DropEntryRefused``, and
  ## ``takeDropEntries`` sets it aside unshipped and reports it. A numbered
  ## record carries ``evidenceSeqSource``, and takes a new outbox name,
  ## chosen under the counter's lock like every root writer's
  ## (``writeNumberedEntry``): the outbox ships in name order, and an entry
  ## that kept its older name would ship ahead of lower numbers already
  ## queued, a gap at the sink until they follow. (A move killed after the
  ## hand-over and run again then queues the record twice, under two
  ## numbers: delivered twice, never a false gap.) Bytes that do not decode
  ## are moved as they are, under their own name: the shipping run reports
  ## them (``outbox-entry-unreadable``), and a number would prove nothing.
  ## So is a record that is not numbered here (no counter, a host without
  ## an attestation key, a record ``mustNumber`` exempts).
  var rec: EvidenceRecord
  try: rec = decodeEvidenceRecord(cast[seq[byte]](e.bytes))
  except CatchableError:
    writeOutboxEntry(outbox, e.name, e.bytes)
    return
  let why = harvestRefusal(source, rec)
  if why.len > 0:
    raise newException(DropEntryRefused, "not numbered or shipped: " & why)
  when mutated("harvest-leaves-unnumbered"):
    # FALSIFYING BUILD: the harvest moves the entries as they are.
    writeOutboxEntry(outbox, e.name, e.bytes)
  else:
    if not numbers(numbering) or not mustNumber(rec.detector, rec.trigger):
      writeNumberedEntry(outbox, "", redact(rec), numbering, name = e.name)
      return
    var r = rec
    r.fields.add((EvidenceSeqSourceField, $source))
    writeNumberedEntry(outbox, harvestKind(r), redact(r), numbering)

proc harvestHookWrapperEvents*(site: ShipSite; host: string): int =
  ## The report-only hooks' wrapper ``verify-*`` lines since the last run,
  ## each as a DET-AO-6 record in the outbox: the apt hook's
  ## (``site.aptHookLog``) and the ALPM hook's (``site.alpmHookLog``; spec
  ## §7.8), each read from its own cursor in the harvest's state directory
  ## (``apt_hook.hookEventLogs``). A record from the ALPM hook's log is of
  ## kind ``alpm-hook-<trigger>`` (``alpmWrapperKind``) and is numbered from
  ## ``alpm-hook-wrapper``; the apt hook's are A10's, unchanged.
  let logs = hookEventLogs(site.aptHookLog, site.alpmHookLog)
  if logs.len == 0: return
  let cursorDir = if site.harvestStateDir.len > 0: site.harvestStateDir
                  else: site.stateDir
  createDir(cursorDir)
  for log in logs:
    let source = if log.kind == hkApt: hsAptHookWrapper
                 else: hsAlpmHookWrapper
    for line in hookEventsSince(cursorDir / log.cursorName, log.logPath):
      let parts = line.splitWhitespace()
      if parts.len < 2 or parts[1] notin HookWrapperKinds: continue
      let kind = if log.kind == hkApt: parts[1]
                 else: alpmWrapperKind(parts[1])
      var r = newEvidenceRecord(ecDetection, $edAptHook, parts[1],
        [("kind", kind), ("message", line), ("host", host)],
        nowMs = int64(epochTime() * 1000))
      r.senderPid = int32(getCurrentProcessId())
      # Built here from the wrapper's line, so only the trigger came from it
      # (and is one of ``HookWrapperKinds``); held to the same rule as the
      # other sources all the same, and marked as harvested.
      let why = harvestRefusal(source, r)
      if why.len > 0:
        stderr.write("repro-addon evidence: " & $log.kind & " hook " &
          "wrapper event not numbered or shipped: " & escapeControl(why) &
          "\n")
        continue
      if numbers(site.numbering):
        r.fields.add((EvidenceSeqSourceField, $source))
      writeOutboxRecord(site.outbox, r, kind, site.numbering)
      inc result

const DropLeftName* = "drop-left"
  ## Under ``<shipping state>/harvest``: how many of the egress check's drop
  ## entries the last harvest could not move into the outbox. The shipping
  ## run counts them as queued for its backoff (``shipRunWait``), since it
  ## cannot see the root drop directory itself.

proc dropLeftPath*(stateDir: string): string = stateDir / "harvest" / DropLeftName

proc harvestDropEntries*(dropDir, outbox: string; stateDir = "";
                         otherLeft = 0;
                         numbering = EvidenceNumbering()): DropHarvest =
  ## The egress check's entries in its root drop directory, each moved into
  ## the outbox (§13 decision 188): run as root, by the shipping unit's
  ## privileged first step and by a root caller before its confined run.
  ## ``takeDropEntries`` follows no link, takes regular files only, each
  ## under ``DropEntryMaxBytes``, and moves anything else aside unread. What
  ## was moved aside and what could not be moved is printed, every name
  ## escaped (it is a name the writer chose). With ``stateDir`` (the shipping
  ## unit's state as root sees it), the count left behind is written there
  ## for the shipping run's backoff (``dropLeftPath``). Each entry is
  ## numbered on its way in with ``numbering`` (``takeNumbered``).
  if dropDir.len == 0: return
  result = takeDropEntries(dropDir, DropEntryMaxBytes,
    take = proc (e: DropEntry) =
      takeNumbered(outbox, e, numbering, hsEgressCheck))
  for r in result.asideNames & result.left:
    stderr.write("repro-addon evidence: drop entry " & escapeControl(r) & "\n")
  for r in displacedAsideNotes:
    stderr.write("repro-addon evidence: " & escapeControl(r) & "\n")
  displacedAsideNotes.setLen(0)
  if stateDir.len > 0:
    try:
      # ``otherLeft``: the legacy outbox's entries this harvest could not
      # move, which keep the path unit's DirectoryNotEmpty= true as well.
      writeDelegatedEntry(stateDir / "harvest", DropLeftName,
                          $(result.left.len + otherLeft) & "\n", mode = 0o644)
    except CatchableError as e:
      stderr.write("repro-addon evidence: cannot record the drop entries " &
        "left: " & escapeControl(e.msg) & "\n")

proc dropLeft(stateDir: string): int =
  ## Read without following a link or blocking (``readDelegatedCount``);
  ## anything but a count is 0 here: it only spaces this run's restarts.
  let c = readDelegatedCount(stateDir, "harvest", DropLeftName)
  if c.ok: c.value else: 0

const LegacyLeftName* = "legacy-left"
  ## Under ``<shipping state>/harvest``: how many legacy outbox entries the
  ## privileged harvest handed over but could not yet remove
  ## (``moveLegacyShipState``), the only entries that could leave twice.
  ## Written "1" before a move starts, so a move killed in the middle leaves
  ## it non-zero, and that count once it ends, whatever stopped it. While it
  ## is non-zero a shipping run ships nothing; the next harvest runs the
  ## move again because of it (A11 round 27, M1), so it never stays non-zero
  ## once a move finishes.

proc legacyLeftPath*(stateDir: string): string =
  stateDir / "harvest" / LegacyLeftName

proc legacyLeft*(stateDir: string): int =
  ## The mark (``LegacyLeftName``), read by root on every harvest and by the
  ## shipping run. The harvest directory and the mark are in the shipping
  ## user's state, so that user can put anything there: it is read through
  ## ``readDelegatedCount`` (no link followed, a FIFO never waited on, at
  ## most a few bytes read; A11 round 30, F1). Absent is 0; a count is that
  ## count; anything else counts as 1, so the move runs again and nothing
  ## it handed over ships until the move has rewritten the mark.
  when mutated("legacy-left-read-by-path"):
    # FALSIFYING BUILD: round 29's read, by path, following a link and
    # blocking on a FIFO.
    try: parseInt(readFile(legacyLeftPath(stateDir)).strip())
    except CatchableError: 0
  else:
    let c = readDelegatedCount(stateDir, "harvest", LegacyLeftName)
    if c.absent: 0
    elif c.ok: c.value
    else: 1

type
  LegacyMove* = object
    ## What one ``moveLegacyShipState`` did.
    found*: bool             ## there was legacy state to move, or an
                             ## unfinished move's mark to clear
    skipped*: string         ## why it moved nothing ("" when it ran)
    entries*: DropHarvest    ## the legacy outbox's entries
    asideOutbox*: string     ## the legacy outbox's place held something
                             ## other than a directory, moved aside: what
    stateMoved*: seq[string] ## state files carried over
    stateKept*: seq[string]  ## legacy state files dropped because the
                             ## dynamic user's state has a newer one
    stateLeft*: seq[string]  ## state files that could not be moved, with why

proc hasLegacyShipState*(site: ShipSite): bool =
  ## Whether ``site`` names legacy state and any of it is there: anything
  ## but a directory in the legacy outbox's place, an entry in that
  ## directory, or a ``LegacyShipStateNames`` file. Judged without following
  ## a link. An empty legacy outbox is no legacy state: the harvest never
  ## removes it (A11 round 28, M-b), so it is there on every migrated host.
  if site.legacyOutbox.len > 0:
    var st: Stat
    if lstat(site.legacyOutbox.cstring, st) == 0:
      if not S_ISDIR(st.st_mode): return true
      when mutated("legacy-outbox-removed-when-empty"):
        return true
      if dirHasEntries(site.legacyOutbox): return true
  if site.legacyStateDir.len > 0:
    for n in LegacyShipStateNames:
      var st: Stat
      if lstat((site.legacyStateDir / n).cstring, st) == 0: return true
  false

proc stateOrder(name, bytes: string): BiggestInt =
  ## How new a shipping state file is, by what it records, or -1 when its
  ## bytes say nothing about that: the receipt by the sink's chain head
  ## (``SinkReceipt.headSeq``: the sink only ever extends its chain), the
  ## shipping and heartbeat times by their milliseconds.
  try:
    case name
    of "receipt": BiggestInt(decodeReceipt(bytes).headSeq)
    of "last-ship", "last-heartbeat": parseBiggestInt(bytes.strip())
    else: -1
  except CatchableError:
    -1

proc shipLockPath*(site: ShipSite): string =
  ## Held for a whole shipping run: one run ships at a time.
  site.stateDir / "ship.lock"

proc repairShipLock*(site: ShipSite) =
  ## Run as root by the privileged harvest and by a root caller's ship,
  ## before anything else: a ``shipLockPath`` that is not the shipping
  ## user's own is handed to it (``ensureDelegatedStateFile``). An engine
  ## from A11 round 28 made it root-owned 0644 when it moved a pre-181
  ## host's shipping state, and that host has shipped nothing since; the
  ## move itself never runs again there (its legacy state is gone), so the
  ## repair cannot wait for it. Absent (or its state directory absent):
  ## nothing, the shipping user makes its own. Run as that user: nothing.
  when not (mutated("confined-lock-root-owned") or mutated("ship-lock-repair-skipped")):
    if geteuid() != 0: return
    let name = extractFilename(shipLockPath(site))
    if delegatedStateFileExists(site.stateDir, name):
      ensureDelegatedStateFile(site.stateDir, name)

proc lockShipping*(site: ShipSite; waitMs: int): ReproFileLock =
  ## The shipping lock, taken from outside a shipping run: ``contain``
  ## holds it while it lists the queued containment records, writes its
  ## own and drops those it supersedes, so no shipping run reads an entry
  ## in between (A11 round 32, F1). As root, the lock file is made, or
  ## repaired, as the shipping user's own before and after it is taken, as
  ## ``moveLegacyShipState`` does. Raises ``ELockTimeout`` when a shipping
  ## run holds it past ``waitMs``, ``IOError``/``OSError`` when it cannot
  ## be taken at all.
  let name = extractFilename(shipLockPath(site))
  if geteuid() == 0:
    ensureDelegatedStateFile(site.stateDir, name)
  result = acquireExclusiveLockWithin(shipLockPath(site), waitMs)
  if geteuid() == 0:
    try:
      ensureDelegatedStateFile(site.stateDir, name)
    except CatchableError:
      releaseExclusiveFileLock(result)
      raise

proc moveLegacyShipState*(site: ShipSite;
                          lockWaitMs = ShipLockWaitSec * 1000): LegacyMove =
  ## The shipping state of a host an engine before §13 decision 181
  ## bootstrapped, moved into the dynamic user's state directory (the
  ## operator's decision of 2026-11-26, "Migrate existing hosts"). Run as
  ## root by the privileged harvest, before any shipping run that follows
  ## it, on every harvest: the engine units that keep the bootstrap engine
  ## (the store-verify and secrets units, the apt hook) write their records
  ## into the legacy outbox for the host's life, and the harvest absorbs
  ## them as a steady state (A11 round 27).
  ##
  ## - A legacy outbox place that holds anything but a directory (a link, a
  ##   FIFO, a file: the egress check, uid 0 with the evidence directory
  ##   writable, can plant one) is moved aside unread and reported; it never
  ##   holds shipping up.
  ## - Every regular ``*.evr`` entry of the legacy outbox is handed into the
  ##   outbox under its own name and then removed (``takeDropEntries``: no
  ##   link followed, anything else moved aside unread into
  ##   ``outbox-rejected``). A move killed between the two leaves the entry
  ##   in both places, and the next run hands it over again under the same
  ##   name, replacing the copy: no entry is lost and none is queued twice.
  ## - Each ``LegacyShipStateNames`` file is carried over unless the dynamic
  ##   user's state already has a newer one (``stateOrder``: the receipt by
  ##   the sink's chain head, the times by their value; for the others the
  ##   dynamic user's is kept), and then removed.
  ## - ``legacyLeftPath`` is "1" while the move runs and the count of
  ##   entries handed over but not removed after it, written whatever
  ##   stopped the move; a mark left non-zero by a killed move makes the
  ##   next harvest run the move again, which clears it.
  ##
  ## Serialised by a root lock in the legacy state directory, and by the
  ## earlier engine's own shipping lock there (``ship.lock``), so neither a
  ## second root caller nor a shipping run of that engine (its units kept
  ## as installed when an apply's dynamic engine had no static image to
  ## re-point at, §13 decision 174) takes an entry the move hands over. A
  ## lock not taken in ``lockWaitMs`` skips the move, reported, and leaves
  ## the mark as it was. Nothing to do: returns at once and writes nothing.
  let pending = when mutated("legacy-left-not-rerun"): false
                else: legacyLeft(site.stateDir) > 0
  if not hasLegacyShipState(site) and not pending: return
  result.found = true
  createDir(site.legacyStateDir)
  var lock, shipLock: ReproFileLock
  try:
    lock = acquireExclusiveLockWithin(site.legacyStateDir / "legacy-move.lock",
                                      lockWaitMs)
  except IOError as e:
    result.skipped = "another move holds its lock: " & e.msg
    return
  defer: releaseExclusiveFileLock(lock)
  when not mutated("legacy-move-ignores-ship-lock"):
    try:
      shipLock = acquireExclusiveLockWithin(site.legacyStateDir / "ship.lock",
                                            lockWaitMs)
    except IOError as e:
      result.skipped = "a shipping run of the earlier engine holds " &
        site.legacyStateDir / "ship.lock" & ": " & e.msg
      return
  defer: releaseExclusiveFileLock(shipLock)
  # And this engine's own shipping lock in the dynamic user's state (A11
  # round 28, L3): no confined shipping run overlaps the move. The lock file
  # must stay the dynamic user's: a file root makes is root's, and its mode
  # is clipped by the unit's UMask= (systemd's default 0022), so round 28's
  # "made 0666" left it root-owned 0644 and no shipping run could open it
  # again; every migrated host stopped shipping for good (A11 round 29).
  # ``ensureDelegatedStateFile`` makes it, or repairs one an earlier engine
  # made, as the directory owner's 0600, without following a link; it runs
  # again once the lock is held, in case the name was replaced in between
  # and ``acquireExclusiveLockWithin`` made a new root file.
  var confinedLock: ReproFileLock
  when not mutated("legacy-move-ignores-confined-lock"):
    try:
      when mutated("confined-lock-root-owned"):
        # FALSIFYING BUILD: round 28's lock, made by root under the umask.
        ensureDelegatedState(site.stateDir)
        confinedLock = acquireExclusiveLockWithin(shipLockPath(site), lockWaitMs,
                                                  mode = 0o666)
      else:
        ensureDelegatedStateFile(site.stateDir, extractFilename(shipLockPath(site)))
        confinedLock = acquireExclusiveLockWithin(shipLockPath(site), lockWaitMs)
        ensureDelegatedStateFile(site.stateDir, extractFilename(shipLockPath(site)))
    except ELockTimeout as e:
      result.skipped = "a shipping run holds " & shipLockPath(site) & ": " & e.msg
      return
    except IOError, OSError:
      # The second ``ensureDelegatedStateFile`` can raise with the lock
      # already held: release it here, as the ``defer`` below is not yet
      # registered (A11 round 30, F2).
      releaseExclusiveFileLock(confinedLock)
      result.skipped = "cannot take this engine's shipping lock " &
        shipLockPath(site) & ": " & getCurrentExceptionMsg()
      return
  defer: releaseExclusiveFileLock(confinedLock)
  writeDelegatedEntry(site.stateDir / "harvest", LegacyLeftName, "1\n",
                      mode = 0o644)
  try:
    # The state files first: a receipt carried over before any entry moves
    # is the head the entries' shipping continues from.
    for n in LegacyShipStateNames:
      let src = site.legacyStateDir / n
      var st: Stat
      if lstat(src.cstring, st) != 0: continue
      if not S_ISREG(st.st_mode) or st.st_size > MaxRecordBytes:
        # Root's own directory: only root wrote there. Anything else is not
        # shipping state, and is left for the operator, reported.
        result.stateLeft.add(n & ": not a regular file of at most " &
          $MaxRecordBytes & " bytes; left in " & site.legacyStateDir)
        continue
      try:
        let bytes = readRecordFileNoFollow(src)
        var keepTheirs = delegatedStateFileExists(site.stateDir, n)
        when not mutated("legacy-state-newer-dropped"):
          if keepTheirs:
            # Bytes the dynamic user wrote, read bounded and not through a
            # link, and only compared: never executed or decoded further.
            let theirs = try: readRecordFileNoFollow(site.stateDir / n)
                         except CatchableError: ""
            let mine = stateOrder(n, bytes)
            if mine >= 0 and mine > stateOrder(n, theirs): keepTheirs = false
        if keepTheirs:
          result.stateKept.add(n)
        else:
          writeDelegatedStateFile(site.stateDir, n, bytes)
          result.stateMoved.add(n)
        if crashPointHook != nil: crashPointHook("state-copied:" & n)
        if posix.unlink(src.cstring) != 0 and errno != ENOENT:
          raiseOSError(osLastError(), "remove " & src)
      except OSError, IOError, ValueError:
        result.stateLeft.add(n & ": " & getCurrentExceptionMsg())
    var ost: Stat
    let outboxThere = site.legacyOutbox.len > 0 and
                      lstat(site.legacyOutbox.cstring, ost) == 0
    if outboxThere and not S_ISDIR(ost.st_mode) and
        not mutated("legacy-outbox-not-dir-raises"):
      let failed = moveAsidePath(site.legacyOutbox)
      result.asideOutbox = "the legacy outbox " & site.legacyOutbox &
        " is not a directory; " & (if failed.len == 0:
          "moved aside unread to " & dropAsideDir(site.legacyOutbox)
        else: "could not be moved aside (" & failed & "), removed if it could be")
    elif outboxThere:
      when mutated("legacy-move-skips-outbox"):
        discard
      else:
        try:
          result.entries = takeDropEntries(site.legacyOutbox, MaxRecordBytes,
            take = proc (e: DropEntry) =
              takeNumbered(site.outbox, e, site.numbering, hsLegacyOutbox))
        except OSError as e:
          # The directory could not be opened: nothing was handed over, so
          # nothing can leave twice; reported, and shipping goes on.
          result.entries.left.add(site.legacyOutbox & ": " & e.msg)
      # The emptied legacy outbox stays (A11 round 28, M-b). The engine units
      # that keep the bootstrap engine write into it with mkdir, a staged
      # write and a rename; removing it in that window made the write fail
      # and lost the record's off-host copy.
      when mutated("legacy-outbox-removed-when-empty"):
        if result.entries.left.len == 0:
          discard posix.rmdir(site.legacyOutbox.cstring)
          if crashPointHook != nil: crashPointHook("legacy-rmdir")
  except CrashPointKill:
    raise                 # tests only: a kill writes nothing more
  except CatchableError:
    # Whatever stopped the move, the mark says what may now leave twice.
    writeDelegatedEntry(site.stateDir / "harvest", LegacyLeftName,
                        $result.entries.stuck.len & "\n", mode = 0o644)
    raise
  writeDelegatedEntry(site.stateDir / "harvest", LegacyLeftName,
                      $result.entries.stuck.len & "\n", mode = 0o644)

proc reportLegacyMove(m: LegacyMove) =
  ## The move on stdout (what moved) and stderr (what did not), every name
  ## escaped.
  if not m.found: return
  if m.skipped.len > 0:
    stderr.write("repro-addon evidence: the shipping state from before " &
      "decision 181 was not moved this time: " & escapeControl(m.skipped) & "\n")
    return
  if m.asideOutbox.len > 0:
    stderr.write("repro-addon evidence: " & escapeControl(m.asideOutbox) & "\n")
  if m.entries.moved > 0 or m.stateMoved.len > 0:
    stdout.write("evidence: moved " & $m.entries.moved & " queued record(s)" &
      (if m.stateMoved.len > 0: " and " & m.stateMoved.join(", ") else: "") &
      " from before the shipping unit's own user (§13 decision 181)\n")
  for k in m.stateKept:
    stdout.write("evidence: kept the shipping state's newer " & k &
      "; removed the one from before decision 181\n")
  for r in m.entries.asideNames & m.entries.left & m.stateLeft:
    stderr.write("repro-addon evidence: legacy shipping state: " &
      escapeControl(r) & "\n")
  for r in displacedAsideNotes:
    stderr.write("repro-addon evidence: " & escapeControl(r) & "\n")
  displacedAsideNotes.setLen(0)

const
  StaleOutboxMs* = 60_000'i64
    ## A file in the outbox that is not an entry (a torn ``.tmp`` of a
    ## writer that died, anything else) is removed after this long and
    ## reported: the path unit's ``DirectoryNotEmpty=`` would otherwise start
    ## the shipping unit for it again and again.
  ShipPassesMax* = ShipPassesMaxN
    ## Re-listings of the outbox one run makes, so records that land while
    ## it ships leave with it (A11 drill D1); bounded against a writer that
    ## never stops.

proc clearStaleOutbox(site: ShipSite; host: string): int =
  ## Remove stale non-entries, writing a record for each.
  if not dirExists(site.outbox): return
  let now = getTime()
  for kind, p in walkDir(site.outbox):
    if kind == pcFile and p.endsWith(".evr"): continue
    try:
      if (now - getLastModificationTime(p)).inMilliseconds < StaleOutboxMs:
        continue
      if kind == pcDir: removeDir(p) else: removeFile(p)
      var r = newEvidenceRecord(ecDetection, $edShip, "outbox-entry-unreadable",
        [("path", p), ("reason", "not an outbox entry; removed"),
         ("host", host)], nowMs = int64(epochTime() * 1000))
      r.senderPid = int32(getCurrentProcessId())
      writeOutboxRecord(site.outbox, r, "outbox-stale")
      inc result
    except CatchableError:
      discard

proc runEvidenceShipOnce(site: ShipSite; conf: EvidenceConf; host: string;
                         forceHeartbeat: bool): ShipResult

proc runEvidenceShip*(site: ShipSite; conf: EvidenceConf; host: string;
                      forceHeartbeat = false;
                      onPass: proc () = nil;
                      lockWaitMs = ShipLockWaitSec * 1000): ShipResult =
  ## One shipping run (see the module documentation): the outbox is listed
  ## again after each pass, so a record that lands while the run ships goes
  ## with it. Never raises for an unreachable sink; raises
  ## ``EvidenceConfError`` for a broken credential or configuration.
  ##
  ## Runs are serialised by ``shipLockPath``: the shipping unit (started by
  ## the path unit as records land) and ``contain``/``release`` (which ship
  ## their record at once) would otherwise both read an entry before either
  ## deleted it, and the sink would hold the record twice. A run that cannot
  ## take the lock within ``lockWaitMs`` ships nothing and says so; the
  ## holder lists the outbox again after each pass.
  createDir(site.stateDir)
  var lock: ReproFileLock
  when not mutated("ship-runs-concurrently"):
    try:
      lock = acquireExclusiveLockWithin(shipLockPath(site), lockWaitMs)
    except ELockTimeout as e:
      result.pending = outboxEntries(site.outbox).len
      result.error = "another shipping run holds " & shipLockPath(site) &
        ": " & e.msg
      return
    except IOError as e:
      # Not a holder: the lock file itself cannot be opened or locked (a
      # file root made that this user cannot open, A11 round 29). Said as
      # such, so it is not read as a busy lock; the next privileged harvest
      # repairs a root-owned one (``moveLegacyShipState``).
      result.pending = outboxEntries(site.outbox).len
      result.error = "cannot take the shipping lock " & shipLockPath(site) &
        ": " & e.msg
      return
  defer: releaseExclusiveFileLock(lock)
  # The move of the shipping state from before §13 decision 181 has not
  # finished (``moveLegacyShipState``): an entry it handed over may still be
  # in the legacy outbox too, so nothing ships until the next harvest has
  # finished it (the owner's decision of 2026-11-26).
  when not mutated("legacy-ship-ungated"):
    if legacyLeft(site.stateDir) > 0:
      result.pending = outboxEntries(site.outbox).len
      result.error = "the shipping state from before the shipping unit's " &
        "own user has not been moved yet (" & legacyLeftPath(site.stateDir) &
        "); nothing ships until the privileged harvest has moved it"
      return
  discard clearStaleOutbox(site, host)
  result = runEvidenceShipOnce(site, conf, host, forceHeartbeat)
  when mutated("evidence-path-changed-only"):
    # FALSIFYING BUILD: one listing per run, as before D1.
    if onPass != nil: onPass()
    return
  var passes = 1
  if onPass != nil: onPass()      # a test's writer, between two passes
  while result.error.len == 0 and passes < ShipPassesMax and
      outboxEntries(site.outbox).len > 0:
    let more = runEvidenceShipOnce(site, conf, host, false)
    result.shipped += more.shipped
    result.pending = more.pending
    result.heartbeat = result.heartbeat or more.heartbeat
    result.error = more.error
    inc passes

proc runEvidenceShipOnce(site: ShipSite; conf: EvidenceConf; host: string;
                         forceHeartbeat: bool): ShipResult =
  createDir(site.stateDir)
  result.hookEvents = harvestHookWrapperEvents(site, host)
  let entries = outboxEntries(site.outbox)
  var records: seq[EvidenceRecord]
  var shippable: seq[string]
  for p in entries:
    try:
      records.add(decodeEvidenceRecord(cast[seq[byte]](readFile(p))))
      shippable.add(p)
    except CatchableError as e:
      # A torn or foreign entry: report it in place of its bytes, then drop
      # it so it cannot block the queue.
      var r = newEvidenceRecord(ecDetection, $edShip, "outbox-entry-unreadable",
        [("path", p), ("reason", e.msg), ("host", host)],
        nowMs = int64(epochTime() * 1000))
      records.add(r)
      shippable.add(p)
  when AddonTestSeams:
    # The seam build's stand-in for a compromised shipping unit
    # (``seams.seamShipDropDetector``): the named detector's detections are
    # removed from the queue unshipped, everything else goes out.
    let drop = seamShipDropDetector(site.stateDir)
    if drop.len > 0:
      var keptRecords: seq[EvidenceRecord]
      var keptPaths: seq[string]
      for i, r in records:
        if r.detector == drop and r.category == ecDetection:
          seamKeepDropped(site.stateDir, shippable[i])
          try: removeFile(shippable[i]) except OSError: discard
          stderr.writeLine("repro-addon test seam: dropped " & r.detector &
            " / " & r.trigger & " (" & extractFilename(shippable[i]) & ")")
        else:
          keptRecords.add(r)
          keptPaths.add(shippable[i])
      records = keptRecords
      shippable = keptPaths
  let now = int64(epochTime() * 1000)
  # How long the oldest record waited to leave (its writer's clock against
  # this run's): a path unit that stopped starting this unit shows up here,
  # since records then wait for the timer (A11 audit F2). A delay past
  # ``ShipDelayAlertMs`` always heartbeats, so the sink hears of it.
  # Counted from the later of the record's writing and this host's last
  # successful shipment: records queued while the sink was unreachable, or
  # before it knew the host at all, are not a stall of the path unit; the
  # first shipment ever has none.
  var delayMs = 0'i64
  let lastOk = lastShipMs(site)
  if lastOk > 0:
    for r in records:
      if r.senderTimeMs > 0:
        delayMs = max(delayMs, now - max(r.senderTimeMs, lastOk))
  let beat = forceHeartbeat or delayMs > ShipDelayAlertMs or
             now - lastHeartbeatMs(site) >= int64(conf.heartbeatSec) * 500
  if records.len == 0 and not beat:
    return
  let a = openAppender(site, conf)
  defer: a.close()
  for r in records: a.append(r)
  when mutated("ship-deletes-before-ack"):
    # FALSIFYING BUILD: the queue is emptied as soon as the records are
    # handed to the appender, acknowledged or not.
    for p in shippable:
      try: removeFile(p) except OSError: discard
  if beat:
    a.append(newEvidenceRecord(ecHeartbeat, $edShip, "",
      [("intervalMs", $(conf.heartbeatSec * 1000)), ("bootId", bootId(site)),
       ("pending", $records.len), ("dpkgLastRun", dpkgLastRun(site.dpkgLog)),
       ("shipDelayMs", $delayMs),
       ("host", host)], nowMs = now))
  discard a.drain(ShipDrainTimeoutMs)
  # The sink acknowledges in queue order: the first ``appended`` records are
  # on the sink. Only those entries are deleted.
  let acked = min(a.appended, shippable.len)
  for i in 0 ..< acked:
    try: removeFile(shippable[i]) except OSError: discard
  result.shipped = acked
  result.pending = shippable.len - acked
  result.heartbeat = beat and a.appended == records.len + 1
  if result.heartbeat:
    writeFile(site.stateDir / "last-heartbeat", $now & "\n")
  if a.appended > 0 and a.appended == records.len + (if beat: 1 else: 0):
    writeFile(site.stateDir / "last-ship", $now & "\n")
  if a.appended < records.len + (if beat: 1 else: 0):
    result.error = (if a.lastError.len > 0: a.lastError
                    else: "the sink did not acknowledge every record")

proc runCredentialCheck*(site: ShipSite; conf: EvidenceConf;
                         host: string): CredentialCheck =
  ## G34's test from the host: append one probe record, then attempt each
  ## forbidden operation with the same credential.
  let a = openAppender(site, conf)
  defer: a.close()
  a.append(newEvidenceRecord(ecAudit, $edShip, "credential-probe",
    [("host", host)], nowMs = int64(epochTime() * 1000)))
  discard a.drain(ShipDrainTimeoutMs)
  result.appended = a.appended == 1
  if not result.appended: result.error = a.lastError
  # Stop the appender before the probes: a drain that timed out leaves a
  # flush in flight, which must neither reconnect nor share anything with
  # them (each probe opens a connection of its own).
  a.close()
  for op in ForbiddenOperation:
    let outcome = try: waitFor a.probeForbiddenOperation(op)
                  except CatchableError: poUndelivered
    if outcome == poUndelivered: result.probeErrors.add($op & ": " & a.lastError)
    result.answered.add((op, outcome))

proc credentialCheckOk*(c: CredentialCheck): bool =
  if not c.appended: return false
  ## Only when the sink took the probe record and confirmed the refusal of
  ## every forbidden operation: an operation it never received tells
  ## nothing about the credential, and fails the self-test.
  if c.answered.len != ForbiddenOperation.high.ord + 1: return false
  for (_, outcome) in c.answered:
    if outcome != poRefused: return false
  true

proc readHost(): string =
  try: readFile("/proc/sys/kernel/hostname").strip()
  except IOError, OSError: "localhost"

proc outboxBusy(outbox: string): bool =
  ## Anything in the outbox (the path unit's ``DirectoryNotEmpty=`` sees it).
  if not dirExists(outbox): return false
  for kind, p in walkDir(outbox): return true
  false

proc shipBackoffSec*(failures, heartbeatSec: int): int =
  ## The wait before a run that left the outbox non-empty exits: doubling
  ## with each consecutive such run from 5 s, at most the heartbeat
  ## interval (and ``ShipBackoffMaxSec``, below the unit's start timeout). Bounds how often the path unit restarts the unit
  ## whatever kept the outbox non-empty (A11 review finding 11).
  let cap = when mutated("ship-backoff-reaches-timeout"):
              min(300, max(5, heartbeatSec))
            else: min(ShipBackoffMaxSec, max(5, heartbeatSec))
  var w = 5
  for i in 0 ..< min(failures, 10): w = min(cap, w * 2)
  min(cap, w)

proc shipRunWait*(site: ShipSite; heartbeatSec: int): int =
  ## The seconds a run waits before it exits: ``shipBackoffSec`` of the runs
  ## in a row that left the outbox non-empty (counted in the unit's state,
  ## ``ship-failures``), 0 once it is empty (the count is cleared). Every
  ## run ends with it, whatever kept the outbox non-empty -- a sink that is
  ## down, a credential that is broken, an entry that will not go -- so the
  ## path unit's ``DirectoryNotEmpty=`` restarts it at a bounded pace (A11
  ## review finding 11).
  let failuresPath = site.stateDir / "ship-failures"
  var failures = 0
  try: failures = parseInt(readFile(failuresPath).strip())
  except CatchableError: discard
  when mutated("ship-no-backoff"):
    return 0
  # Drop entries the privileged harvest could not move count as queued
  # too (A11 round 26): the path unit's DirectoryNotEmpty= on the drop
  # directory would otherwise restart the unit at once, for ever.
  let dropBusy = when mutated("ship-backoff-ignores-drop"): false
                 else: dropLeft(site.stateDir) > 0
  let legacyBusy = legacyLeft(site.stateDir) > 0
  if outboxBusy(site.outbox) or dropBusy or legacyBusy:
    inc failures
    try:
      createDir(site.stateDir)
      writeFile(failuresPath, $failures & "\n")
    except CatchableError: discard
    shipBackoffSec(failures - 1, heartbeatSec)
  else:
    if failures > 0:
      try: removeFile(failuresPath) except CatchableError: discard
    0

# ---------------------------------------------------------------------------
# The confined runs (§13 decision 181). Every decoder of the sink's bytes --
# the shipping run, the credential self-test -- runs as the shipping unit's
# dynamic user, in its sandbox. A root caller (``contain``, ``release``,
# uninstall, an operator's ``evidence-credential-check``) starts a
# transient unit with exactly the shipping unit's confinement
# (``evidenceShipConfinement``), waits for it, and then takes from the
# outbox only what names it holds: never an entry's bytes.
# ---------------------------------------------------------------------------

const SystemdRunCandidates* = ["/usr/bin/systemd-run", "/bin/systemd-run"]
const ConfinedExeCopyDir* = "/var/lib/repro-addon-evidence-run"
  ## Where a confined run's copy of a binary outside the store lives:
  ## root's, 0755, each run in a directory of its own
  ## (``<dir>/run-<pid>-<random>/repro``), made just before the run and
  ## removed just after it, so two runs at once never share or remove each
  ## other's copy. Not in /run (mounted ``noexec``) and not in the dynamic
  ## user's state directory (systemd refuses to execute from it: measured
  ## on debian-13, "Permission denied" at EXEC). In practice only an
  ## uninstall re-run whose store is already gone needs it. Uninstall
  ## removes the directory with the shipping unit's state.

proc escapeControl*(s: string): string =
  ## ``s`` with every byte that is not printable ASCII, a newline or a tab
  ## written as ``\xNN`` (and ``\`` as ``\\``): text a confined run
  ## printed after decoding the sink's bytes, before root prints it, so a
  ## hostile sink cannot reach the operator's terminal with escape
  ## sequences.
  const hexd = "0123456789abcdef"
  when mutated("confined-output-unescaped"):
    return s
  for c in s:
    let b = ord(c)
    if c == '\\': result.add("\\\\")
    elif c in {'\n', '\t'} or (b >= 0x20 and b < 0x7f): result.add(c)
    else:
      result.add("\\x")
      result.add(hexd[b shr 4])
      result.add(hexd[b and 15])

proc sinkAddressOf*(endpoint: string): string =
  ## The address part of ``address:port`` (IPv6 without its brackets).
  let colon = endpoint.rfind(':')
  result = if colon > 0: endpoint[0 ..< colon] else: endpoint
  if result.startsWith("[") and result.endsWith("]"):
    result = result[1 .. ^2]

proc confinedReproExe*(unitFile = unitPath(EvidenceShipUnit);
                       bootstrapRecord = "/var/lib/repro/system/addon/" &
                         "bootstrap-evidence.json";
                       self = getAppFilename()): string =
  ## The add-on's own binary, which a confined run executes as the dynamic
  ## user: this process's when it is in the store; otherwise the one the
  ## installed shipping unit names, or, once uninstall removed the units,
  ## the one bootstrap recorded (an operator may run ``repro`` from a path
  ## the sandbox hides, ``/root`` say); otherwise this process's.
  if self.startsWith(StoreRoot & "/") and fileExists(self): return self
  try:
    for l in readFile(unitFile).splitLines():
      if l.startsWith("ExecStart="):
        let exe = l["ExecStart=".len .. ^1].splitWhitespace()[0]
        if exe.startsWith(StoreRoot & "/") and fileExists(exe): return exe
  except CatchableError: discard
  try:
    let exe = parseJson(readFile(bootstrapRecord)){"reproExe"}.getStr()
    if exe.startsWith(StoreRoot & "/") and fileExists(exe): return exe
  except CatchableError: discard
  self

proc confinedRunArgv*(conf: EvidenceConf; command: openArray[string];
                      reproExe = confinedReproExe(); systemdRun = "";
                      exeCopy = ConfinedExeCopyDir / "run" / "repro"): seq[string] =
  ## ``systemd-run`` for one confined run of ``repro system addon
  ## <command>``: waits for it, passes its output through, and gives it
  ## every line of the shipping unit's confinement.
  let tool = if systemdRun.len > 0: systemdRun
             else: resolveHostTool(SystemdRunCandidates)
  if tool.len == 0:
    raise newException(EvidenceConfError, "systemd-run not found at " &
      SystemdRunCandidates.join(" or ") & "; the sink is reached only from " &
      "the shipping unit's confinement")
  result = @[tool, "--wait", "--pipe", "--quiet", "--collect",
             "--service-type=oneshot",
             "--description=Reprobuild add-on: confined evidence run",
             "-p", "TimeoutStartSec=" & $EvidenceShipTimeoutStartSec]
  let inputs = EvidenceUnitsInputs(sinkAddress: sinkAddressOf(conf.sinkEndpoint))
  for line in evidenceShipConfinement(inputs):
    result.add("-p")
    result.add(line)
  # A binary outside the store may sit where the sandbox hides it (an
  # operator's /root, the test bed's /root/addon): the run executes root's
  # copy of that one file, ``exeCopy``, under ``ConfinedExeCopyDir``
  # (``runConfined`` makes it; systemd-run looks the command up on the
  # host, so it must exist there too).
  result.add("--")
  result.add(if reproExe.startsWith(StoreRoot & "/"): reproExe
             else: exeCopy)
  result.add("system")
  result.add("addon")
  for c in command: result.add(c)

var confinedRunner*: proc (argv: seq[string]): HostToolResult {.nimcall.} = nil
  ## A test seam, nil in production: what runs a confined run's
  ## ``systemd-run`` argv instead of the host (a unit test has no PID 1 to
  ## start a transient unit).

proc confinedCopyPath*(pid = getCurrentProcessId(); nonce = ""): string =
  ## This run's own copy (``ConfinedExeCopyDir``): a directory per run.
  var n = nonce
  if n.len == 0:
    for b in urandom(6): n.add(toHex(int(b), 2).toLowerAscii())
  when mutated("confined-copy-shared"):
    # FALSIFYING BUILD: every run shares one copy, and the first to finish
    # removes it from under the others.
    discard n
    return ConfinedExeCopyDir / "repro"
  ConfinedExeCopyDir / ("run-" & $pid & "-" & n) / "repro"

proc runConfined*(conf: EvidenceConf; command: openArray[string]):
    HostToolResult =
  ## One confined run (``confinedRunArgv``), its output captured with every
  ## control byte escaped (``escapeControl``): it was printed by the
  ## process that decoded the sink's bytes.
  if confinedRunner != nil:
    result = confinedRunner(confinedRunArgv(conf, command,
                                            systemdRun = "/usr/bin/systemd-run"))
    result.output = escapeControl(result.output)
    return
  let exe = confinedReproExe()
  let copied = not exe.startsWith(StoreRoot & "/")
  let copy = confinedCopyPath()
  if copied:
    createDir(ConfinedExeCopyDir)
    discard posix.chmod(ConfinedExeCopyDir.cstring, Mode(0o755))
    createDir(parentDir(copy))
    discard posix.chmod(parentDir(copy).cstring, Mode(0o755))
    writeFileAtomic(copy, readFile(exe), 0o755)
  try:
    result = runHostTool(confinedRunArgv(conf, command, reproExe = exe,
                                         exeCopy = copy),
                         timeoutSec = EvidenceShipTimeoutStartSec + 60)
    result.output = escapeControl(result.output)
  finally:
    if copied:
      # Only this run's own directory; the shared parent goes only when no
      # other run has one in it (an rmdir of a non-empty one fails).
      try: removeDir(parentDir(copy))
      except OSError: discard
      when not mutated("confined-copy-shared"):
        discard posix.rmdir(ConfinedExeCopyDir.cstring)

proc shipFor*(site: ShipSite; conf: EvidenceConf; host: string;
              forceHeartbeat = false): ShipResult =
  ## A shipping run for ``site``: in process for a test's site; for the
  ## host's (``site.confined``) the hook log harvest here, as root, and
  ## the shipping itself in a confined run. ``pending`` is then the count
  ## of entry names left in the outbox, and ``error`` says why any are.
  if not site.confined or mutated("ship-decoded-as-root"):
    var s = site
    s.confined = false
    return runEvidenceShip(s, conf, host, forceHeartbeat)
  try:
    repairShipLock(site)
  except CatchableError as e:
    stderr.write("repro-addon evidence: the shipping lock " &
      escapeControl(shipLockPath(site)) & ": " & escapeControl(e.msg) & "\n")
  result.hookEvents = harvestHookWrapperEvents(site, host)
  var legacyNotMoved = 0
  try:
    let m = moveLegacyShipState(site)
    reportLegacyMove(m)
    legacyNotMoved = m.entries.left.len
  except CatchableError as e:
    # The move records what may leave twice in ``legacyLeftPath``, so the
    # confined run below ships nothing only while that is so.
    stderr.write("repro-addon evidence: the shipping state from before " &
      "the shipping unit's own user: " & escapeControl(e.msg) & "\n")
  var dropLeftOver = 0
  try:
    dropLeftOver = harvestDropEntries(site.dropDir, site.outbox,
                                      site.stateDir, legacyNotMoved,
                                      site.numbering).left.len
  except CatchableError as e:
    # A drop directory that cannot be opened (a link or a file in its
    # place) ships nothing from it, and says so; the outbox still ships.
    stderr.write("repro-addon evidence: the egress check's drop directory " &
      escapeControl(site.dropDir) & ": " & escapeControl(e.msg) & "\n")
  var cmd = @["evidence-ship", "--no-backoff"]
  if forceHeartbeat: cmd.add("--heartbeat")
  let r = runConfined(conf, cmd)
  result.pending = outboxEntries(site.outbox).len
  # Drop entries still not moved are queued records too (uninstall's gate).
  when not mutated("uninstall-ignores-drop"):
    result.pending += dropEntryNames(site.dropDir).len
  # So are the legacy outbox's entries not yet moved.
  if site.legacyOutbox.len > 0:
    result.pending += dropEntryNames(site.legacyOutbox).len
  if r.exitCode != 0:
    result.error = "the confined shipping run (" & confinedReproExe() &
      ") exited " & $r.exitCode & ": " & r.output.strip()
  elif result.pending > 0:
    result.error = $result.pending & " record(s) still queued: " &
      r.output.strip()

proc inConfinedRun(): bool =
  ## Whether this process is the shipping unit or one of its transient
  ## runs (``EvidenceShipConfinedEnv``).
  getEnv(EvidenceShipConfinedEnv) == "1"

proc runHarvest*(site: ShipSite; host: string): int

proc runEvidenceHarvestCommand*(): int =
  ## ``repro system addon evidence-harvest``: the shipping unit's
  ## privileged ``ExecStartPre=+`` step. Turns the apt and ALPM hook
  ## wrappers' events in root's logs into outbox entries, and moves the
  ## egress check's entries from its root drop directory into the outbox
  ## (§13 decision 188); reads nothing from the network.
  runHarvest(defaultShipSite(), readHost())

proc runHarvest*(site: ShipSite; host: string): int =
  ## ``evidence-harvest`` for ``site``. Each half's failure is reported and
  ## does not fail the step (A11 round 26): an ``ExecStartPre=+`` that
  ## failed would stop the shipping run, and with it every record already
  ## in the outbox.
  var failed = false
  var legacyNotMoved = 0
  try:
    repairShipLock(site)
  except CatchableError as e:
    failed = true
    stderr.write("repro system addon evidence-harvest: the shipping lock " &
      escapeControl(shipLockPath(site)) & ": " & escapeControl(e.msg) & "\n")
  try:
    # The shipping state from before §13 decision 181 (the owner's
    # decision of 2026-11-26), before anything else lands in the outbox.
    let m = moveLegacyShipState(site)
    reportLegacyMove(m)
    legacyNotMoved = m.entries.left.len
  except CatchableError as e:
    failed = true
    stderr.write("repro system addon evidence-harvest: the shipping state " &
      "from before the shipping unit's own user: " & escapeControl(e.msg) &
      "\n")
  try:
    let n = harvestHookWrapperEvents(site, host)
    if n > 0: stdout.write("evidence: " & $n & " hook wrapper event(s)\n")
  except CatchableError as e:
    failed = true
    stderr.write("repro system addon evidence-harvest: the apt and ALPM " &
      "hooks' events: " & escapeControl(e.msg) & "\n")
  try:
    # The egress check's entries (§13 decision 188).
    let h = harvestDropEntries(site.dropDir, site.outbox, site.stateDir,
                               legacyNotMoved, site.numbering)
    if h.moved > 0: stdout.write("evidence: " & $h.moved & " egress check entr" &
                                 (if h.moved == 1: "y" else: "ies") & "\n")
  except CatchableError as e:
    failed = true
    stderr.write("repro system addon evidence-harvest: the egress check's " &
      "drop directory " & escapeControl(site.dropDir) & ": " &
      escapeControl(e.msg) & "\n")
  when mutated("harvest-failure-fails-step"):
    return (if failed: 2 else: 0)     # FALSIFYING BUILD: the step fails
  else:
    discard failed
    0

proc runEvidenceShipCommand*(heartbeat, noBackoff: bool): int =
  ## ``repro system addon evidence-ship [--heartbeat]`` (the shipping unit);
  ## ``noBackoff`` (``--no-backoff``, which the confined run of a root
  ## caller's ship is given) skips the unit's wait.
  let force = heartbeat
  if not inConfinedRun() and not mutated("ship-decoded-as-root"):
    # An operator's (or any root) invocation: ship in a confined run.
    try:
      let site = defaultShipSite()
      let conf = loadEvidenceConf(site.confPath)
      let r = shipFor(site, conf, readHost(), force)
      stdout.write("evidence: queued " & $r.pending & "\n")
      if r.error.len > 0: stderr.write("repro-addon evidence: " & r.error & "\n")
      return 0
    except CatchableError as e:
      stderr.write("repro system addon evidence-ship: " & e.msg & "\n")
      return 2
  let site = unitShipSite()
  var heartbeat = DefaultEvidenceHeartbeatSec
  var broken = ""
  result = 0
  try:
    let conf = loadEvidenceConf(site.confPath)
    heartbeat = conf.heartbeatSec
    let r = runEvidenceShip(site, conf, readHost(), force)
    stdout.write("evidence: shipped " & $r.shipped & ", queued " & $r.pending &
      (if r.heartbeat: ", heartbeat sent" else: "") &
      (if r.hookEvents > 0: ", " & $r.hookEvents & " hook wrapper event(s)" else: "") &
      "\n")
    if r.error.len > 0:
      stderr.write("repro-addon evidence: the sink at " & conf.sinkEndpoint &
        " did not take every record (they stay queued): " & r.error & "\n")
  except CatchableError as e:
    broken = e.msg
    stderr.write("repro system addon evidence-ship: " & e.msg & "\n")
    result = 2
  if broken.len > 0:
    # A credential or configuration that cannot be used: a local detection
    # record (the sink will see the heartbeat stop), once per distinct
    # error, not once per restart.
    let lastPath = site.stateDir / "ship-broken"
    let last = try: readFile(lastPath).strip() except CatchableError: ""
    if last != broken:
      try:
        createDir(site.stateDir)
        writeFile(lastPath, broken & "\n")
        discard recordEvidence(EvidenceEvent(detector: edShip,
          category: ecDetection, trigger: "evidence-ship-broken",
          kind: "evidence-ship-broken", fields: @[("message", broken)]),
          defaultSite())
      except CatchableError: discard
  if not noBackoff:
    sleep(1000 * shipRunWait(site, heartbeat))

proc runCredentialCheckCommand*(): int =
  ## ``repro system addon evidence-credential-check``.
  if not inConfinedRun() and not mutated("ship-decoded-as-root"):
    # The sink's answers are decoded in the shipping unit's confinement,
    # never by the calling root process (§13 decision 181).
    try:
      let conf = loadEvidenceConf(defaultShipSite().confPath)
      let r = runConfined(conf, ["evidence-credential-check"])
      stdout.write(r.output)
      return (if r.exitCode in [0, 1, 2]: r.exitCode else: 2)
    except CatchableError as e:
      stderr.write("repro system addon evidence-credential-check: " & e.msg & "\n")
      return 2
  let site = unitShipSite()
  try:
    let conf = loadEvidenceConf(site.confPath)
    let c = runCredentialCheck(site, conf, readHost())
    stdout.write("append: " & (if c.appended: "acknowledged" else:
      "NOT acknowledged (" & c.error & ")") & "\n")
    for (op, outcome) in c.answered:
      stdout.write($op & ": " & (case outcome
        of poAnswered: "ANSWERED (the credential can " & $op & " the sink)"
        of poRefused: "refused, and the sink recorded the refusal"
        of poUndelivered: "NOT DELIVERED (the sink never said it refused " &
          "it; nothing is known of the credential's scope)") & "\n")
    for e in c.probeErrors: stdout.write("  " & e & "\n")
    if credentialCheckOk(c): 0 else: 1
  except CatchableError as e:
    stderr.write("repro system addon evidence-credential-check: " & e.msg & "\n")
    2
