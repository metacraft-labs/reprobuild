## Offline release acceptance (spec §"Acceptance").
##
## A release is accepted when (1) its manifest verifies, (2) it is
## included in a trusted log at a verified checkpoint, (3) at its log
## position every author key is active with the author or maintainer
## role, (4) that is what the *complete* key state of the author's
## principal shows — the key log through the head the checkpoint commits
## to, found through the committed ownership map — and (5) no blocking
## policy statement the checkpoint commits to applies.
##
## Everything here runs offline from bytes a client already holds, and
## from nothing else: the only input besides the release is a
## `SecurityState`, which only `verifySecurityState` constructs.

import std/tables

import ./types
import ./identity
import ./verify
import ./statements
import ./keylog
import ./security
import ./blocking

export security, blocking

type
  AcceptanceInput* = object
    release*: LoggedRecord
    security*: SecurityState

  Decision* = object
    accepted*: bool
    id*: ReleaseId
    reason*: RemixRefusal
    detail*: string
    blocked*: bool
      ## Whether one of §"Blocking" rules 1 to 3 refused it.
    byKey*: bool
      ## Whether that was only for an author key.

proc authorKeyAt*(s: SecurityState; author: Digest32; pos: uint64):
    (bool, RemixRefusal, string) =
  ## Acceptance rules 3 and 4 for one key at one log position: the key,
  ## found through the ownership map, is active as an author or
  ## maintainer in its principal's complete key state, with no revocation
  ## window starting at or before `pos`. Resolution authors pass the same
  ## check (§"Resolutions").
  template no(r: RemixRefusal; d: string) =
    return (false, r, d)
  let (owned, principal) = s.ownerOf(author)
  if not owned:
    no(rrMissingAuthorSignature, "no key log for author " & $KeyId(author))
  let (complete, p) = s.completeKeyState(principal)
  if not complete:
    no(rrIncompleteKeyLog, "the key log of " & $KeyId(principal) &
       " was not served through the head the checkpoint commits to")
  # Across logs (OD-10): from a log configured as a mirror, positions are
  # the mirror's while a window names the origin's, so any revocation in
  # the author's log refuses, whatever the numbers compare to.
  if s.fromMirror:
    for _, h in p.keys:
      if h.revoked:
        no(rrRevokedKey, "the author's key log holds a revocation, and positions " &
           "from a mirror are not comparable with its window; fetch from the origin")
  if author notin p.keys:
    no(rrInactiveKey, "author key " & $KeyId(author) & " was never validly added")
  if pos >= p.keys[author].windowStart:
    no(rrRevokedKey, "author key " & $KeyId(author) &
       " was revoked with a window covering position " & $pos)
  if not p.keyActiveAt(author, pos, {roleAuthor, roleMaintainer}):
    no(rrInactiveKey, "author key " & $KeyId(author) &
       " was not an active author key at position " & $pos)
  (true, rrMalformed, "")

proc acceptRelease*(input: AcceptanceInput): Decision =
  ## Never raises for a policy outcome: a refusal is a `Decision` with the
  ## reason, so callers can show why. Malformed input still raises.
  template deny(r: RemixRefusal; d: string) =
    result.reason = r
    result.detail = d
    return

  let s = input.security
  if not s.verified:
    refuse(rrForbiddenContent, "acceptance needs a verified security state")

  # 1. The manifest.
  let v = decodeAndVerify(input.release.envelopeBytes)
  result.id = v.id

  # 2. Inclusion in a trusted log.
  if not input.release.includedAt(rkManifest, Digest32(v.id), s.verifiedCheckpoint):
    deny(rrNotLogged, "inclusion proof does not verify against the checkpoint")
  let pos = input.release.index

  # 3 and 4. Each author key, looked up in the ownership map, is active in
  # the complete key state of its one principal, with no window starting
  # at or before the release's position.
  let effective = effectiveStatements(s)
  let itself = effective.policyBlocks(Digest32(v.id), @[]).len > 0
  for author in v.manifest.authors:
    let (ok, reason, detail) = s.authorKeyAt(author, pos)
    if not ok:
      result.blocked = itself or reason == rrRevokedKey
      result.byKey = result.blocked and not itself
      deny(reason, detail)

  # 5. Not blocked (§"Blocking" rules 1 and 2), over the effective
  # statements: an in-force block on the release or on an author key.
  let blocks = effective.policyBlocks(Digest32(v.id), v.manifest.authors)
  if blocks.len > 0:
    result.blocked = true
    result.byKey = not itself
    deny(rrBlockedByPolicy, "an in-force quorum statement blocks " &
         (if blocks.len == 1: "this release" else: "this release or an author key"))

  result.accepted = true
