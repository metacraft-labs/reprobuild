## reprobuild/docs/users -- grep gate (C target; it reads the site's files).
##
## IsoNim's reactive core answers a ViewModel's asynchronous questions with
## async values (`isonim/services/async_value`): they drop the answer of a
## replaced question, derive loading and pending from what has arrived, and
## end with their owner. The older resource, suspense and transition API is
## on its way out of IsoNim. This gate keeps both facts true for the site:
##
##  1. No source or test file of the site mentions the old resource, suspense
##     or transition API.
##  2. No product code of the site (`src/`: the static build, the reference
##     gate, the live-reloading and preview servers, the one-shot render, the
##     site configuration and the client bundle `src/main.nim`) keeps a
##     generation counter or a stale guard comparing against one, a
##     hand-written loading flag, or a phase enum with a loading member: that
##     is the wiring an async value replaces.
##
## The scanner, its rules and the list of retired names are IsoNim's
## (`isonim/testing/legacy_api_gate`, whose module documentation states each
## rule), so the site follows the framework when the list changes. Text
## after a `#` (a comment) is ignored, as are string literals for rule 2;
## build output and this file are not scanned. The site's other inputs
## (`content/`, `scenarios/`, `data/`, `_meta/`, `static/`) are Markdown,
## TOML and assets, which the scanner does not read.
##
## Vacuity: the first suite runs the scanner over planted snippets and
## requires each rule to fire on its snippet and stay quiet on a clean one,
## and the last case requires the tree scan to have read the site's sources,
## so a scanner that silently matches nothing fails here rather than passing
## the real tree.
##
## NEEDS THE FRAMEWORK SIBLINGS, like every site entry point: the scanner is
## reached through the `isonim/src` path that `tests/config.nims` takes from
## `src/config.nims`. Run it with `just check` in `docs/users/`, or as the
## first step of `scripts/build_user_docs.sh build`.

import std/[os, unittest]
import isonim/testing/legacy_api_gate

proc scan(file, text: string; product: bool): seq[LegacyApiFinding] =
  scanSource(file, text, product)

proc scanSiteTree(): LegacyApiScan =
  ## `docs/users`, the directory above this file's `tests/`.
  scanSite(currentSourcePath().parentDir.parentDir,
    [ScanRoot(dir: "src", product: true, minFiles: 9),
     ScanRoot(dir: "tests", product: false, minFiles: 1)],
    required = ["src/main.nim", "src/build.nim", "src/dev.nim",
                "src/serve_public.nim"],
    skipDirs = ["build", "nimcache", "public", "node_modules"],
    skipFiles = [currentSourcePath()])

suite "reprobuild_docs_no_legacy_apis -- the scanner sees what it must (vacuity)":
  test "each rule fires on its planted use":
    check scan("x.nim", "let r = createResource(fetchIt)", false).len == 1
    check scan("x.nim", "import isonim/core/suspense", false).len == 1
    check scan("x.nim", "  startTransition(proc() = discard)", false).len == 1
    let counter = "proc onInput(d: var Debouncer): int =\n  inc d.gen\n  d.gen\n" &
      "proc shouldFire(d: Debouncer; token: int): bool =\n  token == d.gen\n"
    let found = scan("x.nim", counter, true)
    check found.len == 2
    check found[0].rule == "generation-counter"
    check found[1].rule == "generation-guard"
    check scan("x.nim", "vm.loadGeneration += 1", true)[0].rule == "generation-counter"
    check scan("x.nim", "epoch = epoch + 1", true)[0].rule == "generation-counter"
    check scan("x.nim", "let isLoading = createSignal(false)", true)[0].rule == "loading-flag"
    check scan("x.nim", "  state: createSignal(asIdle)", true)[0].rule == "loading-flag"
    let phase = "type\n  LoadPhase* = enum\n    lpIdle, lpLoading, lpReady\n"
    check scan("x.nim", phase, true)[0].rule == "phase-enum LoadPhase"

  test "clean code, comments and test-only rule 2 stay quiet":
    check scan("x.nim", "# createResource was the old way", false).len == 0
    check scan("x.nim", "let gen = 3\nlet q = createSignal(\"\")", true).len == 0
    check scan("x.nim", "inc d.gen", false).len == 0 # rule 2 is product code only
    check scan("x.nim", "type SearchMode* = enum smClient, smServer", true).len == 0
    check scan("x.nim", "echo \"inc gen\"", true).len == 0

suite "reprobuild_docs_no_legacy_apis -- the site":
  test "no source or test uses the old resource/suspense/transition API, and no product code keeps hand-written async wiring":
    let findings = scanSiteTree().findings
    for f in findings: checkpoint $f
    check findings.len == 0

  test "the scan covers the site (a scan that reads nothing would pass)":
    # All 9 `src/` files (the 8 entry and configuration modules and
    # `config.nims`) and `tests/config.nims`, with the client bundle, the
    # two servers (the places the site could hold async state) and the
    # build entry among them.
    let scanned = scanSiteTree()
    checkpoint "read " & $scanned.files.len & " files"
    for g in scanned.coverageGaps: checkpoint g
    check scanned.coverageGaps.len == 0
    check "src/main.nim" in scanned.files
    check "src/dev.nim" in scanned.files
    check "src/serve_public.nim" in scanned.files
    check "src/config.nims" in scanned.files
    check "tests/config.nims" in scanned.files
