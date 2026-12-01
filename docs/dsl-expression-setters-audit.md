# DSL setters: what happens when you write an expression

An audit of every `repro.nim` DSL declaration form, asking one question of each
setter: **if the value is not a string literal — a `const`, a `func` call, a
concatenation — what actually happens?**

The answer was supposed to be "it works, or it tells you why not". For most
forms it was neither.

## Why it matters

Two things in this tree are workarounds for this defect, and both name it in
their own comments:

- **274 catalog entries across 219 files** repeated one `nixpkgsRev` and one
  `nixpkgsNarHash` as bare literals, and `t_smoke_catalog_audit_m29` *enforced*
  the repetition by grepping for the literal text. The audit existed because the
  shared const could not be written. **Now migrated** — see below.
- **Recipes carry comments** of the form *"Keep the version string in sync with
  `AptJammyAdapterVersion` in the stdlib module"*
  (`recipes/packages/adapters/apt-jammy/repro.nim`). The const already existed.
  The DSL could not accept it, so the value was pasted and a human was asked to
  keep the two aligned.

Neither is a style preference. They are both hand-maintained duplication
standing in for an assignment the compiler should have made.

## The three failure classes

Sorted by how expensive they are to discover.

### 1. Silent corruption — the value is wrong, and plausible

`stringLiteral()` falls back to `node.repr` for anything that is not a literal,
and the emitters wrap the result in `escForCode`. The field ends up holding
**its own source text**. Measured, not inferred:

| written | reached the registry as |
| --- | --- |
| `sha256 = PinnedSha` | `"PinnedSha"` — 9 chars in a 64-hex field |
| `url = condaUrl("clingo", "5.7.1", …)` | `"condaUrl(\"clingo\", \"5.7.1\", …)"` |
| `executablePath = binDir(plConda) & "/clingo.exe"` | `"binDir(plConda) & \"/clingo.exe\""` |

No error, no warning. A checksum that can never match and a URL that can never
resolve, both reported far from the declaration at fault.

### 2. Silent drop — the setter does nothing

The parser returns `nil`, or `continue`s, and the caller leaves the field at its
ground state. `description SomeConst` compiled, emitted no diagnostic, and left
the description empty. Indistinguishable afterwards from never having written
it.

Worse in one place: a `versions:` entry keyed by a non-literal was shape-matched
as an entry and then skipped **entirely** — revision, url, repository and all.

### 3. Loud error — the honest failure

Only where a whitelist happened to reject the source text as an invalid value,
which was luck rather than design.

## Verdict per form

Every row was confirmed by compiling a probe and reading what reached the
runtime registry — not by reading the parser. Rows marked *fixed* have a test
that was observed to FAIL before the change.

| form | setters | was | now |
| --- | --- | --- | --- |
| `service` | `description`, `type`, `execStart`, … | silent drop | **fixed** — expressions |
| `tarball(...)` | `url`, `sha256`, `executablePath`, `mirrors`, `packageId`, `lockIdentity`, `archiveType`, `cpu`, `os` | silent corruption | **fixed** — expressions |
| `tarball(...)` | `stripComponents` | silent `0` | **fixed** — errors |
| `nixPackage` | `executablePath`, `nixpkgsRef`, `nixpkgsRev`, `nixpkgsNarHash`, `packageId`, `lockIdentity` | silent corruption | **fixed** — expressions |
| `nixPackage` | selector, `expressionFile` | silent corruption | **fixed** — errors (see below) |
| `scoopApp` | every string field | silent corruption | **fixed** — expressions |
| `scoopApp` | `requiresExecutionProfileChecksum` | silent `true` | **fixed** — errors |
| `versions:` | `sourceRevision`, `sourceChecksum`, `sourceUrl`, `sourceRepository` | silent drop | **fixed** — expressions |
| `versions:` | entry key | silent whole-entry drop | **fixed** — errors |
| `versions:` | unknown key | silent drop | **fixed** — warns |
| variant arm `uses` | dependency argument | silent drop | **fixed** — reaches the emitter |
| `library` | `exportedPath` | rejected outright | **fixed** earlier — expressions |
| `param` / interface `param` | `alias` | silent corruption | **fixed** — errors |
| `dependencyPolicy` | `depfile`, `depfiles` | silent corruption | **fixed** — errors |
| `usesImportPath` | path | silent corruption | **fixed** — errors |
| `defaultToolProvisioning` | mode | loud (whitelist, by luck) | **fixed** — errors clearly |
| `executable` / `library` / interface command | name | ident by design | unchanged — correct |
| `library` body | unknown members | silent drop | **fixed** — warns |

### Where "errors" is the right answer, not a consolation

Some fields cannot take an expression, because the macro uses the text to *do*
something at compile time:

- the `nixPackage` selector is tested for the `nixpkgs#` prefix and **sliced**
  to build the default lock identity;
- `expressionFile` is resolved against the declaring file's directory;
- `depfile` entries are **deduplicated** at macro time;
- `usesImportPath` **generates a sibling shim file**;
- a `versions:` entry key is the map key the entry registers under.

For these, refusing is correct. What was wrong was refusing *silently* — or
rather, not refusing at all and quietly substituting the source text.

## The shape of the fix

The principle is **transform, don't evaluate**: the macro relocates the
argument's AST into the generated code and lets the Nim compiler resolve it,
instead of trying to compute the value itself.

Concretely, `escForCode(stringLiteral(node))` became `exprCode(node)` — which
`escape()`s a literal (so the literal path stays byte-identical) and otherwise
emits `node.repr` verbatim — and the emitters splice it rather than re-quoting.

Consequences that had to be worked through, each of which broke something on
the first attempt:

- **`.len == 0` stops meaning "absent".** An expression-valued field holds code,
  so presence had to move onto the argument *node*. `url = ""` is a different
  mistake and keeps its own diagnostic.
- **Validation runs only where there is text.** The empty string is "not
  knowable here", not "invalid" — `""` is itself `unsafeRelativePath`, which the
  first attempt got wrong and a test caught.
- **Derived defaults become emitted expressions.** `packageId` from `url`,
  `lockIdentity` from `sha256`, `nixpkgsRef` from `nixpkgsRev`, scoop's
  `packageId`/`lockIdentity` — all were macro-time concatenation over the
  macro's *view* of the fields, and would otherwise have captured source text.
- **An unset field needs `""`, not nothing.** Splicing an empty string produces
  `field: ,` — a syntax error in the generated literal. Hence `codeOrEmpty`.

## Why the literal path is safe

The 227 `nixPackage`, 29 `scoopApp`, 2 `tarball` and ~865 `versions:` call sites
are all literal today, so the literal path had to stay byte-identical.

`t_dsl_provisioning_literal_unchanged` pins it: every field set explicitly, both
tarball derived defaults, both nix derived shapes (rev+narHash, and the bare
selector fallback), both scoop shapes (version, and manifestChecksum-wins), and
a URL carrying a percent-escape and a backslash to prove the source round-trip.

Evidence: 78 `repro_project_dsl` tests pass; all 258 catalog packages and
`repro.nim` compile clean. A 12-recipe sample compiles except for 4 that fail on
missing generated sibling shims — confirmed pre-existing by reverting the macro
edits and observing the same errors, not assumed from the message.

## The `library` body, and why "measure first" is in this document twice

`library` bodies dropped unknown members silently. The catch-all could not
simply be turned into an error, because the body is consumed by more than one
pass. Taking the inventory it needed:

| member | consumed by |
| --- | --- |
| `kind`, `exportedPath`, `discard` | `parseLibrary` |
| `build` | `emitM4ArtifactBuildLowering` (re-classifies the body, claims `soM4Build`) |
| `cli` | `emitM6CliLowering` (head-matches on any M3 artifact body) |
| anything else | nobody — now warns |

Two things came out of doing this by measurement rather than by grep.

**The blast radius was wrong by two orders of magnitude.** An earlier revision
claimed "41 bodies contain `build:` blocks". An indentation-aware scan of every
`library` body in the tree finds 307 `discard`, 7 `kind`, 4 `build`, 3
`exportedPath` — and nothing else. All the `kind`/`exportedPath` uses are in the
DSL's own tests; exactly **three real recipes** put a `build:` in a library body.
The original figure came from a `grep -A4` spilling into neighbouring lines.

**Making the catch-all speak exposed dead code.** The `of "discard":` arm never
matched: a bare `discard` is `nnkDiscardStmt`, and `calleeName` returns `""` for
anything that is not a Call/Command, so it had been falling through the silent
catch-all since M12. Harmless while the catch-all was silent — and it would have
warned on 307 of the 321 library-body statements in the tree the moment it
wasn't. The silence was hiding its own bug.

## Open

**A `when` inside a `library` body still sets nothing.** It now warns, which
reports the drop rather than fixing it. Supporting it needs the
store-the-body-in-a-template shape described in
`runtime-library-dependencies.md` — the macro stops parsing the body and emits
it as a template that each consumption mode instantiates with its own bindings,
so the compiler resolves the `when` and the macro never sees it.

This is **not a blocker for per-platform layout**. Since the setters take
expressions, the preferred route is a `func` over a layout enum, called at the
point of declaration. For the directory a shared library loads from, the
declaration is the providing package's `runtimeLibrary`, one per host slice;
`library`'s `exportedPath` is a Nim source path and never holds a DLL directory
(`runtime-library-dependencies.md`, "The gap").

```nim
package clingo:
  runtimeLibrary "clingo", dir = runtimeLibDir(plConda),   # "Library/bin"
    cpu = "x86_64", os = "windows"
```

`repro_dsl_stdlib/prefix_layout` provides that vocabulary. `when` remains the
lesser option anyway — it re-derives the condition at every declaration, where a
named layout is defined once and reused.

## The payoff: the catalog pin is declared once

274 provisioning entries across 219 catalog files now reference
`CanonicalNixpkgsRev` / `CanonicalNixpkgsNarHash` from
`repro_dsl_stdlib/nixpkgs_pin` instead of carrying a pasted copy of each string.
548 literals became 2.

The point is not that there is less text. It is that **divergence became
unrepresentable**: an entry can no longer drift from the snapshot by being
forgotten during a bump, because there is nothing per-entry left to forget. The
one deliberate divergence — `accountsservice`, held at release-24.11 for a
documented ABI reason — keeps its own literals, which is what makes it visibly a
decision rather than an oversight.

The audit's job changed shape accordingly. It no longer asks "are these 274
strings still equal to each other" — unanswerable-by-construction now — but
"does every entry go through the const, with no literal left behind". A file
carrying *both* would drift silently at the next bump, so the check requires the
literal to be **gone**, not merely accompanied. The test also stopped carrying
its own third copy of the values and imports the same module the catalog does;
otherwise it could check the catalog against a stale expectation and report
green.

Verified by breaking it on purpose: re-pasting the literal into a migrated entry
fails the audit, and so does a divergent rev; restoring the file makes it green
again. The values reach the registry unchanged, including the derived
`nixpkgsRef` and `lockIdentity` that the Nix CI gate actually probes — checked
against 40 provisioning entries drawn from the multi-entry files
(`host_system_tools` alone has 31).

### Bumping the snapshot now

Edit the two constants in `repro_dsl_stdlib/nixpkgs_pin.nim`. That is the whole
procedure. They are a pair — the rev names the commit, the narHash pins its
content — and a mismatched pair fails at realization with a hash error rather
than at compile time, so change them together.
