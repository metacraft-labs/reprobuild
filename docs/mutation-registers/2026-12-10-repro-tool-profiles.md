# Mutation register — `libs/repro_tool_profiles` (selection, prefix identity, declared executables, stat evidence, arm matching)

**What is under test.** The pure, documented decisions of the tool-profile
library that every `uses:` edge and every home-profile package reference goes
through:

* `realization_selection.nim` — which realization of a package is selected,
  for which target, under which policy and pins, and the lock identity it
  records;
* `prefix_portability.nim` — the staging-path leak scan and the identity of a
  realized input;
* `declared_executable.nim` — when a declared executable path is accepted;
* `executable_evidence.nim` — when cached stat evidence still describes the
  file it was taken from;
* `tarball_conformance.nim` — which catalog arm matches a host.

The large realizer in `repro_tool_profiles.nim` (download, extract, install)
is not in this pass: its behaviour is reached only through end-to-end
fixtures that take minutes per run, and is left for a pass of its own.

**How the pass was run.** A hand-rolled harness (the repository has no
mutation tool): one mutant at a time, the target's sha256 recorded first, the
`replace` text substituted for exactly one occurrence (the harness refuses a
pattern that occurs zero or several times), then each test source of the
mutant's binary list compiled and run, in order, under `timeout`; the first
red source kills the mutant. The target is restored by copying the backup
taken before the edit and its hash is compared with the recorded one; every
one of the 90 restores matched (for `realization_selection.nim`,
`d763fbba0692…`). The before pass was stopped once, at R08, to narrow the
binary lists; that file was restored from git, its hash checked, and R08 run
again from the start.

**How to re-measure one leg.** From the repository root, in the dev shell:

```
cp <target> /tmp/leg.bak && sha256sum <target>          # record first
# replace exactly one occurrence of the `replace` text with the `with` text
# (python3 str.replace(old, new, 1); ⏎ in the tables below is a newline)
nim c --nimcache:build/nimcache/leg --out:/tmp/leg-bin \
  libs/repro_tool_profiles/tests/<binary>.nim && /tmp/leg-bin   # must go red
cp /tmp/leg.bak <target> && sha256sum <target>          # must match the first hash
```

Binary lists (each mutant's `group` below):

| group | binaries, in order |
|---|---|
| `RS` | `t_realization_selection` |
| `RSP` | `t_realization_selection`, `t_provisioning_pin_selects_and_keys` |
| `RSU` | `t_realization_selection`, `t_provisioning_pin_selects_and_keys`, `t_uses_realization_version_range` |
| `PP` | `t_tool_prefix_identity_and_leak_scan` |
| `DE` | before: `t_a_symlinked_declared_executable_is_not_reported_missing`; after: `t_declared_executable_accepts_only_safe_runnable_paths` first |
| `EE` | before: `t_path_mode_probes_the_binary_a_realization_names`; after: `t_executable_evidence_detects_any_stat_change` first |
| `TC` | before: `t_realization_selection`; after: `t_tarball_arm_matching_reads_catalog_spellings` first |

The binary lists are narrower than "every test of the module", deliberately
and for time: each test source takes 30 s to 3 min to compile. The before
pass started with `t_provisioning_pin_selects_and_keys` behind every
`realization_selection` mutant; it killed none of R01–R07, so from R08 on it
was kept only for the lock-identity, contributor and ambiguity mutants
(`RSP`), and `t_uses_realization_version_range` only for the version-range
and pin mutants (`RSU`). A survivor below therefore survived *its* list; it
was not run against all 26 sources.

## Result

Measured 2026-12-10 against `agents` at `2075be954a78` (module sources
unchanged by this work; only tests were added).

| pass | mutants | killed | survived | equivalent | kill rate |
|---|---|---|---|---|---|
| before (existing tests) | 90 | 32 | 58 | — | 35.6 % |
| after (with the added cases) | 90 | 88 | 0 | 2 | 97.8 % (100 % of non-equivalent) |

Equivalent mutants (no observable difference, so no test can kill them):

* **R47** — `parsePlatformCpuToken` already reads `arm64` as aarch64, so
  `platformOfTriple`'s own `arm64` spelling never changes the result.
* **R57** — an ambient selection (PATH, Scoop inventory) never carries a
  contributor, so `contributorLockIdentity("", id)` returns `id` and the
  branch is a shortcut, not a different identity.

No survivor revealed a defect: every one was a gap in what the tests
observed, not a wrong behaviour.

## Mutants

`⏎` is a newline in the replaced text. "killed by" names the first red
source and its first red case.

| id | file | group | replace | with | before | after | disposition |
|---|---|---|---|---|---|---|---|
| R01 | `realization_selection.nim` | `RS` | `if value.len > 0: value else: "canonical-package"` | `if value.len > 0: value else: ""` | survived | killed by `t_realization_selection` — the canonical provider is named, never left blank, in a refusal |  |
| R02 | `realization_selection.nim` | `RS` | `  if contributor.len == 0:⏎    realizationIdentity` | `  if contributor.len >= 0:⏎    realizationIdentity` | killed by `t_realization_selection` — a pinned contributor identity matches the contributor form | — (killed before; not re-run) |  |
| R03 | `realization_selection.nim` | `RS` | `result = value.strip().toLowerAscii()` | `result = value.strip()` | survived | killed by `t_realization_selection` — an archive digest pins in verification precedence, lower-cased and prefixed once |  |
| R04 | `realization_selection.nim` | `RS` | `if result.startsWith(algorithm & ":"):` | `if false:` | survived | killed by `t_realization_selection` — an archive digest pins in verification precedence, lower-cased and prefixed once |  |
| R05 | `realization_selection.nim` | `RS` | `  elif record.detail.sha512.len > 0:⏎    "sha512:"` | `  elif false:⏎    "sha512:"` | killed by `t_realization_selection` — installer-class work belongs to the home archive realizer | — (killed before; not re-run) |  |
| R06 | `realization_selection.nim` | `RS` | `  elif record.detail.sha1.len > 0:⏎    "sha1:"` | `  elif false:⏎    "sha1:"` | survived | killed by `t_realization_selection` — an archive digest pins in verification precedence, lower-cased and prefixed once |  |
| R07 | `realization_selection.nim` | `RS` | `if narHash.len > 0 and not result.contains("narHash="):` | `if narHash.len > 0:` | survived | killed by `t_realization_selection` — a nixpkgs attribute's identity names the locked revision and its narHash exactly once |  |
| R08 | `realization_selection.nim` | `RS` | `result.add("&narHash=")` | `result.add("?narHash=")` | survived | killed by `t_realization_selection` — a nixpkgs attribute's identity names the locked revision and its narHash exactly once |  |
| R09 | `realization_selection.nim` | `RSP` | `if selected.nixpkgsRef.len > 0 and selected.selector.startsWith("nixpkgs#"):` | `if false:` | survived | killed by `t_realization_selection` — a nixpkgs attribute's identity names the locked revision and its narHash exactly once |  |
| R10 | `realization_selection.nim` | `RSP` | `  elif record.nixpkgsRef.len > 0:⏎    effectiveNixSelector(record)` | `  elif false:⏎    effectiveNixSelector(record)` | survived | killed by `t_realization_selection` — a nixpkgs attribute's identity names the locked revision and its narHash exactly once |  |
| R11 | `realization_selection.nim` | `RSP` | `    "scoop:" & record.bucket & "/" & record.app` | `    "scoop:" & record.app` | killed by `t_realization_selection` — nix and scoop records are pinned by their lock identity too | — (killed before; not re-run) |  |
| R12 | `realization_selection.nim` | `RS` | `identity.replace("\n", " ")` | `identity` | survived | killed by `t_realization_selection` — a withdrawn contributor identity is named on one line, with only what that contributor offers |  |
| R13 | `realization_selection.nim` | `RSP` | `    elif contributorAllowed(record.contributor, contributor) and⏎        own notin result.withheld:` | `    elif own notin result.withheld:` | survived | killed by `t_realization_selection` — a withdrawn contributor identity is named on one line, with only what that contributor offers |  |
| R14 | `realization_selection.nim` | `RSP` | `      (if withheld.len > 0:` | `      (if false:` | killed by `t_realization_selection` — a withdrawn identity is a miss naming it and what is offered, never a re-selection | — (killed before; not re-run) |  |
| R15 | `realization_selection.nim` | `RS` | `if detail.installMethod.len > 0 and detail.installMethod != "extract":` | `if detail.installMethod.len > 0:` | survived | killed by `t_realization_selection` — each operation a record asks for is named, and nothing it does not ask for |  |
| R16 | `realization_selection.nim` | `RS` | `if record.archiveType.toLowerAscii() in InstallerOnlyArchiveTypes:` | `if record.archiveType in InstallerOnlyArchiveTypes:` | survived | killed by `t_realization_selection` — each operation a record asks for is named, and nothing it does not ask for |  |
| R17 | `realization_selection.nim` | `RS` | `if detail.nested7z: result.add("nested7z")` | `if false: result.add("nested7z")` | survived | killed by `t_realization_selection` — each operation a record asks for is named, and nothing it does not ask for |  |
| R18 | `realization_selection.nim` | `RS` | `  if record.sha256.len == 0 and⏎      (detail.sha512.len > 0` | `  if true and⏎      (detail.sha512.len > 0` | survived | killed by `t_realization_selection` — each operation a record asks for is named, and nothing it does not ask for |  |
| R19 | `realization_selection.nim` | `RS` | `if record.stripComponents > 0: result.add("stripComponents")` | `if record.stripComponents >= 0: result.add("stripComponents")` | killed by `t_realization_selection` — strip, alias, prune, launcher and closure belong to the uses: edge | — (killed before; not re-run) |  |
| R20 | `realization_selection.nim` | `RS` | `if record.prunePaths.len > 0: result.add("prune")` | `if false: result.add("prune")` | survived | killed by `t_realization_selection` — each operation a record asks for is named, and nothing it does not ask for |  |
| R21 | `realization_selection.nim` | `RS` | `  if not level.ok:⏎    return (false` | `  if false:⏎    return (false` | killed by `t_realization_selection` — an unreadable floor is refused, never read as floorless or skipped | — (killed before; not re-run) |  |
| R22 | `realization_selection.nim` | `RS` | `  if not features.ok:⏎    return (false` | `  if false:⏎    return (false` | survived | killed by `t_realization_selection` — every unreadable platform token of a record is refused by name |  |
| R23 | `realization_selection.nim` | `RS` | `  if not cpu.ok:⏎    return (false` | `  if false:⏎    return (false` | survived | killed by `t_realization_selection` — every unreadable platform token of a record is refused by name |  |
| R24 | `realization_selection.nim` | `RSU` | `if ch in Whitespace:` | `if ch == ' ':` | killed by `t_uses_realization_version_range` — whitespace separates the selector from its range | — (killed before; not re-run) |  |
| R25 | `realization_selection.nim` | `RSU` | `  if version.len == 0: return false` | `  if version.len == 0: return true` | killed by `t_uses_realization_version_range` — unversioned records are admitted only without a range | — (killed before; not re-run) |  |
| R26 | `realization_selection.nim` | `RSU` | `  except ESemverParse:⏎    false` | `  except ESemverParse:⏎    true` | killed by `t_uses_realization_version_range` — invalid ranges and versions cannot silently select | — (killed before; not re-run) |  |
| R27 | `realization_selection.nim` | `RSU` | `    if version.len > 0 and record.detail.version != version:⏎      continue` | `    if false:⏎      continue` | killed by `t_realization_selection` — a version pin selects that version and names what is offered when it is absent | — (killed before; not re-run) |  |
| R28 | `realization_selection.nim` | `RSU` | `if platformMatched and (version.len > 0 or range.isSome):` | `if platformMatched and version.len > 0:` | killed by `t_uses_realization_version_range` — tarball refuses the reported just >=2.0 mismatch | — (killed before; not re-run) |  |
| R29 | `realization_selection.nim` | `RSU` | `    elif contributorFiltered and contributor.isSome:` | `    elif false:` | killed by `t_uses_realization_version_range` — profile exact pins stay exact and contributor pins still filter | — (killed before; not re-run) |  |
| R30 | `realization_selection.nim` | `RSP` | `  if contributor.isNone and result.contributors.len > 1:⏎    result.status = kcAmbiguous⏎    result.detail = "eligible tarball` | `  if contributor.isNone and result.contributors.len > 2:⏎    result.status = kcAmbiguous⏎    result.detail = "eligible tarball` | killed by `t_realization_selection` — two eligible contributors are ambiguous | — (killed before; not re-run) |  |
| R31 | `realization_selection.nim` | `RS` | `        if v.len > 0 and v notin refusedVersions:` | `        if false:` | survived | killed by `t_realization_selection` — a capability shortfall names the version it refused |  |
| R32 | `realization_selection.nim` | `RSU` | `    if not matchesVersionRange(record.detail.version, range): continue` | `    discard` | killed by `t_uses_realization_version_range` — tarball refuses the reported just >=2.0 mismatch | — (killed before; not re-run) |  |
| R33 | `realization_selection.nim` | `RS` | `target.os in {poLinux, poMacos}` | `target.os in {poLinux}` | killed by `t_realization_selection` — nix serves linux and macos targets, never windows | — (killed before; not re-run) |  |
| R34 | `realization_selection.nim` | `RS` | `    if version.len > 0 and record.version != version:⏎      continue⏎    if record.version.len > 0` | `    if false:⏎      continue⏎    if record.version.len > 0` | killed by `t_realization_selection` — a version pin makes nix ineligible (a nixPackage names no version) | — (killed before; not re-run) |  |
| R35 | `realization_selection.nim` | `RS` | `    if record.version.len > 0 and not matchesVersionRange(record.version,` | `    if not matchesVersionRange(record.version,` | killed by `t_realization_selection` — an unversioned nix record stays eligible under a range (checked after realization) | — (killed before; not re-run) |  |
| R36 | `realization_selection.nim` | `RS` | `(if version.len > 0 and "unversioned" in versions:` | `(if false:` | survived | killed by `t_realization_selection` — an unversioned nix record refuses a pin and says why |  |
| R37 | `realization_selection.nim` | `RSP` | `  if contributor.isNone and result.contributors.len > 1:⏎    result.status = kcAmbiguous⏎    result.index = -1⏎    result.detail = "eligible nix` | `  if contributor.isNone and result.contributors.len > 2:⏎    result.status = kcAmbiguous⏎    result.index = -1⏎    result.detail = "eligible nix` | killed by `t_provisioning_pin_selects_and_keys` — unpinned, two contributors refuse in every family, independent of declaration order | — (killed before; not re-run) |  |
| R38 | `realization_selection.nim` | `RSP` | `  if result.index < 0 and contributorMatched:` | `  if result.index < 0:` | killed by `t_provisioning_pin_selects_and_keys` — a pin is never relaxed to another contributor | — (killed before; not re-run) |  |
| R39 | `realization_selection.nim` | `RSU` | `  target.os == poWindows` | `  true` | killed by `t_realization_selection` — scoop serves windows only and honours an exact version | — (killed before; not re-run) |  |
| R40 | `realization_selection.nim` | `RSU` | `    if not matchesVersionRange(record.version, range): continue` | `    discard` | killed by `t_uses_realization_version_range` — scoop refuses incompatible offered version | — (killed before; not re-run) |  |
| R41 | `realization_selection.nim` | `RSU` | `    if (version.len > 0 or range.isSome) and not versionMatched and` | `    if false and` | killed by `t_realization_selection` — scoop serves windows only and honours an exact version | — (killed before; not re-run) |  |
| R42 | `realization_selection.nim` | `RSP` | `  if contributor.isNone and result.contributors.len > 1:⏎    result.status = kcAmbiguous⏎    result.index = -1⏎    result.detail = "eligible scoop` | `  if contributor.isNone and result.contributors.len > 2:⏎    result.status = kcAmbiguous⏎    result.index = -1⏎    result.detail = "eligible scoop` | killed by `t_provisioning_pin_selects_and_keys` — unpinned, two contributors refuse in every family, independent of declaration order | — (killed before; not re-run) |  |
| R43 | `realization_selection.nim` | `RS` | `case token.strip().toLowerAscii()` | `case token` | survived | killed by `t_realization_selection` — policy tokens read case- and space-insensitively, each to its kind |  |
| R44 | `realization_selection.nim` | `RS` | `of "nix": (true, rkNix)` | `of "nix": (true, rkPath)` | survived | killed by `t_realization_selection` — policy tokens read case- and space-insensitively, each to its kind |  |
| R45 | `realization_selection.nim` | `RS` | `parts.add($step.kind & ": " & step.reason)` | `parts.add(step.reason)` | survived | killed by `t_realization_selection` — a trace names each kind with its reason, in policy order |  |
| R46 | `realization_selection.nim` | `RS` | `  if not useDef.platformsDeclared:⏎    return PackageAvailability(declared: false)` | `  if true:⏎    return PackageAvailability(declared: false)` | survived | killed by `t_realization_selection` — a recipe's uses: carries the declared platforms to the same gate |  |
| R47 | `realization_selection.nim` | `RS` | `if parts[0] == "arm64": "aarch64"` | `if false: "aarch64"` | survived | survived | equivalent: `parsePlatformCpuToken` already reads `arm64` as aarch64, so the triple's spelling never reaches selection differently |
| R48 | `realization_selection.nim` | `RS` | `if part.startsWith("mingw") or part == "windows"` | `if part == "windows"` | survived | killed by `t_realization_selection` — a target triple names its platform |  |
| R49 | `realization_selection.nim` | `RS` | `elif part.startsWith("darwin") or part.startsWith("macos"):` | `elif part.startsWith("darwin") or part.startsWith("macos") or part == "apple":` | survived | killed by `t_realization_selection` — a target triple names its platform |  |
| R50 | `realization_selection.nim` | `RS` | `  if os == poAny:⏎    return none(RealizationTarget)` | `  if false:⏎    return none(RealizationTarget)` | survived | killed by `t_realization_selection` — a target triple names its platform |  |
| R51 | `realization_selection.nim` | `RS` | `  refuseUnavailablePlatform(request.packageName, request.availability, target)` | `  discard` | killed by `t_realization_selection` — a declared platform constraint refuses before any kind, PATH included | — (killed before; not re-run) |  |
| R52 | `realization_selection.nim` | `RS` | `        if hit.found and (request.version.len == 0 or⏎            hit.version == request.version):` | `        if hit.found:` | survived | killed by `t_realization_selection` — the Scoop inventory honours a version pin and is not consulted under a contributor pin |  |
| R53 | `realization_selection.nim` | `RSP` | `          request.contributor.isNone and request.lockIdentity.len == 0:` | `          true:` | survived | killed by `t_realization_selection` — the Scoop inventory honours a version pin and is not consulted under a contributor pin |  |
| R54 | `realization_selection.nim` | `RSP` | `      elif request.contributor.isSome:` | `      elif false:` | survived | killed by `t_realization_selection` — a pinned contributor, lock identity or version is never served from PATH |  |
| R55 | `realization_selection.nim` | `RS` | `      elif request.version.len > 0:⏎        choice.status = kcVersionNotOffered` | `      elif false:⏎        choice.status = kcVersionNotOffered` | survived | killed by `t_realization_selection` — a pinned contributor, lock identity or version is never served from PATH |  |
| R56 | `realization_selection.nim` | `RS` | `          if request.probeNames.len > 0: request.probeNames` | `          if false: request.probeNames` | survived | killed by `t_realization_selection` — PATH is probed for the request's executable names, not the package name |  |
| R57 | `realization_selection.nim` | `RS` | `        if result.ambient: result.realizationLockIdentity` | `        if false: result.realizationLockIdentity` | survived | survived | equivalent: an ambient selection never carries a contributor, so `contributorLockIdentity("", id)` returns `id` unchanged |
| R58 | `realization_selection.nim` | `RS` | `  let definitionKnown = request.definitionKnown or⏎    useDef.nixProvisioning.len > 0` | `  let definitionKnown = request.definitionKnown or⏎    false` | survived | killed by `t_realization_selection` — a package with declared records is a known package, and a missing pinned version is named |  |
| R59 | `realization_selection.nim` | `RS` | `        (if request.version.len > 0: " at version '" & request.version & "'"` | `        (if false: " at version '" & request.version & "'"` | survived | killed by `t_realization_selection` — a package with declared records is a known package, and a missing pinned version is named |  |
| R60 | `realization_selection.nim` | `RSP` | `      elif request.lockIdentity.len > 0:⏎        choice.status = kcLockedIdentityNotOffered` | `      elif false:⏎        choice.status = kcLockedIdentityNotOffered` | survived | killed by `t_realization_selection` — a pinned contributor, lock identity or version is never served from PATH |  |
| P01 | `prefix_portability.nim` | `PP` | `      carry = window[window.len - longest .. ^1]` | `      carry = ""` | killed by `t_tool_prefix_identity_and_leak_scan` — a path across a read-chunk boundary is still found | — (killed before; not re-run) |  |
| P02 | `prefix_portability.nim` | `PP` | `let needle = if stagingPath.len > 0: stagingPath else: stagingRoot` | `let needle = stagingRoot` | survived | killed by `t_tool_prefix_identity_and_leak_scan` — an explicit staging path is what is searched for |  |
| P03 | `prefix_portability.nim` | `PP` | `          result.add(StagingPathLeak(file: relative,⏎            spelling: "symlink-target"))` | `          discard` | killed by `t_tool_prefix_identity_and_leak_scan` — a symbolic link into the staging tree by absolute path is a leak | — (killed before; not re-run) |  |
| P04 | `prefix_portability.nim` | `PP` | `    if result.len >= MaxReportedLeaks:` | `    if result.len >= 1:` | killed by `t_tool_prefix_identity_and_leak_scan` — each spelling of the staging path is found and named | — (killed before; not re-run) |  |
| P05 | `prefix_portability.nim` | `PP` | `  if leaks.len == 0:⏎    return` | `  if true:⏎    return` | killed by `t_tool_prefix_identity_and_leak_scan` — each spelling of the staging path is found and named | — (killed before; not re-run) |  |
| P06 | `prefix_portability.nim` | `PP` | `    if node{"schema"}.getStr() != PrefixIdentitySchema:⏎      return` | `    if false:⏎      return` | survived | killed by `t_tool_prefix_identity_and_leak_scan` — a record of another schema, or a key of the wrong shape, is not a key |  |
| P07 | `prefix_portability.nim` | `PP` | `  value.len == 64 and value.allCharsInSet` | `  true or value.allCharsInSet` | survived | killed by `t_tool_prefix_identity_and_leak_scan` — a record of another schema, or a key of the wrong shape, is not a key |  |
| P08 | `prefix_portability.nim` | `PP` | `  storeDir & (if slash < 0: rest else: rest[0 ..< slash])` | `  storeDir & rest` | killed by `t_tool_prefix_identity_and_leak_scan` — a host path is an incomplete input | — (killed before; not re-run) |  |
| P09 | `prefix_portability.nim` | `PP` | `    dir = parent⏎` | `    break⏎` | killed by `t_tool_prefix_identity_and_leak_scan` — a sealed prefix names its recorded key, from any file inside it | — (killed before; not re-run) |  |
| P10 | `prefix_portability.nim` | `PP` | `  parts.sort()⏎` | `  discard⏎` | survived | killed by `t_tool_prefix_identity_and_leak_scan` — the local digest and the build keys do not depend on input order |  |
| P11 | `prefix_portability.nim` | `PP` | `      if key notin keys:⏎        keys.add(key)` | `      if true:⏎        keys.add(key)` | survived | killed by `t_tool_prefix_identity_and_leak_scan` — the local digest and the build keys do not depend on input order |  |
| P12 | `prefix_portability.nim` | `PP` | `  keys.sort()⏎` | `  discard⏎` | survived | killed by `t_tool_prefix_identity_and_leak_scan` — the local digest and the build keys do not depend on input order |  |
| P13 | `prefix_portability.nim` | `PP` | `    if input.incomplete.len > 0:⏎      result.add(input.incomplete)` | `    if true:⏎      result.add(input.incomplete)` | survived | killed by `t_tool_prefix_identity_and_leak_scan` — an input with no realized path is incomplete, and says so |  |
| P14 | `prefix_portability.nim` | `PP` | `    result.incomplete = role & " has no realized path"` | `    discard` | survived | killed by `t_tool_prefix_identity_and_leak_scan` — an input with no realized path is incomplete, and says so |  |
| D01 | `declared_executable.nim` | `DE` | `if normalized.len == 0 or normalized.startsWith("/"):` | `if normalized.len == 0:` | survived | killed by `t_declared_executable_accepts_only_safe_runnable_paths` — an empty, absolute or escaping declaration is unsafe |  |
| D02 | `declared_executable.nim` | `DE` | `    if part == "..":` | `    if false:` | killed by `t_a_symlinked_declared_executable_is_not_reported_missing` — probeDeclaredExecutable returns a verdict per failure mode | — (killed before; not re-run) |  |
| D03 | `declared_executable.nim` | `DE` | `if lower.endsWith(ext) or lower.contains(ext & "."):` | `if lower.endsWith(ext):` | survived | killed by `t_declared_executable_accepts_only_safe_runnable_paths` — a data declaration needs no execute bit, in any case and with a version suffix, but must exist |  |
| D04 | `declared_executable.nim` | `DE` | `let lower = declaredExecutablePath.toLowerAscii` | `let lower = declaredExecutablePath` | survived | killed by `t_declared_executable_accepts_only_safe_runnable_paths` — a data declaration needs no execute bit, in any case and with a version suffix, but must exist |  |
| D05 | `declared_executable.nim` | `DE` | `  if {fpUserExec, fpGroupExec, fpOthersExec}.anyIt(` | `  if {fpUserExec}.anyIt(` | survived | killed by `t_declared_executable_accepts_only_safe_runnable_paths` — any execute bit makes a file executable |  |
| D06 | `declared_executable.nim` | `DE` | `  if rejectSymlinks:⏎` | `  if true:⏎` | killed by `t_a_symlinked_declared_executable_is_not_reported_missing` — probeDeclaredExecutable returns a verdict per failure mode | — (killed before; not re-run) |  |
| D07 | `declared_executable.nim` | `DE` | `  if not fileExists(extendedPath(candidate)):⏎    result.verdict = deMissing` | `  if not fileExists(extendedPath(candidate)) and not declaredExecutablePath.isDataDeclaration:⏎    result.verdict = deMissing` | survived | killed by `t_declared_executable_accepts_only_safe_runnable_paths` — a data declaration needs no execute bit, in any case and with a version suffix, but must exist |  |
| E01 | `executable_evidence.nim` | `EE` | `  a.recorded and b.recorded and a.size == b.size and` | `  a.size == b.size and` | survived | killed by `t_executable_evidence_detects_any_stat_change` — unrecorded evidence is never the same state |  |
| E02 | `executable_evidence.nim` | `EE` | `    a.mtimeNs == b.mtimeNs and a.ctimeNs == b.ctimeNs and` | `    a.ctimeNs == b.ctimeNs and` | survived | killed by `t_executable_evidence_detects_any_stat_change` — every stat field takes part in the comparison |  |
| E03 | `executable_evidence.nim` | `EE` | `    a.fileIdLow == b.fileIdLow` | `    true` | survived | killed by `t_executable_evidence_detects_any_stat_change` — every stat field takes part in the comparison |  |
| E04 | `executable_evidence.nim` | `EE` | `e.recordedAtNs - max(e.mtimeNs, e.ctimeNs) < RacyWindowNs` | `e.recordedAtNs - e.mtimeNs < RacyWindowNs` | survived | killed by `t_executable_evidence_detects_any_stat_change` — a recent modification or change time is racy |  |
| E05 | `executable_evidence.nim` | `EE` | `< RacyWindowNs` | `<= RacyWindowNs` | survived | killed by `t_executable_evidence_detects_any_stat_change` — a recent modification or change time is racy |  |
| T01 | `tarball_conformance.nim` | `TC` | `let osOk = armOs.len == 0 or armOs == "any" or armOs == wantOs` | `let osOk = armOs.len == 0 or armOs == wantOs` | survived | killed by `t_tarball_arm_matching_reads_catalog_spellings` — an empty field and any are both wildcards |  |
| T02 | `tarball_conformance.nim` | `TC` | `(wantCpu == "x86_64" and armCpu in ["amd64", "x64"]) or` | `false or` | survived | killed by `t_tarball_arm_matching_reads_catalog_spellings` — the x86_64 and aarch64 spellings catalogs use all match |  |
| T03 | `tarball_conformance.nim` | `TC` | `(wantCpu == "aarch64" and armCpu in ["arm64"])` | `false` | survived | killed by `t_tarball_arm_matching_reads_catalog_spellings` — the x86_64 and aarch64 spellings catalogs use all match |  |
| T04 | `tarball_conformance.nim` | `TC` | `let armOs = arm.os.toLowerAscii` | `let armOs = arm.os` | survived | killed by `t_tarball_arm_matching_reads_catalog_spellings` — tokens compare case-insensitively, and a different OS never matches |  |
