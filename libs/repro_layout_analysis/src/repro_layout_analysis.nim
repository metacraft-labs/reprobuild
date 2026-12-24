## ``repro_layout_analysis`` — the analysis and search tools of
## ``spec/Build-Layout-Analysis-And-Search.md`` that need no engine: the
## output envelope every tool answers in, the present-state tools T1
## (footprint), T2 (section anatomy) and T3 (duplication) over a build's
## artifacts, git history, T5 churn, import closures and T4 closure overlap,
## the T6 replay core, and the T10 test-group search with its optional
## out-of-process optimizer.
##
## The engine-facing parts (the build graph, the local store's observed
## reads, the ``repro graph`` / ``repro stats`` command lines) live in
## ``repro_cli_support`` and hand plain data in here. Reprobuild never applies
## a layout (spec D1): every tool observes and recommends.

import repro_layout_analysis/[envelope, history, churn, closures, inventory,
  testgroups, partition, replay, artifacts, sections, duplication, footprint]

export envelope, history, churn, closures, inventory, testgroups, partition,
  replay, artifacts, sections, duplication, footprint
