## Signed statements (spec §"Statements", §"Transparency log", §"Quorum").
##
## Every non-author fact about a release, key or log is a statement:
## reviews, vouches, verdicts, revocations, publication, build evidence and
## log checkpoints. This module encodes them canonically, checks quorum for
## policy statements, and turns two conflicting checkpoints into
## self-verifying equivocation evidence.
##
## Who may sign which kind is decided by roles in principals' key logs
## (`keylog.nim`); this module only checks the cryptography and the quorum
## counts it is given.

import std/[enumutils, sequtils, strutils]

import ssz_serialization

import ./types
import ./wire
import ./codec
import ./identity
import ./verify
import ./translog

const
  MaxScopeItems* = 256
  MaxEvidence* = 64

type
  StatementKind* = enum
    ## §"Statements"; closed v1 vocabulary. 6 and 10 to 12 are reserved
    ## (`vulnerability-claim`, `moderation`, `key-rotation`,
    ## `key-revocation`) and read as unknown.
    skPublication = 1
    skBuildEvidence = 2
    skTestEvidence = 3
    skReview = 4
    skVouch = 5
    skVerdict = 7
    skRevocation = 8
    skYank = 9
    skAttestedInference = 13
    skLogCheckpoint = 14
    skWitness = 15
      ## A witness's attestation about one checkpoint (subject: its
      ## `StatementId`), with scope `append-only` and optionally
      ## `projection`.

  SubjectKind* = enum
    ## 2 and 3 are reserved (a composition, an `OriginalRef`) and read as
    ## unknown.
    sbRelease = 1
    sbKey = 4
    sbLog = 5
    sbStatement = 6
      ## A statement identity: what a `witness` attests.

  Statement* = object
    kind*: StatementKind
    subjectKind*: SubjectKind
    subject*: Digest32
    issuer*: Digest32
      ## `KeyId` of the single key that issues a personal statement (review,
      ## vouch, yank, claim, evidence). Part of the identity, so two people's
      ## identical judgements are two statements. Zero for statements a set
      ## of keys co-signs (policy under quorum, log checkpoints).
    scope*: seq[string]
      ## Kind-specific scope items (reviewed surfaces, platform, lock id),
      ## identifiers, ascending, unique.
    policy*: Digest32
    supersedes*: Digest32
      ## Zero when the statement corrects nothing.
    issuedAt*: uint64
      ## Advisory; ordering comes from the log.
    evidence*: seq[BlobRef]
    treeSize*: uint64
    rootHash*: Digest32
      ## Checkpoint fields; zero for every other kind.
    extensions*: seq[Extension]

  StatementW = object
    kind: uint8
    subjectKind: uint8
    subject: Digest32
    issuer: Digest32
    scope: List[SszName, MaxScopeItems]
    policy: Digest32
    supersedes: Digest32
    issuedAt: uint64
    evidence: List[BlobRefW, MaxEvidence]
    treeSize: uint64
    rootHash: Digest32
    extensions: List[ExtensionW, MaxExtensions]

  Checkpoint* = object
    ## A verified `log-checkpoint`: who signed it and what it commits to.
    logKey*: Digest32
    treeSize*: uint64
    rootHash*: Digest32
    envelope*: Envelope

  EquivocationEvidence* = object
    ## Two checkpoints from one log key that cannot both be honest. Anyone
    ## can re-verify it from the two signed envelopes alone.
    a*, b*: Checkpoint

type
  StatementRule = object
    ## One row of the table in §"Statements": the scope words that a
    ## statement of one kind about one kind of subject may have.
    kind: StatementKind
    about: SubjectKind
    words: seq[string]
      ## Words it may have.
    needs: seq[string]
      ## Of these it must have all.
    some: bool
      ## Whether it must have at least one word.
    one: seq[string]
      ## Beginnings that exactly one item has each.
    atMostOne: seq[string]
    many: seq[string]

const
  Surfaces = @["files", "packages", "permissions"]
  StatementRules = [
    ## What a statement may be about, and with which scope words. A
    ## statement that fits no row is malformed, since nothing would act on
    ## it: when it is signed, admitted and read (`defect`).
    ## Not built yet: `verdict` and `revocation` about a `PackageId`
    ## (§"Blocking a package"). A checkpoint that commits to one is refused.
    StatementRule(kind: skPublication, about: sbRelease, atMostOne: @["namespace:"]),
    StatementRule(kind: skBuildEvidence, about: sbRelease, one: @["platform:", "lock:"]),
    StatementRule(kind: skTestEvidence, about: sbRelease, one: @["platform:", "lock:"]),
    StatementRule(kind: skReview, about: sbRelease, words: Surfaces),
    StatementRule(kind: skVouch, about: sbRelease, words: Surfaces),
    StatementRule(kind: skAttestedInference, about: sbRelease, words: Surfaces, some: true),
    StatementRule(kind: skYank, about: sbRelease),
    StatementRule(kind: skVerdict, about: sbRelease, words: @["block", "warn"]),
    StatementRule(kind: skVerdict, about: sbKey, words: @["block"]),
    StatementRule(kind: skRevocation, about: sbRelease, words: @["block"]),
    StatementRule(kind: skRevocation, about: sbKey, words: @["block"]),
    StatementRule(kind: skLogCheckpoint, about: sbLog, one: @["policy:", "keys:", "owners:"],
                  many: @["upstream:"]),
    StatementRule(kind: skWitness, about: sbStatement, words: @["append-only", "projection"],
                  needs: @["append-only"])]
  PolicyKinds* = {skVerdict, skRevocation}
    ## What a quorum of policy keys issues.
  PersonalKinds* = {skBuildEvidence, skTestEvidence, skReview, skVouch, skYank,
                    skAttestedInference, skWitness}
    ## What one key issues, which the statement names and which signs it.

proc bytesOf(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  for i, c in s: result[i] = byte(ord(c))

proc strOf(b: openArray[byte]): string =
  result = newString(b.len)
  for i, x in b: result[i] = char(x)

proc isZero(d: Digest32): bool =
  for b in d:
    if b != 0: return false
  true

proc isPlatformTag(s: string): bool =
  ## `<cpu>-<os>` (§"Platform tags"). Two names that locks use are not tags.
  let parts = s.split('-')
  parts.len == 2 and s notin ["amd64-linux", "arm64-linux"] and
    parts.allIt(it.len > 0 and it[0] in {'a'..'z', '0'..'9'} and
                it.allCharsInSet({'a'..'z', '0'..'9', '_', '.'}))

proc isWellFormed(prefix, value: string): bool =
  ## Whether the rest of a scope word is what its beginning says.
  case prefix
  of "platform:": value.isPlatformTag
  of "lock:": value.len == 64 and value.allCharsInSet({'0'..'9', 'a'..'f'})
  of "namespace:":
    value.len > 0 and value[0] in {'a'..'z', '0'..'9'} and
      value.allCharsInSet({'a'..'z', '0'..'9', '.', '_', '-'})
  else: value.len > 0     # a checkpoint's are compared with what they name

proc defect*(st: Statement): string =
  ## Why the statement is malformed by the table in §"Statements", or "".
  let what = $st.kind & " about " & $st.subjectKind
  for rule in StatementRules:
    if rule.kind != st.kind or rule.about != st.subjectKind: continue
    for word in rule.needs:
      if word notin st.scope: return what & " lacks the scope word " & word
    if rule.some and st.scope.len == 0: return what & " has no scope word"
    for prefix in rule.one:
      if st.scope.countIt(it.startsWith(prefix)) != 1:
        return what & " does not have exactly one " & prefix
    for prefix in rule.atMostOne:
      if st.scope.countIt(it.startsWith(prefix)) > 1:
        return what & " has more than one " & prefix
    for item in st.scope:
      if item in rule.words: continue
      if (rule.one & rule.atMostOne & rule.many).anyIt(
          item.startsWith(it) and isWellFormed(it, item[it.len .. ^1])): continue
      return what & " has the unknown or malformed scope word " & item
    if st.kind in {skReview, skVouch} and st.scope.len == 0 and isZero(st.supersedes):
      return "a " & $st.kind & " without scope words withdraws one, but names none"
    return ""
  "a " & $st.kind & " is not about " & $st.subjectKind

proc isWithdrawal*(st: Statement): bool =
  ## A review or vouch that only takes back the one it names.
  st.kind in {skReview, skVouch} and st.scope.len == 0

proc validateStatement*(st: Statement) =
  for item in st.scope:
    if item.len == 0 or item.len > MaxNameBytes:
      refuse(rrInvalidText, "scope item is empty or too long")
    for c in item:
      if ord(c) < 0x21 or ord(c) > 0x7e:
        refuse(rrInvalidText, "scope item is not printable ASCII")
  for i in 1 ..< st.scope.len:
    if st.scope[i - 1] >= st.scope[i]:
      refuse(rrUnsorted, "scope items are not strictly ascending")
  let isCheckpoint = st.kind == skLogCheckpoint
  let why = defect(st)
  if why.len > 0: refuse(rrMalformed, why)
  if (st.kind in PersonalKinds) == isZero(st.issuer):
    refuse(rrMalformed, "a " & $st.kind & (if isZero(st.issuer): " names no issuer"
                                           else: " names an issuer"))
  if st.kind notin PolicyKinds and not isZero(st.policy):
    refuse(rrMalformed, "a " & $st.kind & " names a policy")
  if st.kind in {skPublication, skLogCheckpoint} and not isZero(st.supersedes):
    refuse(rrMalformed, "a " & $st.kind & " replaces a statement")
  if not isCheckpoint and (st.treeSize != 0 or not isZero(st.rootHash)):
    refuse(rrNonCanonical, "checkpoint fields on a non-checkpoint statement")
  for i, e in st.evidence:
    checkBlob(e, "evidence")
    if i > 0 and toHex(st.evidence[i - 1].id) >= toHex(e.id):
      refuse(rrUnsorted, "evidence is not strictly ascending")
  checkExtensions(st.extensions)

proc encodeStatement*(st: Statement): seq[byte] =
  validateStatement(st)
  var scope: seq[SszName]
  for s in st.scope: scope.add SszName.init(bytesOf(s))
  var ev: seq[BlobRefW]
  for b in st.evidence:
    ev.add BlobRefW(id: b.id, mediaType: SszName.init(bytesOf(b.mediaType)), size: b.size)
  var ex: seq[ExtensionW]
  for e in st.extensions:
    ex.add ExtensionW(id: SszName.init(bytesOf(e.id)), critical: e.critical,
                      payload: List[byte, MaxExtensionBytes].init(e.payload))
  if scope.len > MaxScopeItems or ev.len > MaxEvidence or ex.len > MaxExtensions:
    refuse(rrBound, "statement list exceeds its bound")
  SSZ.encode(StatementW(kind: uint8(ord(st.kind)),
    subjectKind: uint8(ord(st.subjectKind)), subject: st.subject,
    issuer: st.issuer, scope: List[SszName, MaxScopeItems].init(scope), policy: st.policy,
    supersedes: st.supersedes, issuedAt: st.issuedAt,
    evidence: List[BlobRefW, MaxEvidence].init(ev), treeSize: st.treeSize,
    rootHash: st.rootHash, extensions: List[ExtensionW, MaxExtensions].init(ex)))

proc known[T: enum](number: uint8; t: typedesc[T]): bool =
  for x in enumutils.items(t):
    if ord(x) == int(number): return true

proc decodeWire(body: openArray[byte]): StatementW =
  try: SSZ.decode(body, StatementW)
  except SerializationError as e:
    refuse(rrMalformed, "statement: " & e.msg)

proc decodeStatement*(body: openArray[byte]): Statement =
  let w = decodeWire(body)
  if not known(w.kind, StatementKind):
    refuse(rrUnknownVocabulary, "statement kind " & $w.kind)
  if not known(w.subjectKind, SubjectKind):
    refuse(rrUnknownVocabulary, "subject kind " & $w.subjectKind)
  result = Statement(kind: StatementKind(w.kind),
    subjectKind: SubjectKind(w.subjectKind), subject: w.subject,
    issuer: w.issuer, policy: w.policy, supersedes: w.supersedes, issuedAt: w.issuedAt,
    treeSize: w.treeSize, rootHash: w.rootHash)
  for s in asSeq(w.scope): result.scope.add strOf(asSeq(s))
  for b in asSeq(w.evidence):
    result.evidence.add BlobRef(id: b.id, mediaType: strOf(asSeq(b.mediaType)), size: b.size)
  for e in asSeq(w.extensions):
    result.extensions.add Extension(id: strOf(asSeq(e.id)), critical: e.critical,
                                    payload: asSeq(e.payload))
  validateStatement(result)
  if encodeStatement(result) != @body:
    refuse(rrNonCanonical, "statement does not re-encode to the same bytes")

proc isCommittedKind*(body: openArray[byte]): bool =
  ## Whether a statement belongs in the committed `policy` list, whatever
  ## else is wrong with it.
  let w = decodeWire(body)
  w.kind in [uint8(ord(skVerdict)), uint8(ord(skRevocation)), uint8(ord(skYank))]

const ClaimKind = 6'u8
  ## Reserved for `vulnerability-claim`, which never belongs in the list.

proc outsideList*(body: openArray[byte]): bool =
  ## Whether this version can tell that a statement it doesn't list in the
  ## committed `policy` list doesn't belong there.
  try:
    let kind = decodeWire(body).kind
    known(kind, StatementKind) or kind == ClaimKind
  except RemixError: false

proc committedStatement*(env: Envelope): Statement =
  ## A statement behind an entry of the committed `policy` list. One that
  ## this version can't read may be a block it doesn't understand, so a
  ## `verdict` or `revocation` about a release or a key counts as one with
  ## the scope `block`, and a `yank` about a release as a yank. Anything
  ## else that can't be read is refused.
  try: return decodeStatement(env.body)
  except RemixError as e:
    template no() =
      refuse(rrUnknownVocabulary, "the committed statement " & toHex(envelopeIdentity(env)) &
        " can't be read; a newer version may understand it: " & e.msg)
    var w: StatementW
    try: w = decodeWire(env.body)
    except RemixError: no()
    result = Statement(subject: w.subject, issuer: w.issuer, policy: w.policy,
                       supersedes: w.supersedes, issuedAt: w.issuedAt)
    if w.kind in [uint8(ord(skVerdict)), uint8(ord(skRevocation))] and
       w.subjectKind in [uint8(ord(sbRelease)), uint8(ord(sbKey))]:
      result.kind = StatementKind(w.kind)
      result.subjectKind = SubjectKind(w.subjectKind)
      result.scope = @["block"]
    elif w.kind == uint8(ord(skYank)) and w.subjectKind == uint8(ord(sbRelease)):
      result.kind = skYank
      result.subjectKind = sbRelease
    else: no()

proc newStatementEnvelope*(st: Statement): Envelope =
  Envelope(schemaVersion: RemixSchemaVersion, requiredFeatures: 0,
           recordKind: rkStatement, body: encodeStatement(st))

proc statementId*(env: Envelope): Digest32 =
  if env.recordKind != rkStatement:
    refuse(rrUnknownRecordKind, "not a statement envelope")
  envelopeIdentity(env)

# ---------------------------------------------------------------------------
# Quorum (§"Quorum").
# ---------------------------------------------------------------------------

proc verifyQuorum*(env: Envelope; policyKeys: openArray[Digest32];
                   threshold: int): Statement =
  ## A verdict or revocation takes effect only when at
  ## least `threshold` distinct policy keys signed it. Signatures by other
  ## keys are refused rather than ignored, so the evidence is unambiguous.
  if threshold < 1:
    refuse(rrForbiddenContent, "a quorum threshold must be at least one")
  result = decodeStatement(env.body)
  if result.kind notin PolicyKinds:
    refuse(rrForbiddenContent, "quorum applies to policy statements only")
  var count = 0
  for s in verifiedSigners(env):
    if s notin policyKeys:
      refuse(rrForbiddenContent, "a policy statement is signed by a non-policy key")
    inc count
  if count < threshold:
    refuse(rrMissingAuthorSignature, "policy quorum not met: " & $count & " of " & $threshold)

# ---------------------------------------------------------------------------
# Checkpoints and equivocation (§"Transparency log").
# ---------------------------------------------------------------------------

proc verifyCheckpoint*(env: Envelope; trustedLogKeys: openArray[Digest32]): Checkpoint =
  ## A checkpoint is valid when it is a canonical `log-checkpoint` statement
  ## about a trusted log key and signed by exactly that key.
  let st = decodeStatement(env.body)
  if st.kind != skLogCheckpoint:
    refuse(rrForbiddenContent, "not a log checkpoint")
  if st.subject notin trustedLogKeys:
    refuse(rrForbiddenContent, "checkpoint from an untrusted log")
  verifySignatures(env, @[st.subject])
  Checkpoint(logKey: st.subject, treeSize: st.treeSize, rootHash: st.rootHash,
             envelope: env)

proc checkConsistency*(a, b: Checkpoint; proof: openArray[Digest32]):
    (bool, EquivocationEvidence) =
  ## True when `a` and `b` (same log, any order) are consistent under
  ## `proof`. Otherwise returns the pair as equivocation evidence. Callers
  ## must pass two checkpoints that each verified with `verifyCheckpoint`.
  if a.logKey != b.logKey:
    refuse(rrForbiddenContent, "checkpoints from different logs")
  var (lo, hi) = (a, b)
  if lo.treeSize > hi.treeSize: swap(lo, hi)
  let ok = verifyConsistency(lo.treeSize, hi.treeSize, lo.rootHash, hi.rootHash, proof)
  (ok, EquivocationEvidence(a: lo, b: hi))

proc verifyEquivocationEvidence*(ev: EquivocationEvidence;
                                 trustedLogKeys: openArray[Digest32]): bool =
  ## Third-party check of evidence: both checkpoints are genuinely signed by
  ## the same log, and they commit to the same size with different roots.
  ## (Different sizes need a failed consistency proof, which is not
  ## self-contained evidence; a log that refuses a proof is refused.)
  ## The committed state is the root and the `policy`, `keys` and `owners`
  ## commitments; a refresh differs only in `issuedAt` and signature.
  let a = verifyCheckpoint(ev.a.envelope, trustedLogKeys)
  let b = verifyCheckpoint(ev.b.envelope, trustedLogKeys)
  proc committed(env: Envelope): seq[string] =
    for s in decodeStatement(env.body).scope:
      if s.startsWith("policy:") or s.startsWith("keys:") or s.startsWith("owners:"):
        result.add s
  a.logKey == b.logKey and a.treeSize == b.treeSize and
    (a.rootHash != b.rootHash or committed(a.envelope) != committed(b.envelope))
