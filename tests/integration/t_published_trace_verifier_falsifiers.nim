## The published-trace corpus catches every falsifier (M17 §8 gates design,
## §5): an engine with one verification step removed must make at least one
## corpus case violate V1.
##
## Each falsifier is a patch under `tests/e2e/m17_falsifiers/<name>.patch`.
## For each one the gate:
##
## 1. checks this tree out, at `HEAD`, into a detached worktree beside the
##    workspace's other checkouts (`<workspace>/.m17-falsifier-<name>`), where
##    the engine's `config.nims` finds its sibling repositories exactly as it
##    does from this tree;
## 2. applies the patch there, and nothing else: no falsifier hook is
##    compiled into production code;
## 3. copies in this tree's corpus (the consumer fixture and
##    `t_published_trace_consumer_mutations_rebuild`), so the falsifier is
##    measured against the corpus under review, committed or not;
## 4. builds that tree (`scripts/build_apps.sh` and the binary-cache server)
##    and runs the corpus gate compiled from it. The corpus locates every
##    binary relative to its own source, so the producer, the consumer and
##    the oracle all run the patched engine;
## 5. requires at least one `[V1-FAIL]` or `[CANARY-FAIL]` line from the
##    corpus, or, for the timestamp-policy and outside-root falsifiers only,
##    a `[POLICY-FAIL]` line. A run whose producer build or controls broke
##    for another reason does not count: a falsifier is caught only by a V1
##    violation, by a §6 canary's refusal not happening, or by a record that
##    must never leave its host being substituted.
##
## Before any falsifier, the unpatched corpus runs once from this tree and
## must print neither line: a case that is already red would otherwise count
## every falsifier as caught. Each falsifier reports the lines that caught
## it, so a reader can see which case did.
##
## `publish-level1-trace` is skipped on Linux, with its reason. io-mon's only
## Level-1 loss class there cannot arise, so no case can carry a Level-1
## trace (§6). It runs on macOS and Windows. The statically linked canary is
## an unknown-scope (Level 2) loss, and its own falsifier,
## `publish-unobserved-trace`, runs on every platform (§5, amendment of
## 2026-12-07).
##
## A falsifier that leaves every case green is a gap in the corpus, fixed in
## the corpus (§5). `M17_FALSIFIER=<name>` runs one falsifier; without it
## every patch runs in turn, after the baseline. The whole gate is opt-in:
## without `M17_FALSIFIER_GATE=1` or `M17_FALSIFIER`, it prints a skip, so
## a suite run on a host that has Incus does not start hours of builds. The baseline runs this
## tree's own build (`scripts/build_apps.sh` and the binary-cache server), so
## build it first. A falsifier's build and corpus run take about 90 minutes
## together on a 128 GB host, so the whole gate is a long heavy step.
##
## MOCK POLICY: none. The engine under test is a real build of a patched copy
## of this tree; the corpus it runs is the real consumer gate.

import std/[algorithm, os, osproc, strutils, unittest]

from repro_core/process_streams import drainStream
import repro_test_support
import repro_test_support/reasoned_skip
import library_cache_sharing_fixture

const
  GateName = "t_published_trace_verifier_falsifiers"
  FalsifierDir = ReprobuildRoot / "tests" / "e2e" / "m17_falsifiers"
  CorpusTest = "t_published_trace_consumer_mutations_rebuild"
  CorpusFiles = [CorpusTest & ".nim", "published_trace_consumer_fixture.nim",
    "library_cache_sharing_fixture.nim"]
  ExpectedFalsifiers = ["accept-on-lookup-key", "skip-absent-probes",
    "skip-environment-checks", "skip-membership-checks",
    "digest-without-entry-kind", "publish-level1-trace",
    "publish-timestamp-policy", "resolve-outside-logical-roots",
    "publish-unobserved-trace"]
    ## §5's list, and the statically linked canary's falsifier (§6). The
    ## gate fails if a patch is missing, so one cannot be dropped quietly.
  PlatformSkips = when defined(linux):
      @[("publish-level1-trace", "a Level-1 capture cannot arise on Linux: " &
        "io-mon's only Level-1 class, a kill before a batched flush, has no " &
        "batch to lose there, so no case can carry a Level-1 trace (§6); " &
        "this falsifier runs on macOS and Windows")]
    else: newSeq[(string, string)]()
    ## The falsifiers no case on this platform can catch, and why.

proc sh(cmd: string; cwd: string): tuple[output: string, code: int] =
  ## Runs `cmd` with `bash -c` in `cwd`, stdout and stderr together.
  let p = startProcess("bash", workingDir = cwd, args = ["-c", cmd],
    options = {poUsePath, poStdErrToStdOut})
  result.output = drainStream(p.outputStream)
  result.code = p.waitForExit()
  p.close()

const PolicyFalsifiers = ["publish-timestamp-policy",
  "resolve-outside-logical-roots"]
  ## The falsifiers that remove a refusal to publish a record that must
  ## never leave its host. The record's bytes may match on the consumer, so
  ## its substitution is caught as a policy violation (`[POLICY-FAIL]`).

proc failLines(output: string; falsifier = ""): seq[string] =
  ## The corpus lines that count as a catch: a V1 violation, a §6 canary
  ## whose refusal did not happen, and, for `PolicyFalsifiers` (or the
  ## baseline, `falsifier = ""`), a substituted record that must not leave
  ## its host.
  for line in output.splitLines():
    let t = line.strip()
    if t.startsWith("[V1-FAIL]") or t.startsWith("[CANARY-FAIL]") or
        (t.startsWith("[POLICY-FAIL]") and
         (falsifier.len == 0 or falsifier in PolicyFalsifiers)):
      result.add(t)

proc skipLine(output: string): string =
  ## The corpus's `[skip]` line when the host cannot run it at all (no Incus,
  ## no image, ...): the caller skips too, rather than report a pass.
  for line in output.splitLines():
    if line.startsWith("[skip] "):
      return line

proc runCorpus(tree: string): tuple[output: string, code: int] =
  sh("nim c -r --hints:off --nimcache:build/nimcache/" & CorpusTest &
    " --out:build/test-bin/" & CorpusTest & " tests/integration/" &
    CorpusTest & ".nim", tree)

proc runFalsifier(name: string):
    tuple[caught: seq[string]; skipped: string; log: string] =
  let worktree = workspaceRootForRepo(ReprobuildRoot) /
    (".m17-falsifier-" & name)
  var log = ""
  template step(what, cmd: string; cwd = worktree) =
    let r = sh(cmd, cwd)
    log.add("== " & what & " (exit " & $r.code & ")\n" & r.output & "\n")
    doAssert r.code == 0, name & ": " & what & " failed:\n" & r.output
  if dirExists(worktree):
    discard sh("git worktree remove --force " & quoteShell(worktree),
      ReprobuildRoot)
  step("worktree", "git worktree add --detach " & quoteShell(worktree) &
    " HEAD", ReprobuildRoot)
  try:
    step("apply", "git apply --verbose " &
      quoteShell(FalsifierDir / (name & ".patch")))
    for file in CorpusFiles:
      copyFile(ReprobuildRoot / "tests" / "integration" / file,
        worktree / "tests" / "integration" / file)
    step("build", "bash scripts/build_apps.sh")
    step("server", "nim c --hints:off -d:ssl " &
      "--nimcache:build/nimcache/repro_binary_cache " &
      "--out:build/test-bin/repro_binary_cache " &
      "apps/repro-binary-cache/repro_binary_cache.nim")
    # The corpus is expected to FAIL here; only its exit code is not asked.
    let corpus = runCorpus(worktree)
    log.add("== corpus (exit " & $corpus.code & ")\n" & corpus.output & "\n")
    result.skipped = skipLine(corpus.output)
    result.caught = failLines(corpus.output, name)
  finally:
    discard sh("git worktree remove --force " & quoteShell(worktree),
      ReprobuildRoot)
  result.log = log

if getEnv("M17_FALSIFIER_GATE") != "1" and getEnv("M17_FALSIFIER").len == 0:
  echo "[skip] ", GateName, ": opt-in; set M17_FALSIFIER_GATE=1 (every " &
    "falsifier) or M17_FALSIFIER=<name> (one)"
  quit(0)

suite "every M17 falsifier makes a corpus case violate V1":

  test "the falsifier set is §5's":
    var found: seq[string]
    for kind, path in walkDir(FalsifierDir):
      if kind == pcFile and path.endsWith(".patch"):
        found.add(path.extractFilename.changeFileExt(""))
    found.sort()
    var expected = @ExpectedFalsifiers
    expected.sort()
    check found == expected

  # The baseline: the unpatched corpus, built from this tree, is green.
  var baselineGreen = false
  test "the unpatched corpus prints no V1 or canary failure":
    let corpus = runCorpus(ReprobuildRoot)
    let skipped = skipLine(corpus.output)
    if skipped.len > 0:
      echo skipped
      quit(0)
    let fails = failLines(corpus.output)
    for line in fails:
      echo "  [baseline] ", line
    if fails.len > 0 or corpus.code != 0:
      checkpoint(corpus.output)
    check fails.len == 0
    check corpus.code == 0
    baselineGreen = fails.len == 0 and corpus.code == 0

  let only = getEnv("M17_FALSIFIER")
  if only.len > 0 and only notin ExpectedFalsifiers:
    raise newException(ValueError, "M17_FALSIFIER=" & only &
      " names no falsifier; expected one of " & ExpectedFalsifiers.join(", "))

  for name in ExpectedFalsifiers:
    if only.len > 0 and name != only:
      continue
    var platformSkip = ""
    for (skipped, why) in PlatformSkips:
      if skipped == name: platformSkip = why
    test "falsifier: " & name:
      if platformSkip.len > 0:
        echo "  [falsifier] ", name, ": not run here; ", platformSkip
        skip(platformSkip)
      else:
        # Without a green baseline a catch proves nothing about the patch.
        require baselineGreen
        let (caught, skipped, log) = runFalsifier(name)
        if skipped.len > 0:
          echo skipped
          quit(0)
        echo "  [falsifier] ", name, ": ",
          (if caught.len > 0: "caught" else: "NOT CAUGHT")
        for line in caught:
          echo "    by ", line
        if caught.len == 0:
          checkpoint(log)
        check caught.len > 0
