## The signed GENERATION attestation an add-on host puts in its evidence
## records.
##
## WHAT IT IS. A statement, signed with a key generated on the host at
## bootstrap, of what the add-on itself activated: the generation it runs,
## the digest of that generation's ledger and of the profile text it
## applied, the deploy manifest it came from (sequence, ``deploymentId``,
## the producer-side profile digest and the closure digests that manifest
## pinned) and the digest of the add-on binary bootstrap installed. An
## off-host checker compares it with what the producer published for the
## same sequence (``evidence_check``): a generation modified locally, by
## anything that does not hold the attestation key, shows as a mismatch.
##
## WHAT IT IS NOT. It is never host attestation, and nothing here may name
## or present it as such. The kernel, the bootloader and every file the
## distribution's package manager owns (``/usr`` among them) are outside
## anything the add-on measures; a host whose base is compromised signs
## whatever the attacker likes with this key, and so does root on the
## host, which can read the key (threat model deviation D4). Every
## statement therefore carries its scope (``reprobuild.addon.generation-
## attestation.v1``) and what it does not cover (``notCovered``), and the
## record field is ``attestation`` beside a ``kind`` that is never
## ``host``. Remote attestation of a whole host is a full-ReproOS story.
##
## FORMAT. The statement is canonical text -- ``key=value`` lines in a fixed
## order, values free of line breaks -- so the signer and every verifier
## hash the same bytes. The signature is ECDSA-P256 over the SHA-256 of
## those bytes (``repro_peer_cache/auth.signMessage``), the same primitive
## that signs deploy manifests.

import std/[algorithm, os, strutils]

import repro_infra
import repro_peer_cache/auth as peerAuth
import repro_peer_cache/key_types
import repro_deploy_agent/manifest
import repro_deploy_agent/secrets

import ./agent_record
import ./fingerprint
import ./generation0
import ./mutations

const
  AttestationScope* = "reprobuild.addon.generation-attestation.v1"
    ## The statement's first line. A verifier refuses any other.
  AttestationNotCovered* = "kernel bootloader distribution-packages"
    ## What the attestation does NOT cover, carried in every statement so
    ## that no reader can take it for host attestation.
  GenerationLedgerName* = "addon-ledger"
    ## Under ``generations/<id>/``: the ledger the generation committed.
  GenerationUserProfileName* = "addon-user.profile"
    ## Under ``generations/<id>/``: the profile text the generation applied.
  BootstrapEvidenceName* = "bootstrap-evidence.json"
    ## Under ``<state dir>/addon/``: bootstrap's own record, which names the
    ## digest of the binary it installed.

type
  GenerationAttestation* = object
    host*: string
    generation*: string
    ledgerDigest*: string          ## ``sha256:<hex>`` of the generation's ledger
    profileDigest*: string         ## ``sha256:<hex>`` of the profile it applied
    sequence*: uint64              ## the deploy manifest's; 0 for an operator's
    deploymentId*: string
    manifestProfileDigest*: string
      ## The producer-side digest the apply verified the profile against:
      ## ``sha256:<hex>`` of a canonical ``profileText``, or the manifest's
      ## compiled-profile pin for a source profile. "" for an operator's.
    closuresDigest*: string
      ## ``closureDigestsDigest`` of the manifest's pinned closures; "" for
      ## an operator's apply.
    bootstrapDigest*: string       ## SHA-256 of the add-on binary bootstrap ran

  SignedAttestation* = object
    statement*: string             ## the canonical text that was signed
    signature*: string             ## hex (r || s)
    publicKey*: string             ## hex, uncompressed P-256

  AttestationError* = object of CatchableError

proc sha256Tagged(data: string): string = "sha256:" & sha256Hex(data)

proc closureDigestsDigest*(closures: openArray[ClosureDigest]): string =
  ## One digest for the closure set a manifest pins: ``sha256:`` of its
  ## ``<actionId> <digest>`` lines, sorted. "" for none. The producer side
  ## (``evidence_check``) derives the same value from the manifest.
  if closures.len == 0: return ""
  var lines: seq[string]
  for c in closures: lines.add(c.actionId & " " & c.digest)
  lines.sort()
  sha256Tagged(lines.join("\n") & "\n")

proc manifestProfileDigestOf*(m: DeployManifest): string =
  ## What an apply of ``m`` verifies its profile against, as the producer
  ## publishes it: the signed text's own digest when the profile ships as
  ## canonical text, otherwise the compiled-profile pin (the apply refuses a
  ## compile with any other digest, ``agent_checks.compiledProfileCheck``).
  if m.compiledProfile.digest.len > 0: m.compiledProfile.digest
  else: sha256Tagged(m.profileText)

proc oneLine(v, what: string): string =
  ## A value never spans lines: the statement is one ``key=value`` per line
  ## and is split at the first ``=``, so ``=`` inside a value is harmless.
  if v.find({'\n', '\r'}) >= 0:
    raise newException(AttestationError, what & " holds a line break")
  v

proc statement*(a: GenerationAttestation): string =
  ## The canonical text that is signed.
  when mutated("attestation-claims-host"):
    # FALSIFYING BUILD: presented as host attestation, with nothing said
    # about what it does not cover.
    result = "scope=reprobuild.host-attestation.v1\n"
  else:
    result = "scope=" & AttestationScope & "\n"
    result.add("notCovered=" & AttestationNotCovered & "\n")
  result.add("host=" & oneLine(a.host, "host") & "\n")
  result.add("generation=" & oneLine(a.generation, "generation") & "\n")
  result.add("ledgerDigest=" & oneLine(a.ledgerDigest, "ledgerDigest") & "\n")
  result.add("profileDigest=" & oneLine(a.profileDigest, "profileDigest") & "\n")
  result.add("sequence=" & $a.sequence & "\n")
  result.add("deploymentId=" & oneLine(a.deploymentId, "deploymentId") & "\n")
  result.add("manifestProfileDigest=" &
    oneLine(a.manifestProfileDigest, "manifestProfileDigest") & "\n")
  result.add("closuresDigest=" & oneLine(a.closuresDigest, "closuresDigest") & "\n")
  result.add("bootstrapDigest=" & oneLine(a.bootstrapDigest, "bootstrapDigest") & "\n")

proc parseStatement*(text: string): GenerationAttestation =
  ## The fields of a statement, refusing one of another scope or an
  ## incomplete one. Does not check a signature (``verifyAttestation``).
  var seen: seq[string]
  for line in text.splitLines():
    if line.len == 0: continue
    let eq = line.find('=')
    if eq <= 0:
      raise newException(AttestationError, "malformed statement line: " & line)
    let (k, v) = (line[0 ..< eq], line[eq + 1 .. ^1])
    seen.add(k)
    case k
    of "scope":
      if v != AttestationScope:
        raise newException(AttestationError, "not a generation attestation: " &
          "scope " & v)
    of "notCovered": discard
    of "host": result.host = v
    of "generation": result.generation = v
    of "ledgerDigest": result.ledgerDigest = v
    of "profileDigest": result.profileDigest = v
    of "sequence":
      try: result.sequence = parseBiggestUInt(v).uint64
      except ValueError:
        raise newException(AttestationError, "malformed sequence " & v)
    of "deploymentId": result.deploymentId = v
    of "manifestProfileDigest": result.manifestProfileDigest = v
    of "closuresDigest": result.closuresDigest = v
    of "bootstrapDigest": result.bootstrapDigest = v
    else:
      raise newException(AttestationError, "unknown statement field " & k)
  for need in ["scope", "notCovered", "host", "generation", "ledgerDigest",
               "sequence"]:
    if need notin seen:
      raise newException(AttestationError, "statement without " & need)

proc fromHex(hex: string; n: int; what: string): seq[byte] =
  if hex.len != 2 * n or not hex.allCharsInSet(HexDigits):
    raise newException(AttestationError, what & " is not " & $n & " bytes of hex")
  result = newSeq[byte](n)
  for i in 0 ..< n: result[i] = byte(parseHexInt(hex[2 * i .. 2 * i + 1]))

proc toHex(b: openArray[byte]): string =
  const d = "0123456789abcdef"
  for x in b:
    result.add(d[int(x) shr 4]); result.add(d[int(x) and 15])

proc publicKeyOf*(hex: string): PublicKeyBytes =
  let raw = fromHex(hex, P256PubLen, "attestation public key")
  for i in 0 ..< P256PubLen: result[i] = raw[i]

proc verifyAttestation*(s: SignedAttestation; expectedKeyHex: string): string =
  ## "" when ``s`` is a well-formed statement of this scope signed by the
  ## key ``expectedKeyHex`` (the host's enrolled attestation key), otherwise
  ## why not. The key the record itself names is not trusted.
  if expectedKeyHex.len == 0:
    return "no attestation key is enrolled for the host"
  if s.publicKey.toLowerAscii() != expectedKeyHex.toLowerAscii():
    return "signed with " & s.publicKey[0 ..< min(16, s.publicKey.len)] &
      "..., not the host's enrolled attestation key " &
      expectedKeyHex[0 ..< min(16, expectedKeyHex.len)] & "..."
  try: discard parseStatement(s.statement)
  except AttestationError as e: return e.msg
  var sig: SignatureBytes
  try:
    let raw = fromHex(s.signature, sig.len, "attestation signature")
    for i in 0 ..< sig.len: sig[i] = raw[i]
  except AttestationError as e: return e.msg
  let key = try: publicKeyOf(expectedKeyHex)
            except AttestationError as e: return e.msg
  if not peerAuth.verifySignature(key, cast[seq[byte]](s.statement), sig):
    return "the attestation signature does not verify"
  ""

proc ensureAttestationKey*(path = AttestationKeyPath): tuple[publicKeyHex: string;
                                                             created: bool] =
  ## The host's attestation key: generated on first use with the deploy
  ## agent's own key generation (``0400``, created exclusively, never
  ## replacing an existing key), read thereafter.
  let k = ensureRecipientKeyFile(path)
  (peerAuth.publicKeyHex(k.publicKey), k.created)

proc signAttestation*(a: GenerationAttestation;
                      keyPath = AttestationKeyPath): SignedAttestation =
  ## Sign ``a`` with the key at ``keyPath``. Raises when there is no key: a
  ## record that should be attested must not silently go out unsigned (the
  ## caller decides whether a host without one ships unattested records).
  if not fileExists(keyPath):
    raise newException(AttestationError, "no attestation key at " & keyPath)
  var kp: PeerKeypair
  kp.privateKey = peerAuth.loadPrivateKeyFile(keyPath)
  try:
    kp.publicKey = peerAuth.derivePublicKey(kp.privateKey)
    result.statement = statement(a)
    let signed = when mutated("attestation-unsigned"): result.statement & "x"
                 else: result.statement
    let sig = peerAuth.signMessage(kp, cast[seq[byte]](signed))
    result.signature = toHex(sig)
    result.publicKey = peerAuth.publicKeyHex(kp.publicKey)
  finally:
    for i in 0 ..< kp.privateKey.len: kp.privateKey[i] = 0

proc readBootstrapDigest*(stateDir: string): string =
  ## The add-on binary's digest as bootstrap recorded it ("" if unknown).
  let p = stateDir / "addon" / BootstrapEvidenceName
  if not fileExists(p): return ""
  try:
    for line in readFile(p).split({',', '{', '}'}):
      let l = line.strip()
      if l.startsWith("\"binarySha256\""):
        return l.split(':', 1)[1].strip().strip(chars = {'"'})
  except CatchableError:
    discard
  ""

proc currentAttestation*(stateDir, host: string;
                         generation = ""): GenerationAttestation =
  ## The attestation of ``generation`` (default: the current one) from the
  ## generation's own committed files. Raises when there is no committed
  ## generation to attest.
  let gen = if generation.len > 0: generation
            else: readCurrentGenerationId(stateDir)
  if gen.len == 0:
    raise newException(AttestationError, "no committed add-on generation")
  let gd = generationDir(stateDir, gen)
  result.host = host
  result.generation = gen
  let ledger = gd / GenerationLedgerName
  result.ledgerDigest = if fileExists(ledger): "sha256:" & sha256OfFile(ledger)
                        else: ""
  let profile = gd / GenerationUserProfileName
  result.profileDigest = if fileExists(profile): "sha256:" & sha256OfFile(profile)
                         else: ""
  let rec = readAgentRecord(stateDir, gen)
  result.sequence = rec.sequence
  result.deploymentId = rec.deploymentId
  result.manifestProfileDigest = rec.profileDigest
  result.closuresDigest = rec.closuresDigest
  result.bootstrapDigest = readBootstrapDigest(stateDir)

# ---------------------------------------------------------------------------
# The hand-over of a host's evidence keys to new ones (spec §13 decision 52;
# A11 drill finding D7).
# ---------------------------------------------------------------------------

const HandoverScope* = "reprobuild.addon.evidence-key-handover.v1"

type
  KeyHandover* = object
    host*: string
    oldKey*: string                ## the attestation key that signs it, hex
    newKey*: string                ## the next attestation key, hex
    newCredentialHost*: string     ## the next sink credential's host id
    atMs*: int64

proc handoverStatement*(h: KeyHandover): string =
  "scope=" & HandoverScope & "\nhost=" & h.host & "\noldKey=" & h.oldKey &
    "\nnewKey=" & h.newKey & "\nnewCredentialHost=" & h.newCredentialHost &
    "\nat=" & $h.atMs & "\n"

proc parseHandover*(text: string): KeyHandover =
  var scope = ""
  for line in text.splitLines():
    let eq = line.find('=')
    if eq <= 0: continue
    let (k, v) = (line[0 ..< eq], line[eq + 1 .. ^1])
    case k
    of "scope": scope = v
    of "host": result.host = v
    of "oldKey": result.oldKey = v.toLowerAscii()
    of "newKey": result.newKey = v.toLowerAscii()
    of "newCredentialHost": result.newCredentialHost = v.toLowerAscii()
    of "at":
      try: result.atMs = parseBiggestInt(v) except ValueError: discard
    else: discard
  if scope != HandoverScope:
    raise newException(AttestationError, "not a key hand-over statement")
  if result.newKey.len == 0 or result.newCredentialHost.len != 64:
    raise newException(AttestationError, "hand-over names no new key or " &
      "credential")

proc signHandover*(h: KeyHandover; keyPath = AttestationKeyPath):
    tuple[statement, signature: string] =
  ## Sign the hand-over with the CURRENT attestation key at ``keyPath``.
  var kp: PeerKeypair
  kp.privateKey = peerAuth.loadPrivateKeyFile(keyPath)
  try:
    kp.publicKey = peerAuth.derivePublicKey(kp.privateKey)
    result.statement = handoverStatement(h)
    result.signature = toHex(peerAuth.signMessage(kp,
      cast[seq[byte]](result.statement)))
  finally:
    for i in 0 ..< kp.privateKey.len: kp.privateKey[i] = 0

proc verifyHandover*(statement, signature, expectedKeyHex: string):
    tuple[ok: bool; why: string; h: KeyHandover] =
  ## The hand-over verifies when it is well-formed, names ``expectedKeyHex``
  ## (the enrolled key) as its old key, and that key signed it.
  try: result.h = parseHandover(statement)
  except AttestationError as e: return (false, e.msg, result.h)
  if expectedKeyHex.len == 0:
    return (false, "no attestation key is enrolled for the host", result.h)
  if result.h.oldKey != expectedKeyHex.toLowerAscii():
    return (false, "the hand-over names another old key", result.h)
  var sig: SignatureBytes
  try:
    let raw = fromHex(signature, sig.len, "hand-over signature")
    for i in 0 ..< sig.len: sig[i] = raw[i]
  except AttestationError as e: return (false, e.msg, result.h)
  let key = try: publicKeyOf(expectedKeyHex)
            except AttestationError as e: return (false, e.msg, result.h)
  when mutated("handover-unverified"):
    # FALSIFYING BUILD: any well-formed hand-over is followed.
    return (true, "", result.h)
  if not peerAuth.verifySignature(key, cast[seq[byte]](statement), sig):
    return (false, "the hand-over signature does not verify", result.h)
  (true, "", result.h)

# ---------------------------------------------------------------------------
# An operator's containment and release, signed over themselves (spec §13
# decision 51; A11 review finding 3).
# ---------------------------------------------------------------------------

const ContainmentScope* = "reprobuild.addon.containment.v1"
const ContainmentReissueScope* = "reprobuild.addon.containment.v2"
  ## A re-issued containment (spec §13 decision 51, the operator's decision
  ## of 2026-12-09, "Re-record cites original"): the v1 fields plus the
  ## containment it re-issues. Only a re-issue is written in this scope, so
  ## a sink from before it reads every other statement as before, and
  ## refuses a re-issue as not a containment statement it knows.

type
  ContainmentStatement* = object
    host*: string                  ## the host's name
    credentialHost*: string        ## the sink credential's host id, hex
    action*: string                ## ``contain`` | ``release``
    operator*: string
    reason*: string
    sequence*: uint64              ## strictly increasing per host
    atMs*: int64                   ## the host's clock when it was made
    reissues*: ContainmentCitation ## set only on a re-issue (v2)

  ContainmentCitation* = object
    ## The original containment a re-issue cites: its own sequence and time
    ## and the SHA-256 of its statement's bytes. The check honours a
    ## re-issue only for an original it received from the host and judges
    ## liveness at that original's receipt.
    sequence*: uint64
    atMs*: int64
    digest*: string                ## sha256 of the original statement, hex

proc isReissue*(c: ContainmentStatement): bool = c.reissues.sequence > 0'u64

proc containmentDigest*(statement: string): string =
  ## What a re-issue cites the original by.
  sha256Hex(statement)

var containmentReissueKnown* = true
  ## Tests only: false stands for a sink from before the re-issue (round
  ## 31), which knows the v1 scope alone, so a test can show that such a
  ## sink refuses a re-issue without it displacing an honoured containment.

const
  ContainmentV2Keys = ["scope", "host", "credentialHost", "action",
                       "operator", "reason", "sequence", "at",
                       "reissuesSequence", "reissuesAt", "reissuesDigest"]
    ## A v2 statement's lines, each exactly once and in this order (its
    ## canonical form, ``containmentStatement``).

proc hasControlChar*(s: string): bool =
  ## ``s`` carries a C0 control character or DEL.
  for ch in s:
    if ord(ch) < 0x20 or ord(ch) == 0x7f: return true
  false

proc containmentStatement*(c: ContainmentStatement): string =
  ## The canonical statement: one ``key=value`` line per field, each ended
  ## by a newline. A value carrying a control character (a ``\r`` or
  ## ``\n`` would start a line of its own for a reader that splits on it)
  ## is refused, so no operator or reason text can add or override a key
  ## (A11 round 32, F3).
  when mutated("containment-format-lenient"):
    # FALSIFYING BUILD: round 31's writer, which replaced only ``\n``.
    proc one(s: string): string = s.replace("\n", " ")
  else:
    for (k, v) in [("host", c.host), ("credentialHost", c.credentialHost),
                   ("action", c.action), ("operator", c.operator),
                   ("reason", c.reason), ("reissuesDigest", c.reissues.digest)]:
      if hasControlChar(v):
        raise newException(AttestationError, "the containment " & k &
          " carries a control character")
    proc one(s: string): string = s
  result = "scope=" & (if c.isReissue: ContainmentReissueScope
                      else: ContainmentScope) &
    "\nhost=" & one(c.host) & "\ncredentialHost=" &
    c.credentialHost & "\naction=" & c.action & "\noperator=" & one(c.operator) &
    "\nreason=" & one(c.reason) & "\nsequence=" & $c.sequence & "\nat=" &
    $c.atMs & "\n"
  if c.isReissue:
    result.add("reissuesSequence=" & $c.reissues.sequence & "\nreissuesAt=" &
      $c.reissues.atMs & "\nreissuesDigest=" & c.reissues.digest & "\n")

proc parseContainment*(text: string): ContainmentStatement =
  ## A containment statement, refused unless well formed. Lines end at
  ## ``\n`` alone: a ``\r`` inside a value is part of it, never a line
  ## break, and a key given twice is refused, so no value can override
  ## another key. A v2 statement (a re-issue) must also carry exactly its
  ## keys and no control character, and be byte for byte the canonical
  ## form of what it parses to (A11 round 32, F3).
  var scope = ""
  var seen: seq[string]
  let lines = when mutated("containment-format-lenient"): text.splitLines()
              else: text.split('\n')
  for line in lines:
    let eq = line.find('=')
    if eq <= 0: continue
    let (k, v) = (line[0 ..< eq], line[eq + 1 .. ^1])
    when not mutated("containment-format-lenient"):
      if k in seen:
        raise newException(AttestationError, "the containment statement " &
          "gives " & k & " twice")
    seen.add(k)
    try:
      case k
      of "scope": scope = v
      of "host": result.host = v
      of "credentialHost": result.credentialHost = v.toLowerAscii()
      of "action": result.action = v
      of "operator": result.operator = v
      of "reason": result.reason = v
      of "sequence": result.sequence = parseBiggestUInt(v).uint64
      of "at": result.atMs = parseBiggestInt(v)
      of "reissuesSequence": result.reissues.sequence = parseBiggestUInt(v).uint64
      of "reissuesAt": result.reissues.atMs = parseBiggestInt(v)
      of "reissuesDigest": result.reissues.digest = v.toLowerAscii()
      else: discard
    except ValueError:
      raise newException(AttestationError, "malformed " & k)
  let v2 = scope == ContainmentReissueScope and containmentReissueKnown
  if scope != ContainmentScope and not v2:
    raise newException(AttestationError, "not a containment statement")
  if v2:
    when not mutated("containment-format-lenient"):
      if seen != @ContainmentV2Keys:
        raise newException(AttestationError, "a containment re-issue " &
          "statement must carry exactly " & ContainmentV2Keys.join(", ") &
          ", in that order; it carries " & seen.join(", "))
      if hasControlChar(text.replace("\n", "")):
        raise newException(AttestationError, "a containment re-issue " &
          "statement carries a control character")
    # A re-issue: of a contain, citing a whole original, and never newer
    # than itself.
    if result.action != "contain" or result.reissues.sequence == 0'u64 or
        result.reissues.digest.len != 64 or
        result.reissues.sequence >= result.sequence:
      raise newException(AttestationError, "a containment re-issue that " &
        "cites no earlier original containment")
    when not mutated("containment-format-lenient"):
      if containmentStatement(result) != text:
        raise newException(AttestationError, "a containment re-issue " &
          "statement that is not in its canonical form")
  elif result.isReissue:
    raise newException(AttestationError, "a v1 containment statement " &
      "cannot cite an original")
  if result.action notin ["contain", "release"] or result.sequence == 0'u64:
    raise newException(AttestationError, "containment statement names no " &
      "action or sequence")

proc signContainment*(c: ContainmentStatement; keyPath = AttestationKeyPath):
    tuple[statement, signature: string] =
  var kp: PeerKeypair
  kp.privateKey = peerAuth.loadPrivateKeyFile(keyPath)
  try:
    kp.publicKey = peerAuth.derivePublicKey(kp.privateKey)
    result.statement = containmentStatement(c)
    result.signature = toHex(peerAuth.signMessage(kp,
      cast[seq[byte]](result.statement)))
  finally:
    for i in 0 ..< kp.privateKey.len: kp.privateKey[i] = 0

proc signText*(text: string; keyPath = AttestationKeyPath):
    tuple[signature, publicKeyHex: string] =
  ## ``text`` signed by the attestation key (a record the host keeps
  ## locally: §13 decision 62's override record).
  var kp: PeerKeypair
  kp.privateKey = peerAuth.loadPrivateKeyFile(keyPath)
  try:
    kp.publicKey = peerAuth.derivePublicKey(kp.privateKey)
    result.signature = toHex(peerAuth.signMessage(kp, cast[seq[byte]](text)))
    result.publicKeyHex = toHex(kp.publicKey)
  finally:
    for i in 0 ..< kp.privateKey.len: kp.privateKey[i] = 0

type TextSigner* = object
  ## The attestation key, read once and held in memory, for a record that
  ## must be signed after the key file itself is removed: the completion
  ## record of an uninstall's discard (§13 decision 81), written after the
  ## uninstall removed ``/var/lib/repro`` and the key with it. ``wipe``
  ## zeroes the private half.
  kp: PeerKeypair
  publicKeyHex*: string
  loaded*: bool

proc loadTextSigner*(keyPath = AttestationKeyPath): TextSigner =
  ## Reads the key at ``keyPath``. Raises when it cannot be read.
  result.kp.privateKey = peerAuth.loadPrivateKeyFile(keyPath)
  try:
    result.kp.publicKey = peerAuth.derivePublicKey(result.kp.privateKey)
  except CatchableError:
    for i in 0 ..< result.kp.privateKey.len: result.kp.privateKey[i] = 0
    raise
  result.publicKeyHex = toHex(result.kp.publicKey)
  result.loaded = true

proc signWith*(s: TextSigner; text: string): string =
  ## ``text`` signed, hex. Raises when ``s`` holds no key.
  if not s.loaded:
    raise newException(AttestationError, "no attestation key is loaded")
  toHex(peerAuth.signMessage(s.kp, cast[seq[byte]](text)))

proc wipe*(s: var TextSigner) =
  for i in 0 ..< s.kp.privateKey.len: s.kp.privateKey[i] = 0
  s.loaded = false

proc attestationPublicKeyHex*(keyPath = AttestationKeyPath): string =
  ## The public half of the attestation key at ``keyPath``, hex. Raises when
  ## the key cannot be read.
  var priv = peerAuth.loadPrivateKeyFile(keyPath)
  try:
    result = toHex(peerAuth.derivePublicKey(priv))
  finally:
    for i in 0 ..< priv.len: priv[i] = 0

proc verifyText*(text, signature, keyHex: string): tuple[ok: bool; why: string] =
  ## Whether ``signature`` (hex) is ``keyHex``'s signature over exactly the
  ## bytes of ``text``.
  if signature.len == 0:
    return (false, "the signature is empty")
  var sig: SignatureBytes
  try:
    let raw = fromHex(signature, sig.len, "signature")
    for i in 0 ..< sig.len: sig[i] = raw[i]
  except AttestationError as e: return (false, e.msg)
  let key = try: publicKeyOf(keyHex)
            except AttestationError as e: return (false, e.msg)
  if not peerAuth.verifySignature(key, cast[seq[byte]](text), sig):
    return (false, "the signature does not verify over the record's bytes")
  (true, "")

proc verifyContainment*(statement, signature, expectedKeyHex: string):
    tuple[ok: bool; why: string; c: ContainmentStatement] =
  ## Well-formed, of this scope, and signed by the enrolled key.
  try: result.c = parseContainment(statement)
  except AttestationError as e: return (false, e.msg, result.c)
  if expectedKeyHex.len == 0:
    return (false, "no attestation key is enrolled for the host", result.c)
  var sig: SignatureBytes
  try:
    let raw = fromHex(signature, sig.len, "containment signature")
    for i in 0 ..< sig.len: sig[i] = raw[i]
  except AttestationError as e: return (false, e.msg, result.c)
  let key = try: publicKeyOf(expectedKeyHex)
            except AttestationError as e: return (false, e.msg, result.c)
  if not peerAuth.verifySignature(key, cast[seq[byte]](statement), sig):
    return (false, "the containment signature does not verify", result.c)
  (true, "", result.c)
