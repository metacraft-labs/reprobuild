## User-visible Remix states, shared by desktop and web
## (`reprobuild-pm/spec/Remix-Experience-Journeys.md` §"Visible states",
## §"Coverage rule").
##
## Surfaces never invent their own reading of protocol data: they call
## `deriveStates` and render the result with `explanation`. The mappings
## from protocol vocabularies (`stateForRefusal`, `stateForStatement`,
## `decisionForConflict`) are exhaustive `case` statements, so adding a
## refusal code, statement kind or conflict class without deciding how a
## user sees it fails to compile — the mechanical half of the coverage rule.

import std/[algorithm, sequtils]

import ./types
import ./statements
import ./composition

type
  VisibleState* = enum
    ## Closed vocabulary; order is display priority (most severe first).
    vsBlocked = "blocked"
    vsRevoked = "revoked"
    vsUnverifiable = "unverifiable"
    vsIncompatible = "incompatible"
    vsIncompleteLineage = "incomplete-lineage"
    vsStalePolicy = "stale-policy"
    vsEvidenceUnavailable = "evidence-unavailable"
    vsYanked = "yanked"
    vsWarning = "warning"
    vsEmbargoedClaim = "embargoed-claim"
    vsUnknown = "unknown"
    vsLowConfidence = "low-confidence"
    vsReviewed = "reviewed"
    vsCertifiedReview = "certified-review"
    vsSuperseded = "superseded"

  StateAxis* = enum
    axConfidence, axSafety, axAuthorship, axLifecycle, axCompatibility,
    axLineage, axPolicy, axAny

  Gate* = enum
    ## What a state does to the install affordance.
    gAllow = "allow"
    gAllowWithWarning = "allow with warning"
    gAllowWithAcknowledgement = "allow with explicit acknowledgement"
    gRefuseNoAffordance = "refuse, no affordance"
    gRefuseNewInstalls = "refuse new installs"
    gRefuseHere = "refuse here"
    gRefusePlanning = "refuse planning"
    gRefuseUntilRefreshed = "refuse until refreshed"
    gRefuseIfGating = "refuse if install-gating"
    gPerVerdict = "per verdict"

  JourneyDecision* = enum
    ## §"Decision data" D1–D18.
    dPlanApproval = "D1"
    dCapabilityGrant = "D2"
    dConflictAcknowledgement = "D3"
    dSupersededRelease = "D4"
    dRollbackPoint = "D5"
    dOneWayMigration = "D6"
    dVisibility = "D7"
    dEvidenceReview = "D8"
    dSecretScan = "D9"
    dResolutionApproval = "D10"
    dReviewScope = "D11"
    dEmbargo = "D12"
    dPanelCommit = "D13"
    dPanelReveal = "D14"
    dModerationAction = "D15"
    dDualControl = "D16"
    dPolicyChange = "D17"
    dPolicySimulation = "D18"

  StateInfo* = object
    axis*: StateAxis
    gate*: Gate
    explanation*: string

  BlockCause* = enum
    ## What a block on a release comes from (`Remix-Protocol.md`
    ## §"Blocking"), for the safety page.
    bcNone = "nothing"
    bcRelease = "the release itself"
    bcAuthorKey = "an author key"
    bcAncestor = "an ancestor"

  ReleaseView* = object
    ## Everything a surface knows about one release when it renders it.
    ## Every field is protocol data or a gate result; none is a score the
    ## surface computed.
    refusal*: RemixRefusal
    refused*: bool
      ## The install gate refused the release or an ancestor, with `refusal`.
      ## Nothing else shows a release as blocked or revoked.
    cause*: BlockCause
      ## Set when the refusal is a block.
    ancestor*: Digest32
      ## With `bcAncestor`: which one.
    notUnderstood*: int
      ## Statements about it that this version can't read; they have no
      ## effect, except as the gate decides, and are shown as such.
    statements*: seq[Statement]
      ## Statements about this release (quorum and signatures verified by
      ## the caller).
    incompatibleAxis*: string
      ## Non-empty when compatibility failed, naming the axis.
    superseded*: bool
    missingEvidence*: seq[string]
      ## Items the surface could not retrieve.
    missingEvidenceGates*: bool
      ## Whether any missing item is install-gating.

proc info*(s: VisibleState): StateInfo =
  ## The verbatim strings of §"Visible states".
  case s
  of vsUnknown: StateInfo(axis: axConfidence, gate: gAllowWithWarning,
    explanation: "Not enough evidence yet to judge this release.")
  of vsLowConfidence: StateInfo(axis: axConfidence, gate: gAllowWithWarning,
    explanation: "Some evidence, from few independent sources.")
  of vsReviewed: StateInfo(axis: axConfidence, gate: gAllowWithWarning,
    explanation: "Someone other than its authors reviewed the stated scope; read what they found.")
  of vsCertifiedReview: StateInfo(axis: axConfidence, gate: gAllowWithWarning,
    explanation: "Includes an attested automated review within its stated scope.")
  of vsWarning: StateInfo(axis: axSafety, gate: gAllowWithAcknowledgement,
    explanation: "Open concerns exist; read them before installing.")
  of vsBlocked: StateInfo(axis: axSafety, gate: gRefuseNoAffordance,
    explanation: "A safety verdict blocks this release.")
  of vsRevoked: StateInfo(axis: axAuthorship, gate: gRefuseNoAffordance,
    explanation: "A revocation invalidates this release.")
  of vsUnverifiable: StateInfo(axis: axAuthorship, gate: gRefuseNoAffordance,
    explanation: "This release failed verification and cannot be trusted.")
  of vsYanked: StateInfo(axis: axLifecycle, gate: gRefuseNewInstalls,
    explanation: "The author withdrew this release.")
  of vsSuperseded: StateInfo(axis: axLifecycle, gate: gAllow,
    explanation: "A newer release exists.")
  of vsIncompatible: StateInfo(axis: axCompatibility, gate: gRefuseHere,
    explanation: "Does not apply to this system.")
  of vsIncompleteLineage: StateInfo(axis: axLineage, gate: gRefusePlanning,
    explanation: "An ancestor of this release is unavailable.")
  of vsStalePolicy: StateInfo(axis: axPolicy, gate: gRefuseUntilRefreshed,
    explanation: "Safety policy is out of date; refresh before installing.")
  of vsEvidenceUnavailable: StateInfo(axis: axAny, gate: gRefuseIfGating,
    explanation: "This information could not be retrieved.")
  of vsEmbargoedClaim: StateInfo(axis: axSafety, gate: gPerVerdict,
    explanation: "A protected report is under review.")

proc explanation*(s: VisibleState): string = info(s).explanation

proc isInstallable*(states: openArray[VisibleState]): bool =
  ## The single answer surfaces use to decide whether to show an install
  ## affordance at all.
  for s in states:
    if info(s).gate in {gRefuseNoAffordance, gRefuseNewInstalls, gRefuseHere,
                        gRefusePlanning, gRefuseUntilRefreshed}:
      return false
  true

proc stateForRefusal*(r: RemixRefusal): VisibleState =
  ## How a gate refusal reaches the user. Exhaustive.
  case r
  of rrBlockedByPolicy: vsBlocked
  of rrYanked: vsYanked
  of rrRevokedKey: vsRevoked
  of rrIncompleteLineage, rrLineageCycle, rrLineageTooDeep: vsIncompleteLineage
  # Everything that means "these bytes are not what they claim": a bad or
  # missing signature, an inactive key, tampering, or a malformed or
  # non-canonical record. Refused with no affordance, and not described
  # as a revocation or a verdict, because it is neither.
  # A release whose publication or blobs cannot be proven is in the same
  # place: the gate refused it, so it must never look installable.
  # `evidence-unavailable` is reserved for display items that do not gate.
  # So is one whose author key state or committed policy the source did
  # not serve in full: the gate cannot tell a clean history from a
  # withheld revocation.
  of rrNotLogged, rrMissingBlob, rrIncompleteKeyLog, rrIncompleteEvidence,
     rrInactiveKey, rrMissingAuthorSignature, rrBadSignature, rrKeyMismatch,
     rrForbiddenContent, rrDigestMismatch, rrSizeMismatch,
     rrTruncated, rrBadMagic, rrUnknownEnvelopeVersion, rrUnknownTypeId,
     rrLengthMismatch, rrOversize, rrMalformed, rrUnknownSchemaVersion,
     rrUnknownRequiredFeature, rrUnknownRecordKind, rrNonCanonical,
     rrDuplicate, rrUnsorted, rrBound, rrInvalidText, rrUnknownVocabulary,
     rrUnknownCriticalExtension, rrDanglingReference, rrUnknownAlgorithm:
    vsUnverifiable

proc stateForRefused*(v: ReleaseView): VisibleState =
  ## The state of a release the gate refused. A block on an author key is
  ## shown as revoked; one that comes from an ancestor, whatever its kind,
  ## as blocked.
  case v.cause
  of bcNone: stateForRefusal(v.refusal)
  of bcRelease, bcAncestor: vsBlocked
  of bcAuthorKey: vsRevoked

proc stateForStatement*(st: Statement): (bool, VisibleState) =
  ## The state a statement contributes, if any. Exhaustive over kinds.
  case st.kind
  of skVerdict:
    if "warn" in st.scope: (true, vsWarning) else: (false, vsUnknown)
  of skRevocation:
    # Only a verdict warns: the gate asks for no acknowledgement of this.
    # Whether a release is blocked or revoked depends on later statements,
    # its log position and its ancestors too, so only the gate's refusal
    # shows it (`stateForRefused`).
    (false, vsUnknown)
  of skYank: (true, vsYanked)
  of skWitness: (false, vsUnknown)
  of skReview: (not st.isWithdrawal, vsReviewed)
  of skVouch: (not st.isWithdrawal, vsLowConfidence)
  of skAttestedInference: (true, vsCertifiedReview)
  of skPublication, skBuildEvidence, skTestEvidence, skLogCheckpoint:
    (false, vsUnknown)

proc decisionForConflict*(c: ConflictClass): JourneyDecision =
  ## Where a composition conflict is shown. Unresolvable classes still
  ## appear at D3 — as a refusal, never as a choice.
  case c
  of ccSource, ccPatch, ccSymbol, ccPackageVersion, ccConfiguration,
     ccFileOwnership, ccService, ccPort, ccDataMigration, ccLineage:
    dConflictAcknowledgement
  of ccPermission: dCapabilityGrant
  of ccLicense, ccBlocked: dConflictAcknowledgement

proc deriveStates*(v: ReleaseView): seq[VisibleState] =
  ## All states that apply, most severe first, without duplicates.
  if v.refused:
    result.add stateForRefused(v)
  for st in v.statements:
    let (has, s) = stateForStatement(st)
    if has:
      if s notin result: result.add s
  if v.incompatibleAxis.len > 0 and vsIncompatible notin result:
    result.add vsIncompatible
  if v.missingEvidence.len > 0 and vsEvidenceUnavailable notin result:
    result.add vsEvidenceUnavailable
  if v.superseded: result.add vsSuperseded
  # A review says what was looked at and a vouch may be anybody's, so no
  # state of confidence ends the warning.
  if vsReviewed in result or vsCertifiedReview in result:
    result.keepItIf(it != vsLowConfidence)
  elif vsLowConfidence notin result: result.add vsUnknown
  result.sort(proc (a, b: VisibleState): int = cmp(ord(a), ord(b)))

proc decisionForRecordKind*(k: RecordKind): JourneyDecision =
  ## Where each record kind meets the user. Exhaustive.
  case k
  of rkManifest, rkInstallLock, rkBundleIndex: dPlanApproval
  of rkComposition: dResolutionApproval
  of rkStatement: dEvidenceReview
  of rkKeyLogEntry: dEvidenceReview

proc fixtureViews*(): seq[(string, ReleaseView)] =
  ## A named view for every situation the journeys spec names. Statements
  ## are round-tripped through the real codec, so a fixture cannot carry a
  ## statement the protocol would refuse. Used by the coverage check and as
  ## the seed of the UI fixture dataset.
  proc st(kind: StatementKind; scope: seq[string] = @[]; by = 1'u8): Statement =
    var s = Statement(kind: kind, subjectKind: sbRelease, scope: scope)
    if kind in PersonalKinds: s.issuer[0] = by
    decodeStatement(encodeStatement(s))
  result = @[
    ("new release, no evidence", ReleaseView()),
    ("one review", ReleaseView(statements: @[st(skReview, @["files"])])),
    ("one vouch", ReleaseView(statements: @[st(skVouch, @["files"])])),
    ("a review and a vouch", ReleaseView(statements: @[st(skReview, @["files"], 1),
      st(skVouch, @["files"], 2)])),
    ("attested review", ReleaseView(statements: @[st(skAttestedInference, @["files"])])),
    ("open concern", ReleaseView(statements: @[st(skVerdict, @["warn"])])),
    ("blocked by verdict", ReleaseView(refused: true, refusal: rrBlockedByPolicy,
      cause: bcRelease,
      statements: @[st(skVerdict, @["block"])])),
    ("author key revoked", ReleaseView(refused: true, refusal: rrRevokedKey,
      cause: bcAuthorKey)),
    ("author key blocked", ReleaseView(refused: true, refusal: rrBlockedByPolicy,
      cause: bcAuthorKey)),
    ("built on a revoked release", ReleaseView(refused: true, refusal: rrRevokedKey,
      cause: bcAncestor)),
    ("forged signature", ReleaseView(refused: true, refusal: rrBadSignature)),
    ("withdrawn by author", ReleaseView(statements: @[st(skYank)])),
    ("newer release exists", ReleaseView(superseded: true)),
    ("wrong platform", ReleaseView(incompatibleAxis: "platform")),
    ("ancestor missing", ReleaseView(refused: true, refusal: rrIncompleteLineage)),
    ("evidence unreachable", ReleaseView(missingEvidence: @["build report"],
      missingEvidenceGates: false)),
  ]

proc withStalePolicy*(states: seq[VisibleState]): seq[VisibleState] =
  ## Stale policy is a gate outcome (`PlanResult.stalePolicy`), not a
  ## refusal code, so surfaces add it explicitly.
  result = states
  if vsStalePolicy notin result: result.add vsStalePolicy
  result.sort(proc (a, b: VisibleState): int = cmp(ord(a), ord(b)))
