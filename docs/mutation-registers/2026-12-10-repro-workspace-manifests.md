# Mutation register — `libs/repro_workspace_manifests`

**What is under test.** The workspace-manifest library: the strict TOML
readers and the settings reader, role resolution, the resolver and the
layer composer, project sets, develop overrides, the manifest editor, the
lock writer and lock-record paths, the sync planners, tool-provisioning
override tables and the root-role-manifest refusal text. The suite measured
is the library-level one: every Nim unittest in the tree that imports
`repro_workspace_manifests` and does not need a built `repro` binary
(43 test files, 196 cases, at the base). Tests that drive the CLI were not
run, so "survived" below means "survived this suite", not "survived every
test in the repository".

**Result.** 60 mutants over 20 of the 21 submodules. `manifest_refresh.nim`
was not mutated: it drives git and the build engine, and the library suite
does not reach it.

| pass | commit | test files / cases | mutants | killed | survived | equivalent |
|---|---|---|---|---|---|---|
| before | `2075be954a` (base) | 43 / 196 | 60 | 17 | 43 | 0 |
| after | `529b323901` (this change's tests) | 51 / 240 | 60 | 60 | 0 | 0 |

Kill rate 28% before, 100% after. No mutant was judged equivalent, and none
exposed a defect in the current code: every surviving mutant changed a
behaviour the code's own doc comments state, and the new tests pin that
behaviour as it is today.

## How to re-measure one leg

From the repository root, inside the development shell:

```
cp <target> /tmp/leg.bak && sha256sum <target>          # record first
# apply the replacement below (python3 string replace, not a regex)
nim c --out:/tmp/leg-bin <test source>
/tmp/leg-bin                                            # the named case must FAIL
cp /tmp/leg.bak <target> && sha256sum <target>          # must match the first hash
nim c --out:/tmp/leg-bin <test source> && /tmp/leg-bin   # green again
```

Restoration is by file copy against a hash recorded first, never by
re-editing.

Two legs were re-measured this way on 2026-12-10 at `529b323901`, each
compiling only its own test file; both went red on exactly the case named
below and restored to the recorded hash:

| leg | test source | result |
|---|---|---|
| D02 | `tests/unit/t_sync_planner_sha_matching_and_branch_choice.nim` | 5 OK / 1 FAILED: `an abbreviated head commit matches the full locked revision` |
| C13 | `tests/unit/t_lock_names_rel_paths_and_verification_gate.nim` | 5 OK / 1 FAILED: `a well-formed lock record path is its own canonical path` |

## How the whole pass was measured

One compile of the library costs minutes, so the 60 legs were not built one
by one. Each mutated line was instead rewritten into a runtime switch: the
replaced expression `old` became `(if mutOn(N): (new) else: (old))`, and a
dropped statement `s` became `if not mutOn(N): s`. `mutOn(N)` is true only
when the environment variable `REPRO_MUT` equals `N`. All the test files
were imported into one aggregate binary, compiled once per pass, and run
once with `REPRO_MUT` unset (it had to be green) and once per mutant. A
mutant counts as killed when that run exits non-zero. The sources were
restored by copy, and their hashes checked, before any run. A leg described
below behaves the same as its textual replacement. The two hand-measured
legs above are the cross-check of that.

## Surviving mutants and what killed them

| mutant | proc | before | after | killed by (file — case) |
|---|---|---|---|---|
| A02 | `branchNameRejection` | survived | killed | `t_reader_accepts_canonical_shapes_and_refuses_near_misses.nim` — a branch name ending in a dot is refused like one ending in a slash |
| A03 | `lockedCheckoutPathRejection` | survived | killed | `t_reader_accepts_canonical_shapes_and_refuses_near_misses.nim` — a locked checkout path naming one plain directory is accepted |
| A04 | `declaredCheckoutPathRejection` | survived | killed | `t_reader_accepts_canonical_shapes_and_refuses_near_misses.nim` — a manifest may declare the workspace root repository as exactly dot |
| A06 | `readDevelopOverrides` | survived | killed | `t_reader_accepts_canonical_shapes_and_refuses_near_misses.nim` — a v1 develop-overrides file carrying replaces is refused naming the key |
| A07 | `optNonEmptyString` | survived | killed | `t_settings_values_layers_and_role_reports.nim` — an empty records url in the settings file is refused naming the key |
| A09 | `decodeSettingsTree` | survived | killed | `t_settings_values_layers_and_role_reports.nim` — a verify table without require_signature does not require signatures |
| A10 | `composeSettingsLayers` | survived | killed | `t_settings_values_layers_and_role_reports.nim` — a named shared layer without a url takes the local file's url |
| A11 | `reportedFallbackPath` | survived | killed | `t_settings_values_layers_and_role_reports.nim` — a role declared directly reports an empty fallback path |
| A15 | `refuseRetiredSettingsFile` | survived | killed | `t_settings_values_layers_and_role_reports.nim` — health records a retired settings file as a workspace-settings failure |
| B01 | `conflictingFieldIds` | survived | killed | `t_layers_shadow_and_project_sets_refuse_disagreement.nim` — two set members that differ only in revision on one path are refused |
| B02 | `effectiveTags` | survived | killed | `t_tag_filters_and_develop_overrides_keep_their_contract.nim` — a repo declaring a single tag carries only that tag |
| B03 | `repoSelectedByTags` | survived | killed | `t_tag_filters_and_develop_overrides_keep_their_contract.nim` — an excluded tag removes a repo even when nothing is requested |
| B07 | `mergeLayerIntoResult` | survived | killed | `t_layers_shadow_and_project_sets_refuse_disagreement.nim` — a later layer re-declaring a repo replaces the earlier declaration in place |
| B08 | `composeManifestLayersWithOptions` | survived | killed | `t_layers_shadow_and_project_sets_refuse_disagreement.nim` — an additive composition skips a state-file layer that lacks the project |
| B09 | `composeManifestLayersWithOptions` | survived | killed | `t_layers_shadow_and_project_sets_refuse_disagreement.nim` — a single layer lacking the project reports an unknown name, not an inaccessible workspace |
| B10 | `computeOverrideContentIdentity` | survived | killed | `t_tag_filters_and_develop_overrides_keep_their_contract.nim` — the override identity changes with the override's state |
| B12 | `addOverride` | survived | killed | `t_tag_filters_and_develop_overrides_keep_their_contract.nim` — re-adding an override for the same package replaces the old entry |
| B14 | `definedSetNamesAt` | survived | killed | `t_layers_shadow_and_project_sets_refuse_disagreement.nim` — a name defined in several ladder directories is listed once |
| B15 | `resolveManifestNameAt` | survived | killed | `t_layers_shadow_and_project_sets_refuse_disagreement.nim` — two set members that differ only in revision on one path are refused |
| B16 | `unionResolved` | survived | killed | `t_layers_shadow_and_project_sets_refuse_disagreement.nim` — two set members that differ only in revision on one path are refused |
| C01 | `tomlQuote` | survived | killed | `t_manifest_and_lock_writers_escape_and_omit.nim` — a double quote inside a manifest value is written escaped |
| C06 | `removeKey` | survived | killed | `t_manifest_and_lock_writers_escape_and_omit.nim` — removing a key between two blank lines leaves a single blank line |
| C08 | `tomlEscape` | survived | killed | `t_manifest_and_lock_writers_escape_and_omit.nim` — a backslash in a lock field is escaped and reads back unchanged |
| C09 | `serializeLockToToml` | survived | killed | `t_manifest_and_lock_writers_escape_and_omit.nim` — an empty lock creator is omitted from the lock text |
| C10 | `serializeLockToToml` | survived | killed | `t_manifest_and_lock_writers_escape_and_omit.nim` — a locked repo without a revision is refused by the lock writer |
| C11 | `isReservedDeviceStem` | survived | killed | `t_lock_names_rel_paths_and_verification_gate.nim` — a two-digit COM or LPT name is not escaped as a device name |
| C12 | `encodeLockPathSegment` | survived | killed | `t_lock_names_rel_paths_and_verification_gate.nim` — a trailing dot in a lock path name is escaped |
| C13 | `parseLockRecordRelPath` | survived | killed | `t_lock_names_rel_paths_and_verification_gate.nim` — a well-formed lock record path is its own canonical path |
| C14 | `isCanonicalRepoName` | survived | killed | `t_lock_names_rel_paths_and_verification_gate.nim` — a repo name with a parent-directory component is not canonical |
| C15 | `normalizeRelPath` | survived | killed | `t_lock_names_rel_paths_and_verification_gate.nim` — a source-relative path drops current-directory components |
| C16 | `isVerificationActive` | survived | killed | `t_lock_names_rel_paths_and_verification_gate.nim` — requiring a signature alone turns manifest verification on |
| D01 | `looksLikeSha` | survived | killed | `t_sync_planner_sha_matching_and_branch_choice.nim` — a seven character hex revision is a commit, not a branch to attach to |
| D02 | `sameSha` | survived | killed | `t_sync_planner_sha_matching_and_branch_choice.nim` — an abbreviated head commit matches the full locked revision |
| D03 | `classifyRepoState` | survived | killed | `t_sync_planner_sha_matching_and_branch_choice.nim` — a failed fetch is refused even when the stale refs look current |
| D04 | `classifyRepoState` | survived | killed | `t_sync_planner_sha_matching_and_branch_choice.nim` — an opted-in force-push rebase without a recorded base is refused |
| D05 | `chooseAttachBranch` | survived | killed | `t_sync_planner_sha_matching_and_branch_choice.nim` — without a preferred or well-known branch the lowest branch name is attached |
| D06 | `classifyMainlineSync` | survived | killed | `t_sync_planner_sha_matching_and_branch_choice.nim` — a diverged clean branch synced with the rebase flavor plans a rebase |
| D07 | `isToolProvisioningPlatform` | survived | killed | `t_project_set_override_tables_and_root_refusal_text.nim` — an override platform must name a known cpu before its os |
| D08 | `readOverrideTable` | survived | killed | `t_project_set_override_tables_and_root_refusal_text.nim` — a platform override table nested inside another platform table is refused |
| D09 | `readWorkspaceProjects` | survived | killed | `t_project_set_override_tables_and_root_refusal_text.nim` — a state file recording only the single project yields that project |
| D10 | `refusalRemedy` | survived | killed | `t_project_set_override_tables_and_root_refusal_text.nim` — a checkout behind the ref it follows is told to run workspace sync |
| D11 | `describeFailures` | survived | killed | `t_project_set_override_tables_and_root_refusal_text.nim` — the root manifest failure summary lists exactly its limit then a count |
| D12 | `writeWorkspaceProjects` | survived | killed | `t_project_set_override_tables_and_root_refusal_text.nim` — writing a project set drops repeated and empty names in first-seen order |

## Legs

Line numbers are those of the base commit `2075be954a`.

### A01 — `looksLikeCommitId` in `reader.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/reader.nim`, line 923: `if value.len < 7 or value.len > 64:`
* **replace** `value.len < 7`
* **with** `value.len < 8`
* **what changes** A 7-character lowercase hex value stops being treated as a commit id, so branchNameRejection accepts it as a branch name.
* **before** killed by the existing suite — red: `resolved values are branch names`

### A02 — `branchNameRejection` in `reader.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/reader.nim`, line 959: `if value[0] in {'-', '/'} or value[^1] in {'/', '.'}:`
* **replace** `value[^1] in {'/', '.'}`
* **with** `value[^1] in {'/'}`
* **what changes** A branch name ending in '.' is accepted instead of refused.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a branch name ending in a dot is refused like one ending in a slash`
* **new test** `tests/unit/t_reader_accepts_canonical_shapes_and_refuses_near_misses.nim`

### A03 — `lockedCheckoutPathRejection` in `reader.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/reader.nim`, line 821: `if stack.len > 0:`
* **replace** `stack.len > 0`
* **with** `stack.len > 1`
* **what changes** A single-segment locked checkout path is refused.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a locked checkout path naming one plain directory is accepted`
* **new test** `tests/unit/t_reader_accepts_canonical_shapes_and_refuses_near_misses.nim`

### A04 — `declaredCheckoutPathRejection` in `reader.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/reader.nim`, line 609: `if value == workspaceRootCheckoutPath:`
* **replace** `value == workspaceRootCheckoutPath`
* **with** `false`
* **what changes** The canonical root spelling '.' is refused as a declared checkout path.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a manifest may declare the workspace root repository as exactly dot`
* **new test** `tests/unit/t_reader_accepts_canonical_shapes_and_refuses_near_misses.nim`

### A05 — `checkActiveProjectSet` in `reader.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/reader.nim`, line 1447: `if body.projects.len > 0:`
* **replace** `body.projects.len > 0`
* **with** `body.projects.len > 1`
* **what changes** A state file with a one-element projects list and no project key is accepted.
* **before** killed by the existing suite — red: `the state reader tells the empty set from the shapes it rejects`

### A06 — `readDevelopOverrides` in `reader.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/reader.nim`, line 1546: `if found == schemaDevelopOverridesV1 and o.replaces.isSome:`
* **replace** `found == schemaDevelopOverridesV1`
* **with** `found == schemaDevelopOverridesV2`
* **what changes** A v1 develop-overrides file carrying replaces is accepted and a v2 one refused.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a v1 develop-overrides file carrying replaces is refused naming the key`; `a v2 develop-overrides file carrying replaces reads with the value kept`
* **new test** `tests/unit/t_reader_accepts_canonical_shapes_and_refuses_near_misses.nim`

### A07 — `optNonEmptyString` in `settings.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/settings.nim`, line 143: `if result.isSome and result.get().len == 0:`
* **replace** `result.get().len == 0`
* **with** `false`
* **what changes** An empty string for a must-be-non-empty settings key is accepted.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `an empty records url in the settings file is refused naming the key`
* **new test** `tests/unit/t_settings_values_layers_and_role_reports.nim`

### A08 — `localPathUnderReproRejection` in `settings.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/settings.nim`, line 252: `if resolved == state or resolved.startsWith(state & DirSep):`
* **replace** `resolved.startsWith(state & DirSep)`
* **with** `false`
* **what changes** A manifest layer local_path under .repro/ is accepted.
* **before** killed by the existing suite — red: `the strict reader's rules hold in the tree decoder`

### A09 — `decodeSettingsTree` in `settings.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/settings.nim`, line 399: `c.optBool("verify", verify, "require_signature").get(false)`
* **replace** `false`
* **with** `true`
* **what changes** [verify] without require_signature reads as true.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a verify table without require_signature does not require signatures`
* **new test** `tests/unit/t_settings_values_layers_and_role_reports.nim`

### A10 — `composeSettingsLayers` in `settings.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/settings.nim`, line 650: `if local.url.isSome: url = local.url`
* **replace** `local.url.isSome`
* **with** `false`
* **what changes** The local file's url for a named shared layer is ignored; the layer is skipped.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a named shared layer without a url takes the local file's url`
* **new test** `tests/unit/t_settings_values_layers_and_role_reports.nim`

### A11 — `reportedFallbackPath` in `roles.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/roles.nim`, line 430: `if r.fallbackPath.len <= 1: @[] else: r.fallbackPath`
* **replace** `r.fallbackPath.len <= 1`
* **with** `r.fallbackPath.len < 1`
* **what changes** A directly declared role reports a one-element fallback path.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a role declared directly reports an empty fallback path`
* **new test** `tests/unit/t_settings_values_layers_and_role_reports.nim`

### A12 — `resolveRole` in `roles.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/roles.nim`, line 213: `break`
* **replace** the statement `break`
* **with** nothing (the statement is dropped)
* **what changes** A false (absent) declaration no longer wins over a profile's value.
* **before** killed by the existing suite — red: `false_declares_absence`

### A13 — `fragmentDeclarers` in `roles.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/roles.nim`, line 355: `elif rs.defaultProfile.isSome:`
* **replace** `rs.defaultProfile.isSome`
* **with** `false`
* **what changes** A fragment naming no profile ignores the workspace default profile.
* **before** killed by the existing suite — red: `false_declares_absence`; `fragment_beats_profile_beats_default_profile`

### A14 — `setAsideMalformedWorkspaceFile` in `diagnostics.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/diagnostics.nim`, line 191: `if not malformedWorkspaceFilesTolerated:`
* **replace** `not malformedWorkspaceFilesTolerated`
* **with** `false`
* **what changes** Outside tolerance a malformed state file is silently set aside instead of raising.
* **before** killed by the existing suite — red: `test_m13_writer_preserves_composer_mode_manifest_layers`; `test_m13_writer_refuses_a_layer_it_cannot_move`; `the state reader refuses the retired schema that carried layers`

### A15 — `refuseRetiredSettingsFile` in `retired_names.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/retired_names.nim`, line 118: `if not setAsideMalformedWorkspaceFile(err, mwkSettings, retired = true):`
* **replace** `mwkSettings`
* **with** `mwkState`
* **what changes** A retired settings file is recorded as a state-file failure.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `health records a retired settings file as a workspace-settings failure`
* **new test** `tests/unit/t_settings_values_layers_and_role_reports.nim`

### A16 — `branchRoleValueFromToml` in `types.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/types.nim`, line 249: `if node.boolVal:`
* **replace** `node.boolVal`
* **with** `not node.boolVal`
* **what changes** false/true for a role value are swapped.
* **before** killed by the existing suite — red: `a new fragment declaring a role is written as repo.v2 with mainline`; `every table decodes`; `the writer emits settings.v1 the reader reads back`

### B01 — `conflictingFieldIds` in `resolver.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/resolver.nim`, line 378: `result.add("revision")`
* **replace** the statement `result.add("revision")`
* **with** nothing (the statement is dropped)
* **what changes** A revision-only difference is not reported as a conflicting field.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `two set members that differ only in revision on one path are refused`; `a revision-only difference between two resolved repos is reported as the revision field`
* **new test** `tests/unit/t_layers_shadow_and_project_sets_refuse_disagreement.nim`

### B02 — `effectiveTags` in `resolver.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/resolver.nim`, line 560: `if repo.tags.len > 0: repo.tags`
* **replace** `repo.tags.len > 0`
* **with** `repo.tags.len > 1`
* **what changes** A repo with exactly one tag is treated as tagged default.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a repo declaring a single tag carries only that tag`
* **new test** `tests/unit/t_tag_filters_and_develop_overrides_keep_their_contract.nim`

### B03 — `repoSelectedByTags` in `resolver.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/resolver.nim`, line 574: `return false`
* **replace** the statement `return false`
* **with** nothing (the statement is dropped)
* **what changes** Exclusion tags no longer exclude.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `an excluded tag removes a repo even when nothing is requested`
* **new test** `tests/unit/t_tag_filters_and_develop_overrides_keep_their_contract.nim`

### B04 — `isVerbatimFetchBase` in `resolver.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/resolver.nim`, line 637: `fetch.endsWith(".git") or fetch.endsWith(".git/")`
* **replace** `fetch.endsWith(".git") or fetch.endsWith(".git/")`
* **with** `fetch.endsWith(".git") and fetch.endsWith(".git/")`
* **what changes** A fetch base ending in .git is no longer used verbatim.
* **before** killed by the existing suite — red: `t_unconverted_project_resolves_unchanged`

### B05 — `resolveFragment` in `resolver.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/resolver.nim`, line 1247: `if fragmentRevision.len > 0: fragmentRevision else: fragmentBranch`
* **replace** `fragmentRevision.len > 0`
* **with** `false`
* **what changes** A fragment's pinned revision is replaced by its branch.
* **before** killed by the existing suite — red: `t_project_members_and_branch_precedence`; `t_unconverted_project_resolves_unchanged`; `test_m6_resolve_reprobuild_project_happy_path`

### B06 — `expandMembers` in `resolver.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/resolver.nim`, line 1447: `continue`
* **replace** the statement `continue`
* **with** nothing (the statement is dropped)
* **what changes** A repo reached twice through members is appended twice.
* **before** killed by the existing suite — red: `t_members_dedup_by_checkout_path`

### B07 — `mergeLayerIntoResult` in `compose.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/compose.nim`, line 402: `if triple in seen:`
* **replace** `triple in seen`
* **with** `false`
* **what changes** A later layer's same-triple repo is appended instead of shadowing.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a later layer re-declaring a repo replaces the earlier declaration in place`
* **new test** `tests/unit/t_layers_shadow_and_project_sets_refuse_disagreement.nim`

### B08 — `composeManifestLayersWithOptions` in `compose.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/compose.nim`, line 519: `if options.layersMayOmitProject or entry.from_settings.get(false):`
* **replace** `options.layersMayOmitProject or entry.from_settings.get(false)`
* **with** `options.layersMayOmitProject and entry.from_settings.get(false)`
* **what changes** With layersMayOmitProject a non-settings layer lacking the project raises.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `an additive composition skips a state-file layer that lacks the project`; `a single layer lacking the project reports an unknown name, not an inaccessible workspace`
* **new test** `tests/unit/t_layers_shadow_and_project_sets_refuse_disagreement.nim`

### B09 — `composeManifestLayersWithOptions` in `compose.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/compose.nim`, line 563: `if not mergedAnyLayer and lookedFor.len > 0:`
* **replace** `lookedFor.len > 0`
* **with** `lookedFor.len > 1`
* **what changes** A single omittable layer lacking the project reports every layer inaccessible.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a single layer lacking the project reports an unknown name, not an inaccessible workspace`
* **new test** `tests/unit/t_layers_shadow_and_project_sets_refuse_disagreement.nim`

### B10 — `computeOverrideContentIdentity` in `override_resolution.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/override_resolution.nim`, line 248: `payload.writeStringRecord(entry.state)`
* **replace** the statement `payload.writeStringRecord(entry.state)`
* **with** nothing (the statement is dropped)
* **what changes** The override content identity no longer depends on state.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `the override identity changes with the override's state`
* **new test** `tests/unit/t_tag_filters_and_develop_overrides_keep_their_contract.nim`

### B11 — `resolvePackageWithOverrides` in `override_resolution.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/override_resolution.nim`, line 297: `if not dirExists(absPath) and not fileExists(absPath):`
* **replace** `not dirExists(absPath) and not fileExists(absPath)`
* **with** `not dirExists(absPath) or not fileExists(absPath)`
* **what changes** An override pointing at an existing directory is refused as missing.
* **before** killed by the existing suite — red: `test_m21_resolver_returns_override_when_present`; `test_m21_remove_override_restores_upstream`

### B12 — `addOverride` in `develop_overrides.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/develop_overrides.nim`, line 143: `` result.`override`[i] = entry ``
* **replace** the statement `` result.`override`[i] = entry ``
* **with** nothing (the statement is dropped)
* **what changes** addOverride for an existing package keeps the old entry.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `re-adding an override for the same package replaces the old entry`
* **new test** `tests/unit/t_tag_filters_and_develop_overrides_keep_their_contract.nim`

### B13 — `isExplicitDevelopOverride` in `develop_overrides.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/develop_overrides.nim`, line 320: `return p.len > developOverrideOnlyProvenancePrefix.len`
* **replace** `p.len > developOverrideOnlyProvenancePrefix.len`
* **with** `p.len >= developOverrideOnlyProvenancePrefix.len`
* **what changes** Provenance exactly the --only= prefix counts as explicit.
* **before** killed by the existing suite — red: `test_explicit_and_bulk_override_provenance_is_classified`

### B14 — `definedSetNamesAt` in `project_set.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/project_set.nim`, line 64: `if name notin result:`
* **replace** `name notin result`
* **with** `true`
* **what changes** A name defined in two ladder directories is listed twice.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a name defined in several ladder directories is listed once`
* **new test** `tests/unit/t_layers_shadow_and_project_sets_refuse_disagreement.nim`

### B15 — `resolveManifestNameAt` in `project_set.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/project_set.nim`, line 142: `if source.hasFile(rel.project):`
* **replace** `source.hasFile(rel.project)`
* **with** `false`
* **what changes** The projects/ rung of the name ladder is skipped.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `two set members that differ only in revision on one path are refused`; `a name defined only under projects resolves through the projects rung`
* **new test** `tests/unit/t_layers_shadow_and_project_sets_refuse_disagreement.nim`

### B16 — `unionResolved` in `project_set.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/project_set.nim`, line 296: `if differences.len > 0:`
* **replace** `differences.len > 0`
* **with** `differences.len > 1`
* **what changes** Two set members differing in one fact on a shared path are merged silently.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `two set members that differ only in revision on one path are refused`
* **new test** `tests/unit/t_layers_shadow_and_project_sets_refuse_disagreement.nim`

### C01 — `tomlQuote` in `manifest_editor.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/manifest_editor.nim`, line 134: `of '"': result.add("\\\"")`
* **replace** `"\\\""`
* **with** `"\""`
* **what changes** A double quote inside a value is not escaped.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a double quote inside a manifest value is written escaped`
* **new test** `tests/unit/t_manifest_and_lock_writers_escape_and_omit.nim`

### C02 — `renderKey` in `manifest_editor.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/manifest_editor.nim`, line 147: `if key.len > 0 and key.allCharsInSet({'A'..'Z', 'a'..'z', '0'..'9', '_', '-'}):`
* **replace** `{'A'..'Z', 'a'..'z', '0'..'9', '_', '-'}`
* **with** `{'A'..'Z', 'a'..'z', '0'..'9', '_'}`
* **what changes** Keys containing '-' are rendered quoted.
* **before** killed by the existing suite — red: `a missing table is appended under its own header`

### C03 — `manifestDocFromText` in `manifest_editor.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/manifest_editor.nim`, line 636: `if nl > start and text[nl - 1] == '\r':`
* **replace** `nl > start and text[nl - 1] == '\r'`
* **with** `false`
* **what changes** CRLF line endings are not recognised.
* **before** killed by the existing suite — red: `a CRLF file keeps its line endings`; `a CRLF file keeps CRLF at its end after an edit`

### C04 — `setKey` in `manifest_editor.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/manifest_editor.nim`, line 1313: `return false`
* **replace** the statement `return false`
* **with** nothing (the statement is dropped)
* **what changes** setKey with an unchanged value reports a change.
* **before** killed by the existing suite — red: `setting a key to the value it already has writes nothing`; `the editor keeps a v2 file v2 and refuses the retired spellings`

### C05 — `insertEntry` in `manifest_editor.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/manifest_editor.nim`, line 1216: `anchor = lastScalar`
* **replace** the statement `anchor = lastScalar`
* **with** nothing (the statement is dropped)
* **what changes** A new scalar goes after the table's last entry instead of the last scalar.
* **before** killed by the existing suite — red: `a role is added in place, in the same schema`; `t_manifest_editor_places_a_new_scalar_with_the_scalars`

### C06 — `removeKey` in `manifest_editor.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/manifest_editor.nim`, line 1333: `inc last`
* **replace** the statement `inc last`
* **with** nothing (the statement is dropped)
* **what changes** Removing an entry between blank lines leaves a double gap.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `removing a key between two blank lines leaves a single blank line`
* **new test** `tests/unit/t_manifest_and_lock_writers_escape_and_omit.nim`

### C07 — `insertElement` in `manifest_editor.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/manifest_editor.nim`, line 1397: `if doc.charAt(after) != ',':`
* **replace** `doc.charAt(after) != ','`
* **with** `false`
* **what changes** Appending to a one-per-line array without a trailing comma omits the comma.
* **before** killed by the existing suite — red: `the last element without a trailing comma gets one`

### C08 — `tomlEscape` in `lock_writer.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/lock_writer.nim`, line 155: `of '\\': result.add("\\\\")`
* **replace** `"\\\\"`
* **with** `"\\"`
* **what changes** A backslash in a lock field is emitted unescaped.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a backslash in a lock field is escaped and reads back unchanged`
* **new test** `tests/unit/t_manifest_and_lock_writers_escape_and_omit.nim`

### C09 — `serializeLockToToml` in `lock_writer.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/lock_writer.nim`, line 284: `if lock.createdBy.len > 0:`
* **replace** `lock.createdBy.len > 0`
* **with** `lock.createdBy.len >= 0`
* **what changes** An empty createdBy is emitted as created_by = "".
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `an empty lock creator is omitted from the lock text`
* **new test** `tests/unit/t_manifest_and_lock_writers_escape_and_omit.nim`

### C10 — `serializeLockToToml` in `lock_writer.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/lock_writer.nim`, line 299: `if entry.revision.len == 0:`
* **replace** `entry.revision.len == 0`
* **with** `false`
* **what changes** A repo entry with an empty revision is serialized instead of refused.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a locked repo without a revision is refused by the lock writer`
* **new test** `tests/unit/t_manifest_and_lock_writers_escape_and_omit.nim`

### C11 — `isReservedDeviceStem` in `lock_paths.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/lock_paths.nim`, line 101: `if upper.len == 4 and upper[3] in {'1'..'9'} and`
* **replace** `upper.len == 4`
* **with** `upper.len >= 4`
* **what changes** COM10-like names are treated as reserved device stems.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a two-digit COM or LPT name is not escaped as a device name`
* **new test** `tests/unit/t_lock_names_rel_paths_and_verification_gate.nim`

### C12 — `encodeLockPathSegment` in `lock_paths.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/lock_paths.nim`, line 117: `if result[^1] == '.':`
* **replace** `result[^1] == '.'`
* **with** `false`
* **what changes** A trailing '.' in a lock path segment is not escaped.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a trailing dot in a lock path name is escaped`
* **new test** `tests/unit/t_lock_names_rel_paths_and_verification_gate.nim`

### C13 — `parseLockRecordRelPath` in `lock_paths.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/lock_paths.nim`, line 248: `result.canonicalRelPath = result.relPath`
* **replace** the statement `result.canonicalRelPath = result.relPath`
* **with** nothing (the statement is dropped)
* **what changes** A valid canonical lock path parses with an empty canonicalRelPath.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a well-formed lock record path is its own canonical path`
* **new test** `tests/unit/t_lock_names_rel_paths_and_verification_gate.nim`

### C14 — `isCanonicalRepoName` in `lock_paths.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/lock_paths.nim`, line 263: `if part.len == 0 or part == "." or part == "..": return false`
* **replace** `part == ".."`
* **with** `false`
* **what changes** isCanonicalRepoName accepts '..' components.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a repo name with a parent-directory component is not canonical`
* **new test** `tests/unit/t_lock_names_rel_paths_and_verification_gate.nim`

### C15 — `normalizeRelPath` in `manifest_source.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/manifest_source.nim`, line 141: `if part.len == 0 or part == ".":`
* **replace** `part.len == 0 or part == "."`
* **with** `part.len == 0`
* **what changes** normalizeRelPath keeps '.' components.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a source-relative path drops current-directory components`
* **new test** `tests/unit/t_lock_names_rel_paths_and_verification_gate.nim`

### C16 — `isVerificationActive` in `provenance.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/provenance.nim`, line 68: `spec.requireSignature or spec.pinnedRevision.len > 0`
* **replace** `spec.requireSignature or spec.pinnedRevision.len > 0`
* **with** `spec.requireSignature and spec.pinnedRevision.len > 0`
* **what changes** Verification is inactive unless both a signature and a pin are required.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `requiring a signature alone turns manifest verification on`
* **new test** `tests/unit/t_lock_names_rel_paths_and_verification_gate.nim`

### D01 — `looksLikeSha` in `sync_planner.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/sync_planner.nim`, line 274: `if value.len < 7 or value.len > 64:`
* **replace** `value.len < 7`
* **with** `value.len < 8`
* **what changes** A 7-hex-char revision is no longer recognised as a SHA when choosing an attach branch.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a seven character hex revision is a commit, not a branch to attach to`
* **new test** `tests/unit/t_sync_planner_sha_matching_and_branch_choice.nim`

### D02 — `sameSha` in `sync_planner.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/sync_planner.nim`, line 266: `a.startsWith(b) or b.startsWith(a)`
* **replace** `a.startsWith(b) or b.startsWith(a)`
* **with** `a.startsWith(b)`
* **what changes** An abbreviated head SHA no longer matches the full locked tip.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `an abbreviated head commit matches the full locked revision`
* **new test** `tests/unit/t_sync_planner_sha_matching_and_branch_choice.nim`

### D03 — `classifyRepoState` in `sync_planner.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/sync_planner.nim`, line 453: `if observation.fetchFailed:`
* **replace** `observation.fetchFailed`
* **with** `false`
* **what changes** A failed fetch is classified from stale data instead of refused.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a failed fetch is refused even when the stale refs look current`
* **new test** `tests/unit/t_sync_planner_sha_matching_and_branch_choice.nim`

### D04 — `classifyRepoState` in `sync_planner.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/sync_planner.nim`, line 516: `observation.forcePushedBaseSha.len > 0`
* **replace** `observation.forcePushedBaseSha.len > 0`
* **with** `true`
* **what changes** A force-push rebase is scheduled without a recorded superseded base.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `an opted-in force-push rebase without a recorded base is refused`
* **new test** `tests/unit/t_sync_planner_sha_matching_and_branch_choice.nim`

### D05 — `chooseAttachBranch` in `sync_planner.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/sync_planner.nim`, line 329: `if candidate < result:`
* **replace** `candidate < result`
* **with** `candidate > result`
* **what changes** The fallback attach branch is the highest name instead of the lowest.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `without a preferred or well-known branch the lowest branch name is attached`
* **new test** `tests/unit/t_sync_planner_sha_matching_and_branch_choice.nim`

### D06 — `classifyMainlineSync` in `sync_planner.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/sync_planner.nim`, line 993: `result.action = if flavor == msfRebase: msaRebase else: msaMerge`
* **replace** `msaRebase`
* **with** `msaMerge`
* **what changes** Rebase flavor plans a merge.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a diverged clean branch synced with the rebase flavor plans a rebase`
* **new test** `tests/unit/t_sync_planner_sha_matching_and_branch_choice.nim`

### D07 — `isToolProvisioningPlatform` in `tool_provisioning_config.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/tool_provisioning_config.nim`, line 119: `dash > 0 and key[0 ..< dash] in ToolProvisioningPlatformCpus and`
* **replace** `key[0 ..< dash] in ToolProvisioningPlatformCpus`
* **with** `true`
* **what changes** An unknown cpu prefix is accepted as a platform.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `an override platform must name a known cpu before its os`
* **new test** `tests/unit/t_project_set_override_tables_and_root_refusal_text.nim`

### D08 — `readOverrideTable` in `tool_provisioning_config.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/tool_provisioning_config.nim`, line 148: `if platform.len > 0:`
* **replace** `platform.len > 0`
* **with** `false`
* **what changes** A platform table nested in a platform table is accepted.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a platform override table nested inside another platform table is refused`
* **new test** `tests/unit/t_project_set_override_tables_and_root_refusal_text.nim`

### D09 — `readWorkspaceProjects` in `workspace_branch.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/workspace_branch.nim`, line 883: `return @[local.workspace.project]`
* **replace** the statement `return @[local.workspace.project]`
* **with** nothing (the statement is dropped)
* **what changes** A state file with only the scalar project yields no projects.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a state file recording only the single project yields that project`
* **new test** `tests/unit/t_project_set_override_tables_and_root_refusal_text.nim`

### D10 — `refusalRemedy` in `root_role_manifests.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/root_role_manifests.nim`, line 311: `if d.currentBranch.len == 0 or d.followedRef.len == 0 or not d.atTip:`
* **replace** `not d.atTip`
* **with** `false`
* **what changes** A behind-the-tip diagnosis gets the already-at-tip remedy.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `a checkout behind the ref it follows is told to run workspace sync`
* **new test** `tests/unit/t_project_set_override_tables_and_root_refusal_text.nim`

### D11 — `describeFailures` in `root_role_manifests.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/root_role_manifests.nim`, line 221: `if i >= limit:`
* **replace** `i >= limit`
* **with** `i > limit`
* **what changes** describeFailures lists one failure more than its limit.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `the root manifest failure summary lists exactly its limit then a count`
* **new test** `tests/unit/t_project_set_override_tables_and_root_refusal_text.nim`

### D12 — `writeWorkspaceProjects` in `workspace_branch.nim`

* **target** `libs/repro_workspace_manifests/src/repro_workspace_manifests/workspace_branch.nim`, line 920: `if p.len > 0 and p notin deduped:`
* **replace** `p.len > 0 and p notin deduped`
* **with** `p.len > 0`
* **what changes** Duplicate project names are not folded out when writing.
* **before** SURVIVED (all 196 existing cases green)
* **after** killed — red: `writing a project set drops repeated and empty names in first-seen order`
* **new test** `tests/unit/t_project_set_override_tables_and_root_refusal_text.nim`
