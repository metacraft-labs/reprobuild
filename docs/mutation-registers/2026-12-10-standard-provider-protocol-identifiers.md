# Mutation register — `repro_standard_provider_protocol`: the identifiers engine and standard provider share

**What is under test.** `libs/repro_standard_provider_protocol` is five
string constants: `StandardProviderArtifactId`,
`StandardProviderRootEntryPointId`, `StandardProviderRootBodyHash`,
`StandardProviderPackageName` and `StandardProviderNamespace`. The library
exists so the engine (`repro_cli_support`'s Tier 2b dispatch) and the
`repro-standard-provider` binary, built separately, take them from one place
and cannot drift on a single side's edit. Before this register the library had
**no tests**: every mutant below survived by construction.

**What the tests hold the constants to.** Two test sources, both new:

| short name | test source | nim flags |
|---|---|---|
| `IDS` | `libs/repro_standard_provider_protocol/tests/t_standard_provider_identifiers.nim` | (none) |
| `ENGINE` | `libs/repro_standard_provider_protocol/tests/t_standard_provider_manifest_is_accepted_by_the_engine.nim` | (none) |

`IDS` checks the shape the identifiers promise and pins the published values.
Its cases, by the short name the table below uses:

* `I-root` — the root entry point is `<packageName>.root`, as the engine names
  every per-project provider's root;
* `I-hash` — the root body hash is `<root entry point>.v<digits>`;
* `I-artifact` — the artifact id is `repro-standard-provider.v<digits>`, the
  provider binary's name plus a protocol version;
* `I-digest` — the artifact id stays the exact prefix once the engine appends
  `"." & digest`;
* `I-namespace` — the graph lands in the `project` namespace;
* `I-token` — each identifier is non-empty printable ASCII with no
  whitespace, and the namespace has no `:` (the node-id prefix separator);
* `I-distinct` — the five identifiers are pairwise distinct;
* `I-published` — the published values, verbatim.

`ENGINE` plays both sides: invoked with the provider protocol's
`--repro-provider-request`/`--repro-provider-response` arguments it answers as
`repro-standard-provider` does (one project-root entry point named, labelled
and hashed by the protocol; a fragment echoing the request), and otherwise it
runs the engine's real `refreshProviderGraph` and `readProviderManifest`
against itself with the configuration the Tier 2b dispatch builds:

* `E-refresh` — the root the engine asks for is advertised and refreshed; the
  stored fragment carries the protocol's body hash and namespace under the key
  `graphInvocationKey` derives;
* `E-attributed` — the snapshot is attributed to the artifact namespace plus
  the binary's digest;
* `E-reuse` — a second refresh of the same binary reuses the stored graph;
* `E-manifest` — `readProviderManifest` accepts the manifest;
* `E-devenv` — the root is not the package's dev-env introspection entry
  point (`devEnvIntrospectionEntryPointId`).

**How to re-measure one leg.** From the repository root, inside the dev shell:

```
t=libs/repro_standard_provider_protocol/src/repro_standard_provider_protocol.nim
cp $t /tmp/leg.bak && sha256sum $t                     # record first
# replace the ONE quoted literal of the constant, e.g. "project" -> "projects"
# (python3 str.replace on the quoted value; each occurs exactly once)
nim c --out:/tmp/leg-ids <IDS source> && /tmp/leg-ids        # named cases FAIL
nim c --out:/tmp/leg-engine <ENGINE source> && /tmp/leg-engine
cp /tmp/leg.bak $t && sha256sum $t                     # must match the first hash
```

Restoration is by file copy against the hash recorded first
(`3d222abeb1b9e3794e5f400ca1a930254b0bf9077d079aaa4b572b63d13ed875`), checked
after every leg.

## Result

| pass | tree | mutants | killed | survived | equivalent |
|---|---|---|---|---|---|
| before | `2075be954` (library has no tests) | 53 | 0 | 53 | 0 |
| after | `8cb179c7e` (`IDS` + `ENGINE`) | 53 | 53 | 0 | 0 |

53 mutants, 52 distinct: M49 (`"Project"`, listed as a namespace operator) is
the same text as M28 (first-character case flip) and is kept so the numbering
matches the recorded run. No mutant was classed equivalent.

**Stated limitation, because the total would otherwise over-claim.** Two
mutants are killed **only** by `I-published`: M31 (artifact id `v1` → `v2`)
and M42 (root body hash `v0` → `v1`). Inside one build both are consistent
renames that every shape check and the engine accept. What they change is the
identity of every persisted graph snapshot and of the provider to any binary
built from another revision, which is exactly what a protocol bump is for. So
these two legs measure that a bump is deliberate and recorded in the test, not
that the engine would misbehave.

Only three mutants turn `ENGINE` red — M07 and M13 (an empty root entry point
id or body hash, refused by the engine's manifest validation) and M38 (root
renamed to the package's dev-env entry point). Every other value is accepted
by the engine as long as both sides read the same constant, which is the
property the library exists to provide. `ENGINE` therefore measures that
property, and `IDS` measures the values.

## The legs

Target for every leg:
`libs/repro_standard_provider_protocol/src/repro_standard_provider_protocol.nim`.
Each replaces the quoted value of the named constant; the original values are
those in `I-published`.

| id | constant | replacement | operator | red cases |
|---|---|---|---|---|
| M01 | `ArtifactId` | `""` | empty string | I-artifact, I-token, I-published |
| M02 | `ArtifactId` | `"repro-standard-provider.v"` | drop last char | I-artifact, I-published |
| M03 | `ArtifactId` | `"epro-standard-provider.v1"` | drop first char | I-artifact, I-published |
| M04 | `ArtifactId` | `"Repro-standard-provider.v1"` | flip case of first char | I-artifact, I-published |
| M05 | `ArtifactId` | `"repro-standard-provider.v1 "` | trailing space | I-artifact, I-token, I-published |
| M06 | `ArtifactId` | `"xrepro-standard-provider.v1"` | prefix a char | I-artifact, I-published |
| M07 | `RootEntryPointId` | `""` | empty string | I-root, I-hash, I-token, I-published, E-refresh, E-attributed, E-reuse, E-manifest |
| M08 | `RootEntryPointId` | `"standardProvider.roo"` | drop last char | I-root, I-hash, I-published |
| M09 | `RootEntryPointId` | `"tandardProvider.root"` | drop first char | I-root, I-hash, I-published |
| M10 | `RootEntryPointId` | `"StandardProvider.root"` | flip case of first char | I-root, I-hash, I-published |
| M11 | `RootEntryPointId` | `"standardProvider.root "` | trailing space | I-root, I-hash, I-token, I-published |
| M12 | `RootEntryPointId` | `"xstandardProvider.root"` | prefix a char | I-root, I-hash, I-published |
| M13 | `RootBodyHash` | `""` | empty string | I-hash, I-token, I-published, E-refresh, E-attributed, E-reuse, E-manifest |
| M14 | `RootBodyHash` | `"standardProvider.root.v"` | drop last char | I-hash, I-published |
| M15 | `RootBodyHash` | `"tandardProvider.root.v0"` | drop first char | I-hash, I-published |
| M16 | `RootBodyHash` | `"StandardProvider.root.v0"` | flip case of first char | I-hash, I-published |
| M17 | `RootBodyHash` | `"standardProvider.root.v0 "` | trailing space | I-hash, I-token, I-published |
| M18 | `RootBodyHash` | `"xstandardProvider.root.v0"` | prefix a char | I-hash, I-published |
| M19 | `PackageName` | `""` | empty string | I-root, I-token, I-published |
| M20 | `PackageName` | `"standardProvide"` | drop last char | I-root, I-published |
| M21 | `PackageName` | `"tandardProvider"` | drop first char | I-root, I-published |
| M22 | `PackageName` | `"StandardProvider"` | flip case of first char | I-root, I-published |
| M23 | `PackageName` | `"standardProvider "` | trailing space | I-root, I-token, I-published |
| M24 | `PackageName` | `"xstandardProvider"` | prefix a char | I-root, I-published |
| M25 | `Namespace` | `""` | empty string | I-namespace, I-token, I-published |
| M26 | `Namespace` | `"projec"` | drop last char | I-namespace, I-published |
| M27 | `Namespace` | `"roject"` | drop first char | I-namespace, I-published |
| M28 | `Namespace` | `"Project"` | flip case of first char | I-namespace, I-published |
| M29 | `Namespace` | `"project "` | trailing space | I-namespace, I-token, I-published |
| M30 | `Namespace` | `"xproject"` | prefix a char | I-namespace, I-published |
| M31 | `ArtifactId` | `"repro-standard-provider.v2"` | version bump | I-published |
| M32 | `ArtifactId` | `"repro-standard-provider.v0-scaffold"` | back to the M0 scaffold id | I-artifact, I-published |
| M33 | `ArtifactId` | `"repro-standard-provider"` | drop version suffix | I-artifact, I-published |
| M34 | `ArtifactId` | `"repro-standard-provider-v1"` | '.' -> '-' before version | I-artifact, I-published |
| M35 | `ArtifactId` | `"repro-cmake-trycompile-provider.v6"` | another provider's artifact id | I-artifact, I-published |
| M36 | `ArtifactId` | `"standardProvider.root"` | swap with RootEntryPointId | I-artifact, I-distinct, I-published |
| M37 | `RootEntryPointId` | `"standardProvider.main"` | rename entry role | I-root, I-hash, I-published |
| M38 | `RootEntryPointId` | `"standardProvider.dev-env"` | collide with dev-env entry point | I-root, I-hash, I-published, E-devenv |
| M39 | `RootEntryPointId` | `"standardProvider.root.v0"` | swap with RootBodyHash | I-root, I-hash, I-distinct, I-published |
| M40 | `RootEntryPointId` | `"standardProvider-root"` | '.' -> '-' | I-root, I-hash, I-published |
| M41 | `RootEntryPointId` | `"cmakeReprobuildTryCompile.root"` | another provider's root id | I-root, I-hash, I-published |
| M42 | `RootBodyHash` | `"standardProvider.root.v1"` | version bump | I-published |
| M43 | `RootBodyHash` | `"standardProvider.root"` | drop version suffix (== entry id) | I-hash, I-distinct, I-published |
| M44 | `RootBodyHash` | `"standardProvider.root.vx"` | non-numeric version | I-hash, I-published |
| M45 | `RootBodyHash` | `"standardProvider.main.v0"` | hash of another entry | I-hash, I-published |
| M46 | `PackageName` | `"repro-standard-provider"` | binary name as package name | I-root, I-published |
| M47 | `PackageName` | `"standardprovider"` | lower-case | I-root, I-published |
| M48 | `PackageName` | `"project"` | swap with Namespace | I-root, I-distinct, I-published |
| M49 | `Namespace` | `"Project"` | capitalised (same mutant as M28) | I-namespace, I-published |
| M50 | `Namespace` | `"projects"` | plural | I-namespace, I-published |
| M51 | `Namespace` | `"project:"` | separator inside namespace | I-namespace, I-token, I-published |
| M52 | `Namespace` | `"standardProvider"` | swap with PackageName | I-namespace, I-distinct, I-published |
| M53 | `Namespace` | `"build"` | another namespace | I-namespace, I-published |

## Observation, not a mutant

The library's module doc comment still describes the M0 scaffold: an artifact
id "suffixed `v0-scaffold` so any production engine wiring rejects it". The
value has been `repro-standard-provider.v1` since `27b05e6bb` ("Invalidate
standard provider graphs after binary changes"), and the constant's own doc
comment now says the engine appends the binary's content digest. M32 restores
the scaffold id and is killed by `I-artifact`. The prose is left as it is here:
this register adds tests only.
