# Mutation register — `libs/reprobuild`, the canonical import surface

**What is under test.** `libs/reprobuild` is the import surface of the DSL
(`libs/reprobuild/README.md`). It holds no logic of its own: four
hand-written umbrellas (`reprobuild.nim`, `reprobuild/dsl.nim`,
`reprobuild/home.nim`, `reprobuild/system.nim`), each one `import` plus one
`export`, and 429 generated `reprobuild/dsl/<module>` facades, each
`import repro_dsl_stdlib/<module> as impl` / `export impl`. Its behaviour
is therefore WHICH NAMES each import makes visible, and the mutation
operators are the ones that change that:

* **drop** the `export` line;
* **retarget** the import to a neighbouring library (the umbrella to the
  core DSL, the core to the umbrella, a profile to the project DSL, a facade
  to another stdlib module);
* **narrow** the export with `except <symbol>`, once for each symbol the
  module docs or the README promise (and a few they do not, to show where
  the promise ends);
* for the generated facades only: **delete** the file, **append** a line
  (an `{.error.}` pragma, an unused import, a second re-export), or **edit
  the generator's marker line**.

Generated code is normally left out of a mutation pass. It is sampled here
(12 of 429) because the facades ARE the module's main promise
(`reprobuild/dsl/<module>` denotes the same symbols as
`repro_dsl_stdlib/<module>`), and because the sample shows which of the two
guards catches what.

**The gates.** A mutant is killed when any of these fails against the
mutated tree:

| short name | what | how it is run |
|---|---|---|
| `lint` | `python3 scripts/generate_reprobuild_dsl_modules.py --check`, the step of `just lint` that compares the facade tree with the generator's output byte for byte | from the repository root |
| `ux_m1` | `tests/integration/t_ux_m1_reprobuild_module_hierarchy_and_lsp.nim`, the module's integration test | compiled once with `nim c` from the unmutated tree (the binary embeds no part of `libs/reprobuild`: every case runs the real `nim check` against the tree on disk), then run with `NIMTEST_ABORT_ON_ERROR=1` and its 18 non-`nimsuggest` case names as filters |
| `new` | `tests/integration/t_reprobuild_import_names_carry_their_documented_vocabulary.nim`, added with this register | as `ux_m1`, all 8 cases |

`ux_m1`'s three `nimsuggest` cases were not part of either pass: the
measuring container's Nim toolchain ships no `nimsuggest`, so they fail
before reaching the tree (`no nimsuggest found …`) with or without a
mutant. None of the mutants below touches what they measure (where `def`
lands), but that is a statement about the operators, not a measurement.

**How to re-measure one leg.** From the repository root, inside the dev
shell:

```
cp <target> /tmp/leg.bak && sha256sum <target>          # record first
# apply the change in the table (python3 str.replace on the exact text; it occurs once)
python3 scripts/generate_reprobuild_dsl_modules.py --check     # lint
nim c --out:/tmp/new tests/integration/t_reprobuild_import_names_carry_their_documented_vocabulary.nim
/tmp/new                                                 # new
cp /tmp/leg.bak <target> && sha256sum <target>          # must match the first hash
```

Restoration is by file copy against the hash recorded first, never by
re-editing, and both passes asserted the hash and a clean
`git status libs/reprobuild` after every mutant.

In the table, `⏎` is a newline; `UL` is the umbrella's pair
`import repro_dsl_stdlib⏎export repro_dsl_stdlib⏎`, `DL` the core's
`import repro_project_dsl⏎export repro_project_dsl⏎`, `PL` a profile's
`import repro_profile⏎export repro_profile⏎`. The `ux_m1` and `lint`
columns are the BEFORE pass, every gate run on every mutant; the `after`
column stops at the first gate that goes red, in the order lint, new,
ux_m1.

## Result

| pass | tree | mutants | killed | survived | of the survivors |
|---|---|---|---|---|---|
| before | `2075be954` (its `libs/reprobuild`, the three libraries it re-exports, `t_ux_m1` and the generator are byte-identical at `721b015`, the parent of this series) | 59 | **28** (`ux_m1` alone 22, `lint` alone 12) | 31 | — |
| after | `6ce62fa`, the second test commit of this series | 59 | **53** | 6 | 2 equivalent, 4 not promised by the docs |

Kill rate 47 % → 90 %, and every mutant that changes a documented
promise is killed. Unmutated, at the same trees: `ux_m1` 18 OK (plus the
three `nimsuggest` cases, which fail for the reason above), `new` 8 OK.

Measured on 2026-12-10 with Nim 2.3.1 (the dev shell's fork). Every mutant
was restored to its recorded hash.

| id | target | mutation | `ux_m1` | lint | before | after | killed by / disposition |
|---|---|---|---|---|---|---|---|
| U01 | `reprobuild.nim` | UL → `import repro_dsl_stdlib⏎` | **red** | green | killed | killed | killed by `t_ux_m1`: an import fixture |
| U02 | `reprobuild.nim` | UL → `import repro_project_dsl⏎export repro_project_dsl⏎` | **red** | green | killed | killed | killed by `t_ux_m1`: an import fixture |
| U03 | `reprobuild.nim` | UL → `import repro_dsl_stdlib⏎export repro_dsl_stdlib except package⏎` | **red** | green | killed | killed | killed by `t_ux_m1`: an import fixture |
| U04 | `reprobuild.nim` | UL → `import repro_dsl_stdlib⏎export repro_dsl_stdlib except target⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `import reprobuild: the core DSL and the standard prelude` |
| U05 | `reprobuild.nim` | UL → `import repro_dsl_stdlib⏎export repro_dsl_stdlib except aggregate⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `import reprobuild: the core DSL and the standard prelude` |
| U06 | `reprobuild.nim` | UL → `import repro_dsl_stdlib⏎export repro_dsl_stdlib except collect⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `import reprobuild: the core DSL and the standard prelude` |
| U07 | `reprobuild.nim` | UL → `import repro_dsl_stdlib⏎export repro_dsl_stdlib except defaultBuildAction⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `import reprobuild: the core DSL and the standard prelude` |
| U08 | `reprobuild.nim` | UL → `import repro_dsl_stdlib⏎export repro_dsl_stdlib except writeText⏎` | **red** | green | killed | killed | killed by `t_ux_m1`: an import fixture |
| U09 | `reprobuild.nim` | UL → `import repro_dsl_stdlib⏎export repro_dsl_stdlib except copyFile⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `import reprobuild: the core DSL and the standard prelude` |
| U10 | `reprobuild.nim` | UL → `import repro_dsl_stdlib⏎export repro_dsl_stdlib except ensureDir⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `import reprobuild: the core DSL and the standard prelude` |
| U11 | `reprobuild.nim` | UL → `import repro_dsl_stdlib⏎export repro_dsl_stdlib except stamp⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `import reprobuild: the core DSL and the standard prelude` |
| U12 | `reprobuild.nim` | UL → `import repro_dsl_stdlib⏎export repro_dsl_stdlib except currentBuildContext⏎` | **red** | green | killed | killed | killed by `t_ux_m1`: `reprobuild/dsl carries the core DSL only…` (its umbrella half) |
| U13 | `reprobuild.nim` | UL → `import repro_dsl_stdlib⏎export repro_dsl_stdlib except lockFile⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `import reprobuild: the core DSL and the standard prelude` |
| U14 | `reprobuild.nim` | UL → `import repro_dsl_stdlib⏎export repro_dsl_stdlib except configurable⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `import reprobuild: the core DSL and the standard prelude` |
| U15 | `reprobuild.nim` | UL → `import repro_dsl_stdlib⏎export repro_dsl_stdlib except config⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `import reprobuild: the core DSL and the standard prelude` |
| U16 | `reprobuild.nim` | UL → `import repro_dsl_stdlib⏎export repro_dsl_stdlib except shell⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `import reprobuild: the core DSL and the standard prelude` |
| U17 | `reprobuild.nim` | UL → `import repro_dsl_stdlib⏎export repro_dsl_stdlib except reproDslMode⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `the full DSL through reprobuild: reproDslMode…` |
| D01 | `reprobuild/dsl.nim` | DL → `import repro_project_dsl⏎` | **red** | green | killed | killed | killed by `t_ux_m1`: an import fixture |
| D02 | `reprobuild/dsl.nim` | DL → `import repro_dsl_stdlib⏎export repro_dsl_stdlib⏎` | **red** | green | killed | killed | killed by `t_ux_m1`: `reprobuild/dsl carries the core DSL only…` |
| D03 | `reprobuild/dsl.nim` | DL → `import repro_project_dsl/full⏎export full⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): first red `the full DSL through reprobuild/dsl: reproDslMode…`; the thin case (`a program's compile through reprobuild/dsl: thin…`) alone, run separately, is red too |
| D04 | `reprobuild/dsl.nim` | DL → `import repro_project_dsl⏎export repro_project_dsl except package⏎` | **red** | green | killed | killed | killed by `t_ux_m1`: an import fixture |
| D05 | `reprobuild/dsl.nim` | DL → `import repro_project_dsl⏎export repro_project_dsl except shell⏎` | **red** | green | killed | killed | killed by `t_ux_m1`: an import fixture |
| D06 | `reprobuild/dsl.nim` | DL → `import repro_project_dsl⏎export repro_project_dsl except target⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `import reprobuild/dsl: the core runtime` |
| D07 | `reprobuild/dsl.nim` | DL → `import repro_project_dsl⏎export repro_project_dsl except aggregate⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `import reprobuild/dsl: the core runtime` |
| D08 | `reprobuild/dsl.nim` | DL → `import repro_project_dsl⏎export repro_project_dsl except collect⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `import reprobuild/dsl: the core runtime` |
| D09 | `reprobuild/dsl.nim` | DL → `import repro_project_dsl⏎export repro_project_dsl except defaultBuildAction⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `import reprobuild/dsl: the core runtime` |
| D10 | `reprobuild/dsl.nim` | DL → `import repro_project_dsl⏎export repro_project_dsl except writeText⏎` | green | green | SURVIVED | SURVIVED | **not promised**: the module docs say `reprobuild/dsl` does NOT carry the typed filesystem operations; what is removed is the core's `ReproFs`-receiver overload (open question) |
| D11 | `reprobuild/dsl.nim` | DL → `import repro_project_dsl⏎export repro_project_dsl except copyFile⏎` | green | green | SURVIVED | SURVIVED | **not promised**: the module docs say `reprobuild/dsl` does NOT carry the typed filesystem operations; what is removed is the core's `ReproFs`-receiver overload (open question) |
| D12 | `reprobuild/dsl.nim` | DL → `import repro_project_dsl⏎export repro_project_dsl except ensureDir⏎` | green | green | SURVIVED | SURVIVED | **not promised**: the module docs say `reprobuild/dsl` does NOT carry the typed filesystem operations; what is removed is the core's `ReproFs`-receiver overload (open question) |
| D13 | `reprobuild/dsl.nim` | DL → `import repro_project_dsl⏎export repro_project_dsl except stamp⏎` | green | green | SURVIVED | SURVIVED | **not promised**: the module docs say `reprobuild/dsl` does NOT carry the typed filesystem operations; what is removed is the core's `ReproFs`-receiver overload (open question) |
| D14 | `reprobuild/dsl.nim` | DL → `import repro_project_dsl⏎export repro_project_dsl except reproDslMode⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `the full DSL through reprobuild/dsl: reproDslMode…` |
| H01 | `reprobuild/home.nim` | PL → `import repro_profile⏎` | **red** | green | killed | killed | killed by `t_ux_m1`: the `home` profile fixture |
| H02 | `reprobuild/home.nim` | PL → `import repro_dsl_stdlib⏎export repro_dsl_stdlib⏎` | **red** | green | killed | killed | killed by `t_ux_m1`: the `home` profile fixture |
| H03 | `reprobuild/home.nim` | PL → `import repro_profile⏎export repro_profile except profile⏎` | **red** | green | killed | killed | killed by `t_ux_m1`: the `home` profile fixture |
| H04 | `reprobuild/home.nim` | PL → `import repro_profile⏎export repro_profile except activity⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `the profile DSL through reprobuild/home…` (`activity`) |
| H05 | `reprobuild/home.nim` | PL → `import repro_profile⏎export repro_profile except resources⏎` | green | green | SURVIVED | SURVIVED | **equivalent**: `resources` is no exported routine, only the submodule `repro_profile/resources`; `resources:` is a section the `profile` macro reads by name |
| H06 | `reprobuild/home.nim` | PL → `import repro_profile⏎export repro_profile except fsSystemDirectory⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `the profile DSL through reprobuild/home…` (`fsSystemDirectory`) |
| H07 | `reprobuild/home.nim` | PL → `import repro_profile⏎export repro_profile except predicate⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `the profile DSL through reprobuild/home…` (`predicate`) |
| H08 | `reprobuild/home.nim` | PL → `import repro_profile⏎export repro_profile except host⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `the profile DSL through reprobuild/home…` (`host`) |
| S01 | `reprobuild/system.nim` | PL → `import repro_profile⏎` | **red** | green | killed | killed | killed by `t_ux_m1`: the `system` profile fixture |
| S02 | `reprobuild/system.nim` | PL → `import repro_dsl_stdlib⏎export repro_dsl_stdlib⏎` | **red** | green | killed | killed | killed by `t_ux_m1`: the `system` profile fixture |
| S03 | `reprobuild/system.nim` | PL → `import repro_profile⏎export repro_profile except profile⏎` | **red** | green | killed | killed | killed by `t_ux_m1`: the `system` profile fixture |
| S04 | `reprobuild/system.nim` | PL → `import repro_profile⏎export repro_profile except activity⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `the profile DSL through reprobuild/system…` (`activity`) |
| S05 | `reprobuild/system.nim` | PL → `import repro_profile⏎export repro_profile except resources⏎` | green | green | SURVIVED | SURVIVED | **equivalent**: `resources` is no exported routine, only the submodule `repro_profile/resources`; `resources:` is a section the `profile` macro reads by name |
| S06 | `reprobuild/system.nim` | PL → `import repro_profile⏎export repro_profile except fsSystemDirectory⏎` | **red** | green | killed | killed | killed by `t_ux_m1`: the `system` profile fixture |
| S07 | `reprobuild/system.nim` | PL → `import repro_profile⏎export repro_profile except predicate⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `the profile DSL through reprobuild/system…` (`predicate`) |
| S08 | `reprobuild/system.nim` | PL → `import repro_profile⏎export repro_profile except host⏎` | green | green | SURVIVED | killed | killed by `t_reprobuild_import_names…` (new): `the profile DSL through reprobuild/system…` (`host`) |
| G01 | `reprobuild/dsl/fs.nim` | `import repro_dsl_stdlib/fs as impl⏎export impl⏎` → `import repro_dsl_stdlib/fs as impl⏎` | **red** | **red** | killed | killed | killed by the generator's `--check` (byte equality) and by `t_ux_m1`'s facade content check |
| G02 | `reprobuild/dsl/operations.nim` | `import repro_dsl_stdlib/operations as impl⏎export impl⏎` → `import repro_dsl_stdlib/operations as impl⏎export impl except compile⏎` | **red** | **red** | killed | killed | killed by the generator's `--check` (byte equality) and by `t_ux_m1`'s facade content check |
| G03 | `reprobuild/dsl/constructors.nim` | `import repro_dsl_stdlib/constructors as impl⏎export impl⏎` → `import repro_dsl_stdlib/configurables as impl⏎export impl⏎` | **red** | **red** | killed | killed | killed by the generator's `--check` (byte equality) and by `t_ux_m1`'s facade content check |
| G04 | `reprobuild/dsl/packages/cargo.nim` | delete the file | **red** | **red** | killed | killed | killed by the generator's `--check` (byte equality) and by `t_ux_m1`'s facade content check |
| G05 | `reprobuild/dsl/types.nim` | append `{.error: "mutant".}⏎` | green | **red** | killed | killed | killed by the generator's `--check` (byte equality) only; `t_ux_m1` checks a substring (see note) |
| G06 | `reprobuild/dsl/generated_config.nim` | append `import std/os⏎` | green | **red** | killed | killed | killed by the generator's `--check` (byte equality) only; `t_ux_m1` checks a substring (see note) |
| G07 | `reprobuild/dsl/packaging.nim` | `## GENERATED by scripts/` → `## Generated by scripts/` | green | **red** | killed | killed | killed by the generator's `--check` (byte equality) only; `t_ux_m1` checks a substring (see note) |
| G08 | `reprobuild/dsl/foreign_env.nim` | `import repro_dsl_stdlib/foreign_env as impl⏎export impl⏎` → `import repro_dsl_stdlib/foreign_env/apply as impl⏎export impl⏎` | **red** | **red** | killed | killed | killed by the generator's `--check` (byte equality) and by `t_ux_m1`'s facade content check |
| G09 | `reprobuild/dsl/packages/nim.nim` | append `import repro_dsl_stdlib/packages/cargo⏎export cargo⏎` | green | **red** | killed | killed | killed by the generator's `--check` (byte equality) only; `t_ux_m1` checks a substring (see note) |
| G10 | `reprobuild/dsl/configurables.nim` | append `{.error: "mutant".}⏎` | green | **red** | killed | killed | killed by the generator's `--check` (byte equality) only; `t_ux_m1` checks a substring (see note) |
| G11 | `reprobuild/dsl/packages/curl.nim` | `import repro_dsl_stdlib/packages/curl as impl⏎export impl⏎` → `import repro_dsl_stdlib/packages/curl as impl⏎` | **red** | **red** | killed | killed | killed by the generator's `--check` (byte equality) and by `t_ux_m1`'s facade content check |
| G12 | `reprobuild/dsl/operations.nim` | append `{.error: "mutant".}⏎` | green | **red** | killed | killed | killed by the generator's `--check` (byte equality) only; `t_ux_m1` checks a substring (see note) |

## The survivors, and why they stay

**H05, S05 — `except resources` on a profile: equivalent.** No routine or
type named `resources` is exported. The name that `except` drops is the
submodule symbol `repro_profile/resources` (the probe `let x: int =
resources` answers `undeclared identifier: 'resources'` with the single
candidate being that module). `resources:` inside a `profile` is a
section the `profile` macro reads by name from untyped code, so no
documented form can tell the difference.

**D10–D13 — `reprobuild/dsl` exporting `except` `writeText`, `copyFile`,
`ensureDir`, `stamp`: observable, but not promised.** The core runtime
keeps `ReproFs`-receiver overloads of these four, so they are declared
under `import reprobuild/dsl`. The module's own doc says the opposite of a
promise: "unlike the `reprobuild` umbrella it does not load the standard
prelude (typed filesystem operations, …)", and `t_ux_m1`'s prelude case
notes that `writeText` cannot tell the two imports apart. Whether a helper
module importing only `reprobuild/dsl` may call `fs.writeText(...)` is a
question for the owner; a test for it would make the overloads a contract
the docs do not state, so none is written.

## Note on the generated facades

The facades have two guards and they are not the same strength. `lint`
compares every facade with the generator's output byte for byte and kills
all twelve. `ux_m1`'s case `every repro_dsl_stdlib module has its
reprobuild/dsl re-export, and no other` checks that the expected
`import … as impl⏎export impl⏎` text OCCURS in the file, so a facade that
keeps that text and gains a line passes it. G05, G10 and G12 (an
`{.error.}` pragma, which makes the module unimportable), G06 (an unused
import, which fails any importer compiled with
`--warningAsError[UnusedImport]:on`), G09 (a second re-export, so the
canonical name no longer denotes the same symbols as the legacy one) and
G07 (an edited marker line, so the generator refuses to regenerate the
file) are caught by `lint` only. That is enough while `just lint` runs on
every change; it is recorded here so nobody reads `ux_m1` alone as the
facade guard. No test was added for these: the generator check is the
documented guard for the generated tree (`libs/reprobuild/README.md`).
