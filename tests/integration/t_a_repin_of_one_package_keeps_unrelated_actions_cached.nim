## A re-pin of one package keeps unrelated actions cached
## (docs/user-guide/workspace-locking.md, "re-pin one package": a targeted
## re-pin rewrites only the named packages' `packages` entries).
##
## THE PREMISE UNDER TEST. Every action is keyed on the identity of the lock
## that governs it. That premise is what makes a cached result safe to reuse
## under a lock, and it is also what a one-package re-pin can turn into a
## rebuild of everything: if the identity an action is keyed on is the whole
## solved graph's, moving any one pin changes every action's key.
##
## THE PROPERTY. A project's lock pins two independent packages, `nim` and
## `bash`. One of its actions, a copy of a project file, reads nothing either
## package provides: neither is in its closure. `repro lock refresh
## --repin=nim` re-solves `nim` alone, and the written lock differs from the
## committed one only in `nim`'s `packages` entry. The action whose closure
## excludes `nim` must stay a cache hit on the next build: a one-package
## re-pin must not cost a rebuild of everything the lock governs.
##
## THE HOSTILE INPUT, isolated from everything else. A recipe edit changes
## the provider the actions are lowered from, so it is made, committed and
## BUILT (until the copy is a hit again) before the re-pin. The recipe
## starts at `nim >=2.2 <3.0` with the lock pinning `nim = 2.2.0`, and is
## widened to `nim >=1.6 <3.0`, which that pin still satisfies, so the build
## after the edit uses the unchanged lock. Only then does `--repin=nim`
## re-solve `nim`, which moves it to `1.6.0` and nothing else. Between the
## warm build and the measured one the recipe, the project file and every
## other lock entry are unchanged; the one difference is `nim`'s pin. If
## every action is keyed on the identity of the whole solved graph, that one
## entry changes the key of every action, and the copy re-executes.
##
## THE CONTROL. The same sequence with a widening the re-pin does not act on
## (`<3.0` to `<3.1`: `nim` stays at `2.2.0`). The re-pin writes no
## `packages` change and the copy must hit, which shows the recipe edit, the
## re-pin command and the rebuild do not make the copy miss on their own.
##
## THE MEASURED BUILD LOWERS THE GRAPH AFRESH. A lowered graph cached before
## the re-pin carries every action as it was lowered under the old lock, the
## identity each action is keyed on included, so a build that reuses it
## measures the old lock's keys and says nothing about the new one. In both
## cases above the measured build therefore starts with the project's
## lowered-graph cache removed, and must report `lowering project graph`.
##
## THE CACHED GRAPH UNDER A NEW LOCK. The third case keeps that cache: the
## re-pin is the only change since a warm build that was served from it, and
## a lowered graph cached under one lock must not be served under another, so
## the build after the re-pin must lower the graph again.
##
## Everything goes through the built `./build/bin/repro`: a real recipe
## compile, a real solve against a real `reprobuild-packages` catalog, the
## real targeted re-pin and the real action cache (isolated with
## `--action-cache-root`). Hit or miss is read from the engine's own
## `--write-report` (`launched`, `cacheDecision`, `cacheMissReason`); the
## lock identity each refresh prints is kept for the failure message.
##
## MOCK POLICY: none. The catalog is the real one; the copy is the stdlib's
## built-in `fs.copyFile`.
##
## Skip rule: `git` missing on PATH, repro unbuilt, or no `reprobuild-packages`
## checkout to resolve the `nim` / `bash` tool uses against.

import repro_test_support/binary_cache_route
import std/[json, os, osproc, strutils, unittest]
import repro_lock
import repro_test_support/reasoned_skip

const ReprobuildRepoRoot = currentSourcePath().parentDir().parentDir().parentDir()
const reproBinary = ReprobuildRepoRoot / "build/bin/repro".addFileExt(ExeExt)

const CopyId = "consumer.copy-data"
const LoweringPhase = "lowering project graph"
  ## The phase a build reports when it lowers the project graph instead of
  ## serving it from the lowered-graph cache.

const consumerRecipe = """
import repro_project_dsl

package consumer:
  defaultToolProvisioning "path"
  uses:
    "nim $1"
    "bash >=4"
  build:
    let copied = fs.copyFile(
      actionId = "consumer.copy-data",
      source = "data/input.txt",
      output = "out/copied.txt")
    defaultBuildAction(copied)
"""

proc q(value: string): string = quoteShell(value)

proc run(command: string; cwd = ""): tuple[code: int; output: string] =
  let res = execCmdEx(command, workingDir = cwd)
  (code: res.exitCode, output: res.output)

proc git(gitBin, repo, rest: string): tuple[code: int; output: string] =
  run(q(gitBin) & " -C " & q(repo) & " " & rest)

proc packagesRoot(): string =
  ## A `reprobuild-packages` checkout: `REPROBUILD_PACKAGES_ROOT` when set,
  ## else the workspace sibling of this checkout. "" when neither exists.
  let fromEnv = getEnv("REPROBUILD_PACKAGES_ROOT")
  if fromEnv.len > 0 and dirExists(fromEnv): return fromEnv
  let sibling = ReprobuildRepoRoot.parentDir() / "reprobuild-packages"
  if dirExists(sibling): return sibling
  ""

template withCatalogEnv(catalog: string; body: untyped) =
  ## `REPROBUILD_PACKAGES_ROOT` replaces the whole catalog search, so it is set
  ## for this case only and restored after it: the group binary runs other
  ## cases in this process after this one.
  let hadCatalogEnv = existsEnv("REPROBUILD_PACKAGES_ROOT")
  let oldCatalogEnv = getEnv("REPROBUILD_PACKAGES_ROOT")
  putEnv("REPROBUILD_PACKAGES_ROOT", catalog)
  defer:
    if hadCatalogEnv: putEnv("REPROBUILD_PACKAGES_ROOT", oldCatalogEnv)
    else: delEnv("REPROBUILD_PACKAGES_ROOT")
  body

proc packageEntries(lockBody: string): seq[tuple[name, rendered: string]] =
  for p in parseLockedDependencies(lockBody).packages:
    result.add((name: p.name, rendered: serializeLockedDependencies(
      LockedDependencies(schema: SolvedGraphLockSchemaV2, packages: @[p]))))

proc packageVersion(lockBody, name: string): string =
  for p in parseLockedDependencies(lockBody).packages:
    if p.name == name: return p.version
  ""

proc changedPackages(before, after: string): seq[string] =
  ## Names of `packages` entries that differ (added, removed or rewritten).
  let a = packageEntries(before)
  let b = packageEntries(after)
  for x in b:
    var same = false
    for y in a:
      if y.name == x.name and y.rendered == x.rendered:
        same = true
    if not same: result.add(x.name)
  for y in a:
    var present = false
    for x in b:
      if x.name == y.name: present = true
    if not present: result.add(y.name)

proc lockIdentityLine(output: string): string =
  ## The identity `repro lock refresh` reports for the lock it wrote.
  for line in output.splitLines():
    if "lock identity " in line:
      return line.strip()
  "<no lock identity reported>"

type
  Fixture = object
    gitBin, scratch, project, cacheRoot: string
  CopyOutcome = object
    found, launched: bool
    cacheDecision, cacheMissReason: string
    output: string
    lowered: bool
      ## The build lowered the project graph rather than serving it from the
      ## lowered-graph cache.
  RepinRun = object
    changed: seq[string]
    nimBefore, nimAfter: string
    identityBefore, identityAfter: string
    warm: CopyOutcome
      ## The last build before the re-pin: unchanged recipe, unchanged lock.
    copy: CopyOutcome

proc newFixture(label: string): Fixture =
  result.gitBin = findExe("git")
  result.scratch = expandFilename(getTempDir()) /
    ("repin-keeps-unrelated-" & label & "-" & $getCurrentProcessId())
  removeDir(result.scratch)
  createDir(result.scratch)
  result.project = result.scratch / "consumer"
  result.cacheRoot = result.scratch / "cache"
  createDir(result.project / "data")
  doAssert git(result.gitBin, "", "init -q -b main " & q(result.project)).code == 0
  discard git(result.gitBin, result.project, "config user.email t@example.invalid")
  discard git(result.gitBin, result.project, "config user.name Tester")
  discard git(result.gitBin, result.project, "config commit.gpgsign false")
  writeFile(result.project / ".gitignore", ".repro/\nout/\n")
  writeFile(result.project / "data" / "input.txt", "unrelated to nim\n")
  writeFile(result.project / "repro.nim", consumerRecipe % [">=2.2 <3.0"])
  doAssert git(result.gitBin, result.project, "add -A").code == 0
  doAssert git(result.gitBin, result.project, "commit -q -m consumer").code == 0

proc refresh(fx: Fixture; args: string): tuple[code: int; output: string] =
  run("REPROBUILD_NO_RUNQUOTA=1 " & q(reproBinary) & " lock refresh " & args &
    " 2>&1", fx.project)

proc commitAll(fx: Fixture; message: string) =
  discard git(fx.gitBin, fx.project, "add -A")
  discard git(fx.gitBin, fx.project, "commit -q --allow-empty -m " & q(message))

proc buildCopy(fx: Fixture; label: string): CopyOutcome =
  ## `repro build` with the engine's report; returns the copy's outcome. A
  ## failed build is a setup failure, never the property under test.
  let report = fx.scratch / (label & ".report.json")
  let res = run("REPROBUILD_NO_RUNQUOTA=1 " & q(reproBinary) &
    " build --daemon=off --tool-provisioning=path" &
    " --action-cache-root=" & q(fx.cacheRoot) &
    " --write-report=" & q(report) & " 2>&1", fx.project)
  result.output = res.output
  result.lowered = LoweringPhase in res.output
  doAssert res.code == 0, "setup: " & label & " build failed:\n" & res.output
  doAssert fileExists(report), "setup: " & label & " wrote no report"
  for action in parseJson(readFile(report))["actions"]:
    if action["id"].getStr() == CopyId:
      result.found = true
      result.launched = action{"launched"}.getBool()
      result.cacheDecision = action{"cacheDecision"}.getStr()
      result.cacheMissReason = action{"cacheMissReason"}.getStr()
  doAssert result.found, "setup: " & label & " report has no " & CopyId &
    " action:\n" & readFile(report)

proc describe(o: CopyOutcome): string =
  CopyId & ": launched=" & $o.launched & " cacheDecision=" & o.cacheDecision &
    " cacheMissReason=" & o.cacheMissReason

proc settle(fx: Fixture; label: string): CopyOutcome {.discardable.} =
  ## Build until the copy is served from the cache: the first build after a
  ## recipe edit may re-run it; the next must not. Returns that warm build.
  discard fx.buildCopy(label)
  result = fx.buildCopy(label & "-warm")
  doAssert not result.launched,
    "setup: an unchanged rebuild re-ran the copy (" & label & "): " &
    result.describe

proc runRepin(label, widenedRange: string;
              keepLoweredGraph = false): RepinRun =
  ## Lock at `nim >=2.2 <3.0` (nim = 2.2.0) and a warm cache; the recipe is
  ## widened to `widenedRange`, committed and built warm on the UNCHANGED
  ## lock; then `--repin=nim`, commit, and the measured build. Unless
  ## `keepLoweredGraph`, the project's lowered-graph cache is removed before
  ## the measured build, so that build lowers the graph under the new lock.
  let fx = newFixture(label)
  defer: removeDir(fx.scratch)
  let lockPath = fx.project / "repro.lock"

  let baseline = fx.refresh("")
  doAssert baseline.code == 0, "setup: baseline refresh failed:\n" &
    baseline.output
  fx.commitAll("lock")
  doAssert packageVersion(readFile(lockPath), "nim") == "2.2.0",
    "setup: the baseline lock does not pin nim 2.2.0:\n" & readFile(lockPath)
  doAssert packageVersion(readFile(lockPath), "bash").len > 0,
    "setup: the baseline lock records no bash:\n" & readFile(lockPath)
  let first = fx.buildCopy(label & "-first")
  doAssert first.launched, "setup: the first build did not run the copy: " &
    first.describe
  fx.settle(label & "-baseline")

  # The recipe edit, settled on the unchanged lock before anything is re-pinned.
  writeFile(fx.project / "repro.nim", consumerRecipe % [widenedRange])
  fx.commitAll("widen nim")
  let committed = readFile(lockPath)
  result.warm = fx.settle(label & "-widened")
  doAssert readFile(lockPath) == committed,
    "setup: building the widened recipe rewrote the lock"

  let repin = fx.refresh("--repin=nim")
  checkpoint("--repin=nim (exit " & $repin.code & "):\n" & repin.output)
  doAssert repin.code == 0, "setup: --repin=nim failed:\n" & repin.output
  let repinned = readFile(lockPath)
  result.changed = changedPackages(committed, repinned)
  result.nimBefore = packageVersion(committed, "nim")
  result.nimAfter = packageVersion(repinned, "nim")
  result.identityBefore = lockIdentityLine(baseline.output)
  result.identityAfter = lockIdentityLine(repin.output)
  fx.commitAll("repin nim")

  if not keepLoweredGraph:
    let graphCache = fx.project / ".repro" / "build" / "repro" /
      "lowered-graph-cache"
    doAssert dirExists(graphCache),
      "setup: the warm builds left no lowered-graph cache at " & graphCache
    removeDir(graphCache)

  result.copy = fx.buildCopy(label & "-after-repin")
  checkpoint("build after the re-pin:\n" & result.copy.output)

suite "a re-pin of one package keeps unrelated actions cached":

  test "control: a re-pin that moves nothing keeps the copy cached":
    if findExe("git").len == 0:
      skip("git not on PATH; the project is a real git repository")
    elif not fileExists(reproBinary):
      skip("build/bin/repro is not built; this case drives the real CLI")
    elif packagesRoot().len == 0:
      skip("no reprobuild-packages checkout (set REPROBUILD_PACKAGES_ROOT); " &
        "the solve resolves the `nim` / `bash` tool uses against it")
    else:
      withCatalogEnv(packagesRoot()):
        let r = runRepin("control", ">=2.2 <3.1")
        checkpoint("packages entries the re-pin changed: " & $r.changed)
        checkpoint("before: " & r.identityBefore & "; after: " &
          r.identityAfter)
        check r.changed.len == 0
        check r.nimAfter == "2.2.0"
        doAssert r.copy.lowered,
          "setup: the measured build did not lower the project graph"
        checkpoint(r.copy.describe)
        check not r.copy.launched

  test "moving only nim's pin keeps the copy whose closure excludes nim cached":
    if findExe("git").len == 0:
      skip("git not on PATH; the project is a real git repository")
    elif not fileExists(reproBinary):
      skip("build/bin/repro is not built; this case drives the real CLI")
    elif packagesRoot().len == 0:
      skip("no reprobuild-packages checkout (set REPROBUILD_PACKAGES_ROOT); " &
        "the solve resolves the `nim` / `bash` tool uses against it")
    else:
      withCatalogEnv(packagesRoot()):
        let r = runRepin("moved", ">=1.6 <3.0")
        checkpoint("packages entries the re-pin changed: " & $r.changed)
        checkpoint("before: " & r.identityBefore & "; after: " &
          r.identityAfter)
        # The hostile input really is a one-package re-pin. Which version
        # the catalog moves nim to is the catalog's business: only that it
        # moves is a precondition.
        check r.changed == @["nim"]
        doAssert r.nimBefore == "2.2.0",
          "setup: the committed lock does not pin nim 2.2.0"
        doAssert r.nimAfter != r.nimBefore,
          "setup: --repin=nim did not move nim (" & r.nimAfter & ")"
        doAssert r.copy.lowered,
          "setup: the measured build did not lower the project graph"
        checkpoint(r.copy.describe)
        if r.copy.launched:
          checkpoint("the re-pin of nim alone (" & r.nimBefore & " -> " &
            r.nimAfter & ") re-executed " & CopyId &
            ", an action whose closure excludes nim")
        check not r.copy.launched

  test "a lowered graph cached under the old lock is not served after the re-pin":
    if findExe("git").len == 0:
      skip("git not on PATH; the project is a real git repository")
    elif not fileExists(reproBinary):
      skip("build/bin/repro is not built; this case drives the real CLI")
    elif packagesRoot().len == 0:
      skip("no reprobuild-packages checkout (set REPROBUILD_PACKAGES_ROOT); " &
        "the solve resolves the `nim` / `bash` tool uses against it")
    else:
      withCatalogEnv(packagesRoot()):
        let r = runRepin("stale-graph", ">=1.6 <3.0", keepLoweredGraph = true)
        checkpoint("packages entries the re-pin changed: " & $r.changed)
        checkpoint("before: " & r.identityBefore & "; after: " &
          r.identityAfter)
        doAssert r.changed == @["nim"],
          "setup: --repin=nim did not rewrite nim's entry alone: " & $r.changed
        # The cache is in use: the warm build on the unchanged lock was served
        # from it, so a lowering after the re-pin is the lock change's doing.
        checkpoint("warm build before the re-pin:\n" & r.warm.output)
        check not r.warm.lowered
        if not r.copy.lowered:
          checkpoint("the build after the re-pin served the graph lowered " &
            "under the old lock: " & r.copy.describe)
        check r.copy.lowered
