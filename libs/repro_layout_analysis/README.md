# repro_layout_analysis

Analysis and search over a build's layout, from the data Reprobuild already
has (the Build-Layout-Analysis-And-Search specification):

| Module | Tool |
|---|---|
| `envelope` | the output contract every tool answers in (status, scope, revision, window, gaps, rows, findings; estimates with intervals) |
| `history` | first-parent git history: each commit's changed files |
| `churn` | T5 `repro stats churn`: per file, module and target change counts, shares, trends and target co-change |
| `closures` | Nim import closures, and T4 `repro graph --view=closure-overlap` |
| `inventory` | the test entries and their compile-option keys (a `TestSpec` table, or the `t_*.nim` convention) |
| `testgroups` | the T10 test-group cost model, sorted chunks, greedy + FM refinement, and the `reprobuild-optimizer` client |
| `partition` | T10 `--kind=test-groups` candidates, budgets and recipe text; the test-group half of T6 `--layout` |
| `replay` | the T6 `repro stats replay` core: changed files through the invalidation map |
| `artifacts` | the artifacts T1-T3 read (objects, archives, linked images, via `repro_hcr_linkgraph`), their summaries, and the derived-store cache of them keyed by content digest (`link-facts.sqlite`) |
| `sections` | T2 `repro graph --view=sections`: bytes by section role per artifact |
| `duplication` | T3 `repro graph --view=duplication`: the whole-program symbol join, attribution, COMDAT and generic units, Nix-closure duplicates |
| `footprint` | T1 `repro stats footprint`: storage by bucket, with need, portability and reclaimable bytes |

The engine-facing parts (build graph, local-store observed reads, the command
lines) are in `repro_cli_support`. The exact solver is the separate, optional
`reprobuild-optimizer` package (`tools/reprobuild-optimizer`); without it every
search answers with the built-in `greedy-fm` backend, labelled `heuristic`.

Tests: `libs/repro_layout_analysis/tests/`.
