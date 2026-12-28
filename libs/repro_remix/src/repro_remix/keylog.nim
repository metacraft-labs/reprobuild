## Principal key logs (spec §"Key logs", §"Roles").
##
## A principal's keys are a hash chain of signed `rkKeyLogEntry` records.
## `replayKeyLog` checks the chain and produces, for every key the
## principal ever held, the transparency-log positions where it became
## active, stopped being active, and — if revoked — from which position its
## signatures are void. `keyActiveAt` is the question acceptance asks.
##
## Positions come from the transparency log: each entry is replayed with
## the log index at which it was included, and the replay refuses entries
## whose positions go backwards. Rotation (`add-key` then `remove-key`)
## never rewrites history: a key's past signatures are judged at the
## position they were logged.

import std/[algorithm, sequtils, sets, tables]

import ssz_serialization

import ./types
import ./identity
import ./verify
import ../../../repro_peer_cache/src/repro_peer_cache/auth as peerAuth

const
  MaxRecoveryKeys* = 16

type
  Role* = enum
    ## §"Roles"; closed v1 vocabulary. Bit `ord(role)` in the role mask.
    roleAuthor = 0
    roleMaintainer = 1
    roleRegistry = 2
    roleBuilder = 3
    roleReviewer = 4
    roleVulnerabilityVerifier = 5
    roleAttestedInference = 6
    rolePolicy = 7
    roleManage = 8
      ## Writes the principal's own key-log entries and nothing else. A
      ## genesis entry has to list it.
    roleWitness = 9
      ## Signs `witness` statements about logs it watches; nothing else.

  KeyLogOp* = enum
    klGenesis = 1
    klAddKey = 2
    klRemoveKey = 3
    klRevokeKey = 4
    klSetRecovery = 5

  KeyLogEntry* = object
    principal*: Digest32
      ## Zero in the genesis entry; the genesis `KeyId` afterwards.
    sequence*: uint64
    previous*: Digest32
      ## Identity of the previous entry; zero for genesis.
    operation*: KeyLogOp
    algorithm*: SignatureAlgorithm
    publicKey*: seq[byte]
    roles*: set[Role]
    target*: Digest32
    compromisedFrom*: uint64
    recoveryKeys*: seq[Digest32]
    recoveryThreshold*: uint8

  KeyLogEntryW = object
    principal: Digest32
    sequence: uint64
    previous: Digest32
    operation: uint8
    algorithm: uint8
    publicKey: List[byte, MaxPublicKeyBytes]
    roles: uint16
    target: Digest32
    compromisedFrom: uint64
    recoveryKeys: List[Digest32, MaxRecoveryKeys]
    recoveryThreshold: uint8

  KeyHistory* = object
    keyId*: Digest32
    publicKey*: seq[byte]
    roles*: set[Role]
    addedAt*: uint64
    removedAt*: uint64
      ## `high(uint64)` while still active.
    windowStart*: uint64
      ## First position of the key's revocation window; `high(uint64)` when
      ## it has none. Every record it signed from here on is blocked.
    revoked*: bool
      ## A valid `revoke-key` names the key, whatever its window.

  Revocation* = object
    ## An authorized `revoke-key` entry.
    target*: Digest32
    byRecovery*: bool
    compromisedFrom*: uint64
      ## Meaningful when `byRecovery`; the entry's own position otherwise.

  Principal* = object
    id*: Digest32
    keys*: Table[Digest32, KeyHistory]
    recoveryKeys*: seq[Digest32]
    recoveryThreshold*: int
    head*: Digest32
      ## Identity of the last replayed entry.
    sequence*: uint64
    voided*: seq[uint64]
      ## Sequences of void entries: well-formed and in the chain, but with
      ## no counting authorization, so their operations never happened.
    revocations*: seq[Revocation]
      ## In log order.

const NotRemoved = high(uint64)

proc rolesToMask(r: set[Role]): uint16 =
  for x in r: result = result or (1'u16 shl ord(x))

proc maskToRoles(m: uint16): set[Role] =
  for x in Role:
    if (m and (1'u16 shl ord(x))) != 0: result.incl x
  if (m and not rolesToMask(result)) != 0:
    refuse(rrUnknownVocabulary, "unknown role bits " & $m)

proc isZero(d: Digest32): bool =
  for b in d:
    if b != 0: return false
  true

proc cmpD(a, b: Digest32): int =
  for i in 0 ..< 32:
    if a[i] != b[i]: return cmp(a[i], b[i])
  0

proc encodeKeyLogEntry*(e: KeyLogEntry): seq[byte] =
  for i in 1 ..< e.recoveryKeys.len:
    if cmpD(e.recoveryKeys[i - 1], e.recoveryKeys[i]) >= 0:
      refuse(rrUnsorted, "recovery keys are not strictly ascending")
  if int(e.recoveryThreshold) > e.recoveryKeys.len:
    refuse(rrForbiddenContent, "recovery threshold exceeds the recovery keys")
  if e.recoveryKeys.len > 0 and e.recoveryThreshold == 0:
    refuse(rrForbiddenContent, "a recovery set needs a threshold of at least one")
  if e.recoveryKeys.len > MaxRecoveryKeys:
    refuse(rrBound, "too many recovery keys")
  if e.publicKey.len > MaxPublicKeyBytes:
    refuse(rrBound, "public key too long")
  # Key fields exist only on operations that introduce a key; elsewhere they
  # are written as zero/empty so each entry has exactly one encoding.
  let introducesKey = e.operation in {klGenesis, klAddKey}
  if not introducesKey and (e.publicKey.len != 0 or e.roles != {}):
    refuse(rrNonCanonical, "key fields on an operation that introduces no key")
  if introducesKey and e.publicKey.len != 65:
    refuse(rrMalformed, "an ECDSA-P256 key must be 65 bytes")
  if e.operation == klGenesis and roleManage notin e.roles:
    refuse(rrMalformed, "a genesis entry must list the manage role")
  if (e.operation in {klRemoveKey, klRevokeKey}) == isZero(e.target):
    refuse(rrNonCanonical, if isZero(e.target): "the operation names no key"
                           else: "a target on an operation that uses none")
  if e.operation != klRevokeKey and e.compromisedFrom != 0:
    refuse(rrNonCanonical, "a compromise window on an operation that revokes no key")
  if e.operation notin {klGenesis, klSetRecovery} and
     (e.recoveryKeys.len > 0 or e.recoveryThreshold != 0):
    refuse(rrNonCanonical, "recovery keys on an operation that sets none")
  SSZ.encode(KeyLogEntryW(principal: e.principal, sequence: e.sequence,
    previous: e.previous, operation: uint8(ord(e.operation)),
    algorithm: (if introducesKey: uint8(ord(e.algorithm)) else: 0'u8),
    publicKey: List[byte, MaxPublicKeyBytes].init(e.publicKey),
    roles: rolesToMask(e.roles), target: e.target,
    compromisedFrom: e.compromisedFrom,
    recoveryKeys: List[Digest32, MaxRecoveryKeys].init(e.recoveryKeys),
    recoveryThreshold: e.recoveryThreshold))

proc decodeKeyLogEntry*(body: openArray[byte]): KeyLogEntry =
  var w: KeyLogEntryW
  try:
    w = SSZ.decode(body, KeyLogEntryW)
  except SerializationError as e:
    refuse(rrMalformed, "key-log entry: " & e.msg)
  if w.operation < 1 or w.operation > uint8(ord(KeyLogOp.high)):
    refuse(rrUnknownVocabulary, "key-log operation " & $w.operation)
  let introducesKey = KeyLogOp(w.operation) in {klGenesis, klAddKey}
  if introducesKey and w.algorithm != uint8(ord(saEcdsaP256)):
    refuse(rrUnknownAlgorithm, "key algorithm " & $w.algorithm)
  if not introducesKey and w.algorithm != 0:
    refuse(rrNonCanonical, "an algorithm on an operation that introduces no key")
  result = KeyLogEntry(principal: w.principal, sequence: w.sequence,
    previous: w.previous, operation: KeyLogOp(w.operation),
    algorithm: saEcdsaP256, publicKey: asSeq(w.publicKey),
    roles: maskToRoles(w.roles), target: w.target,
    compromisedFrom: w.compromisedFrom, recoveryKeys: asSeq(w.recoveryKeys),
    recoveryThreshold: w.recoveryThreshold)
  if encodeKeyLogEntry(result) != @body:
    refuse(rrNonCanonical, "key-log entry does not re-encode to the same bytes")

proc newKeyLogEnvelope*(e: KeyLogEntry): Envelope =
  Envelope(schemaVersion: RemixSchemaVersion, requiredFeatures: 0,
           recordKind: rkKeyLogEntry, body: encodeKeyLogEntry(e))

proc activeAt(h: KeyHistory; pos: uint64): bool =
  pos >= h.addedAt and pos < h.removedAt and pos < h.windowStart

proc keyActiveAt*(p: Principal; key: Digest32; pos: uint64; anyOf: set[Role]): bool =
  ## Whether `key` could sign, in one of `anyOf` roles, a record logged at
  ## transparency-log position `pos`.
  if key notin p.keys: return false
  let h = p.keys[key]
  h.activeAt(pos) and (h.roles * anyOf) != {}

type
  Checked = object
    entry: KeyLogEntry
    signers: seq[Digest32]
    pos: uint64
    id: Digest32

proc quorumOf(signers, keys: seq[Digest32]; threshold: int): bool =
  ## `threshold` distinct recovery keys among the signers. An empty
  ## recovery set is no quorum at all.
  if threshold <= 0: return false
  var n = 0
  for s in signers:
    if s in keys: inc n
  n >= threshold

proc windowStart(e: KeyLogEntry; pos: uint64): uint64 =
  ## Where the window of a recovery-signed revocation at `pos` begins: in
  ## the past if it says so, and never after the revocation itself.
  min(e.compromisedFrom, pos)

proc walk(checked: openArray[Checked]; windows: Table[Digest32, uint64];
          kept: HashSet[uint64]): Principal =
  ## The main pass: from genesis on, with the recovery windows in hand.
  ## `kept`: the entries that the recovery pass found void, by sequence.
  let g = checked[0].entry
  let gkid = checked[0].signers[0]
  result.id = gkid
  result.keys[gkid] = KeyHistory(keyId: gkid, publicKey: g.publicKey,
    roles: g.roles, addedAt: checked[0].pos, removedAt: NotRemoved,
    windowStart: windows.getOrDefault(gkid, NotRemoved))
  result.recoveryKeys = g.recoveryKeys
  result.recoveryThreshold = int(g.recoveryThreshold)
  for c in checked.toOpenArray(1, checked.high):
    let e = c.entry
    let pos = c.pos
    let recoverySigned = quorumOf(c.signers, result.recoveryKeys, result.recoveryThreshold)
    # An operational signature counts only from a key active with
    # `manage` in the state so far, and before every window for it.
    var managers: seq[Digest32]
    for s in c.signers:
      if s in result.keys and result.keys[s].activeAt(pos) and
         roleManage in result.keys[s].roles:
        managers.add s
    let held = e.target in result.keys
    var authorized =
      case e.operation
      of klGenesis: false
      of klAddKey:
        # Possession is required whoever authorizes the addition: without
        # it a principal could claim someone else's key, or graft a key
        # revoked elsewhere into its own log.
        let kid = Digest32(keyId(e.algorithm, e.publicKey))
        kid notin result.keys and kid in c.signers and
          (recoverySigned or managers.len > 0)
      of klRemoveKey:
        # Retirement by the key itself, or the quorum; never another
        # `manage` key, so a stolen one cannot lock the others out.
        held and result.keys[e.target].removedAt == NotRemoved and
          (recoverySigned or (e.target in c.signers and
                              result.keys[e.target].activeAt(pos)))
      of klRevokeKey:
        held and (recoverySigned or managers.anyIt(it != e.target))
      of klSetRecovery:
        recoverySigned
    let recoverable = if e.operation == klSetRecovery: e.recoveryThreshold > 0
                      else: result.recoveryThreshold > 0
    if authorized and e.operation in {klRemoveKey, klRevokeKey, klSetRecovery} and
       not recoverable:
      # A principal left with no `manage` key and no recovery set could
      # never write another entry.
      var remaining = false
      for k, h in result.keys:
        if k != e.target and roleManage in h.roles and h.removedAt == NotRemoved and
           h.windowStart > pos:
          remaining = true
      authorized = remaining
    # The recovery pass alone decides what happens to the recovery set. A
    # later window can bring a `manage` key back, which would make the entry
    # valid here and the revocation with that window void.
    if e.sequence in kept: authorized = false
    if not authorized:
      result.voided.add e.sequence
    else:
      case e.operation
      of klGenesis: discard
      of klAddKey:
        let kid = Digest32(keyId(e.algorithm, e.publicKey))
        result.keys[kid] = KeyHistory(keyId: kid, publicKey: e.publicKey,
          roles: e.roles, addedAt: pos, removedAt: NotRemoved,
          windowStart: windows.getOrDefault(kid, NotRemoved))
      of klRemoveKey:
        result.keys[e.target].removedAt = pos
      of klRevokeKey:
        let start = if recoverySigned: e.windowStart(pos) else: pos
        result.keys[e.target].revoked = true
        result.revocations.add Revocation(target: e.target, byRecovery: recoverySigned,
                                          compromisedFrom: start)
        result.keys[e.target].removedAt = min(result.keys[e.target].removedAt, pos)
        result.keys[e.target].windowStart = min(result.keys[e.target].windowStart, start)
      of klSetRecovery:
        result.recoveryKeys = e.recoveryKeys
        result.recoveryThreshold = int(e.recoveryThreshold)

proc replayKeyLog*(entries: openArray[(Envelope, uint64)]): Principal =
  ## Replay `(entry envelope, log position)` pairs in sequence order
  ## (spec §"Key logs", "Replay").
  ##
  ## A malformed log — a broken `previous` link, a bad sequence, positions
  ## going backwards, a signature that does not verify — is refused
  ## whole. A well-formed entry without the authorization its operation
  ## needs is *void*: it stays in the chain, its operation never happens,
  ## and its sequence is listed in `voided`.
  ##
  ## Two passes. The recovery pass walks the entries the recovery quorum
  ## signed and collects their revocation windows, which may start
  ## anywhere in the past. The main pass then walks from genesis with
  ## those windows in hand, so a key's signature counts only before its
  ## window; a `manage`-signed revocation's window starts at its own
  ## position, so it voids nothing earlier.
  if entries.len == 0:
    refuse(rrMalformed, "an empty key log")
  var checked: seq[Checked]
  var lastPos = 0'u64
  var head: Digest32
  for i, (env, pos) in entries:
    if env.recordKind != rkKeyLogEntry:
      refuse(rrUnknownRecordKind, "not a key-log entry")
    let e = decodeKeyLogEntry(env.body)
    let signers = verifiedSigners(env)
    if i > 0 and pos < lastPos:
      refuse(rrNonCanonical, "key-log positions go backwards")
    lastPos = pos
    if e.sequence != uint64(i):
      refuse(rrNonCanonical, "key-log sequence " & $e.sequence & " at entry " & $i)
    if i == 0:
      if e.operation != klGenesis or not isZero(e.principal) or not isZero(e.previous):
        refuse(rrMalformed, "the first key-log entry must be a genesis entry")
      let kid = Digest32(keyId(e.algorithm, e.publicKey))
      if signers != @[kid]:
        refuse(rrMissingAuthorSignature, "genesis must be signed by its own key, alone")
    elif e.operation == klGenesis:
      refuse(rrMalformed, "a genesis entry after the first")
    elif e.principal != checked[0].signers[0] or e.previous != head:
      refuse(rrNonCanonical, "key-log entry does not extend this principal's chain")
    head = envelopeIdentity(env)
    checked.add Checked(entry: e, signers: signers, pos: pos, id: head)

  let g = checked[0].entry
  # Recovery pass. The recovery set changes only through `set-recovery`,
  # which only the quorum in force may sign, so this chain is the fixed
  # point a stolen `manage` key cannot move.
  var windows: Table[Digest32, uint64]
  var kept: HashSet[uint64]
  block:
    var keys = g.recoveryKeys
    var threshold = int(g.recoveryThreshold)
    for i, c in checked.toOpenArray(1, checked.high):
      if not quorumOf(c.signers, keys, threshold): continue
      case c.entry.operation
      of klRevokeKey:
        windows[c.entry.target] = min(windows.getOrDefault(c.entry.target, NotRemoved),
                                      c.entry.windowStart(c.pos))
      of klSetRecovery:
        # Void when nobody could write another entry after it. The entries
        # and windows before it decide that, for both passes: if it holds,
        # no quorum can add a window later.
        if c.entry.recoveryThreshold == 0 and
           c.entry.sequence in walk(checked.toOpenArray(0, i + 1), windows, kept).voided:
          kept.incl c.entry.sequence
          continue
        keys = c.entry.recoveryKeys
        threshold = int(c.entry.recoveryThreshold)
      else: discard

  result = walk(checked, windows, kept)
  # A revocation the recovery pass found counts even where the main pass
  # voids the entry, as when it names a key added only later.
  for k in result.keys.mvalues:
    if k.windowStart != NotRemoved: k.revoked = true
  result.head = checked[^1].id
  result.sequence = checked[^1].entry.sequence

proc entrySigned*(e: KeyLogEntry; signers: openArray[PeerKeypair]): Envelope =
  ## Convenience for tools and tests: build and sign an entry.
  result = newKeyLogEnvelope(e)
  for k in signers:
    result.signEnvelope(k)

proc activeKeys*(p: Principal; pos: uint64): seq[Digest32] =
  for k, h in p.keys:
    if h.activeAt(pos): result.add k
  result.sort(cmpD)
