# The Three Modes

Reprobuild describes a project to its action graph through one of three
modes, distinguished by how much you write by hand. The modes coexist
in the same workspace — you don't pick one and live with it forever.

This page is the user-facing summary: everything you need in order to
choose and use a mode is on it, and the per-language recognition rules are
summarized on each [language page](README.md#languages).

## Mode 1 — layout-as-manifest

*Supported for single-language Rust and Nim workspaces. The loader also
recognises Go, Python, JS/TS, C/C++, Fortran, Zig and D targets. Fortran,
Zig and D have no import scanner, so Mode 1 infers no dependency between
their targets: a workspace whose targets depend on each other needs Mode 3,
where `depends_on` declares the edge.*

In Mode 1 the directory tree IS the spec. There is no project file at
all. You drop files into directories whose names match a recognized
layout convention (`apps/<name>/`, `libs/<name>/`, `tools/<name>/`,
plus per-ecosystem alternates like `cmd/<name>/`, `pkg/<name>/`,
`bin/<name>/`) and reprobuild figures out the rest from a file-extension
census and an import scan.

```text
my-monorepo/
  apps/
    calc/
      src/
        main.rs            # `use mathlib::add;`
  libs/
    mathlib/
      src/
        lib.rs             # `pub fn add(a: i32, b: i32) -> i32`
```

Run `repro build` from the workspace root. The Mode 1 loader walks
`apps/<name>/` + `libs/<name>/`, censuses extensions (both targets are
Rust here), synthesises an in-memory `repro.nim` + `repro.scanned-deps.nim`
under `.repro/mode1-synth/`, and dispatches to the rust-direct
convention. NOTHING is written to your workspace root — the synth tree
is plain build scratch.

Mode 1 reuses the Mode 3 scanner; the only difference is "do we persist
the scanner's output to disk?" In Mode 1 the answer is no — the
inferred dep graph lives only in memory and is recomputed every build.

**Status: M48 (2026-05-29).** Mode 1 ships for single-language Rust and
Nim workspaces; the other Mode 3 languages are recognised as described
above. Phase 3
conventions (Java/Maven, Kotlin/Gradle, C#/.NET, Swift/SwiftPM,
OCaml/Dune) are NOT meaningful in Mode 1 — they require an ecosystem
manifest by construction. Mixed-language Mode 1 workspaces are
DEFERRED; the loader errors out and points you to Mode 3.

### Mode 1 debugging — `repro show-conventions`

Mode 1's defining failure mode is silent wrong-builds on ambiguous
imports. `repro show-conventions` is the load-bearing window into what
the loader inferred:

```text
$ repro show-conventions my-monorepo
[Mode 1 — inferred from layout]
Project: D:/work/my-monorepo
Project file: (none — Mode 1 synthesises in-memory)

Inferred targets:
  - calc (executable)
    Source dir: apps/calc
    Language: rust
    Entry source: apps/calc/src/main.rs
    Extension census: .rs=1
  - mathlib (library)
    Source dir: libs/mathlib
    Language: rust
    Entry source: libs/mathlib/src/lib.rs
    Extension census: .rs=1

Inferred dep edges (scanner):
  - apps/calc -> libs/mathlib (evidence: apps/calc/src/main.rs:7: use mathlib::add;)
```

When the loader sees an ambiguous import (e.g. `use greet::hi;` that
could resolve to both `libs/greet/` and `tools/greet/`), it HARD-ERRORS:

```text
$ repro build my-ambig-workspace
Mode 1: ambiguous import detected in D:/work/my-ambig-workspace
  - apps/hello/src/main.rs:1: import 'greet' resolves to candidates: libs/greet, tools/greet

Resolve by graduating to Mode 3: write a repro.nim with explicit `depends_on` lines naming the intended target.
```

No silent pick. No wrong build.

## Mode 2 — delegate to ecosystem build systems

The project already has a `Cargo.toml` / `pyproject.toml` /
`package.json` / `Makefile.am` / `CMakeLists.txt` / `<pkg>.nimble`.
Reprobuild's standard provider recognizes the manifest, reads it, and
emits per-source compile actions tuned to that ecosystem's conventions.

```text
my-rust-crate/
  Cargo.toml                       # ecosystem manifest
  repro.nim                   # tiny shim — declares the package
  src/
    main.rs
    lib.rs
```

The `repro.nim` is a one-line shim — it declares the package
exists and what toolchain it uses. The interesting metadata
(dependencies, source layout, link order) all lives in the ecosystem
manifest, where the ecosystem's own tools can read it.

Mode 2 is the **robust** choice. The ecosystem's graph is the source
of truth: `cargo metadata`, `npm ls`, the autotools-generated Makefile,
or the CMake-driven generator answers "what does this build?" with
authority. When the input doesn't fit the convention, the standard
provider bails cleanly to "no convention matched" and you can fall back
to Tier 1 with an explicit `build:` block.

**Use Mode 2 when:**
- You already have an ecosystem manifest (existing project).
- You need external package management (`cargo`, `pip`, `npm`, etc.).
- You want to keep IDE / editor / language-server integration that
  depends on the ecosystem manifest being present.

## Mode 3 — minimal curated `repro.nim` *(recommended default)*

A small `repro.nim` declares packages, their `uses:` constraints, and
their inter-package dependencies. Everything else — sources, layout,
member discovery, link order, and test discovery where the language's
convention provides it — comes from the language conventions. You write
only what conventions cannot infer. Each language page says whether its
convention discovers tests; Rust's `#[test]`, Go's `_test.go` and Zig's
`test` blocks are not discovered, so a Mode 3 project in those languages
runs its tests through Mode 2 (`cargo test`, `go test`) or, for Zig, which
has no Mode 2, a `build:` block that runs `zig test`. The project
file is `repro.nim` in every mode; `reprobuild.nim` is accepted as its
legacy name, and a directory that holds both is refused.

```nim
# repro.nim
import repro_project_dsl

package greet:
  uses:
    "go"
  library greet

package hello:
  uses:
    "go"
  executable hello:
    discard

# Workspace-internal dep graph, regenerated by `repro deps refresh`.
include "repro.scanned-deps.nim"
```

That's the entire project file for a two-target Go workspace. No
`build:` block (the standard provider supplies it), no source paths
(the Go convention locates `cmd/hello/main.go` and `greet/`). Its
`_test.go` files are not run by `repro test`: the Go convention does not
discover them, as the paragraph above says.

The `repro.scanned-deps.nim` file is **computer-authored** — generated
by `repro deps refresh`, with a "DO NOT EDIT" header. Reprobuild walks
the workspace, reads import lines from your sources, and emits the
inter-target dependency edges into that file. You commit it; CI checks
that it's up to date via `repro deps refresh --check`. A new project
runs `repro deps refresh` once before its first `repro build`: `repro.nim`
includes the file, so it cannot be compiled until the file exists.

**Use Mode 3 when:**
- New project, no ecosystem manifest yet.
- You want a single workspace describing several packages without
  one ecosystem manifest per package.
- You want a clean boundary between "what I wrote" (`repro.nim`) and
  "what the scanner inferred" (`repro.scanned-deps.nim`) for
  review-time clarity.

## Decision flowchart — which mode?

```text
                ┌──────────────────────────────────┐
                │  Do you already have a manifest? │
                │  (Cargo.toml, package.json, ...) │
                └───────────────┬──────────────────┘
                                │
                       yes ◄────┴────► no
                        │              │
                        ▼              ▼
              ┌──────────────┐   ┌──────────────────────┐
              │ Use Mode 2.  │   │ Do you need external │
              │ Add a one-   │   │ ecosystem deps?      │
              │ line shim    │   │ (crates.io, pypi,    │
              │ reprobuild   │   │  npm, ...)           │
              │ .nim.        │   └──────┬───────────────┘
              └──────────────┘          │
                              yes ◄─────┴─────► no
                               │                │
                               ▼                ▼
                       ┌──────────────┐  ┌──────────────┐
                       │ Use Mode 2.  │  │ Use Mode 3.  │
                       │ Write the    │  │ Write a      │
                       │ ecosystem    │  │ small        │
                       │ manifest.    │  │ repro.nim.   │
                       └──────────────┘  └──────────────┘
```

**One additional rule:** if the convention doesn't fit (you have a
custom code-generation step, or a non-stock build tool, or you need a
specific compiler flag the convention doesn't thread), add an explicit
`build:` block to the package. That graduates the package to
Tier 1 — fully imperative, exactly as expressive as a raw shell script.
Today the block applies to the whole project file: the conventions then
build none of the packages in it, so the block has to declare the
actions for all of them. *(Planned, not built yet: the other packages
stay in their mode.)*

## Migration paths

Reprobuild's modes are designed so you can graduate between them with
minimal disruption.

### Mode 1 → Mode 3

Once Mode 1 ships, a one-time scan will write a starter `repro.nim`
describing the packages it discovered plus the initial
`repro.scanned-deps.nim`, after which you own the `repro.nim` and the
scanned file is refreshed for you. *(Not available yet: no `repro` verb
performs this scan today, so write the `repro.nim` by hand.)*

### Mode 3 → Mode 2

Add the ecosystem manifest (`Cargo.toml`, `pyproject.toml`, etc.) to
the package's directory. The standard provider sees the manifest and
switches that package over to Mode 2. You can keep the `repro.nim`
entry — or even simplify it to the Mode 2 shim form. Today most conventions read the
manifest only at the workspace root, so this works where the package is the whole
workspace; see
[Any direction is fine](#any-direction-is-fine) for what is planned.

### Mode 2 → escape hatch (Tier 1)

Add a `build:` block to the package's `repro.nim` (or
`repro.nim`). The standard provider stops trying to recognize the
package and the `build:` block runs verbatim. Today this holds for every
package in the same project file. Use this when you need
a feature the convention doesn't have — custom codegen, non-stock
compilers, etc. — without abandoning reprobuild entirely.

### Any direction is fine

You can move packages between modes one at a time, and the rest of the
workspace doesn't notice. There is no "monorepo flag day" required.

*(Not fully available yet: today one convention builds the whole workspace,
and most conventions look for an ecosystem manifest at the workspace root
only. So a package that needs another convention than the rest can't move on
its own yet. A `build:` block also applies to the whole project file today:
the conventions then build none of its packages.)*

## What about the `repro deps refresh` CLI?

Mode 3's `repro.scanned-deps.nim` file is regenerated by:

```text
repro deps refresh                  # scan from cwd, write next to repro.nim
repro deps refresh --check          # exit non-zero if regeneration would change anything
repro deps refresh path/to/project  # scan a specific workspace
```

The `--check` form is the **CI gate**: wire it into your CI pipeline
(GitHub Actions, pre-commit, `just verify`, etc.) and it'll fail the
build if anyone forgets to refresh after touching imports. Analogous to
`gofmt -l` in CI.

The refresh command writes only to `repro.scanned-deps.nim`. It NEVER
edits `repro.nim`, NEVER touches user-authored files. The human /
computer authorship boundary is a **file boundary**, not a region or
comment marker.

## Related reading

- [Languages](README.md#languages) — the per-language recognition rules
  that Modes 1 and 2 share, one page per language.
- [Getting Started](getting-started.md) — five-minute walkthrough.
- [Reprobuild docs home](../README.md) — engine internals and
  capabilities.
