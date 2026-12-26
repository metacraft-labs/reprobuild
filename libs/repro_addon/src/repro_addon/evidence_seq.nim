## The host's evidence sequence (spec §10.4 "The host's evidence sequence";
## threat model T64, G57, DET-AO-11).
##
## WHY. The shipping unit (``repro-addon-evidence.service``) decodes the
## sink's bytes and is assumed compromisable (threat model §2, T63, C104).
## Confined as it is, it still owns the outbox and the sink write
## credential: it can drop a chosen record -- a store-integrity detection --
## and keep heartbeating, and nothing would notice. So every ROOT writer of
## a record numbers it before the shipping unit can read it: the next
## number of a per-host counter only root can write (``EvidenceSeqDirPath``),
## signed together with the record's digest under the host's attestation
## key, which the shipping unit cannot read. The sink's ``addon-check``
## (``evidence_check``) then sees a skipped number, a number used by two
## different records, and a number no record carries although a later one
## does, and raises DET-AO-11. The shipping unit can delay every record;
## it cannot drop a chosen one unseen, nor renumber or forge one to fill
## the gap it made.
##
## THE RECORD. A numbered record carries, inside the sink's own record
## form (``repro_peer_cache/evidence_record``), the fields
##
## * ``evidenceSeq``: the number, decimal, from 1;
## * ``evidenceSeqLast`` (deploy-agent tick heartbeats only): the last
##   number the host assigned, which for the tick is its own, taken under
##   the same lock;
## * ``evidenceSeqSignature``: hex, the attestation key's signature
##   (``attestation.signText``) over the statement
##
##       repro-addon-evidence-seq v1
##       host <the sink credential's host id, 64 hex>
##       seq <n>
##       digest sha256:<hex>
##
##   where the digest is ``recordDigest``: the SHA-256 of the record's own
##   encoding with its fields in a canonical order (sorted by name, then
##   value) and without the signature field. Everything else is covered:
##   the category, detector and trigger, the sender's time and pid, every
##   other field (``evidenceSeq`` and ``evidenceSeqLast`` included) and the
##   payload with its digest and size. The sink stamps nothing INSIDE a
##   record -- the sender's host id, the sink's own sequence and the
##   receipt time live in the store entry around it -- and re-applies
##   ``redact``, which is idempotent; ``numberRecord`` refuses a record
##   that redaction would change, so the bytes the sink keeps are the bytes
##   that were signed.
##
##   The host line is the sink credential's host id because it is the one
##   name of the host the sink check can bind: the sink stamps it on every
##   entry from the verified TLS credential. A record's own ``host`` field
##   (the host name) is whatever the writer says; it is in the digest, but
##   nothing off-host could compare it with anything.
##
## THE COUNTER. ``<dir>/last`` holds the last number assigned (absent: none
## yet, so the first is 1). Every writer takes ``<dir>/lock`` (``flock``,
## opened ``O_NOFOLLOW|O_CLOEXEC`` by ``acquireExclusiveLockWithin``) and
## holds it from reading the counter until its outbox entry is renamed in,
## so numbers enter the outbox in order and two writers never share one.
## The directory is opened through ``record_dir``'s checked open (a
## directory root owns that no group or other can write, never through a
## link), the counter read without following a link and refused unless it
## is a regular file root owns, and written durably (a temporary in the
## same directory, fsync, ``renameat``, directory fsync). A counter that is
## empty or not a number FAILS CLOSED: no number is assigned, and the
## sequence never silently restarts at 1. The record is not lost for it:
## ``writeNumbered`` ships it unnumbered with ``evidenceSeqError`` saying
## why, the sink raises DET-AO-11 ``evidence-seq-unnumbered`` for it, and
## the writer reports the error on stderr (the journal). Raising out of
## the record writer instead would have kept the record from the sink as
## well, and stopped the writer's later records of the same run (a store
## verification's detections, then its heartbeat).
##
## A number is consumed once the counter is written. The entry is written
## after that, so a crash between the two leaves a gap, which DET-AO-11
## reports: that record never left the host, and the alert is true. A
## write that fails before its entry landed gives its number back
## (``numberAndWrite``), so a transient failure of the outbox, which the
## harvest retries, does not read as a dropped record. A counter rewound by
## a disk restore hands out numbers again, which the sink reports as
## reused (spec §10.4).
##
## WHO NUMBERS. Every root writer: ``evidence.recordEvidence`` (apply,
## re-assert, store verification, apt hook, the deploy agent's ticks --
## the add-on's units and the full engine's -- rollback, containment,
## enrolment, bootstrap's first record) and the shipping unit's privileged
## first step (``evidence_ship``: the apt hook wrapper's events, the egress
## check's drop entries and the outbox from before §13 decision 181). Not
## numbered: the shipping unit's records about itself (``mustNumber``),
## the egress check's own writes (it cannot read the attestation key; the
## harvest numbers them -- only what each source's writer may write,
## ``evidence_ship.harvestRefusal``, each marked ``evidenceSeqSource`` and
## never taken as a floor), and the key hand-over, which goes straight to
## the sink (``evidence_enrol.shipHandover``) and carries a signed
## statement of its own. A host without an attestation key (bootstrapped
## without a sink) ships nothing and numbers nothing.

import std/[algorithm, os, strutils, times]

import repro_core/file_lock
import repro_peer_cache/evidence_record
import repro_peer_cache/pki
import repro_peer_cache/types

import ./attestation
import ./fingerprint
import ./mutations
import ./record_dir

type
  EvidenceSeqError* = object of CatchableError
    ## No number could be assigned (a counter that fails closed, a lock
    ## that is not given up, a key that cannot sign). Raised before the
    ## record's entry is written.

  EvidenceNumbering* = object
    ## What a root writer needs to number a record. ``dir`` "" assigns no
    ## numbers: the shipping unit's own view, the egress check (whose
    ## entries the harvest numbers), and a test that does not exercise the
    ## sequence.
    dir*: string              ## the counter's directory (``EvidenceSeqDirPath``)
    attestationKey*: string   ## signs the number (``AttestationKeyPath``)
    credentialCert*: string   ## the sink credential, whose host id the
    credentialKey*: string    ## statement names

const
  EvidenceSeqScope* = "repro-addon-evidence-seq v1"
    ## The statement's first line: what the signature is over.
  EvidenceSeqField* = "evidenceSeq"
  EvidenceSeqLastField* = "evidenceSeqLast"
  EvidenceSeqSignatureField* = "evidenceSeqSignature"
  EvidenceSeqErrorField* = "evidenceSeqError"
    ## Why a record that should carry a number does not (``writeNumbered``).
  EvidenceSeqSourceField* = "evidenceSeqSource"
    ## On a record the privileged harvest numbered (``evidence_ship``), the
    ## source it took the record from (``egress-check``, ``apt-hook-wrapper``,
    ## ``alpm-hook-wrapper``, ``legacy-outbox``), inside the signed digest.
    ## Absent on a record a root writer numbered itself. The number of a
    ## harvested record says only that root saw it in that source, whose
    ## writer is less trusted than a root writer (the egress check holds no
    ## attestation key by design), so such a record never carries the
    ## sequence floor (``floor_record.floorCarrierRefusal``).
  EvidenceSeqCounterName* = "last"
  EvidenceSeqLockName* = "lock"
  EvidenceSeqLockWaitMs* = 30_000
    ## How long a writer waits for another to finish numbering. A holder
    ## keeps it for one signature and two small durable writes; a lock
    ## still held after this is a hung writer, and the record ships
    ## unnumbered (reported) rather than never.
  ShipDetector* = "addon-evidence-ship"
    ## The shipping unit's records about itself: never numbered (spec
    ## §10.4: "Records the shipping unit writes about itself carry no host
    ## sequence"). It cannot reach the counter, and a number it assigned
    ## would prove nothing.

proc mustNumber*(detector, trigger: string): bool =
  ## Whether a record of ``detector`` / ``trigger`` from a host that numbers
  ## its records must carry a number: every record but the shipping unit's
  ## own and the key hand-over (``rekey-handover``), which goes straight to
  ## the sink with a signed statement of its own, so a hand-over the sink
  ## refused would otherwise leave a number never delivered.
  detector != ShipDetector and
    not (detector == "addon-evidence-keys" and trigger == "rekey-handover")

proc harvested*(r: EvidenceRecord): bool =
  ## Whether ``r`` was numbered by the privileged harvest rather than by the
  ## root writer that made it (``EvidenceSeqSourceField`` present, whatever
  ## its value).
  for (k, _) in r.fields:
    if k == EvidenceSeqSourceField: return true
  false

proc carriesSeqFields*(r: EvidenceRecord): string =
  ## The first evidence-sequence field ``r`` carries (``evidenceSeq``,
  ## ``evidenceSeqLast``, ``evidenceSeqSignature``, ``evidenceSeqError``,
  ## ``evidenceSeqSource``, or any other of that prefix), "" when none.
  for (k, _) in r.fields:
    if k.startsWith(EvidenceSeqField): return k
  ""

proc numbers*(nb: EvidenceNumbering): bool =
  ## Whether a writer with ``nb`` assigns numbers: a counter directory, and
  ## an attestation key to sign them with (a host bootstrapped without a
  ## sink has none, and ships nothing).
  nb.dir.len > 0 and fileExists(nb.attestationKey)

proc credentialHostIdOf*(cert: string): string =
  ## The sink credential's host id -- the id the sink stamps on every entry
  ## it receives from this host -- or "" when the host has no credential or
  ## its certificate does not read as a host CA. Derived from the
  ## certificate's public key alone (``identity.loadOrCreateHostIdentity``
  ## derives it the same way), so numbering a record never loads the
  ## credential's private key, and never creates an identity: a writer that
  ## raced bootstrap's creation of the credential could otherwise mint a
  ## second one the sink does not know.
  if cert.len == 0: return ""
  try:
    let der = certPemToDer(readFile(cert))
    if not findIsCa(der): return ""
    $derivePeerIdFromPublicKey(certPublicKey(der))
  except CatchableError: ""

proc recordDigest*(r: EvidenceRecord): string =
  ## ``sha256:<hex>`` of ``r`` as shipped, with its fields in a canonical
  ## order and without ``evidenceSeqSignature``: the one digest both the
  ## writer (``numberRecord``) and the sink's check (``verifyEvidenceSeq``)
  ## compute. Over the record's own encoding (``encodeEvidenceRecord``), so
  ## it covers every byte of it.
  var c = r
  c.fields = @[]
  for f in r.fields:
    if f[0] != EvidenceSeqSignatureField: c.fields.add(f)
  c.fields.sort(proc (a, b: (string, string)): int =
    result = cmp(a[0], b[0])
    if result == 0: result = cmp(a[1], b[1]))
  "sha256:" & sha256Hex(cast[string](encodeEvidenceRecord(c)))

proc seqStatement*(host: string; n: uint64; digest: string): string =
  ## The text the attestation key signs for record number ``n``.
  EvidenceSeqScope & "\nhost " & host & "\nseq " & $n & "\ndigest " &
    digest & "\n"

proc seqOf*(r: EvidenceRecord): tuple[present, valid: bool; n: uint64] =
  ## The record's number: ``present`` when it carries the field, ``valid``
  ## when that is a positive decimal.
  let s = r.field(EvidenceSeqField)
  if s.len == 0: return
  result.present = true
  if s.len > 20 or not s.allCharsInSet(Digits): return
  try:
    result.n = parseBiggestUInt(s).uint64
    result.valid = result.n > 0'u64
  except ValueError: discard

proc seqLastOf*(r: EvidenceRecord): uint64 =
  ## A tick's ``evidenceSeqLast``, or its own number when it has none.
  let s = r.field(EvidenceSeqLastField)
  if s.len > 0 and s.len <= 20 and s.allCharsInSet(Digits):
    try: return parseBiggestUInt(s).uint64
    except ValueError: discard
  seqOf(r).n

proc verifyEvidenceSeq*(r: EvidenceRecord; hostIds, keys: openArray[string]):
    tuple[ok: bool; n: uint64; why: string] =
  ## Whether ``r``'s number is signed, over ``r``'s own digest, by one of
  ## ``keys`` (the host's enrolled attestation keys) for one of ``hostIds``
  ## (the sink-stamped ids of the host: its own, and those it took over
  ## from by a key hand-over). The key and id the record could name are not
  ## trusted: only the enrolled ones are tried.
  let s = seqOf(r)
  result.n = s.n
  if not s.valid:
    return (false, s.n, "evidenceSeq is not a positive number: " &
      r.field(EvidenceSeqField))
  when mutated("evidence-seq-forgery-accepted"):
    # FALSIFYING BUILD: the check takes any number at its word.
    return (true, s.n, "")
  let sig = r.field(EvidenceSeqSignatureField)
  if sig.len == 0:
    return (false, s.n, "the number carries no signature")
  if keys.len == 0:
    return (false, s.n, "no attestation key is enrolled for the host")
  let digest = recordDigest(r)
  for host in hostIds:
    let text = seqStatement(host, s.n, digest)
    for k in keys:
      if k.len > 0 and verifyText(text, sig, k).ok: return (true, s.n, "")
  (false, s.n, "the signature of number " & $s.n & " does not verify under " &
    "the host's enrolled attestation key over this record")

# ---------------------------------------------------------------------------
# The counter (root's, under ``EvidenceSeqDirPath``).
# ---------------------------------------------------------------------------

proc counterPath*(nb: EvidenceNumbering): string =
  nb.dir / EvidenceSeqCounterName

proc readCounter*(nb: EvidenceNumbering): uint64 =
  ## The last number assigned; 0 when none was (no counter file yet).
  ## Raises ``EvidenceSeqError`` for a counter that is a link, not a
  ## regular file, not root's, empty or not a number: it never restarts the
  ## sequence (a rewound counter would hand out numbers the sink already
  ## holds, and an empty one is what a crash or a tamper leaves).
  let p = counterPath(nb)
  if not existsInCheckedDir(p): return 0
  var text = ""
  try: text = readInCheckedDir(p, ownedOnly = true)
  except CatchableError as e:
    raise newException(EvidenceSeqError, "the evidence counter " & p &
      " cannot be read: " & e.msg)
  let s = text.strip()
  if s.len == 0 or s.len > 20 or not s.allCharsInSet(Digits):
    when mutated("evidence-counter-restarts"):
      # FALSIFYING BUILD: a counter it cannot read restarts the sequence.
      return 0
    else:
      raise newException(EvidenceSeqError, "the evidence counter " & p &
        " is " & (if s.len == 0: "empty" else: "not a number") &
        "; refusing to restart the host's evidence sequence")
  try: parseBiggestUInt(s).uint64
  except ValueError:
    raise newException(EvidenceSeqError, "the evidence counter " & p &
      " is out of range")

proc writeCounter(nb: EvidenceNumbering; n: uint64) =
  ## Durably, through the checked directory (``writeInCheckedDir``:
  ## temporary created exclusively without following a link, fsync,
  ## ``renameat``, directory fsync).
  writeInCheckedDir(counterPath(nb), $n & "\n", 0o600, replace = true,
                    create = false)

proc numberRecord*(nb: EvidenceNumbering; rec: EvidenceRecord; n: uint64;
                   host: string; carryLast: bool): EvidenceRecord =
  ## ``rec`` (already redacted) as number ``n`` of ``host``: the number,
  ## the tick's ``evidenceSeqLast`` when ``carryLast``, then the signature
  ## over the statement of the digest of all of it. Raises
  ## ``EvidenceSeqError`` when it cannot sign, or when the sink's
  ## redaction would change the numbered record (too many fields), which
  ## would make the signature fail at the sink.
  result = rec
  # The sink's appender fills a zero sender time or pid before it sends
  # (``repro_peer_cache/evidence``); both are in the digest, so they are
  # filled here first, or the record the sink keeps would not be the one
  # signed. A root writer's records always carry both; a record the harvest
  # takes from another writer may not.
  if result.senderTimeMs == 0: result.senderTimeMs = int64(epochTime() * 1000)
  if result.senderPid == 0: result.senderPid = int32(getCurrentProcessId())
  result.fields.add((EvidenceSeqField, $n))
  if carryLast: result.fields.add((EvidenceSeqLastField, $n))
  let text = seqStatement(host, n, recordDigest(result))
  let signed = when mutated("evidence-seq-unsigned"): text & "x" else: text
  try:
    result.fields.add((EvidenceSeqSignatureField,
                       signText(signed, nb.attestationKey).signature))
  except CatchableError as e:
    raise newException(EvidenceSeqError, "cannot sign evidence number " &
      $n & " with " & nb.attestationKey & ": " & e.msg)
  if encodeEvidenceRecord(redact(result)) != encodeEvidenceRecord(result):
    raise newException(EvidenceSeqError, "the numbered record would not " &
      "reach the sink as signed (the sink's redaction changes it: more " &
      "than " & $MaxFields & " fields?)")

proc numberAndWrite*(nb: EvidenceNumbering; rec: EvidenceRecord;
                     carryLast: bool; put: proc (r: EvidenceRecord);
                     landed: proc (): bool = nil): uint64 =
  ## Number ``rec`` and hand it to ``put`` (which writes the outbox entry)
  ## while holding the counter's lock, so numbers reach the outbox in
  ## order. Returns the number. Raises ``EvidenceSeqError``, having called
  ## nothing, when no number can be assigned; an error of ``put`` itself
  ## propagates, and its number is given back first when ``landed`` says
  ## the entry did not land (the lock is still held, so no other writer has
  ## taken a later number).
  var lock: ReproFileLock
  try:
    ensureCheckedDir(nb.dir)
    when not mutated("evidence-counter-unlocked"):
      lock = acquireExclusiveLockWithin(nb.dir / EvidenceSeqLockName,
                                        EvidenceSeqLockWaitMs)
  except CatchableError as e:
    raise newException(EvidenceSeqError, "cannot take the evidence " &
      "counter's lock in " & nb.dir & ": " & e.msg)
  defer: releaseExclusiveFileLock(lock)
  let host = credentialHostIdOf(nb.credentialCert)
  if host.len == 0:
    raise newException(EvidenceSeqError, "no sink credential at " &
      nb.credentialCert & " names the host's id")
  let last = readCounter(nb)
  let n = last + 1
  let numbered = numberRecord(nb, rec, n, host, carryLast)
  try: writeCounter(nb, n)
  except CatchableError as e:
    raise newException(EvidenceSeqError, "cannot write the evidence " &
      "counter " & counterPath(nb) & ": " & e.msg)
  try:
    put(numbered)
  except CatchableError:
    if landed != nil:
      var back = false
      try: back = not landed()
      except CatchableError: discard
      if back:
        try: writeCounter(nb, last)
        except CatchableError: discard   # the gap is then reported off-host
    raise
  n

proc writeNumbered*(nb: EvidenceNumbering; rec: EvidenceRecord;
                    carryLast: bool; put: proc (r: EvidenceRecord);
                    landed: proc (): bool = nil): uint64 =
  ## The one path a root writer's record takes to the outbox: numbered
  ## (``numberAndWrite``) when ``nb`` numbers and the record must be
  ## numbered (``mustNumber``) and does not carry a number already;
  ## otherwise as it is. When no number can be assigned the record still
  ## goes out, unnumbered, with ``evidenceSeqError`` naming why, and the
  ## error is reported on stderr: the sink raises DET-AO-11 for it
  ## (``evidence-seq-unnumbered``). Returns the number, or 0.
  if not numbers(nb) or not mustNumber(rec.detector, rec.trigger) or
      seqOf(rec).present:
    put(rec)
    return 0
  when mutated("evidence-seq-not-assigned"):
    # FALSIFYING BUILD: the writer ships its record unnumbered.
    put(rec)
    return 0
  try:
    result = numberAndWrite(nb, rec, carryLast, put, landed)
  except EvidenceSeqError as e:
    stderr.write("repro-addon evidence: record " & rec.detector & " " &
      rec.trigger & " is shipped without a number: " & e.msg & "\n")
    var r = rec
    r.fields.add((EvidenceSeqErrorField, e.msg))
    put(redact(r))
    result = 0
