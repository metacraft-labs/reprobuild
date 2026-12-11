# Mutation register — `libs/repro_resources`

**What is under test.** The resource and service-state library: leases and
their run-edge records, the reconcile decision and its canonical orders, the
state store and its quarantine, the reaper's gate and what a sweep keeps,
service identity and scope keys, the attach snapshot, the service instance
registry and its contributions record, readiness, the resource protocol and
its marshalling, the `resourceType` macro, and the resource graph payload.

**Why this file exists in the repository.** A mutation summary is a claim
about what a suite can detect. Every leg below can be re-measured from this
file alone: the target path, the exact text replaced, the exact replacement,
the test file to rebuild, and the case that must go red.

**How to re-measure one leg.** From the repository root, inside
`nix develop`:

```
cp <target> /tmp/leg.bak && sha256sum <target>          # record first
# apply the replacement below (python3 string replace of the exact text, once)
nim c --out:/tmp/leg-bin <test source>
setpriv --reuid=65534 --regid=65534 --clear-groups \
  env HOME=/tmp/leg-home TMPDIR=/tmp/leg-home USER=nobody LOGNAME=nobody \
  /tmp/leg-bin                                          # the named case must FAIL
cp /tmp/leg.bak <target> && sha256sum <target>          # must match the first hash
nim c --out:/tmp/leg-bin <test source> && /tmp/leg-bin  # green again
```

Every test source is under `libs/repro_resources/tests/` and builds with no
extra flags. Restoration is **by file copy against a hash recorded first**,
never by re-editing.

Two conditions of the run are load-bearing. Without them, cases fail that no
mutant touched:

* **Not as root.** Two cases prove that an unlistable quarantine directory
  fails closed: in `t_l1_state_store.nim`, `a quarantine directory that cannot
  be listed fails closed`, and in `t_l2_lease_edge.nim`, `(r) reap fails on an
  unidentified quarantined entry and an unlistable directory`. Root can list
  any directory, so both go red under root. Run the binary as an unprivileged
  user, as above.
* **With `USER` set.** `t_l4_service_instance_identity_and_state.nim` derives the
  `user` scope from it. With it unset, `` `user` scope is one key regardless
  of which root asked `` and `the four scopes do not collide` go red.

## How the pass was run

All 58 mutants were measured on **2026-12-10** against `agents` at
`2075be954a78` (the before column), then against the same tree plus the new
tests (the after column). A mutant counts as **killed** when a test fails,
and as **survived** when every test passes.

* **Before.** Every test of the module was green, run as above: 375 cases in
  one binary that imports every test module, plus the 3 cases of
  `t_service_registry_writes_are_concurrency_safe.nim`, which re-executes
  itself and so runs alone.
* **Schemata.** To fit 58 mutants into the time available, 56 of them were
  applied at once, each behind a guard true only when the environment
  variable `REPRO_MUT` names that mutant. One build then served every
  mutant, at about 30 s per run instead of about 4 min per rebuild.
  * With `REPRO_MUT` unset, the guarded build gave the same 375 + 3 OK as
    the clean tree.
  * A01–A06 were also measured one at a time; both methods gave the same
    result.
  * The guarded files were restored by copy and checked against their
    recorded hashes before anything was committed.
* **Classic legs.** These were measured one at a time with the recipe above:
  * A08 and C18, which act at compile time (a template and a macro).
  * B07, B08, B11 and B15, whose tests were written after the schema pass.

## Result

| | mutants | killed | survived | equivalent | kill rate |
|---|---|---|---|---|---|
| before (existing tests) | 58 | 18 | 40 | 0 | 31.0 % |
| after (with the tests below) | 58 | 57 | 1 | 0 | 98.3 % |

The one survivor, C15, is not equivalent: the mutant changes what is written
for an absent binding. No test reaches that branch, for the reason given at
its leg. No mutant was found equivalent.

The new tests and the mutants each kills (a mutant that already died before
is not listed again):

| test | kills |
|---|---|
| `t_the_reap_gate_is_due_at_the_deadline.nim` | C01, C02, C03 |
| `t_a_kept_record_keeps_what_it_depends_on.nim` | C04, C05 |
| `t_a_truncated_quarantine_name_is_unidentified.nim` | A15 |
| `t_a_process_without_the_daemon_never_reaps_a_service_instance.nim` | B13 |
| `t_reconcile_blocks_drift_and_keeps_its_order_canonical.nim` | A09, A11, A12, A13, A14 |
| `t_the_resource_vocabulary_round_trips.nim` | A02, A03, A04, A06, A07, A08 |
| `t_a_resource_type_records_where_it_is_declared.nim` | C18 |
| `t_resource_ops_carry_a_destroy_across_the_protocol.nim` | C12, C13 |
| `t_an_unregistered_attrs_payload_passes_through_verbatim.nim` | C16, C17 |
| `t_the_resource_graph_payload_is_versioned_by_content.nim` | C19, C20, C21 |
| `t_service_identity_edges_are_refused_or_stable.nim` | B02, B03, B04, B06 |
| `t_an_unusable_readiness_probe_is_never_ready.nim` | C08, C09, C10 |
| `t_a_service_instance_record_survives_a_rebuild.nim` | B16, B19 |
| `t_a_service_snapshot_names_its_identity_and_project.nim` | B07, B08, B11 |
| `t_a_contributions_record_depends_on_its_instance.nim` | B15 |

No mutant exposed a defect. Every new test was green on the unmutated tree,
and none needed a change to production code.

**Open: C15.** `reconcileResourcesViaSession` writes a state record only for a
present binding. It is reachable only through a driver whose apply reports
an absent binding, or through a recorded absent binding that a live state
with a matching digest contradicts. Pinning it needs one of two things:
* a test driver that misreports in this way; or
* a decision that the guard is defensive only, in which case it can be
  recorded as unreachable.

---

## A01 — delayed(minutes=,hours=,seconds=) sugar: minutes and hours swapped, so delayed(minutes = 30) yields a 30h ttl (deadlineFrom result shifts)

* **target** `libs/repro_resources/src/repro_resources/lease.nim`
* **replace** `delayed(initDuration(minutes = minutes, hours = hours, seconds = seconds))`
* **with** `delayed(initDuration(minutes = hours, hours = minutes, seconds = seconds))`
* **binary** `t_l6_attach_decision_has_three_outcomes.nim`
* **expected red case** `the holder set comes from real LeasedDeps through deadlineFrom`; `a holder whose delayed lease has expired no longer blocks`; `dated holders survive write -> read and still decide the replace`
* **measured** before: **killed** by the existing suite. After: unchanged (killed).

## A02 — leased(address, policy) 2-arg overload no longer defaults consumerId to the address (documented holder id becomes empty)

* **target** `libs/repro_resources/src/repro_resources/lease.nim`
* **replace** `LeasedDep(address: address, consumerId: address, policy: policy)`
* **with** `LeasedDep(address: address, consumerId: "", policy: policy)`
* **binary** `t_the_resource_vocabulary_round_trips.nim` (new)
* **expected red case** `a lease with no consumer id is held under the state's own address`
* **measured** before: **survived** (every module test green). After: **killed**.

## A03 — registeredResourceProviderIds returns an empty seq regardless of registrations

* **target** `libs/repro_resources/src/repro_resources/instance.nim`
* **replace** `result.add(k)`
* **with** `discard k`
* **binary** `t_the_resource_vocabulary_round_trips.nim` (new)
* **expected red case** `every registered type id is listed`
* **measured** before: **survived** (every module test green). After: **killed**.

## A04 — registerResourceProvider no longer REPLACES an existing provider for a typeId (first registration wins); lookupResourceProvider returns the stale def

* **target** `libs/repro_resources/src/repro_resources/instance.nim`
* **replace** `resourceProviderRegistry[def.typeId] = def`
* **with** `discard resourceProviderRegistry.hasKeyOrPut(def.typeId, def)`
* **binary** `t_the_resource_vocabulary_round_trips.nim` (new)
* **expected red case** `a later registration of a type id replaces the earlier one`
* **measured** before: **survived** (every module test green). After: **killed**.

## A05 — resource(...) no longer carries the provider's declared determinism onto the collected ResourceInstance

* **target** `libs/repro_resources/src/repro_resources/collect.nim`
* **replace** `determinism: def.determinism,`
* **with** `determinism: low(ResourceDeterminism),`
* **binary** `t_resource_provider_lane.nim`, `t_rp4_resource_type_macro.nim`
* **expected red case** `resource(...) collects a graph; reconcile respects dependsOn`; `macro registered the provider + marshaller (runtime lane works)`
* **measured** before: **killed** by the existing suite. After: unchanged (killed).

## A06 — toRunEdgeLease drops the delayed ttl; toLeasedDep(toRunEdgeLease(delayed(30m))) round-trips to a zero ttl

* **target** `libs/repro_resources/src/repro_resources/run_edge.nim`
* **replace** `ttlSeconds: dep.policy.ttl.inSeconds)`
* **with** `ttlSeconds: 0)`
* **binary** `t_the_resource_vocabulary_round_trips.nim` (new)
* **expected red case** `each policy round-trips through the run-edge record unchanged`; `the run-edge record carries a delayed lease's ttl in seconds`
* **measured** before: **survived** (every module test green). After: **killed**.

## A07 — toLeasedDep maps an immediate run-edge lease to keep (never-reap)

* **target** `libs/repro_resources/src/repro_resources/run_edge.nim`
* **replace** `of lkImmediate: immediate()`
* **with** `of lkImmediate: keep()`
* **binary** `t_the_resource_vocabulary_round_trips.nim` (new)
* **expected red case** `each policy round-trips through the run-edge record unchanged`
* **measured** before: **survived** (every module test green). After: **killed**.

## A08 — stateGroup registers every previously collected resource as a member, not only those declared inside its block

* **target** `libs/repro_resources/src/repro_resources/run_edge.nim`
* **replace** `for stateGroupIdx in stateGroupFirstIndex ..< stateGroupAllResources.len:`
* **with** `for stateGroupIdx in 0 ..< stateGroupAllResources.len:`
* **binary** `t_the_resource_vocabulary_round_trips.nim` (new)
* **expected red case** `a state group's members are only the resources declared inside it`
* **measured** before: **survived** (classic run, every module test green). After: **killed** (classic run); restored by copy to the recorded hash.

## A09 — decide returns rakUpdate for operator drift by default and rakDriftBlocked when reconcileDrift=true

* **target** `libs/repro_resources/src/repro_resources/reconcile.nim`
* **replace** `if options.reconcileDrift:`
* **with** `if not options.reconcileDrift:`
* **binary** `t_reconcile_blocks_drift_and_keeps_its_order_canonical.nim` (new)
* **expected red case** `live state reprobuild never wrote is drift, and is blocked by default`; `reconcileDrift converges the same drift with an update`
* **measured** before: **survived** (every module test green). After: **killed**.

## A10 — decide: a resource whose observed digest equals the recorded post-write digest becomes rakDriftBlocked instead of rakUpdate

* **target** `libs/repro_resources/src/repro_resources/reconcile.nim`
* **replace** `recorded.get.postWriteDigest == observed.digest:`
* **with** `recorded.get.postWriteDigest != observed.digest:`
* **binary** `t_resource_provider_lane.nim`
* **expected red case** `a changed attribute drives an update, not a no-op`
* **measured** before: **killed** by the existing suite. After: unchanged (killed).

## A11 — applyHolderRenewal / mergeHolderDeadlines return keepHolders in insertion order, not ascending

* **target** `libs/repro_resources/src/repro_resources/reconcile.nim`
* **replace** `rec.keepHolders.sort()           # canonical: ascending, no duplicates`
* **with** `discard`
* **binary** `t_reconcile_blocks_drift_and_keeps_its_order_canonical.nim` (new)
* **expected red case** `keep holders are recorded ascending, whatever order they renew in`
* **measured** before: **survived** (every module test green). After: **killed**.

## A12 — holdConsumedStates: addresses no longer sorted and in-use locks taken in map order (documented ascending)

* **target** `libs/repro_resources/src/repro_resources/reconcile.nim`
* **replace** `result.addresses.sort()`
* **with** `discard`
* **binary** `t_reconcile_blocks_drift_and_keeps_its_order_canonical.nim` (new)
* **expected red case** `the consumed states are held once each, in ascending order`
* **measured** before: **survived** (every module test green). After: **killed**.

## A13 — renewConsumedStatesAtEnd raises IOError instead of skipping a consumed state whose record was removed

* **target** `libs/repro_resources/src/repro_resources/reconcile.nim`
* **replace** `if hasStateRecord(hold.store, address):`
* **with** `if true:`
* **binary** `t_reconcile_blocks_drift_and_keeps_its_order_canonical.nim` (new)
* **expected red case** `the end-of-consume renewal skips a state whose record is gone`
* **measured** before: **survived** (every module test green). After: **killed**.

## A14 — topoOrder silently accepts a duplicate resource address (last wins) instead of raising ValueError

* **target** `libs/repro_resources/src/repro_resources/reconcile.nim`
* **replace** `if byAddr.hasKey(inst.address):`
* **with** `if false:`
* **binary** `t_reconcile_blocks_drift_and_keeps_its_order_canonical.nim` (new)
* **expected red case** `a duplicate address raises instead of silently dropping one`
* **measured** before: **survived** (every module test green). After: **killed**.

## A15 — decodeRecordFileName (via listQuarantine) indexes past the end on a name ending in a truncated '%X' escape instead of rejecting it as unidentified

* **target** `libs/repro_resources/src/repro_resources/state_store.nim`
* **replace** `` if i + 2 >= safe.len:          # `%` needs two hex digits after it ``
* **with** `` if i + 2 > safe.len:          # `%` needs two hex digits after it ``
* **binary** `t_a_truncated_quarantine_name_is_unidentified.nim` (new)
* **expected red case** `one hex digit before the record suffix`; `a complete escape beside it is still recovered`
* **measured** before: **survived** (every module test green). After: **killed**.

## A16 — probeConsumedRecord gives up (IOError) after one round when a sweep moves a valid record out and back

* **target** `libs/repro_resources/src/repro_resources/state_store.nim`
* **replace** `const ConsumeProbeAttempts = 3`
* **with** `const ConsumeProbeAttempts = 1`
* **binary** `t_l1_state_store.nim`
* **expected red case** `a consume's probe survives a sweep moving a valid record out and back`; `a probe out of rounds with the record in quarantine is refused`
* **measured** before: **killed** by the existing suite. After: unchanged (killed).

## A17 — pre4KeepHoldersKnown: a v3/legacy record with a dated deadline (or never renewed) decodes as keepHoldersKnown=false, so it is never reapable

* **target** `libs/repro_resources/src/repro_resources/state_store.nim`
* **replace** `effectiveDeadline.isSome or lastRenewed == fromUnix(0)`
* **with** `effectiveDeadline.isSome and lastRenewed == fromUnix(0)`
* **binary** `t_rss_ssz_envelope_roundtrip.nim`
* **expected red case** `back-compat: a legacy (u32 v2 LE) record still reads as the same record`; `back-compat: a GOLDEN v3 SSZ record still decodes (keep holders unknown unless dated)`; `renewing a DATED v3 record follows the normal rule (it decodes as known)`; `back-compat: a v3 record never re`
* **measured** before: **killed** by the existing suite. After: unchanged (killed).

## A18 — scanStateRecords removes fresh (in-progress) temp files and keeps stale orphans

* **target** `libs/repro_resources/src/repro_resources/state_store.nim`
* **replace** `if getTime() - getLastModificationTime(path) > StaleTempAge:`
* **with** `if getTime() - getLastModificationTime(path) < StaleTempAge:`
* **binary** `t_l3_reaper.nim`
* **expected red case** `(17) a temp orphaned by a crashed write is swept; a live write's temp is not`
* **measured** before: **killed** by the existing suite. After: unchanged (killed).

## B01 — parseRegistrarProvenance: an unknown/missing provenance word reads as `development` instead of `unstamped`

* **target** `libs/repro_resources/src/repro_resources/service_registry_vocabulary.nim`
* **replace** `result = rprUnstamped`
* **with** `result = rprDevelopment`
* **binary** `t_dss73_the_instance_attribute_is_durable_and_replaced.nim`, `t_f5_the_durable_row_carries_its_provenance.nim`
* **expected red case** `` a stored row with an unknown provenance word reads `unstamped` ``; `` a row written BEFORE the field existed reads `unstamped` ``; `` an unknown provenance word reads `unstamped`, and does not raise ``
* **measured** before: **killed** by the existing suite. After: unchanged (killed).

## B02 — canonicalRoot("/") returns "" instead of "/" (filesystem root no longer survives canonicalisation)

* **target** `libs/repro_resources/src/repro_resources/service_identity.nim`
* **replace** `while result.len > 1 and result.endsWith("/"):`
* **with** `while result.len > 0 and result.endsWith("/"):`
* **binary** `t_service_identity_edges_are_refused_or_stable.nim` (new)
* **expected red case** `` the filesystem root stays `/` ``; `a trailing slash is dropped from any other directory`
* **measured** before: **survived** (every module test green). After: **killed**.

## B03 — serviceDeclaredOutputPaths returns paths in declaration order, not sorted; renderedOutputDigests order follows

* **target** `libs/repro_resources/src/repro_resources/service_identity.nim`
* **replace** `seen.sort()`
* **with** `discard`
* **binary** `t_service_identity_edges_are_refused_or_stable.nim` (new)
* **expected red case** `outputs are deduplicated and sorted, whatever order they are declared in`
* **measured** before: **survived** (every module test green). After: **killed**.

## B04 — serviceIdentity accepts a whitespace-only `identity stable` id instead of raising ServiceIdentityError

* **target** `libs/repro_resources/src/repro_resources/service_identity.nim`
* **replace** `if def.identity.stableId.strip().len == 0:`
* **with** `if def.identity.stableId.len == 0:`
* **binary** `t_service_identity_edges_are_refused_or_stable.nim` (new)
* **expected red case** `an id of only whitespace is refused like an empty one`
* **measured** before: **survived** (every module test green). After: **killed**.

## B05 — serviceInstanceKey keeps surrounding whitespace in the environment, changing the key/address/state root

* **target** `libs/repro_resources/src/repro_resources/service_identity.nim`
* **replace** `environment: environment.strip(),`
* **with** `environment: environment,`
* **binary** `t_l5_environment_is_in_the_instance_key.nim`
* **expected red case** `surrounding whitespace in the selection is stripped, not kept`
* **measured** before: **killed** by the existing suite. After: unchanged (killed).

## B06 — scopeKeyDigest truncates to 12 hex chars: every serviceInstanceAddress / serviceStateRoot changes

* **target** `libs/repro_resources/src/repro_resources/service_identity.nim`
* **replace** `ServiceScopeKeyDigestChars* = 16`
* **with** `ServiceScopeKeyDigestChars* = 12`
* **binary** `t_service_identity_edges_are_refused_or_stable.nim` (new)
* **expected red case** `the scope key's path component is a fixed digest prefix`
* **measured** before: **survived** (every module test green). After: **killed**.

## B07 — serviceInterfaceMembers lists the service itself as its own smkSiblingService member, changing members and fingerprint

* **target** `libs/repro_resources/src/repro_resources/service_attach.nim`
* **replace** `if sibling == svc.name:`
* **with** `if false:`
* **binary** `t_a_service_snapshot_names_its_identity_and_project.nim` (new)
* **expected red case** `a service lists its sibling, and never itself`
* **measured** before: **survived** (every module test green). After: **killed**, 3 OK / 1 FAILED, measured classically against `9f261e6` plus the new file; restored by copy to the recorded hash.

## B08 — serviceInterfaceMembers: the `identity` signature no longer carries the stable id, so changing a stable id no longer changes the per-service fingerprint (attach silently instead of warn)

* **target** `libs/repro_resources/src/repro_resources/service_attach.nim`
* **replace** `(if svc.identityMode == isimStable:`
* **with** `(if svc.identityMode != isimStable:`
* **binary** `t_a_service_snapshot_names_its_identity_and_project.nim` (new)
* **expected red case** `a stable identity is spelled with its id`; `a derived identity is the bare word, with no id`
* **measured** before: **survived** (every module test green). After: **killed**, 2 OK / 2 FAILED, measured classically against `9f261e6` plus the new file; restored by copy to the recorded hash.

## B09 — holderIsLive: a holder whose deadline equals now counts as live and blocks replaceDecision

* **target** `libs/repro_resources/src/repro_resources/service_attach.nim`
* **replace** `holder.deadline.isNone or holder.deadline.get > now`
* **with** `holder.deadline.isNone or holder.deadline.get >= now`
* **binary** `t_l6_attach_decision_has_three_outcomes.nim`
* **expected red case** `the holder set comes from real LeasedDeps through deadlineFrom`; `two other live holders REFUSE the replace, and are named`; `a LAPSED holder is not a blocker, and is reported separately`
* **measured** before: **killed** by the existing suite. After: unchanged (killed).

## B10 — replaceDecision.blockingHolders returned in holder order, not sorted

* **target** `libs/repro_resources/src/repro_resources/service_attach.nim`
* **replace** `result.blockingHolders.sort()`
* **with** `discard`
* **binary** `t_l6_attach_decision_has_three_outcomes.nim`
* **expected red case** `two other live holders REFUSE the replace, and are named`; `` `--force` proceeds, and still names what it is overriding ``
* **measured** before: **killed** by the existing suite. After: unchanged (killed).

## B11 — serviceInterfaceSnapshot no longer records the package-wide projectFingerprint (empty in snapshot and persisted record)

* **target** `libs/repro_resources/src/repro_resources/service_attach.nim`
* **replace** `projectFingerprint: toHex(interfaceFingerprint(value).bytes).toLowerAscii())`
* **with** `projectFingerprint: "")`
* **binary** `t_a_service_snapshot_names_its_identity_and_project.nim` (new)
* **expected red case** `the snapshot records the package interface's fingerprint`
* **measured** before: **survived** (every module test green). After: **killed**, 3 OK / 1 FAILED, measured classically against `9f261e6` plus the new file; restored by copy to the recorded hash.

## B12 — holdersFromStateRecord flags mayHaveUnnamedKeepHolder on any pre-v4 record or any undated record, refusing converge --replace / release

* **target** `libs/repro_resources/src/repro_resources/service_attach.nim`
* **replace** `record.effectiveDeadline.isNone and not record.keepHoldersKnown`
* **with** `record.effectiveDeadline.isNone or not record.keepHoldersKnown`
* **binary** `t_l6_attach_decision_has_three_outcomes.nim`, `t_l7_instance_registry_converges_in_any_order.nim`
* **expected red case** `dated holders survive write -> read and still decide the replace`; `a KEEP holder is pinned and NAMED on disk since state-record v4`; `` the `keep` default is fully counted in memory AND across a restart ``
* **measured** before: **killed** by the existing suite. After: unchanged (killed).

## B13 — convergeRefused(scoRefuseOtherHolders) returns false: a --replace refused over live holders is not reported as a refusal

* **target** `libs/repro_resources/src/repro_resources/service_registry.nim`
* **replace** `scoRefuseUnknownProvenance, scoRefuseOtherHolders,`
* **with** `scoRefuseUnknownProvenance,`
* **binary** `t_a_process_without_the_daemon_never_reaps_a_service_instance.nim` (new)
* **expected red case** `a --replace refused over other holders is a refusal`; `every refusal outcome is a refusal`
* **measured** before: **survived** (every module test green). After: **killed**.

## B14 — serviceInstanceReapDecline claims it destroyed the instance, so the reaper drops the record of a still-running service

* **target** `libs/repro_resources/src/repro_resources/service_registry.nim`
* **replace** `ReapHandlerOutcome(destroyed: false, wasPresent: true,`
* **with** `ReapHandlerOutcome(destroyed: true, wasPresent: true,`
* **binary** `t_l7_instance_registry_converges_in_any_order.nim`
* **expected red case** `` `reapOnce(force = true)` over a `keep`-held instance does not raise ``
* **measured** before: **killed** by the existing suite. After: unchanged (killed).

## B15 — writeServiceContributions writes the contributions record with no dependsOn edge onto the service instance (reaper ordering)

* **target** `libs/repro_resources/src/repro_resources/service_registry.nim`
* **replace** (verbatim, line breaks and indentation included)

  ```nim
      attrsJson: encodeServiceContributions(value),
      dependsOn: @[serviceInstanceAddress(key)],
  ```

* **with** (verbatim, line breaks and indentation included)

  ```nim
      attrsJson: encodeServiceContributions(value),
      dependsOn: @[],
  ```

* **binary** `t_a_contributions_record_depends_on_its_instance.nim` (new)
* **expected red case** `a deposit writes the record with the instance as its one dependency`; `a withdrawal rewrites the record and keeps the dependency`
* **measured** before: **survived** (every module test green). After: **killed**, 0 OK / 2 FAILED, measured classically against `9f261e6` plus the new file; restored by copy to the recorded hash.

## B16 — decodeServiceInstanceAttrs loses process.outputLog: a rebuilt registry entry has no output-log path

* **target** `libs/repro_resources/src/repro_resources/service_registry.nim`
* **replace** `result.process.outputLog = processNode{"outputLog"}.getStr("")`
* **with** `discard`
* **binary** `t_a_service_instance_record_survives_a_rebuild.nim` (new)
* **expected red case** `every process field round-trips through the record's codec`; `a rebuilt registry lists its instances sorted by address`
* **measured** before: **survived** (every module test green). After: **killed**.

## B17 — releaseServiceInstance answers srlNotHeld for the first (sorted) holder instead of dropping it

* **target** `libs/repro_resources/src/repro_resources/service_registry.nim`
* **replace** `if known.find(holderId) < 0:`
* **with** `if known.find(holderId) <= 0:`
* **binary** `t_l7_instance_registry_converges_in_any_order.nim`
* **expected red case** `a release with other holders leaves the instance running; the last one releases it`; `two environments are two instances, and two identities are two instances`
* **measured** before: **killed** by the existing suite. After: unchanged (killed).

## B18 — reconcileServiceRegistrations reuses a row across registrars (or across members of the same registrar) instead of re-minting

* **target** `libs/repro_resources/src/repro_resources/service_registry.nim`
* **replace** `if reg.member != members[i] or reg.registrar != registrar:`
* **with** `if reg.member != members[i] and reg.registrar != registrar:`
* **binary** `t_dss11_cross_process_contribution_store.nim`, `t_dss72_reuse_is_keyed_on_the_registrar.nim`
* **expected red case** `a consumer's member survives the owner's next reconcile, byte-identical`; `a SECOND consumer arriving mints only its own member`; `a DIFFERENT registrar RE-MINTS rather than reusing`; `switching BACK re-mints again, in the other direction`
* **measured** before: **killed** by the existing suite. After: unchanged (killed).

## B19 — registeredServiceInstances returns entries in table-hash order, not sorted by address

* **target** `libs/repro_resources/src/repro_resources/service_registry.nim`
* **replace** `addresses.sort()`
* **with** `discard`
* **binary** `t_a_service_instance_record_survives_a_rebuild.nim` (new)
* **expected red case** `a rebuilt registry lists its instances sorted by address`
* **measured** before: **survived** (every module test green). After: **killed**.

## C01 — isReapable: a record whose effectiveDeadline equals `now` (no live holder) is no longer due; reaping is delayed past the deadline

* **target** `libs/repro_resources/src/repro_resources/reaper.nim`
* **replace** `rec.effectiveDeadline.get <= now`
* **with** `rec.effectiveDeadline.get < now`
* **binary** `t_the_reap_gate_is_due_at_the_deadline.nim` (new)
* **expected red case** `` an `immediate` lease is due at the instant it was stamped ``; `a holder whose deadline is now is not live; one a second later is`; `a deadline one second in the future is not yet due`
* **measured** before: **survived** (every module test green). After: **killed**.

## C02 — hasLiveHolder: a holder whose deadline is exactly `now` (an `immediate` lease) counts as live, so isReapable/reapOnce keep the state

* **target** `libs/repro_resources/src/repro_resources/reaper.nim`
* **replace** `if deadline > now:`
* **with** `if deadline >= now:`
* **binary** `t_the_reap_gate_is_due_at_the_deadline.nim` (new)
* **expected red case** `` an `immediate` lease is due at the instant it was stamped ``; `a holder whose deadline is now is not live; one a second later is`
* **measured** before: **survived** (every module test green). After: **killed**.

## C03 — isReapable(force=true) selects an ABSENT (present=false) record too, so a --force sweep destroys/removes records that should be skipped

* **target** `libs/repro_resources/src/repro_resources/reaper.nim`
* **replace** `return rec.present`
* **with** `return true`
* **binary** `t_the_reap_gate_is_due_at_the_deadline.nim` (new)
* **expected red case** `force never selects a record that is already absent`
* **measured** before: **survived** (every module test green). After: **killed**.

## C04 — reapOnce(force=true): a record reported rfkInUse no longer holds its dependencies, so they are destroyed from under a live consumer

* **target** `libs/repro_resources/src/repro_resources/reaper.nim`
* **replace** `holdDependencies(rec, rec.address)`
* **with** `discard`
* **binary** `t_a_kept_record_keeps_what_it_depends_on.nim` (new)
* **expected red case** `a force sweep holds what an in-use record depends on`
* **measured** before: **survived** (every module test green). After: **killed**.

## C05 — reapOnce: a record kept on re-read (raKept, renewed since scan) no longer keeps its dependencies; they get reaped under it

* **target** `libs/repro_resources/src/repro_resources/reaper.nim`
* **replace** (verbatim, line breaks and indentation included)

  ```nim
  dependencies with it.
          result.skipped.add(rec.address)
          keepDependencies(rec)
  ```

* **with** (verbatim, line breaks and indentation included)

  ```nim
  dependencies with it.
          result.skipped.add(rec.address)
          discard
  ```

* **binary** `t_a_kept_record_keeps_what_it_depends_on.nim` (new)
* **expected red case** `a record renewed during the sweep keeps what it depends on`
* **measured** before: **survived** (every module test green). After: **killed**.

## C06 — runReap: unidentified quarantined entries no longer make the exit code 1 (returns 0)

* **target** `libs/repro_resources/src/repro_resources/reaper.nim`
* **replace** `report.unidentifiedQuarantine.len > 0 or`
* **with** `false or`
* **binary** `t_l2_lease_edge.nim`
* **expected red case** `(r) reap fails on an unidentified quarantined entry and an unlistable directory`
* **measured** before: **killed** by the existing suite. After: unchanged (killed).

## C07 — artifactSessionTransport: types WITH a registered artifact are routed in-process and in-tree types over a session (inverted routing)

* **target** `libs/repro_resources/src/repro_resources/reaper.nim`
* **replace** `let inProcess = proc (typeId: string): bool = not byType.hasKey(typeId)`
* **with** `let inProcess = proc (typeId: string): bool = byType.hasKey(typeId)`
* **binary** `t_l3_reaper.nim`
* **expected red case** `(21) a hybrid session transport reaps IN-TREE records in-process`; `(24) a stale sibling record does not mask a reachable artifact`
* **measured** before: **killed** by the existing suite. After: unchanged (killed).

## C08 — readinessSatisfied: an httpGet probe with an EMPTY url reads as ready (without any prober) instead of unsatisfied

* **target** `libs/repro_resources/src/repro_resources/readiness_edge.nim`
* **replace** (verbatim, line breaks and indentation included)

  ```nim
        if probe.url.len == 0:
          false
  ```

* **with** (verbatim, line breaks and indentation included)

  ```nim
        if probe.url.len == 0:
          true
  ```

* **binary** `t_an_unusable_readiness_probe_is_never_ready.nim` (new)
* **expected red case** `an httpGet probe with no url is not ready, with no prober installed`
* **measured** before: **survived** (every module test green). After: **killed**.

## C09 — serviceNodeDigest (node driver digest): changing the httpGet readiness url no longer changes the service node's digest

* **target** `libs/repro_resources/src/repro_resources/readiness_edge.nim`
* **replace** `& "\x00" & a.readinessUrl)`
* **with** `)`
* **binary** `t_an_unusable_readiness_probe_is_never_ready.nim` (new)
* **expected red case** `changing only the readiness url changes the node's digest`
* **measured** before: **survived** (every module test green). After: **killed**.

## C10 — planRegistrationEdge: more contributors than members is accepted instead of refused with ReadinessEdgeError

* **target** `libs/repro_resources/src/repro_resources/readiness_edge.nim`
* **replace** `if members.len != contributors.len:`
* **with** `if members.len > contributors.len:`
* **binary** `t_an_unusable_readiness_probe_is_never_ready.nim` (new)
* **expected red case** `more contributors than members is refused`
* **measured** before: **survived** (every module test green). After: **killed**.

## C11 — setServiceRegistrar: the development registrar is refused under its own provenance and accepted claiming issuer/unstamped

* **target** `libs/repro_resources/src/repro_resources/readiness_edge.nim`
* **replace** `identity.provenance != rprDevelopment:`
* **with** `identity.provenance == rprDevelopment:`
* **binary** `t_dss72_registrar_provenance_is_marked_and_refusable.nim`
* **expected red case** `` a development registrar's value is stamped `development` ``; `the stamp comes from the installed registrar, not from the caller`; `clearing the collaborators resets the identity to unstamped`; `a development value is REFUSED, naming what it got and what it needed`
* **measured** before: **killed** by the existing suite. After: unchanged (killed).

## C12 — encodeResourceBinding: present=false encodes as 1, so a destroyed binding decodes as present over the wire

* **target** `libs/repro_resources/src/repro_resources/protocol.nim`
* **replace** `result.add(if b.present: 1'u8 else: 0'u8)`
* **with** `result.add(1'u8)`
* **binary** `t_resource_ops_carry_a_destroy_across_the_protocol.nim` (new)
* **expected red case** `a binding left by a destroy decodes as absent`; `apply hands the driver the planned destroy`
* **measured** before: **survived** (every module test green). After: **killed**.

## C13 — dispatchResourceOp `apply`: the action arg is ignored, so a session destroy/update is dispatched to the driver as rakCreate

* **target** `libs/repro_resources/src/repro_resources/protocol.nim`
* **replace** `if args.len >= 3 and args[2].typeId == "reprobuild.resource-action.v1":`
* **with** `if args.len > 3 and args[2].typeId == "reprobuild.resource-action.v1":`
* **binary** `t_resource_ops_carry_a_destroy_across_the_protocol.nim` (new)
* **expected red case** `apply hands the driver the planned destroy`; `apply hands the driver an update as an update`
* **measured** before: **survived** (every module test green). After: **killed**.

## C14 — decodeObservedState: a well-formed payload whose raw bytes end exactly at the buffer end is refused as truncated

* **target** `libs/repro_resources/src/repro_resources/protocol.nim`
* **replace** `if pos + rawLen > bytes.len:`
* **with** `if pos + rawLen >= bytes.len:`
* **binary** `t_rp5b_resource_protocol_marshalling.nim`
* **expected red case** `ObservedState round-trips (present/digest/rawBytes)`
* **measured** before: **killed** by the existing suite. After: unchanged (killed).

## C15 — reconcileResourcesViaSession: a destroyed (present=false) binding is still written as a state record

* **target** `libs/repro_resources/src/repro_resources/protocol.nim`
* **replace** `if store.isSome and effective.isSome and effective.get.present:`
* **with** `if store.isSome and effective.isSome:`
* **binary** none
* **measured** before: **survived**. After: **survived** — not covered. `decide` never returns `rakDestroy`, so the guarded branch is reached only when a driver's apply reports an absent binding, or when a recorded absent binding is contradicted by a live state whose digest matches. Neither is a path a caller takes today; see the open question below.

## C16 — marshalAttrs: an opaque RawExtensionBox is no longer passed through verbatim; it raises KeyError for an unregistered typeId

* **target** `libs/repro_resources/src/repro_resources/marshal.nim`
* **replace** `if box of RawExtensionBox:`
* **with** `if false:`
* **binary** `t_an_unregistered_attrs_payload_passes_through_verbatim.nim` (new)
* **expected red case** `the opaque box carries the payload and re-marshals to it`; `an empty payload stays empty, and a non-empty one is never emptied`
* **measured** before: **survived** (every module test green). After: **killed**.

## C17 — unmarshalAttrsOrRaw: an unregistered typeId's payload is dropped (raw=""), breaking the documented byte-identical round-trip

* **target** `libs/repro_resources/src/repro_resources/marshal.nim`
* **replace** `result = RawExtensionBox(typeId: typeId, raw: payload)`
* **with** `result = RawExtensionBox(typeId: typeId, raw: "")`
* **binary** `t_an_unregistered_attrs_payload_passes_through_verbatim.nim` (new)
* **expected red case** `the opaque box carries the payload and re-marshals to it`; `an empty payload stays empty, and a non-empty one is never emptied`
* **measured** before: **survived** (every module test green). After: **killed**.

## C18 — resourceType macro: the emitted ResourceTypeInterfaceDef.sourceLine points one line below the decl

* **target** `libs/repro_resources/src/repro_resources/resource_type.nim`
* **replace** `newLit(typeLoc.line)))))`
* **with** `newLit(typeLoc.line + 1)))))`
* **binary** `t_a_resource_type_records_where_it_is_declared.nim` (new)
* **expected red case** `the type's record names this file and the line of its declaration`
* **measured** before: **survived** (classic run, every module test green). After: **killed** (classic run); restored by copy to the recorded hash.

## C19 — encodeResourceGraphPayload: always emits v2 (with an empty artifact section) instead of the byte-identical v1 layout when no artifacts

* **target** `libs/repro_resources/src/repro_resources/resource_graph.nim`
* **replace** `if providerArtifacts.len == 0: ResourceGraphVersionV1`
* **with** `if providerArtifacts.len < 0: ResourceGraphVersionV1`
* **binary** `t_the_resource_graph_payload_is_versioned_by_content.nim` (new)
* **expected red case** `no provider artifact: the v1 layout`
* **measured** before: **survived** (every module test green). After: **killed**.

## C20 — registeredResourceProviderArtifacts: returned in DESCENDING typeId order instead of the documented sorted order

* **target** `libs/repro_resources/src/repro_resources/resource_graph.nim`
* **replace** `cmp(a[0], b[0]))`
* **with** `cmp(b[0], a[0]))`
* **binary** `t_the_resource_graph_payload_is_versioned_by_content.nim` (new)
* **expected red case** `registered artifacts are listed in ascending type-id order`
* **measured** before: **survived** (every module test green). After: **killed**.

## C21 — run-edge consumer provider apply (registerRunEdgeConsumerProvider): a destroyed consumer returns present=true, so the bookkeeping record is never released

* **target** `libs/repro_resources/src/repro_resources/resource_graph.nim`
* **replace** `present: action != rakDestroy)`
* **with** `present: true)`
* **binary** `t_the_resource_graph_payload_is_versioned_by_content.nim` (new)
* **expected red case** `a destroyed consumer is reported absent, a created one present`
* **measured** before: **survived** (every module test green). After: **killed**.
