## Effective statements and the blocking predicate (spec §"Statements",
## supersession; §"Blocking"; §"Install planning (M6)", gate step 5).
##
## Supersession is decided per edge. An edge S' → S is valid when the two
## have the same kind and subject, S' is authorized as S was (a personal
## statement by its own issuer, a policy statement under the policy that
## issued S or one the trust configuration names as its successor), and
## S' is logged after S. A statement any valid edge targets is
## *displaced*, for good: a chain S0 ← S1 ← S2 displaces S0 and S1, and S0
## does not come back when S1 is displaced. Among the non-displaced policy
## statements of one kind about one subject, the latest position is in
## force. Everything here reads a verified `SecurityState`, so every
## position is a proven first leaf.
##
## A block or a warning is lifted only by a statement the issuing policy
## (or its named successor) issued; position alone never lifts it. So a
## non-displaced one stays effective unless the latest later statement of
## its kind and subject issued under that policy or a successor omits
## `block` or `warn` respectively (spec §"Statements", supersession).

import std/tables

import ./types
import ./identity
import ./verify
import ./statements
import ./keylog
import ./security

type
  Effective* = object
    ## The effective policy and personal statements of one state.
    inForce: Table[(StatementKind, SubjectKind, Digest32), (Envelope, uint64)]
    live: Table[(StatementKind, SubjectKind, Digest32), seq[(Statement, Envelope, uint64)]]
      ## Every non-displaced policy statement per kind and subject.
    trust: TrustConfig
    yanks: seq[(Envelope, uint64)]
      ## Non-displaced yanks, each by a key active as an author or
      ## maintainer of its release at its position (checked by the gate,
      ## which holds the release).
    displaced: seq[Digest32]

proc successorOf(trust: TrustConfig; earlier, later: Digest32): bool =
  if earlier == later: return true
  for (a, b) in trust.policySuccessors:
    if a == earlier and b == later: return true
  false

proc yankAuthorized(s: SecurityState; env: Envelope; pos: uint64): bool =
  ## Whether a yank is signed by its issuer alone, whose key was active as
  ## an author or maintainer at `pos` in its principal's complete key
  ## state. A yank that fails this has no effect of any kind: it withdraws
  ## nothing and displaces nothing, so a key stolen and later revoked
  ## cannot undo its owner's withdrawal.
  let st = decodeStatement(env.body)
  if verifiedSigners(env) != @[st.issuer]: return false
  let (owned, principal) = s.ownerOf(st.issuer)
  if not owned: return false
  let (complete, p) = s.completeKeyState(principal)
  complete and p.keyActiveAt(st.issuer, pos, {roleAuthor, roleMaintainer})

proc effectiveStatements*(s: SecurityState): Effective =
  ## Apply supersession over the state's policy statements and yanks.
  var all: Table[Digest32, (Statement, Envelope, uint64)]
  for (env, pos) in s.policyStatements:
    all[envelopeIdentity(env)] = (decodeStatement(env.body), env, pos)
  for (env, pos) in s.yanks:
    all[envelopeIdentity(env)] = (decodeStatement(env.body), env, pos)
  result.trust = s.trust
  var displaced: Table[Digest32, bool]
  for id, (st, _, pos) in all:
    if st.supersedes == default(Digest32) or st.supersedes notin all: continue
    let (target, _, targetPos) = all[st.supersedes]
    if st.kind != target.kind or st.subjectKind != target.subjectKind or
       st.subject != target.subject or pos <= targetPos:
      continue
    let authorized =
      if st.kind in {skVerdict, skRevocation, skModeration}:
        # Both met this client's quorum (they are in the state); the
        # policy that issued the target must be the same or name S' as its
        # successor.
        successorOf(s.trust, target.policy, st.policy)
      else:
        st.issuer == target.issuer and st.issuer != default(Digest32) and
          s.yankAuthorized(all[id][1], pos)
    if authorized:
      displaced[st.supersedes] = true
  for id, (st, env, pos) in all:
    if id in displaced:
      result.displaced.add id
      continue
    if st.kind == skYank:
      result.yanks.add (env, pos)
      continue
    let key = (st.kind, st.subjectKind, st.subject)
    result.live.mgetOrPut(key, @[]).add (st, env, pos)
    if key notin result.inForce or result.inForce[key][1] < pos:
      result.inForce[key] = (env, pos)

proc inForce*(e: Effective; kind: StatementKind; subjectKind: SubjectKind;
              subject: Digest32): (bool, Statement) =
  let key = (kind, subjectKind, subject)
  if key in e.inForce: (true, decodeStatement(e.inForce[key][0].body))
  else: (false, Statement())

proc isDisplaced*(e: Effective; id: Digest32): bool = id in e.displaced

proc standing(e: Effective; kinds: openArray[StatementKind]; subjectKind: SubjectKind;
              subject: Digest32; item: string): seq[Digest32] =
  ## Non-displaced statements whose scope has `item`, and which no later
  ## statement of their kind under their issuing policy, or a successor,
  ## has lifted by omitting it.
  for kind in kinds:
    let key = (kind, subjectKind, subject)
    if key notin e.live: continue
    for (b, env, pos) in e.live[key]:
      if item notin b.scope: continue
      var latest = pos
      var lifts = false
      for (st, _, p) in e.live[key]:
        if p > latest and successorOf(e.trust, b.policy, st.policy):
          latest = p
          lifts = item notin st.scope
      if not lifts:
        result.add envelopeIdentity(env)

proc effectiveBlocks(e: Effective; subjectKind: SubjectKind; subject: Digest32): seq[Digest32] =
  e.standing([skVerdict, skRevocation], subjectKind, subject, "block")

proc policyBlocks*(e: Effective; release: Digest32; authors: seq[Digest32]): seq[Digest32] =
  ## Blocking rules 1 and 2: every standing `verdict` or `revocation` whose
  ## scope contains `block`, about the release or about one of its author
  ## keys. Rule 3 (a revocation window) is acceptance rule 4; rules 4 and
  ## 5 (ancestors, members) hold because the gate accepts every one.
  result = e.effectiveBlocks(sbRelease, release)
  for a in authors:
    result.add e.effectiveBlocks(sbKey, a)

proc warnings*(e: Effective; release: Digest32): seq[Digest32] =
  ## Standing warnings about the release: every `verdict` whose scope
  ## contains `warn` and that its own policy, or a named successor, has not
  ## lifted. Two policies' warnings stand side by side, and the approval
  ## acknowledges each. A `revocation` does not warn.
  e.standing([skVerdict], sbRelease, release, "warn")

proc yanksOf*(e: Effective; s: SecurityState; release: Digest32;
              authors: seq[Digest32]): seq[Digest32] =
  ## Effective yanks about `release`: not displaced, issued by one of its
  ## author keys, which was active as an author or maintainer at the
  ## yank's position in its principal's complete key state.
  for (env, pos) in e.yanks:
    let st = decodeStatement(env.body)
    if st.subjectKind != sbRelease or st.subject != release: continue
    if st.issuer notin authors: continue
    if s.yankAuthorized(env, pos):
      result.add envelopeIdentity(env)
