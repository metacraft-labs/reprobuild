# Mutation register — `libs/repro_diagnostics`

**What is under test.** The whole public surface of `libs/repro_diagnostics`
(its README: "Structured diagnostic helpers for early repository checks and app
entry points"):

* `src/repro_diagnostics.nim` — the `Diagnostic` object (`id`, `message`) and
  its constructor `diagnostic(id, message)`;
* `src/repro_diagnostics/types.nim` — the `Severity` enum
  (`sevInfo`, `sevWarning`, `sevError`).

What the tests hold the library to: a diagnostic is the id and the message it
was built from, verbatim (no trimming, no case folding, nothing appended or cut
off), the constructor agrees with the public object literal, and a diagnostic is
a value (equal inputs compare equal; a copy is independent). The severity levels
are exactly three, ranked `sevInfo < sevWarning < sevError`, one `succ` step
apart, and a `case` over them is exhaustive.

**Before this change the library had no tests.** Its only gate was
`scripts/check_nim_sources.sh`, which runs `nim check` on
`src/repro_diagnostics.nim` and so never even compiles `types.nim` (nothing
imports it). That gate killed **0 of the 42** mutants below.

**How to re-measure one leg.** From the repository root, inside the dev shell:

```
cp <target> /tmp/leg.bak && sha256sum <target>          # record first
# apply the replacement below (python3 string replace, not a regex;
# the old text occurs exactly once in the target)
nim c --nimcache:/tmp/leg-cache --out:/tmp/leg-bin <test source>
/tmp/leg-bin                                            # the named case must FAIL
cp /tmp/leg.bak <target> && sha256sum <target>          # must match the first hash
nim c --nimcache:/tmp/leg-cache --out:/tmp/leg-bin <test source> && /tmp/leg-bin   # green again
```

Restoration is **by file copy against a hash recorded first**, never by
re-editing. A leg counts as killed when `nim check` of the main module fails,
or when either test source fails to compile or exits non-zero. No mutant here
breaks `nim check` of the main module: every kill below comes from the tests.

Binaries and flags (no extra flags; the repository's `config.nims` applies):

| short name | test source |
|---|---|
| `DIAG` | `libs/repro_diagnostics/tests/t_diagnostic_carries_its_id_and_message.nim` |
| `SEV` | `libs/repro_diagnostics/tests/t_severity_levels_rank_info_warning_error.nim` |

In the suite the two sources share one group binary,
`t_group_libs_repro_diagnostics_tests_g01`; each also builds and runs on its
own, which is how the legs were measured.

`D` legs target `libs/repro_diagnostics/src/repro_diagnostics.nim`; `T` legs
target `libs/repro_diagnostics/src/repro_diagnostics/types.nim`. `CTOR` below
is the constructor's body line, `  Diagnostic(id: id, message: message)`.

## Summary

| | mutants | killed | survived | of the survivors: equivalent | of the survivors: not promised |
|---|---|---|---|---|---|
| before (no tests; `nim check` only), at `2075be9` | 42 | 0 | 42 | — | — |
| after, tests at `e82dd3d` | 42 | **32** | 10 | 5 | 5 |

Kill rate: 0 % before, 76 % after; **32 of 37 (86 %)** once the five
equivalent mutants are set aside. No survivor revealed a bug.

## `D` — `Diagnostic` and `diagnostic(id, message)`

Red cases are named in full in the first row that uses them, and by their
opening words after that.

| leg | replace | with | binary | red cases | result |
|---|---|---|---|---|---|
| D01 | `CTOR` | `Diagnostic(id: message, message: id)` | `DIAG` | `the diagnostic carries the id and the message it was given`, `id and message are kept verbatim: case, whitespace and newlines included`, `the constructor agrees with the public object literal`, `a diagnostic is a value: changing a copy leaves the original alone` | killed |
| D02 | `CTOR` | `Diagnostic(id: "", message: message)` | `DIAG` | carries…, verbatim…, agrees with the literal…, `a diagnostic is a value: equal inputs give equal diagnostics`, changing a copy… | killed |
| D03 | `CTOR` | `Diagnostic(id: id, message: "")` | `DIAG` | as D02 | killed |
| D04 | `CTOR` | `Diagnostic(message: message)` | `DIAG` | as D02 | killed |
| D05 | `CTOR` | `Diagnostic(id: id)` | `DIAG` | as D02 | killed |
| D06 | `CTOR` | `default(Diagnostic)` | `DIAG` | as D02 | killed |
| D07 | `CTOR` | `Diagnostic(id: message, message: message)` | `DIAG` | as D02 | killed |
| D08 | `CTOR` | `Diagnostic(id: id, message: id)` | `DIAG` | as D02 | killed |
| D09 | `CTOR` | `Diagnostic(id: id & " ", message: message)` | `DIAG` | as D02, plus `an empty id and an empty message stay empty` | killed |
| D10 | `CTOR` | `Diagnostic(id: id, message: message & "\n")` | `DIAG` | as D09 | killed |
| D11 | `CTOR` | `Diagnostic(id: id.substr(0, id.high - 1), message: message)` | `DIAG` | as D02 | killed |
| D12 | `CTOR` | `Diagnostic(id: id, message: message.substr(1))` | `DIAG` | as D01 | killed |
| D13 | `CTOR`, and `import std/strutils` prepended | `Diagnostic(id: id.toLowerAscii, message: message)` | `DIAG` | as D01 | killed |
| D14 | `CTOR`, and `import std/strutils` prepended | `Diagnostic(id: id, message: message.strip)` | `DIAG` | verbatim… only | killed |
| D15 | `CTOR`, and `import std/strutils` prepended | `Diagnostic(id: id.strip, message: message)` | `DIAG` | verbatim… only (its id is `" Repo.Lock-Missing\t"`; the first draft of that case had no whitespace in the id and let this leg survive) | killed |
| D16 | `CTOR` | `Diagnostic(id: id, message: message & "")` | — | — | **equivalent**: appending the empty string is the identity |
| D17 | `  Diagnostic* = object` | `  Diagnostic* = ref object` | `DIAG` | agrees with the literal…, equal inputs…, changing a copy… (reference equality and a shared copy) | killed |
| D18 | `  Diagnostic* = object` | `  Diagnostic = object` | `DIAG` | compile error: `Diagnostic` is not visible to an importer | killed |
| D19 | `    id*: string` | `    id: string` | `DIAG` | compile error: field `id` is not visible | killed |
| D20 | `    message*: string` | `    message: string` | `DIAG` | compile error: field `message` is not visible | killed |
| D21 | `proc diagnostic*(id, message: string)` | `proc diagnostic(id, message: string)` | `DIAG` | compile error: `diagnostic` is not visible | killed |
| D22 | `    id*: string` + `    message*: string` | the two lines swapped | — | — | **not promised**: changes only the order in which Nim's generic `$` and `fieldPairs` list the fields; construction by name, field access, equality and copying are unchanged |
| D23 | `  Diagnostic* = object` | `  Diagnostic* = object of RootObj` | — | — | **not promised**: adds a hidden type header (so `sizeof` grows); no field, equality or copy behaviour changes |
| D24 | `proc diagnostic*(id, message: string)` | `func diagnostic*(id, message: string)` | — | — | **equivalent**: the body has no side effects, so `func` (a `proc` with `noSideEffect`) behaves identically |
| D25 | `proc diagnostic*(id, message: string)` | `proc diagnostic*(id: string, message = "")` | — | — | **equivalent** for every call that compiles against the original: it only admits a new one-argument call |
| D26 | `proc diagnostic*(id, message: string): Diagnostic =` | `template diagnostic*(id, message: string): Diagnostic =` | `DIAG` | compile error (`identifier expected, but found '"RB0001"'`): the template substitutes its arguments into the object constructor's field names | killed |
| D27 | `proc diagnostic*(id, message: string)` | `proc diagnostic*(message, id: string)` | `DIAG` | as D01 | killed |

## `T` — `Severity`

| leg | replace | with | binary | red cases | result |
|---|---|---|---|---|---|
| T01 | `  Severity* = enum` | `  Severity = enum` | `SEV` | compile error: `Severity` is not visible to an importer | killed |
| T02 | `sevInfo`, `sevWarning` (in that order) | the two swapped | `SEV` | `the levels rank info < warning < error`, `info is the lowest level and error the highest`, `each level is one step above the one before it`, `there are exactly three levels, in ascending order` | killed |
| T03 | `sevWarning`, `sevError` (in that order) | the two swapped | `SEV` | as T02 | killed |
| T04 | `sevInfo`, `sevWarning`, `sevError` | `sevError`, `sevWarning`, `sevInfo` | `SEV` | as T02 | killed |
| T05 | the `sevInfo` line | (deleted) | `SEV` | compile error: undeclared `sevInfo` | killed |
| T06 | the `sevWarning` line | (deleted) | `SEV` | compile error: undeclared `sevWarning` | killed |
| T07 | the `sevError` line | (deleted) | `SEV` | compile error: undeclared `sevError` | killed |
| T08 | the `sevError` line | `sevError` then a new line `sevFatal` | `SEV` | compile error (`not all cases are covered; missing: {sevFatal}`): the `case` in `levelName` has no `else` | killed |
| T09 | `    sevInfo` | `    sevInfo = 1` | — | — | **not promised**: shifts every `ord` by one; ranking, `low`/`high`, `succ`/`pred` and iteration are unchanged, and nothing documents the ordinal values |
| T10 | `    sevError` | `    sevError = 5` | `SEV` | compile error at `succ(sevInfo)` in `each level is one step above the one before it`: Nim refuses `succ` on an enum with holes | killed |
| T11 | `    sevWarning` | `    sevWarning = "warning"` | — | — | **not promised**: changes only `$sevWarning` (`"warning"` instead of `"sevWarning"`); nothing documents the rendered names |
| T12 | `    sevWarning` | `    sevWarn` | `SEV` | compile error: undeclared `sevWarning` | killed |
| T13 | `  Severity* = enum` | `  Severity* {.pure.} = enum` | — | — | **equivalent**: unqualified member names still resolve when unambiguous, so every use compiles and means the same |
| T14 | `  Severity* = enum` | `  Severity* {.size: 1.} = enum` | — | — | **equivalent**: a three-member enum already occupies one byte (`sizeof(Severity) == 1`, checked on the unmutated tree) |
| T15 | `  Severity* = enum` | `  Severity* {.size: 4.} = enum` | — | — | **not promised**: changes only `sizeof(Severity)` |

## What the survivors leave open

The five **not promised** survivors are all representation details: the order
Nim's generic `$` prints `Diagnostic`'s fields in (D22), its `sizeof` (D23,
T15), `Severity`'s ordinal values (T09) and its rendered names (T11). Pinning
any of them would make the tests a snapshot of the current declaration rather
than of a documented behaviour. If one of them becomes a contract — for
example, if severities are written somewhere by `ord` or by `$` — the test
belongs with the change that makes it one.

`Severity` is reachable only by importing `repro_diagnostics/types`: the
library's main module neither imports nor re-exports it, so
`import repro_diagnostics` does not see it. The `SEV` test imports `types`
directly for that reason.
