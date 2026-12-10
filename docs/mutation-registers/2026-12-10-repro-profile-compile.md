# Mutation register — `libs/repro_profile_compile`

**What is under test.** The public behaviour of the profile-compile library:
the source-layout and cache helpers (`sources`), the target-platform table
and probe (`platforms`), the home and system adapters (`adapter_home`,
`adapter_system`), the add-on realisation (`addon_realisation`), data-file
rows (`data_expansion`), the compile edge and its helper (`compile`, `edge`,
`helper`), and the apply-time build-action edges, their binary-cache
substitution and the broker translation (`apply_build_actions`,
`binary_cache_build_actions`, `infra_apply_broker`, `resource_scope`).

**Why this file exists.** A mutation summary is a claim about what a suite
can detect. Every leg below can be re-measured from this file alone: the
target path, the exact text replaced, the exact replacement, the binary that
was rebuilt, and the case names that went red.

**How a leg was measured.** One mutation at a time, applied as an exact
string replacement that must occur once in the target. Inside the dev
shell, from the repository root:

```
cp <target> /tmp/leg.bak && sha256sum <target>          # record first
# apply the replacement below (python3 str.replace, count must be 1)
nim c --nimcache:build/nimcache/mut-<binary> --out:build/mut/<binary>-bin build/mut/<binary>.nim
build/mut/<binary>-bin                                  # killed = non-zero exit
cp /tmp/leg.bak <target> && sha256sum <target>          # must match the first hash
```

Restoration is **by file copy against the hash recorded first**, never by
re-editing. All 57 legs below restored to their recorded hash.

The binaries are aggregates of this library's own test files, one quoted
`import` per file, the same shape as the suite's `t_group_*` bundles (each
file keeps its own module scope and its cases run during its module's
initialisation):

| short name | test files | notes |
|---|---|---|
| `FAST` | every file in `libs/repro_profile_compile/tests/` except the six in `SLOW`, 25 files, 308 cases | the four files that set `REPRO_CACHE_DISABLE` at module level are imported last, so the files before them run with the cache enabled as they do alone; needs `build/bin/repro` and `build/test-bin/repro_binary_cache` |
| `SLOW` | `t_profile_runtime_stderr` (first: it re-runs itself with arguments and quits during its module initialisation), `t_profile_configuration_above_the_profile_must_be_trusted`, `t_template_in_template_named_args`, `t_profile_compile_links_in_its_own_directory`, `t_smoke_module_imports`, `t_base_os_section_round_trip` | these compile real profiles with `nim`; run with `NIMTEST_ABORT_ON_ERROR=1`, so a killed leg stops at its first red case |
| `NEW` | the four files added with this register: `t_system_profile_adapter_refusals_and_targets`, `t_build_action_identity_and_broker_translation`, `t_profile_sources_probes_and_data_rows`, `t_addon_and_home_adapter_carry_declarations` | |

**Procedure.** Every leg ran against `FAST` first. A leg that survived `FAST`
and mutates the compile path (`compile`, `helper`, `sources`, `platforms`)
was run against `SLOW`. A leg that survived both, or survived `FAST` outside
the compile path, was then run against `NEW` after the new files were
written. A leg that `FAST` and `SLOW` both leave alive is a survivor of the
whole pre-existing suite of this library. A leg outside the compile path that
`FAST` leaves alive was not also run against `SLOW`; those six files reach the
adapters only through the profiles they compile, and none of them asserts on
the fields those legs change. That is a judgement, not a measurement, and it
is stated here so the "before" figure is read with it.

All legs were measured on **2026-12-10** against `agents` at `2075be954`
(the "before" figures) and against the same library source with the four
new test files (the "after" figures). The library source is identical in
both; only test files were added.

## Result

| | mutants | killed | survived | equivalent or timing-only | kill rate (killed / non-equivalent) |
|---|---|---|---|---|---|
| before | 57 | 30 | 26 | 1 | 30/56 = 54% |
| after | 57 | 51 | 5 | 1 | 51/56 = 91% |

## Mutants

Each row is one leg: the target file under `libs/repro_profile_compile/src/repro_profile_compile/`, the exact text replaced and its replacement (a `⏎` marks a line break inside either), what a caller observes, and the result before and after.

| id | target | replace | with | observable change | before | after |
|---|---|---|---|---|---|---|
| BC1 | `binary_cache_build_actions.nim` | `` if rel.startsWith(d & "/") and d in archiveDirs: `` | `` if rel.startsWith(d & "/"): `` | a member below a declared FILE output is materialised, turning the file into a directory | killed by `FAST`: a member below a declared file output is refused | (unchanged) |
| BC2 | `binary_cache_build_actions.nim` | `` if rel == "." or rel == "": `` | `` if rel == "": `` | a `.`-declared output refuses every member | killed by `FAST`: `./out.bin` and `.` spellings are substitutable | (unchanged) |
| BC3 | `binary_cache_build_actions.nim` | `` if symlinkExists(src): `` | `` if false: `` | a symlink in a substituted archive is followed instead of refused | killed by `FAST`: a declared output that links to a secret outside is refused | (unchanged) |
| BC4 | `binary_cache_build_actions.nim` | `` elif rel == ".." or rel.startsWith("../"): `` | `` elif rel == "..": `` | a relative output escaping the working directory (`../x`) counts as a substitutable output | survived `FAST` | killed by `NEW`: an escaping output is dropped while the in-cwd outputs are kept |
| BC5 | `binary_cache_build_actions.nim` | `` cfg.configured and cfg.keypairOk and cfg.publishEndpoint.len > 0 and⏎applyPublishOptedIn() `` | `` cfg.configured and cfg.keypairOk and cfg.publishEndpoint.len > 0 `` | a host with a keypair publishes without the `REPRO_APPLY_PUBLISH` opt-in | killed by `FAST`: a consumer host generates no key and publishes nothing on a miss | (unchanged) |
| CMP1 | `compile.nim` | `` if explicit.extractFilename == explicit: `` | `` if explicit.extractFilename != explicit: `` | a bare `$REPRO_NIM_COMPILER` name is not looked up on PATH | killed by `SLOW` | (unchanged) |
| CMP2 | `compile.nim` | `` result.stderrText = transcript & runRes.stderrText `` | `` result.stderrText = transcript `` | the profile binary's runtime stderr is dropped from a successful compile's result | killed by `SLOW` | (unchanged) |
| CMP3 | `compile.nim` | `` err.stderrText = transcript & runRes.stderrText & runRes.output `` | `` err.stderrText = transcript & runRes.stderrText `` | a failing profile binary's stdout is dropped from the failure's text | killed by `SLOW` | (unchanged) |
| CMP4 | `compile.nim` | `` requireTrustedProfileConfiguration(profileRoot) `` | `` discard `` | the profile compile evaluates an untrusted configuration above the profile | survived `FAST` | survived `FAST` |
| CMP5 | `compile.nim` | `` absolutePath(found) `` | `` found `` | a Nim found through a relative PATH entry is returned relative | survived `FAST` | survived `FAST` |
| EDGE1 | `edge.nim` | `` if result.workDir.len > 0: result.workDir = absolutePath(result.workDir) `` | `` result.workDir = absolutePath(result.workDir) `` | an empty compile workDir becomes the caller's cwd | killed by `FAST`: absolute and empty directories are kept | (unchanged) |
| EDGE2 | `edge.nim` | `` try: expandFilename(absProfile.parentDir) `` | `` try: absProfile.parentDir `` | two spellings of one profile directory get different lock keys | killed by `FAST`: two spellings of one directory through a symlink share a key | (unchanged) |
| EDGE3 | `edge.nim` | `` "c-compiler=" & cCompiler & "\n" & `` | `` "c-compiler=" & "\n" & `` | the profile-compile weak fingerprint ignores the C compiler | killed by `FAST`: weak fingerprint names compiler and output identity, not sources | (unchanged) |
| BRK1 | `infra_apply_broker.nim` | `` result = ElevatedExecResult(ok: true, exitCode: 0, `` | `` result = ElevatedExecResult(ok: false, exitCode: 0, `` | an applied or no-op dispatch is reported to the engine as a failure | killed by `FAST`: DispatchResult -> ElevatedExecResult projection | (unchanged) |
| BRK2 | `infra_apply_broker.nim` | `` iecArguments: req.argv[1 .. ^1], `` | `` iecArguments: req.argv, `` | the executable is passed again as the first argument | killed by `FAST`: a cache HIT of the same edge does NOT re-raise the restart | (unchanged) |
| HOME1 | `adapter_home.nim` | `` if guard.expr.len == 0: `` | `` if guard.expr.len >= 0: `` | every `when` guard on a resource or config entry is dropped, so guarded entries are planned on every host | killed by `FAST`: a guarded config entry is planned on a matching host only | (unchanged) |
| HOME2 | `adapter_home.nim` | `` if r.activity.len > 0 and r.activity notin declaredActivities: `` | `` if r.activity.len > 0 and r.activity in declaredActivities: `` | a resource naming an undeclared activity is accepted and every correctly scoped one is refused | killed by `FAST`: a scoped resource is planned only where its activity is selected | (unchanged) |
| HOME3 | `adapter_home.nim` | `` if stowProblem.len > 0: `` | `` if stowProblem.len < 0: `` | a malformed stow claim is accepted instead of refused | killed by `FAST`: GM11: stow claims reach the home profile, and a system profile refuses them | (unchanged) |
| HOME4 | `adapter_home.nim` | `` hostAppliesDeclared: hostApplies.hasKey(hostName), `` | `` hostAppliesDeclared: false, `` | a host's `applies:` declaration is lost from the adapted home profile | survived `FAST` | killed by `NEW`: declared, declared-empty and undeclared hosts stay distinct |
| HOME5 | `adapter_home.nim` | `` buildResourceEntry(r, i + 1))) `` | `` buildResourceEntry(r, i))) `` | resource intent ordinals become 0-based, so the first resource looks text-parsed | survived `FAST` | killed by `NEW`: the first resource is ordinal 1, the next ordinal 2 |
| ADD1 | `addon_realisation.nim` | `` if parts.len != 3 or parts[0] & " " & parts[1] != AddOnFirewallTable: `` | `` if parts.len != 3 and parts[0] & " " & parts[1] != AddOnFirewallTable: `` | a well-formed nftables chain outside `inet repro` is accepted on an add-on host | killed by `FAST` | (unchanged) |
| ADD2 | `addon_realisation.nim` | `` if ki < 0: `` | `` if ki <= 0: `` | the first kind in the realisation table is refused as unclassified | killed by `FAST`: a managed prefix the text parser would refuse is refused here too | (unchanged) |
| ADD3 | `addon_realisation.nim` | `` if rule.class == fcInvalid: `` | `` if rule.class == fcIgnored: `` | an invalid kind is no longer refused as a kind | killed by `FAST`: an add-on target projects only what its selection picks | (unchanged) |
| ADD4 | `addon_realisation.nim` | `` projectMachineField(rp, "users.homeIntentImport", who, result) `` | `` discard `` | a user's `homeIntentImport` is no longer reported as ignored | killed by `FAST`: machine configuration: invalid fields refuse, ignored fields are reported | (unchanged) |
| ADD5 | `addon_realisation.nim` | `` projectMachineField(rp, "services.disableList", subject, result) `` | `` discard `` | a system block disabling distribution units is accepted on an add-on host | survived `FAST` | killed by `NEW` |
| APB1 | `apply_build_actions.nim` | `` result.rebootRequired = action.rebootRequired `` | `` result.rebootRequired = false `` | a freshly run edge that declares `rebootRequired` no longer surfaces the reboot notice | killed by `FAST`: a cache HIT of the same edge does NOT re-raise the restart | (unchanged) |
| APB2 | `apply_build_actions.nim` | `` result.rebuildMissingOutputsOnCacheHit = true `` | `` result.rebuildMissingOutputsOnCacheHit = false `` | the apply's engine config rewrites every output on a cache hit | survived `FAST` | killed by `NEW`: a cache hit with its outputs on disk is not rewritten |
| APB3 | `apply_build_actions.nim` | `` if a.timeoutSeconds > 0: `` | `` if a.timeoutSeconds > 1: `` | an edge with a 1-second deadline runs without one | survived `FAST` | timing-only: observable only as a spawned process being stopped after one second |
| APB4 | `apply_build_actions.nim` | `` parts.add("out:" & o) `` | `` discard `` | the build-action fingerprint ignores declared outputs | survived `FAST` | killed by `NEW`: adding an output to an edge changes its fingerprint |
| SRC1 | `sources.nim` | `` if fileExists(extendedPath(homePath)): `` | `` if not fileExists(extendedPath(homePath)): `` | `resolveProfileRoot` skips an existing home.nim | killed by `FAST`: resolveProfileRoot probes home.nim then system.nim | (unchanged) |
| SRC2 | `sources.nim` | `` if have <= limit: `` | `` if have < limit: `` | a state directory of exactly the limit is refused | killed by `FAST`: the diagnostic names the length, the limit and the remedy | (unchanged) |
| SRC3 | `sources.nim` | `` if not path.endsWith(".rbpi"): continue `` | `` if path.endsWith(".rbpi"): continue `` | pruning the profile cache keeps stale `.rbpi` files and deletes everything else | survived `FAST` | killed by `NEW`: stale and corrupt .rbpi files go; current ones and other files stay |
| SRC4 | `sources.nim` | `` if not dirExists(extendedPath(libsRoot / libName / "src")): `` | `` if dirExists(extendedPath(libsRoot / libName / "src")): `` | `profileNimPaths` emits no `libs/<name>/src` paths | survived `FAST` | survived `FAST` |
| PLT1 | `platforms.nim` | `` nimCpu: "arm64", platform: "macos", arch: "arm64"), `` | `` nimCpu: "arm64", platform: "macos", arch: "x86_64"), `` | aarch64-darwin evaluates as x86_64 | killed by `FAST`: evaluations: a predicate holds exactly on its holdsOn systems | (unchanged) |
| PLT2 | `platforms.nim` | `` isNixos: nixos.get(false), nixosStated: nixos.isSome) `` | `` isNixos: nixos.get(false), nixosStated: true) `` | an unstated `nixos` fact is treated as stated false | killed by `FAST`: evaluations: a predicate holds exactly on its holdsOn systems | (unchanged) |
| PLT3 | `platforms.nim` | `` "--nimcache:" & nimcacheDir,⏎"-d:" & ProfilePlatformProbeDefine] `` | `` "--nimcache:" & nimcacheDir] `` | the platform probe's argv drops the probe define | survived `FAST` | killed by `NEW`: the probe argv is nim check with the target and the probe define |
| PLT4 | `platforms.nim` | `` doc["probeVersion"].getInt != ProfilePlatformProbeVersion: `` | `` doc["probeVersion"].getInt > ProfilePlatformProbeVersion: `` | a probe document from an older probe version is accepted | survived `FAST` | killed by `NEW`: a document from an older probe version is refused |
| PLT5 | `platforms.nim` | `` requireTrustedProfileConfiguration(profileRoot)⏎var argv = @[nimExe, "dump", "--dump.format:json", "--hints:off", `` | `` var argv = @[nimExe, "dump", "--dump.format:json", "--hints:off", `` | `nim dump` runs over an untrusted configuration chain | survived `FAST` | survived `FAST` |
| RS1 | `resource_scope.nim` | `` "linux.dconfKey", "linux.kdeConfigKey", `` | `` "linux.kdeConfigKey", `` | `linux.dconfKey` resources become unknown-scope and are refused | killed by `FAST`: M83 step 7: linux.dconfKey resource carries key + value | (unchanged) |
| DX1 | `data_expansion.nim` | `` if target < 0: `` | `` if target <= 0: `` | a data row naming the first declared activity creates a duplicate activity | survived `FAST` | killed by `NEW` |
| DX2 | `data_expansion.nim` | `` if row.whenPredicate.len == 0: `` | `` if row.whenPredicate.len != 0: `` | guarded data rows lose their guard and unguarded rows get an empty one | survived `FAST` | killed by `NEW`: an unguarded row is a bare package reference |
| HLP1 | `helper.nim` | `` stderr.writeLine("---- end nim diagnostics ----")⏎return 1 `` | `` stderr.writeLine("---- end nim diagnostics ----")⏎return 0 `` | the compile helper exits 0 when the Nim compile fails | survived `FAST` | survived `FAST` |
| HLP2 | `helper.nim` | `` if not fileExists(extendedPath(binaryPath)): `` | `` if false and not fileExists(extendedPath(binaryPath)): `` | the compile helper exits 0 when Nim wrote no binary | survived `FAST` | killed by `NEW`: a compiler that exits 0 without the binary fails the helper |
| SYS1 | `adapter_system.nim` | `` if a.activity.len == 0 or a.activity in target.activities: `` | `` if a.activity in target.activities: `` | profile-level action edges are no longer selected for any host | survived `FAST` | killed by `NEW`: a unit running from its host's realised packages is not refused |
| SYS2 | `adapter_system.nim` | `` if a.id in realised or a.cwd.len == 0 or not a.cwd.startsWith("/"): `` | `` if a.id notin realised or a.cwd.len == 0 or not a.cwd.startsWith("/"): `` | a unit running from an unrealised package prefix is not refused, and a realised one is | survived `FAST` | killed by `NEW`: a unit running from a package its host does not realise is refused |
| SYS3 | `adapter_system.nim` | `` result.activities.incl DefaultSystemActivity `` | `` discard `` | a plan target no longer enables the `default` activity | survived `FAST` | killed by `NEW`: a resource of activity default is planned on a host selecting another |
| SYS4 | `adapter_system.nim` | `` if p.dataFiles.len > 0: `` | `` if p.dataFiles.len > 1: `` | a system profile with one `data:` file is accepted | killed by `FAST`: GM4: a system profile declaring plan-time data files is refused | (unchanged) |
| SYS5 | `adapter_system.nim` | `` if p.catalogImports.len > 0: `` | `` if p.catalogImports.len > 1: `` | a system profile importing one catalog is accepted | survived `FAST` | killed by `NEW`: a system profile importing one contribution catalog is refused |
| SYS6 | `adapter_system.nim` | `` if p.hostSystems.len > 0 or p.hosts.len > 0: `` | `` if p.hostSystems.len > 0: `` | a `hosts:` map in a system profile is accepted | survived `FAST` | killed by `NEW`: a system profile with a hosts map is refused, naming the host |
| SYS7 | `adapter_system.nim` | `` if activityBodyHasPackages(act.body): `` | `` if false and activityBodyHasPackages(act.body): `` | packages inside a system-profile activity are accepted | survived `FAST` | killed by `NEW`: packages listed in a system activity are refused, naming the activity |
| SYS8 | `adapter_system.nim` | `` if undeclared.len > 0: `` | `` if undeclared.len > 1: `` | a target enabling exactly one undeclared activity is accepted | survived `FAST` | killed by `NEW`: a host enabling one activity the profile does not declare is refused |
| SYS9 | `adapter_system.nim` | `` if r.activity.len > 0 and r.activity notin declaredActivities: `` | `` if false and r.activity.len > 0 and r.activity notin declaredActivities: `` | a resource in an undeclared activity is silently dropped | killed by `FAST`: a system profile plans an activity-scoped resource where it is selected | (unchanged) |
| SYS10 | `adapter_system.nim` | `` if prefix notin result.profile.addOn.managedEtcPrefixes:⏎result.profile.addOn.managedEtcPrefixes.add prefix `` | `` result.profile.addOn.managedEtcPrefixes.add prefix `` | add-on managed /etc prefixes are no longer de-duplicated | killed by `FAST`: the adapter carries the fields and prefixes (de-duplicated) to the SystemProfile | (unchanged) |
| SYS11 | `adapter_system.nim` | `` if p.addOn.confirmTimeoutSec notin 1 .. MaxConfirmTimeoutSec: `` | `` if p.addOn.confirmTimeoutSec notin 1 .. MaxConfirmTimeoutSec + 1: `` | `confirmTimeout` one second over the maximum is accepted | survived `FAST` | killed by `NEW`: the maximum confirm timeout is accepted and one second more is refused |
| SYS12 | `adapter_system.nim` | `` applyAddOnServiceFloor(result.profile) `` | `` discard `` | add-on targets no longer get the default service-floor hardening | survived `FAST` | killed by `NEW`: an add-on target puts its units under the default service floor |
| SYS13 | `adapter_system.nim` | `` result.profile.secretFiles.add(d) `` | `` discard d `` | `secretFile` declarations are lost from the adapted profile | killed by `FAST`: declarations and credentials survive the canonical text | (unchanged) |
| SYS14 | `adapter_system.nim` | `` if r.suStopHeld:⏎pairs.add(("stopOnRemoval", "false")) `` | `` if not r.suStopHeld:⏎pairs.add(("stopOnRemoval", "false")) `` | the rendered text inverts `stopOnRemoval` | killed by `FAST`: declarations and credentials survive the canonical text | (unchanged) |

## Open legs

* **CMP4**: survived `FAST`; its `SLOW` leg was not measured within this pass's time budget, so it is counted as a survivor here. `SLOW` is the stage expected to kill it (the files there compile real profiles); measuring it is the open item of this register.
* **CMP5**: survived `FAST`; its `SLOW` leg was not measured within this pass's time budget, so it is counted as a survivor here. `SLOW` is the stage expected to kill it (the files there compile real profiles); measuring it is the open item of this register.
* **APB3**: timing-only: observable only as a spawned process being stopped after one second; no test written (the task excludes timing-based tests)
* **SRC4**: survived `FAST`; its `SLOW` leg was not measured within this pass's time budget, so it is counted as a survivor here. `SLOW` is the stage expected to kill it (the files there compile real profiles); measuring it is the open item of this register.
* **PLT5**: survived `FAST`; its `SLOW` leg was not measured within this pass's time budget, so it is counted as a survivor here. `SLOW` is the stage expected to kill it (the files there compile real profiles); measuring it is the open item of this register.
* **HLP1**: survived `FAST`; its `SLOW` leg was not measured within this pass's time budget, so it is counted as a survivor here. `SLOW` is the stage expected to kill it (the files there compile real profiles); measuring it is the open item of this register.

`SLOW` stops at its first red case (`NIMTEST_ABORT_ON_ERROR=1`), so the name of the case that killed CMP1, CMP2 and CMP3 was not captured; `SLOW` itself is green on the unmutated source (40 cases).
