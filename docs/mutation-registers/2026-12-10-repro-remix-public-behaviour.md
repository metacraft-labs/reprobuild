# Mutation register — `libs/repro_remix` (Remix protocol library)

**What is under test.** The public behaviour of the Remix protocol library:
the manifest and envelope codec with its text, ordering and bound rules
(`codec.nim`, `identity.nim`, `types.nim`), signature and lineage checks
(`verify.nim`, `lineage.nim`), export bundles (`bundle.nim`), the
unified-diff reader (`patchdiff.nim`), composition and its conflict classes
(`composition.nim`), the transparency log, signed statements and key logs
(`translog.nim`, `statements.nim`, `keylog.nim`), and the install gate,
policy snapshot, event aggregation, visible states and recipe lowering
(`acceptance.nim`, `install.nim`, `policy.nim`, `events.nim`, `states.nim`,
`lowering.nim`). `wire.nim` holds only type declarations and was not mutated.

**How the pass was run.** Hand-rolled: there is no mutation tool for Nim in
this repository. Each leg below replaces ONE exact substring of one source
file (the `replace` text occurs exactly once in that file), runs the module's
whole suite, records killed or survived, and restores the file **by copy
against a sha256 recorded first** — never by re-editing. A leg is *killed*
when any case of the suite fails (or the binary exits non-zero); every leg
compiled.

**How to re-measure one leg.** From the repository root, inside the dev shell:

```
cp <target> /tmp/leg.bak && sha256sum <target>          # record first
# apply the replacement below (python3 str.replace, count 1 — not a regex)
nim c --out:/tmp/leg-bin <runner>                        # see the table below
/tmp/leg-bin                                             # the named case must FAIL
cp /tmp/leg.bak <target> && sha256sum <target>           # must match the first hash
```

To run the whole suite in one compile, the pass used a runner file (not
committed; it lives under the ignored `build/` directory) that does nothing
but import every test module of the library — each module's `suite`s run at
start-up and `std/unittest` sets a non-zero exit status on any failure:

| runner | contents |
|---|---|
| `BEFORE` | `import` of the 10 test files present at the base commit (`libs/repro_remix/tests/t_*.nim` before this change) |
| `AFTER` | `import` of all 15 test files, i.e. the 10 above plus the 5 this change adds |

Any single test file can be used in place of the runner for a leg whose
killing case it contains (`nim c -r libs/repro_remix/tests/<file>.nim`).

Measured on **2026-12-10**: BEFORE against `agents` at `2075be9`, AFTER
against the same source tree with the five new test files as committed in
`0591794` (the source files under `src/` are byte-identical in both). Every
leg restored to its recorded hash. The new test files were passed through
`nimpretty` (with its `--checkEquivalent` AST check) while the AFTER pass was
starting, so at most its first leg compiled the unformatted, AST-identical
text. Without any mutation, the 15 test binaries are green at `0591794`
(134 cases), and the 10 at `2075be9` (65 cases).

The leg ids are local to this register: `Z` legs target the codec, identity
and type rules, `A` signature checks, lineage, bundles and the diff reader,
`B` composition, `C` the transparency log, statements and key logs, `D` the
install gate, policy, events, states and lowering. Each new test file covers
one of those groups.


## Summary

| pass | mutants | killed | survived | equivalent | kill rate | kill rate, equivalents excluded |
|---|---|---|---|---|---|---|
| BEFORE (10 test files) | 114 | 56 | 55 | 3 | 49.1 % | 50.5 % |
| AFTER (15 test files) | 114 | 111 | 0 | 3 | 97.4 % | 100.0 % |

Spread: `acceptance.nim` 3, `bundle.nim` 4, `codec.nim` 35, `composition.nim` 18, `events.nim` 4, `identity.nim` 6, `install.nim` 4, `keylog.nim` 7, `lineage.nim` 4, `lowering.nim` 3, `patchdiff.nim` 4, `policy.nim` 3, `statements.nim` 5, `states.nim` 3, `translog.nim` 6, `types.nim` 1, `verify.nim` 4.

## Survivors of the BEFORE pass and their disposition

| leg | mutation | disposition |
|---|---|---|
| Z01 | codec.nim:94 checkIdent admits space | killed by `t_remix_manifest_field_rules`: identifiers refuse an interior space and the DEL byte |
| Z02 | codec.nim:94 checkIdent admits DEL | killed by `t_remix_manifest_field_rules`: identifiers refuse an interior space and the DEL byte |
| Z03 | codec.nim:108 checkSpacedAscii admits doubled space | killed by `t_remix_manifest_field_rules`: spaced fields accept single spaces and refuse doubled, leading or trailing ones |
| Z04 | codec.nim:103 checkSpacedAscii admits trailing space | killed by `t_remix_manifest_field_rules`: spaced fields accept single spaces and refuse doubled, leading or trailing ones |
| Z05 | codec.nim:118 checkFreeText admits DEL | killed by `t_remix_manifest_field_rules`: free text keeps newline and tab and refuses DEL and C1 controls |
| Z07 | codec.nim:118 checkFreeText refuses tab | killed by `t_remix_manifest_field_rules`: free text keeps newline and tab and refuses DEL and C1 controls |
| Z08 | codec.nim:130 checkRevision admits uppercase hex | killed by `t_remix_manifest_field_rules`: object ids are full-width lowercase hex, 40 or 64 characters |
| Z09 | codec.nim:146 checkDigestText admits uppercase hex | killed by `t_remix_manifest_field_rules`: tree digests name a known algorithm at its own width, in lowercase |
| Z10 | codec.nim:143 checkDigestText git-sha1 width 64 | killed by `t_remix_manifest_field_rules`: tree digests name a known algorithm at its own width, in lowercase; a patch is bounded by the list its kind points into |
| Z11 | codec.nim:152 checkRemixName admits a second slash | equivalent — a slug containing a second `/` is already refused by the slug character rule ([a-z0-9._-]) with the same `invalid-text` reason, so the explicit second-slash test is redundant |
| Z13 | codec.nim:337 checkBlob admits empty blob | killed by `t_remix_manifest_field_rules`: a declared blob of zero bytes is refused |
| Z17 | codec.nim:381 patch index boundary off by one | killed by `t_remix_manifest_field_rules`: a patch index equal to the list length dangles; a patch is bounded by the list its kind points into |
| Z19 | codec.nim:383 patch strip boundary off by one | killed by `t_remix_manifest_field_rules`: patch strip admits 16 and refuses 17 |
| Z20 | codec.nim:410 test fragment boundary off by one | killed by `t_remix_manifest_field_rules`: a test naming the fragment one past the end dangles |
| Z21 | codec.nim:422 health timeout 0 admitted | killed by `t_remix_manifest_field_rules`: health check timeouts run from 1 to 3600 seconds |
| Z22 | codec.nim:422 health timeout upper boundary off by one | killed by `t_remix_manifest_field_rules`: health check timeouts run from 1 to 3600 seconds |
| Z24 | codec.nim:451 manifest with no authors admitted | killed by `t_remix_manifest_field_rules`: a manifest with no authors is refused |
| Z27 | codec.nim:483 decodeManifest drops the re-encode check | equivalent — the pinned SSZ decoder accepts only canonical encodings (booleans 0/1, exact first offset, non-decreasing offsets, list limits), so no accepted body re-encodes differently; the check is defence in depth |
| Z31 | codec.nim:578 decodeEnvelope drops the re-encode check | equivalent — every frame field is checked explicitly before the re-encode and the wrapper is decoded by the same strict SSZ decoder, so no accepted envelope re-encodes differently; the check is defence in depth |
| Z32 | codec.nim:400 configuration sort key ignores priority/operation | killed by `t_remix_manifest_field_rules`: one configurable may take contributions at different priorities |
| Z33 | codec.nim:442 dataMigration edge unchecked | killed by `t_remix_manifest_field_rules`: a data migration names both its store and its edge |
| Z39 | identity.nim:87 releaseId of a non-manifest admitted | killed by `t_remix_manifest_field_rules`: only a manifest envelope has a release id |
| Z40 | identity.nim:30 statement identity uses the release context | killed by `t_remix_manifest_field_rules`: each record kind's identity is framed by its own published context |
| Z42 | types.nim:289 ipc permission takes no scope | killed by `t_remix_manifest_field_rules`: scoped permission kinds require a scope |
| A04 | verify.nim:90 drop not-a-manifest recordKind guard in verifyManifestEnvelope (non-manifest envelope then fails later with a different reason) | killed by `t_remix_bundle_lineage_and_patch_edges`: a non-manifest envelope is refused as the wrong record kind before its body is read |
| A05 | lineage.nim:41 shift depth boundary > to >= (a lineage of exactly maxDepth is refused) | killed by `t_remix_bundle_lineage_and_patch_edges`: a lineage exactly as deep as the bound is accepted, one more is refused; the default depth bound admits a lineage of exactly that many generations |
| A09 | bundle.nim:148 drop rrDuplicate refusal for a repeated index entry (writer dedups, no test crafts a duplicate index) | killed by `t_remix_bundle_lineage_and_patch_edges`: an index that lists the same entry twice is refused as a duplicate |
| A10 | bundle.nim:180 drop bundled-blob size vs BlobRef.size check | killed by `t_remix_bundle_lineage_and_patch_edges`: a bundled blob whose size differs from the manifest's declared size is refused |
| A14 | patchdiff.nim:142 overlaps drops the insertion (oldCount==0) widening for a; insertion right before an edited line no longer conflicts | killed by `t_remix_bundle_lineage_and_patch_edges`: an insertion conflicts with an edit of the next line, from either side |
| A15 | patchdiff.nim:115 hunk body/header check ignores the old-side count (a short '-' side at EOF is accepted; existing lying-count test still hits the empty-line refusal) | killed by `t_remix_bundle_lineage_and_patch_edges`: a hunk whose old side ends early at end of input disagrees with its header |
| B01 | composition.nim:404 drop duplicate-member refusal | killed by `t_remix_composition_conflict_classes`: a release listed twice as a member is refused as a duplicate |
| B02 | composition.nim:415 drop refusal of variant setting an unexposed configurable | killed by `t_remix_composition_conflict_classes`: a variant may set only a configurable the release exposes |
| B04 | composition.nim:480 source conflict on a single revision (> -> >=) | killed by `t_remix_composition_conflict_classes`: members sharing one source revision do not conflict; different revisions do |
| B06 | composition.nim:506 exact pin vs range treated as compatible | killed by `t_remix_composition_conflict_classes`: an exact fingerprint pin against a version range is a package-version conflict |
| B07 | composition.nim:309 rangesIntersect accepts touching exclusive bounds (< -> <=) | killed by `t_remix_composition_conflict_classes`: version ranges that only touch at an excluded bound do not intersect |
| B09 | composition.nim:562 drop replace+append equal-priority config conflict | killed by `t_remix_composition_conflict_classes`: an equal-priority replace and append on one configurable conflict |
| B12 | composition.nim:349 SPDX AND evaluated as OR in licenseAdmitted | killed by `t_remix_composition_conflict_classes`: a license expression joined by AND needs every operand admitted |
| B14 | composition.nim:628 replacement value accepted for non-configuration conflicts | killed by `t_remix_composition_conflict_classes`: a replacement value resolves only a configuration conflict |
| C01 | translog.nim:143 verifyInclusion drops the sn == 0 check (accepts truncated/over-long proofs) | killed by `t_remix_transparency_and_key_log_edges`: an inclusion proof for a smaller tree does not verify a larger claimed size |
| C04 | translog.nim:177 verifyConsistency no longer binds the proof to firstRoot | killed by `t_remix_transparency_and_key_log_edges`: a consistency proof is bound to the earlier root, not only the later one; a forked earlier checkpoint is not consistent with the honest later one |
| C06 | translog.nim:56 logLeaf stops committing to the signed envelope bytes | killed by `t_remix_transparency_and_key_log_edges`: the log leaf commits to the exact signed bytes, not only the identity |
| C08 | statements.nim:196 verifyQuorum accepts non-policy statement kinds | killed by `t_remix_transparency_and_key_log_edges`: a quorum of policy keys on a non-policy statement is refused |
| C10 | statements.nim:230 checkConsistency no longer orders checkpoints (larger-first fails) | killed by `t_remix_transparency_and_key_log_edges`: checkpoints are consistent in either order |
| C11 | statements.nim:242 verifyEquivocationEvidence accepts two identical checkpoints as evidence | killed by `t_remix_transparency_and_key_log_edges`: the same checkpoint twice is not equivocation evidence |
| C13 | keylog.nim:167 activeAt ignores addedAt (key active before it was added) | killed by `t_remix_transparency_and_key_log_edges`: a key is not active before the position it was added at |
| C14 | keylog.nim:174 keyActiveAt ignores the role mask | killed by `t_remix_transparency_and_key_log_edges`: a key is active only in the roles it was given |
| C18 | keylog.nim:236 add-key of an already-known key overwrites its history (resurrects removed/revoked keys) | killed by `t_remix_transparency_and_key_log_edges`: a removed key cannot be added back to the same principal |
| D02 | acceptance.nim:88 drop missing-author-key-log refusal (author with no key log accepted) | killed by `t_remix_install_gate_policy_and_event_edges`: an author with no key log is refused as missing its author signature |
| D03 | acceptance.nim:94 quorum-signed release revocation (skRevocation + block) no longer blocks | killed by `t_remix_install_gate_policy_and_event_edges`: a quorum-signed blocking revocation of a release refuses it like a verdict |
| D04 | install.nim:128 shift stale-policy boundary > to >= (snapshot exactly maxAge old refused) | killed by `t_remix_install_gate_policy_and_event_edges`: a policy snapshot exactly max-age old still plans; one second older is stale |
| D06 | install.nim:171 drop csReady guard (non-ready composition still yields a gated plan) | killed by `t_remix_install_gate_policy_and_event_edges`: a composition that is not ready yields no plan |
| D08 | policy.nim:57 drop de-duplication in policyCommitment (duplicate ids change commitment) | killed by `t_remix_install_gate_policy_and_event_edges`: the policy commitment ignores duplicates and order |
| D10 | policy.nim:86 buildPolicySnapshot accepts a policy list that does not match the checkpoint commitment (withheld revocation) | killed by `t_remix_install_gate_policy_and_event_edges`: a policy list that withholds a committed statement is refused |
| D12 | events.nim:165 shift burst-cap boundary > to >= (day exactly at bound recorded as correction) | killed by `t_remix_install_gate_policy_and_event_edges`: a day exactly at the burst bound is not capped; one above is capped and recorded |
| D13 | events.nim:130 retractions applied without eligibility check | killed by `t_remix_install_gate_policy_and_event_edges`: a retraction whose eligibility does not verify withdraws nothing |
| D15 | states.nim:215 low-confidence rule shifted to two reviews (one review shows reviewed) | killed by `t_remix_install_gate_policy_and_event_edges`: one review is low confidence; two reviews are reviewed |
| D16 | states.nim:180 block moderation statement contributes no visible state | killed by `t_remix_install_gate_policy_and_event_edges`: a blocking moderation statement shows the release as blocked |
| D19 | lowering.nim:140 drop patch-blob digest check (substituted blob written as patch) | killed by `t_remix_install_gate_policy_and_event_edges`: a patch blob whose bytes do not match its digest is refused when lowering |

**Bugs found:** none. Every survivor was either a gap in the suite (now closed) or equivalent; no survivor showed production code contradicting its documented behaviour.

## Legs

Every leg, grouped by target file: the exact text replaced (`⏎` marks a newline inside it), the replacement, and the case(s) that went red in each pass.


### `libs/repro_remix/src/repro_remix/codec.nim`

#### Z01 — checkIdent admits space

* **line** 94
* **replace** `if ord(c) < 0x21 or ord(c) > 0x7e:`
* **with** `if ord(c) < 0x20 or ord(c) > 0x7e:`
* **before** **survived**
* **after** killed — identifiers refuse an interior space and the DEL byte

#### Z02 — checkIdent admits DEL

* **line** 94
* **replace** `if ord(c) < 0x21 or ord(c) > 0x7e:`
* **with** `if ord(c) < 0x21 or ord(c) > 0x7f:`
* **before** **survived**
* **after** killed — identifiers refuse an interior space and the DEL byte

#### Z03 — checkSpacedAscii admits doubled space

* **line** 108
* **replace** `if c == ' ' and i > 0 and s[i - 1] == ' ':`
* **with** `if false:`
* **before** **survived**
* **after** killed — spaced fields accept single spaces and refuse doubled, leading or trailing ones

#### Z04 — checkSpacedAscii admits trailing space

* **line** 103
* **replace** `if s[0] == ' ' or s[^1] == ' ':`
* **with** `if s[0] == ' ':`
* **before** **survived**
* **after** killed — spaced fields accept single spaces and refuse doubled, leading or trailing ones

#### Z05 — checkFreeText admits DEL

* **line** 118
* **replace** `v == 0x7f or`
* **with** `false or`
* **before** **survived**
* **after** killed — free text keeps newline and tab and refuses DEL and C1 controls

#### Z06 — checkFreeText admits C1 controls

* **line** 119
* **replace** `(v >= 0x80 and v < 0xa0)`
* **with** `false`
* **before** killed — free text must be valid UTF-8 without control characters
* **after** killed — free text must be valid UTF-8 without control characters; free text keeps newline and tab and refuses DEL and C1 controls

#### Z07 — checkFreeText refuses tab

* **line** 118
* **replace** `v != 0x0a and v != 0x09`
* **with** `v != 0x0a`
* **before** **survived**
* **after** killed — free text keeps newline and tab and refuses DEL and C1 controls

#### Z08 — checkRevision admits uppercase hex

* **line** 130
* **replace** `if s.len notin [40, 64] or not isLowerHex(s):`
* **with** `if s.len notin [40, 64]:`
* **before** **survived**
* **after** killed — object ids are full-width lowercase hex, 40 or 64 characters

#### Z09 — checkDigestText admits uppercase hex

* **line** 146
* **replace** `if hex.len != width or not isLowerHex(hex):`
* **with** `if hex.len != width:`
* **before** **survived**
* **after** killed — tree digests name a known algorithm at its own width, in lowercase

#### Z10 — checkDigestText git-sha1 width 64

* **line** 143
* **replace** `of "git-sha1": 40`
* **with** `of "git-sha1": 64`
* **before** **survived**
* **after** killed — tree digests name a known algorithm at its own width, in lowercase; a patch is bounded by the list its kind points into

#### Z11 — checkRemixName admits a second slash

* **line** 152
* **replace** `s.find('/', slash + 1) >= 0`
* **with** `false`
* **before** **equivalent** — a slug containing a second `/` is already refused by the slug character rule ([a-z0-9._-]) with the same `invalid-text` reason, so the explicit second-slash test is redundant
* **after** **equivalent** — a slug containing a second `/` is already refused by the slug character rule ([a-z0-9._-]) with the same `invalid-text` reason, so the explicit second-slash test is redundant

#### Z12 — checkRemixName admits leading punctuation

* **line** 155
* **replace** `if part[0] notin {'a'..'z', '0'..'9'}:`
* **with** `if part[0] notin {'a'..'z', '0'..'9', '.', '_', '-'}:`
* **before** killed — traversal-shaped and non-ASCII names are refused
* **after** killed — traversal-shaped and non-ASCII names are refused; remix name parts must start with a lowercase letter or digit

#### Z13 — checkBlob admits empty blob

* **line** 337
* **replace** `if b.size == 0:`
* **with** `if false:`
* **before** **survived**
* **after** killed — a declared blob of zero bytes is refused

#### Z14 — checkBlob size bound off by one

* **line** 339
* **replace** `if b.size > maxSize:`
* **with** `if b.size > maxSize + 1:`
* **before** killed — oversized fields and declared sizes are refused
* **after** killed — oversized fields and declared sizes are refused

#### Z15 — assets use the generic blob bound

* **line** 429
* **replace** `checkBlob(b, "assets[" & $i & "]", MaxAssetBytes)`
* **with** `checkBlob(b, "assets[" & $i & "]")`
* **before** killed — oversized fields and declared sizes are refused
* **after** killed — oversized fields and declared sizes are refused

#### Z16 — exact-fingerprint target may carry a range

* **line** 353
* **replace** `if t.constraint.len != 0:`
* **with** `if false:`
* **before** killed — ambiguity: unsorted, duplicate and non-canonical encodings
* **after** killed — ambiguity: unsorted, duplicate and non-canonical encodings

#### Z17 — patch index boundary off by one

* **line** 381
* **replace** `if int(p.appliesToIndex) >= bound:`
* **with** `if int(p.appliesToIndex) > bound:`
* **before** **survived**
* **after** killed — a patch index equal to the list length dangles; a patch is bounded by the list its kind points into

#### Z18 — patch bound uses the other list

* **line** 380
* **replace** `(if p.appliesToKind == ptTarget: m.targets.len else: m.sources.len)`
* **with** `(if p.appliesToKind == ptTarget: m.sources.len else: m.targets.len)`
* **before** killed — the unmodified fixture is accepted (positive control); frame-level corruption is refused before decoding; unknown schema versions, feature bits and record kinds fail closed; ambiguity: unsorted, duplicate and non-canonical encodings; oversized fields and declared sizes are refused; unknown vocabulary and forbidden contributions are refused; unknown critical extensions refuse; unknown non-critical ones are kept; malformed signatures are refused; every byte-level mutation ends in a refusal or a verified identical release
* **after** killed — the unmodified fixture is accepted (positive control); frame-level corruption is refused before decoding; unknown schema versions, feature bits and record kinds fail closed; ambiguity: unsorted, duplicate and non-canonical encodings; oversized fields and declared sizes are refused; unknown vocabulary and forbidden contributions are refused; unknown critical extensions refuse; unknown non-critical ones are kept; malformed signatures are refused; every byte-level mutation ends in a refusal or a verified identical release; a two-author manifest verifies only with exactly its authors' signatures;

#### Z19 — patch strip boundary off by one

* **line** 383
* **replace** `if p.strip > MaxPatchStrip:`
* **with** `if p.strip >= MaxPatchStrip:`
* **before** **survived**
* **after** killed — patch strip admits 16 and refuses 17

#### Z20 — test fragment boundary off by one

* **line** 410
* **replace** `if int(t.fragment) >= m.graphFragments.len:`
* **with** `if int(t.fragment) > m.graphFragments.len:`
* **before** **survived**
* **after** killed — a test naming the fragment one past the end dangles

#### Z21 — health timeout 0 admitted

* **line** 422
* **replace** `if h.timeoutSeconds == 0 or h.timeoutSeconds > MaxHealthTimeoutSeconds:`
* **with** `if h.timeoutSeconds > MaxHealthTimeoutSeconds:`
* **before** **survived**
* **after** killed — health check timeouts run from 1 to 3600 seconds

#### Z22 — health timeout upper boundary off by one

* **line** 422
* **replace** `if h.timeoutSeconds == 0 or h.timeoutSeconds > MaxHealthTimeoutSeconds:`
* **with** `if h.timeoutSeconds == 0 or h.timeoutSeconds >= MaxHealthTimeoutSeconds:`
* **before** **survived**
* **after** killed — health check timeouts run from 1 to 3600 seconds

#### Z23 — scopeless permission may carry a scope

* **line** 435
* **replace** `elif p.scope.len != 0:`
* **with** `elif false:`
* **before** killed — unknown vocabulary and forbidden contributions are refused
* **after** killed — unknown vocabulary and forbidden contributions are refused

#### Z24 — manifest with no authors admitted

* **line** 451
* **replace** `if m.authors.len == 0:`
* **with** `if false:`
* **before** **survived**
* **after** killed — a manifest with no authors is refused

#### Z25 — critical/non-critical extension rule inverted

* **line** 457
* **replace** `if e.critical and e.id notin KnownExtensions:`
* **with** `if not e.critical and e.id notin KnownExtensions:`
* **before** killed — unknown critical extensions refuse; unknown non-critical ones are kept; a signed manifest round-trips byte-for-byte and verifies offline; equivalent manifests serialize identically; signatures are not part of the release identity; every semantically material field and blob changes the identity; a required-feature bit is part of the identity; lineage preserves every ancestor once, in deterministic order
* **after** killed — unknown critical extensions refuse; unknown non-critical ones are kept; a signed manifest round-trips byte-for-byte and verifies offline; equivalent manifests serialize identically; signatures are not part of the release identity; every semantically material field and blob changes the identity; a required-feature bit is part of the identity; lineage preserves every ancestor once, in deterministic order

#### Z26 — sorted lists admit duplicates

* **line** 79
* **replace** `    if c == 0:⏎      refuse(rrDuplicate`
* **with** `    if false:⏎      refuse(rrDuplicate`
* **before** killed — ambiguity: unsorted, duplicate and non-canonical encodings
* **after** killed — ambiguity: unsorted, duplicate and non-canonical encodings; one configurable may take contributions at different priorities

#### Z27 — decodeManifest drops the re-encode check

* **line** 483
* **replace** `if again != @body:`
* **with** `if false:`
* **before** **equivalent** — the pinned SSZ decoder accepts only canonical encodings (booleans 0/1, exact first offset, non-decreasing offsets, list limits), so no accepted body re-encodes differently; the check is defence in depth
* **after** **equivalent** — the pinned SSZ decoder accepts only canonical encodings (booleans 0/1, exact first offset, non-decreasing offsets, list limits), so no accepted body re-encodes differently; the check is defence in depth

#### Z28 — unknown required feature bits admitted

* **line** 564
* **replace** `if (w.requiredFeatures and not RemixKnownFeatures) != 0:`
* **with** `if false:`
* **before** killed — unknown schema versions, feature bits and record kinds fail closed; every committed vector reproduces exactly; the unmodified bundle survives a mutation sweep only unchanged
* **after** killed — unknown schema versions, feature bits and record kinds fail closed; every committed vector reproduces exactly; the unmodified bundle survives a mutation sweep only unchanged

#### Z29 — frame oversize check dropped

* **line** 553
* **replace** `if length > MaxFrameBytes:`
* **with** `if false:`
* **before** killed — frame-level corruption is refused before decoding
* **after** killed — frame-level corruption is refused before decoding

#### Z30 — signature value length unchecked

* **line** 514
* **replace** `if s.publicKey.len != 65 or s.value.len != 64:`
* **with** `if s.publicKey.len != 65:`
* **before** killed — malformed signatures are refused
* **after** killed — malformed signatures are refused

#### Z31 — decodeEnvelope drops the re-encode check

* **line** 578
* **replace** `if encodeEnvelope(result) != @bytes:`
* **with** `if false:`
* **before** **equivalent** — every frame field is checked explicitly before the re-encode and the wrapper is decoded by the same strict SSZ decoder, so no accepted envelope re-encodes differently; the check is defence in depth
* **after** **equivalent** — every frame field is checked explicitly before the re-encode and the wrapper is decoded by the same strict SSZ decoder, so no accepted envelope re-encodes differently; the check is defence in depth

#### Z32 — configuration sort key ignores priority/operation

* **line** 400
* **replace** `toBytes(c.configurable) & @[0'u8, byte(ord(c.priority)), byte(ord(c.operation))]`
* **with** `toBytes(c.configurable)`
* **before** **survived**
* **after** killed — one configurable may take contributions at different priorities

#### Z33 — dataMigration edge unchecked

* **line** 442
* **replace** `checkIdent(d.edge, "dataMigrations[" & $i & "].edge")`
* **with** `discard`
* **before** **survived**
* **after** killed — a data migration names both its store and its edge

#### Z34 — decodeManifest body size check dropped

* **line** 473
* **replace** `if body.len > MaxBodyBytes:`
* **with** `if false:`
* **before** killed — oversized fields and declared sizes are refused
* **after** killed — oversized fields and declared sizes are refused

#### Z35 — frame type id unchecked

* **line** 550
* **replace** `if getU16(bytes, 6) != RemixEnvelopeTypeId:`
* **with** `if false:`
* **before** killed — frame-level corruption is refused before decoding
* **after** killed — frame-level corruption is refused before decoding


### `libs/repro_remix/src/repro_remix/identity.nim`

#### Z36 — record identity omits requiredFeatures

* **line** 72
* **replace** `    h.putU16Le(schemaVersion)⏎    h.putU32Le(requiredFeatures)`
* **with** `    h.putU16Le(schemaVersion)`
* **before** killed — every committed vector reproduces exactly; a required-feature bit is part of the identity
* **after** killed — every committed vector reproduces exactly; a required-feature bit is part of the identity; each record kind's identity is framed by its own published context

#### Z37 — keyId omits the algorithm tag

* **line** 94
* **replace** `KeyId(domainDigest(KeyContext, @[byte(ord(algorithm))], @publicKey))`
* **with** `KeyId(domainDigest(KeyContext, @publicKey))`
* **before** killed — every committed vector reproduces exactly
* **after** killed — every committed vector reproduces exactly

#### Z38 — signing message is the bare identity

* **line** 100
* **replace** `@(domainDigest(SignatureContext, @identity))`
* **with** `@identity`
* **before** killed — every committed vector reproduces exactly
* **after** killed — every committed vector reproduces exactly

#### Z39 — releaseId of a non-manifest admitted

* **line** 87
* **replace** `if env.recordKind != rkManifest:`
* **with** `if false:`
* **before** **survived**
* **after** killed — only a manifest envelope has a release id

#### Z40 — statement identity uses the release context

* **line** 30
* **replace** `of rkStatement: StatementContext`
* **with** `of rkStatement: ReleaseContext`
* **before** **survived**
* **after** killed — each record kind's identity is framed by its own published context

#### Z41 — toHex high nibble wrong

* **line** 112
* **replace** `result[2 * i] = hexChars[int(b shr 4)]`
* **with** `result[2 * i] = hexChars[int(b and 0x0f)]`
* **before** killed — every committed vector reproduces exactly
* **after** killed — every committed vector reproduces exactly; digests print as 64 lowercase hex characters, high nibble first


### `libs/repro_remix/src/repro_remix/types.nim`

#### Z42 — ipc permission takes no scope

* **line** 289
* **replace** `kind in {pkFilesystemRead, pkFilesystemWrite, pkDevice, pkIpc,`
* **with** `kind in {pkFilesystemRead, pkFilesystemWrite, pkDevice,`
* **before** **survived**
* **after** killed — scoped permission kinds require a scope


### `libs/repro_remix/src/repro_remix/verify.nim`

#### A01 — drop key-hashes-to-keyId check in verifiedSigners

* **line** 54
* **replace** `    if Digest32(keyId(s.algorithm, s.publicKey)) != s.keyId:⏎`
* **with** `    if false:⏎`
* **before** killed — malformed signatures are refused
* **after** killed — malformed signatures are refused; a signature carrying another key than its key id names is a key mismatch

#### A02 — drop refusal of signers outside the required set

* **line** 78
* **replace** `    if s notin required:⏎`
* **with** `    if false:⏎`
* **before** killed — malformed signatures are refused; a signed resolution artifact settles the conflicts and is attributable
* **after** killed — malformed signatures are refused; a two-author manifest verifies only with exactly its authors' signatures; a signed resolution artifact settles the conflicts and is attributable

#### A03 — drop refusal when a required signer has not signed

* **line** 81
* **replace** `    if a notin signed:⏎`
* **with** `    if false:⏎`
* **before** killed — malformed signatures are refused; a signed resolution artifact settles the conflicts and is attributable; every committed vector reproduces exactly
* **after** killed — malformed signatures are refused; a two-author manifest verifies only with exactly its authors' signatures; a signed resolution artifact settles the conflicts and is attributable; every committed vector reproduces exactly

#### A04 — drop not-a-manifest recordKind guard in verifyManifestEnvelope (non-manifest envelope then fails later with a different reason)

* **line** 90
* **replace** `  if env.recordKind != rkManifest:⏎`
* **with** `  if false:⏎`
* **before** **survived**
* **after** killed — a non-manifest envelope is refused as the wrong record kind before its body is read


### `libs/repro_remix/src/repro_remix/lineage.nim`

#### A05 — shift depth boundary > to >= (a lineage of exactly maxDepth is refused)

* **line** 41
* **replace** `    if depth > maxDepth:⏎`
* **with** `    if depth >= maxDepth:⏎`
* **before** **survived**
* **after** killed — a lineage exactly as deep as the bound is accepted, one more is refused; the default depth bound admits a lineage of exactly that many generations

#### A06 — drop cycle refusal in walkLineage

* **line** 50
* **replace** `      if pid in onPath:⏎`
* **with** `      if false:⏎`
* **before** killed — lineage cycles and excessive depth are refused, not followed
* **after** killed — lineage cycles and excessive depth are refused, not followed; a release listing itself or a descendant as parent is a cycle

#### A07 — drop onPath.excl so a diamond's shared ancestor is misreported as a cycle

* **line** 57
* **replace** `    onPath.excl id⏎`
* **with** `    discard id⏎`
* **before** killed — lineage preserves every ancestor once, in deterministic order
* **after** killed — a diamond's shared ancestor is listed once and is not a cycle; lineage preserves every ancestor once, in deterministic order

#### A08 — isAncestor always returns false

* **line** 74
* **replace** `      return true⏎`
* **with** `      return false⏎`
* **before** killed — composing a release with its own ancestor is a lineage conflict; lineage preserves every ancestor once, in deterministic order
* **after** killed — a diamond's shared ancestor is listed once and is not a cycle; composing a release with its own ancestor is a lineage conflict; lineage preserves every ancestor once, in deterministic order


### `libs/repro_remix/src/repro_remix/bundle.nim`

#### A09 — drop rrDuplicate refusal for a repeated index entry (writer dedups, no test crafts a duplicate index)

* **line** 148
* **replace** `      if c == 0: refuse(`
* **with** `      if false: refuse(`
* **before** **survived**
* **after** killed — an index that lists the same entry twice is refused as a duplicate

#### A10 — drop bundled-blob size vs BlobRef.size check

* **line** 180
* **replace** `          if uint64(e.bytes.len) != r.size:⏎`
* **with** `          if false:⏎`
* **before** **survived**
* **after** killed — a bundled blob whose size differs from the manifest's declared size is refused

#### A11 — drop refusal of trailing uncovered data bytes

* **line** 163
* **replace** `  if expectOffset != dataLen:⏎`
* **with** `  if false:⏎`
* **before** killed — truncation, trailing bytes and a lying index are refused
* **after** killed — data bytes after the last indexed entry are refused; truncation, trailing bytes and a lying index are refused

#### A12 — drop missing-blob completeness refusal

* **line** 184
* **replace** `      if not found:⏎`
* **with** `      if false:⏎`
* **before** killed — every committed vector reproduces exactly; a missing or resized blob makes the bundle incomplete
* **after** killed — a manifest whose referenced blob is absent makes the bundle incomplete; every committed vector reproduces exactly; a missing or resized blob makes the bundle incomplete


### `libs/repro_remix/src/repro_remix/patchdiff.nim`

#### A13 — overlaps no longer treats touching ranges as conflicting

* **line** 144
* **replace** `  not (aEnd + 1 < b.oldStart or bEnd + 1 < a.oldStart)`
* **with** `  not (aEnd < b.oldStart or bEnd < a.oldStart)`
* **before** killed — conflicting members need an explicit resolution and install nothing until then; a signed resolution artifact settles the conflicts and is attributable; resolutions cannot be unused, misdirected or smuggle extra changes; hunk overlap treats touching ranges as conflicting
* **after** killed — an insertion conflicts with an edit of the next line, from either side; edits of adjacent lines conflict, edits one line apart do not; a replacement value resolves only a configuration conflict; conflicting members need an explicit resolution and install nothing until then; a signed resolution artifact settles the conflicts and is attributable; resolutions cannot be unused, misdirected or smuggle extra changes; hunk overlap treats touching ranges as conflicting

#### A14 — overlaps drops the insertion (oldCount==0) widening for a; insertion right before an edited line no longer conflicts

* **line** 142
* **replace** `  let aEnd = a.oldStart + max(a.oldCount, 1) - 1⏎`
* **with** `  let aEnd = a.oldStart + a.oldCount - 1⏎`
* **before** **survived**
* **after** killed — an insertion conflicts with an edit of the next line, from either side

#### A15 — hunk body/header check ignores the old-side count (a short '-' side at EOF is accepted; existing lying-count test still hits the empty-line refusal)

* **line** 115
* **replace** `        if seenOld != oc or seenNew != nc:⏎`
* **with** `        if seenNew != nc:⏎`
* **before** **survived**
* **after** killed — a hunk whose old side ends early at end of input disagrees with its header

#### A16 — stripPath stops refusing '..' components (path traversal)

* **line** 52
* **replace** `    if part == ".." or part == "." or part.len == 0:⏎`
* **with** `    if part == "." or part.len == 0:⏎`
* **before** killed — traversal, absolute paths, renames, creation and lying counts are refused
* **after** killed — a '..' component anywhere in the stripped path is refused; traversal, absolute paths, renames, creation and lying counts are refused


### `libs/repro_remix/src/repro_remix/composition.nim`

#### B01 — drop duplicate-member refusal

* **line** 404
* **replace** `    if members[i - 1].release.id == members[i].release.id:`
* **with** `    if false:`
* **before** **survived**
* **after** killed — a release listed twice as a member is refused as a duplicate

#### B02 — drop refusal of variant setting an unexposed configurable

* **line** 415
* **replace** `      if not exposed:`
* **with** `      if false:`
* **before** **survived**
* **after** killed — a variant may set only a configurable the release exposes

#### B03 — ignore blocked/revoked author keys

* **line** 459
* **replace** `    if input.isBlocked(Digest32(k)): blocked = true`
* **with** `    if false: blocked = true`
* **before** killed — a blocked member or ancestor refuses the composition and cannot be resolved
* **after** killed — a blocked member or ancestor refuses the composition and cannot be resolved

#### B04 — source conflict on a single revision (> -> >=)

* **line** 480
* **replace** `    if revs.len > 1:`
* **with** `    if revs.len >= 1:`
* **before** **survived**
* **after** killed — members sharing one source revision do not conflict; different revisions do

#### B05 — exact-fingerprint pins compatible iff different (== -> !=)

* **line** 500
* **replace** `          compatible = ta.original.interfaceFingerprint == tb.original.interfaceFingerprint`
* **with** `          compatible = ta.original.interfaceFingerprint != tb.original.interfaceFingerprint`
* **before** killed — compatible members compose to one identity and one plan in every order; conflicting members need an explicit resolution and install nothing until then; a signed resolution artifact settles the conflicts and is attributable; two members' patches are written in plan order and applied idempotently
* **after** killed — members sharing one source revision do not conflict; different revisions do; an exact fingerprint pin against a version range is a package-version conflict; a replacement value resolves only a configuration conflict; an unresolvable conflict refuses the composition even beside open resolvable ones; compatible members compose to one identity and one plan in every order; conflicting members need an explicit resolution and install nothing until then; a signed resolution artifact settles the conflicts and is attributable; two members' patches are written in plan order and applied idempotently

#### B06 — exact pin vs range treated as compatible

* **line** 506
* **replace** `          # catalog's version of that fingerprint; refuse to guess.⏎          compatible = false`
* **with** `          # catalog's version of that fingerprint; refuse to guess.⏎          compatible = true`
* **before** **survived**
* **after** killed — an exact fingerprint pin against a version range is a package-version conflict

#### B07 — rangesIntersect accepts touching exclusive bounds (< -> <=)

* **line** 309
* **replace** `  c < 0 or (c == 0 and lo.inclusive and hi.inclusive)`
* **with** `  c <= 0 or (c == 0 and lo.inclusive and hi.inclusive)`
* **before** **survived**
* **after** killed — version ranges that only touch at an excluded bound do not intersect

#### B08 — equal-priority config clash check inverted

* **line** 558
* **replace** `        if ca.priority == cb.priority:`
* **with** `        if ca.priority != cb.priority:`
* **before** killed — conflicting members need an explicit resolution and install nothing until then; a signed resolution artifact settles the conflicts and is attributable
* **after** killed — an equal-priority replace and append on one configurable conflict; a replacement value resolves only a configuration conflict; conflicting members need an explicit resolution and install nothing until then; a signed resolution artifact settles the conflicts and is attributable

#### B09 — drop replace+append equal-priority config conflict

* **line** 562
* **replace** `          if ca.operation != cb.operation:`
* **with** `          if false:`
* **before** **survived**
* **after** killed — an equal-priority replace and append on one configurable conflict

#### B10 — data-migration conflict needs 3 migrators (> 1 -> > 2)

* **line** 576
* **replace** `    if ms.len > 1:`
* **with** `    if ms.len > 2:`
* **before** killed — sources, versions, migrations, permissions and licenses are classified
* **after** killed — an unresolvable conflict refuses the composition even beside open resolvable ones; sources, versions, migrations, permissions and licenses are classified

#### B11 — permission conflict on granted instead of ungranted

* **line** 585
* **replace** `      if (p.kind, p.scope) notin granted:`
* **with** `      if (p.kind, p.scope) in granted:`
* **before** killed — compatible members compose to one identity and one plan in every order; sources, versions, migrations, permissions and licenses are classified
* **after** killed — an unresolvable conflict refuses the composition even beside open resolvable ones; compatible members compose to one identity and one plan in every order; sources, versions, migrations, permissions and licenses are classified

#### B12 — SPDX AND evaluated as OR in licenseAdmitted

* **line** 349
* **replace** `      result = result and r`
* **with** `      result = result or r`
* **before** **survived**
* **after** killed — a license expression joined by AND needs every operand admitted

#### B13 — replacement patch may touch two files

* **line** 625
* **replace** `          if files.len != 1 or files[0].path`
* **with** `          if files.len > 2 or files[0].path`
* **before** killed — resolutions cannot be unused, misdirected or smuggle extra changes
* **after** killed — resolutions cannot be unused, misdirected or smuggle extra changes

#### B14 — replacement value accepted for non-configuration conflicts

* **line** 628
* **replace** `          if c.class != ccConfiguration:`
* **with** `          if false:`
* **before** **survived**
* **after** killed — a replacement value resolves only a configuration conflict

#### B15 — drop refusal of unused resolutions

* **line** 633
* **replace** `    if not u:`
* **with** `    if false:`
* **before** killed — resolutions cannot be unused, misdirected or smuggle extra changes
* **after** killed — resolutions cannot be unused, misdirected or smuggle extra changes

#### B16 — drop break: later open resolvable conflict downgrades csRefused to csNeedsResolution

* **line** 651
* **replace** `        result.status = csRefused⏎        break⏎`
* **with** `        result.status = csRefused⏎`
* **before** killed — a blocked member or ancestor refuses the composition and cannot be resolved; sources, versions, migrations, permissions and licenses are classified
* **after** killed — a license expression joined by AND needs every operand admitted; an unresolvable conflict refuses the composition even beside open resolvable ones; a blocked member or ancestor refuses the composition and cannot be resolved; sources, versions, migrations, permissions and licenses are classified

#### B17 — droppedBy keeps the rejected member and drops the selected one

* **line** 672
* **replace** `        of rsSelectMember: return r.selected != mid`
* **with** `        of rsSelectMember: return r.selected == mid`
* **before** killed — a signed resolution artifact settles the conflicts and is attributable
* **after** killed — a signed resolution artifact settles the conflicts and is attributable

#### B18 — plan.ancestors includes members themselves

* **line** 660
* **replace** `    if a notin memberIds: anc.add a`
* **with** `    anc.add a`
* **before** killed — composing a release with its own ancestor is a lineage conflict
* **after** killed — composing a release with its own ancestor is a lineage conflict


### `libs/repro_remix/src/repro_remix/translog.nim`

#### C01 — verifyInclusion drops the sn == 0 check (accepts truncated/over-long proofs)

* **line** 143
* **replace** `  sn == 0 and r == root`
* **with** `  r == root`
* **before** **survived**
* **after** killed — an inclusion proof for a smaller tree does not verify a larger claimed size

#### C02 — verifyInclusion swaps hashNode operands for left siblings

* **line** 134
* **replace** `r = hashNode(p, r)`
* **with** `r = hashNode(r, p)`
* **before** killed — two members' patches are written in plan order and applied idempotently; items lowering cannot yet express are reported, not dropped
* **after** killed — a policy snapshot exactly max-age old still plans; one second older is stale; a release logged at the first compromised position is refused as revoked; an author with no key log is refused as missing its author signature; a quorum-signed blocking revocation of a release refuses it like a verdict; a composition that is not ready yields no plan; a policy list that withholds a committed statement is refused; a patch blob whose bytes do not match its digest is refused when lowering; two members' patches are written in plan order and applied idempotently; items lowering cannot yet express are repor

#### C03 — verifyConsistency accepts equal-size checkpoints with different roots

* **line** 150
* **replace** `return proof.len == 0 and firstRoot == secondRoot`
* **with** `return proof.len == 0`
* **before** killed — equivocation is detectable and the evidence is self-verifying; every inclusion and consistency proof verifies, and every tampered one fails
* **after** killed — equivocation is detectable and the evidence is self-verifying; every inclusion and consistency proof verifies, and every tampered one fails

#### C04 — verifyConsistency no longer binds the proof to firstRoot

* **line** 177
* **replace** `fr == firstRoot and sr == secondRoot and sn == 0`
* **with** `sr == secondRoot and sn == 0`
* **before** **survived**
* **after** killed — a consistency proof is bound to the earlier root, not only the later one; a forked earlier checkpoint is not consistent with the honest later one

#### C05 — inclusionPath boundary shift (wrong proofs when m == k)

* **line** 90
* **replace** `if m < k:`
* **with** `if m <= k:`
* **before** killed — every committed vector reproduces exactly; two members' patches are written in plan order and applied idempotently; items lowering cannot yet express are reported, not dropped
* **after** killed — every committed vector reproduces exactly; a policy snapshot exactly max-age old still plans; one second older is stale; a release logged at the first compromised position is refused as revoked; an author with no key log is refused as missing its author signature; a quorum-signed blocking revocation of a release refuses it like a verdict; a composition that is not ready yields no plan; a policy list that withholds a committed statement is refused; a patch blob whose bytes do not match its digest is refused when lowering; two members' patches are written in plan order and applied idempotently;

#### C06 — logLeaf stops committing to the signed envelope bytes

* **line** 56
* **replace** `for b in d: result.add b`
* **with** `discard d`
* **before** **survived**
* **after** killed — the log leaf commits to the exact signed bytes, not only the identity


### `libs/repro_remix/src/repro_remix/statements.nim`

#### C07 — verifyQuorum accepts one signature short of the threshold

* **line** 203
* **replace** `if count < threshold:`
* **with** `if count + 1 < threshold:`
* **before** killed — checkpoints, inclusion proofs and policy quorum are enforced
* **after** killed — checkpoints, inclusion proofs and policy quorum are enforced

#### C08 — verifyQuorum accepts non-policy statement kinds

* **line** 196
* **replace** `if result.kind notin {skVerdict, skRevocation, skModeration}:`
* **with** `if false:`
* **before** **survived**
* **after** killed — a quorum of policy keys on a non-policy statement is refused

#### C09 — verifyCheckpoint accepts a checkpoint from an untrusted log key

* **line** 216
* **replace** `if st.subject notin trustedLogKeys:`
* **with** `if false:`
* **before** killed — checkpoints, inclusion proofs and policy quorum are enforced
* **after** killed — checkpoints, inclusion proofs and policy quorum are enforced

#### C10 — checkConsistency no longer orders checkpoints (larger-first fails)

* **line** 230
* **replace** `if lo.treeSize > hi.treeSize: swap(lo, hi)`
* **with** `if false: swap(lo, hi)`
* **before** **survived**
* **after** killed — checkpoints are consistent in either order

#### C11 — verifyEquivocationEvidence accepts two identical checkpoints as evidence

* **line** 242
* **replace** `a.logKey == b.logKey and a.treeSize == b.treeSize and a.rootHash != b.rootHash`
* **with** `a.logKey == b.logKey and a.treeSize == b.treeSize`
* **before** **survived**
* **after** killed — the same checkpoint twice is not equivocation evidence


### `libs/repro_remix/src/repro_remix/keylog.nim`

#### C12 — activeAt ignores removal (removed keys stay active)

* **line** 167
* **replace** `pos >= h.addedAt and pos < h.removedAt and (not h.revoked or pos < h.compromisedFrom)`
* **with** `pos >= h.addedAt and (not h.revoked or pos < h.compromisedFrom)`
* **before** killed — a valid release chain verifies offline, and survives key rotation
* **after** killed — a valid release chain verifies offline, and survives key rotation; a removed key cannot be added back to the same principal

#### C13 — activeAt ignores addedAt (key active before it was added)

* **line** 167
* **replace** `pos >= h.addedAt and pos < h.removedAt and (not h.revoked or pos < h.compromisedFrom)`
* **with** `pos < h.removedAt and (not h.revoked or pos < h.compromisedFrom)`
* **before** **survived**
* **after** killed — a key is not active before the position it was added at

#### C14 — keyActiveAt ignores the role mask

* **line** 174
* **replace** `h.activeAt(pos) and (h.roles * anyOf) != {}`
* **with** `h.activeAt(pos)`
* **before** **survived**
* **after** killed — a key is active only in the roles it was given

#### C15 — add-key no longer requires proof of possession

* **line** 227
* **replace** `if e.operation == klAddKey and not possession:`
* **with** `if false:`
* **before** killed — a key cannot be added without proving possession, nor grafted between principals
* **after** killed — a key cannot be added without proving possession, nor grafted between principals

#### C16 — recovery quorum off by one (one key short accepted)

* **line** 229
* **replace** `recovery < result.recoveryThreshold)`
* **with** `recovery + 1 < result.recoveryThreshold)`
* **before** killed — recovery needs the recovery quorum, not one recovery key
* **after** killed — recovery needs the recovery quorum, not one recovery key

#### C17 — revocation window starts at the revoke entry, not compromisedFrom

* **line** 246
* **replace** `result.keys[e.target].compromisedFrom = e.compromisedFrom`
* **with** `result.keys[e.target].compromisedFrom = pos`
* **before** killed — a revoked key refuses every path, inside its compromise window; revoked keys cannot publish accepted new releases
* **after** killed — a release logged at the first compromised position is refused as revoked; a revoked key refuses every path, inside its compromise window; revoked keys cannot publish accepted new releases

#### C18 — add-key of an already-known key overwrites its history (resurrects removed/revoked keys)

* **line** 236
* **replace** `if result.keys.hasKey(kid):`
* **with** `if false:`
* **before** **survived**
* **after** killed — a removed key cannot be added back to the same principal


### `libs/repro_remix/src/repro_remix/acceptance.nim`

#### D01 — shift compromise-window boundary >= to > (release at compromisedFrom no longer rrRevokedKey)

* **line** 82
* **replace** `if h.revoked and pos >= h.compromisedFrom:`
* **with** `if h.revoked and pos > h.compromisedFrom:`
* **before** killed — a revoked key refuses every path, inside its compromise window; revoked keys cannot publish accepted new releases
* **after** killed — a release logged at the first compromised position is refused as revoked; a revoked key refuses every path, inside its compromise window; revoked keys cannot publish accepted new releases

#### D02 — drop missing-author-key-log refusal (author with no key log accepted)

* **line** 88
* **replace** `    if not found:⏎      deny(rrMissingAuthorSignature`
* **with** `    if false:⏎      deny(rrMissingAuthorSignature`
* **before** **survived**
* **after** killed — an author with no key log is refused as missing its author signature

#### D03 — quorum-signed release revocation (skRevocation + block) no longer blocks

* **line** 94
* **replace** `st.kind in {skVerdict, skRevocation}`
* **with** `st.kind in {skVerdict}`
* **before** **survived**
* **after** killed — a quorum-signed blocking revocation of a release refuses it like a verdict


### `libs/repro_remix/src/repro_remix/install.nim`

#### D04 — shift stale-policy boundary > to >= (snapshot exactly maxAge old refused)

* **line** 128
* **replace** `now - snap.issuedAt > snap.maxAgeSeconds`
* **with** `now - snap.issuedAt >= snap.maxAgeSeconds`
* **before** **survived**
* **after** killed — a policy snapshot exactly max-age old still plans; one second older is stale

#### D05 — drop gating of supplied ancestors (blocked parent laundered via child)

* **line** 140
* **replace** `    result.refusals.add gateOne(Candidate(record: a), snap)`
* **with** `    discard gateOne(Candidate(record: a), snap)`
* **before** killed — a block cannot be laundered through a child release
* **after** killed — a block cannot be laundered through a child release

#### D06 — drop csReady guard (non-ready composition still yields a gated plan)

* **line** 171
* **replace** `  if comp.status != csReady:`
* **with** `  if false:`
* **before** **survived**
* **after** killed — a composition that is not ready yields no plan

#### D07 — requireGated accepts a non-nil ungated plan

* **line** 96
* **replace** `if p.isNil or not p.gated:`
* **with** `if p.isNil:`
* **before** killed — no code outside the gate can construct a plan
* **after** killed — no code outside the gate can construct a plan


### `libs/repro_remix/src/repro_remix/policy.nim`

#### D08 — drop de-duplication in policyCommitment (duplicate ids change commitment)

* **line** 57
* **replace** `if i > 0 and d == prev: continue`
* **with** `if i < 0 and d == prev: continue`
* **before** **survived**
* **after** killed — the policy commitment ignores duplicates and order

#### D09 — drop ascending sort in policyCommitment (order-dependent commitment)

* **line** 53
* **replace** `  ids.sort(cmpD)⏎`
* **with** `  discard⏎`
* **before** killed — every committed vector reproduces exactly
* **after** killed — every committed vector reproduces exactly; the policy commitment ignores duplicates and order

#### D10 — buildPolicySnapshot accepts a policy list that does not match the checkpoint commitment (withheld revocation)

* **line** 86
* **replace** `if toHex(policyCommitment(ids)) != committed:`
* **with** `if false:`
* **before** **survived**
* **after** killed — a policy list that withholds a committed statement is refused


### `libs/repro_remix/src/repro_remix/events.nim`

#### D11 — shift window-end boundary > to >= (events on windowEnd dropped)

* **line** 134
* **replace** `e.epoch > cfg.windowEnd:`
* **with** `e.epoch >= cfg.windowEnd:`
* **before** killed — legitimate events update the right aggregates; replays count once; ineligible bots count nothing; an eligible burst is capped and recorded; rollbacks and uninstalls lower popularity through the healthy share
* **after** killed — an event on the last day of the window is counted; the day after is dropped; a day exactly at the burst bound is not capped; one above is capped and recorded; legitimate events update the right aggregates; replays count once; ineligible bots count nothing; an eligible burst is capped and recorded; rollbacks and uninstalls lower popularity through the healthy share

#### D12 — shift burst-cap boundary > to >= (day exactly at bound recorded as correction)

* **line** 165
* **replace** `if observed > bound:`
* **with** `if observed >= bound:`
* **before** **survived**
* **after** killed — a day exactly at the burst bound is not capped; one above is capped and recorded

#### D13 — retractions applied without eligibility check

* **line** 130
* **replace** `      if cfg.verifyEligibility(e):⏎        retracted.incl`
* **with** `      if true:⏎        retracted.incl`
* **before** **survived**
* **after** killed — a retraction whose eligibility does not verify withdraws nothing

#### D14 — negate reviewed check (interest reported for reviewed, not for unreviewed)

* **line** 186
* **replace** `if not s.reviewed:`
* **with** `if s.reviewed:`
* **before** killed — legitimate events update the right aggregates; replays count once; self-traffic is bounded to one count per installation per day; ineligible bots count nothing; an eligible burst is capped and recorded; private releases and retracted events do not count
* **after** killed — legitimate events update the right aggregates; replays count once; self-traffic is bounded to one count per installation per day; ineligible bots count nothing; an eligible burst is capped and recorded; private releases and retracted events do not count


### `libs/repro_remix/src/repro_remix/states.nim`

#### D15 — low-confidence rule shifted to two reviews (one review shows reviewed)

* **line** 215
* **replace** `elif reviews == 1:`
* **with** `elif reviews == 2:`
* **before** **survived**
* **after** killed — one review is low confidence; two reviews are reviewed

#### D16 — block moderation statement contributes no visible state

* **line** 180
* **replace** `if "block" in st.scope: (true, vsBlocked) else: (false, vsUnknown)`
* **with** `if "block" in st.scope: (false, vsUnknown) else: (false, vsUnknown)`
* **before** **survived**
* **after** killed — a blocking moderation statement shows the release as blocked

#### D17 — isInstallable ignores refuse-until-refreshed (stale policy installable)

* **line** 139
* **replace** `gRefusePlanning, gRefuseUntilRefreshed}:`
* **with** `gRefusePlanning}:`
* **before** killed — 3. every state that gates installation explains itself
* **after** killed — 3. every state that gates installation explains itself; a stale policy removes the install affordance


### `libs/repro_remix/src/repro_remix/lowering.nim`

#### D18 — copy the original recipe's .repro build outputs into the lowered catalog

* **line** 131
* **replace** `if name == ".repro": continue`
* **with** `discard`
* **before** killed — two members' patches are written in plan order and applied idempotently
* **after** killed — two members' patches are written in plan order and applied idempotently

#### D19 — drop patch-blob digest check (substituted blob written as patch)

* **line** 140
* **replace** `if blobId(bytes) != step.patch.blob.id:`
* **with** `if false:`
* **before** **survived**
* **after** killed — a patch blob whose bytes do not match its digest is refused when lowering

#### D20 — shift notLowered boundary (single configuration contribution silently dropped)

* **line** 111
* **replace** `if comp.plan.configuration.len > 0:`
* **with** `if comp.plan.configuration.len > 1:`
* **before** killed — items lowering cannot yet express are reported, not dropped
* **after** killed — items lowering cannot yet express are reported, not dropped

