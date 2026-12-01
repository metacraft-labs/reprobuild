## The writers of the committed lock move the project's other committed solve
## files with it, and the H1/H2 check reads them as the write will leave
## them.
##
## The companion re-pin itself is held by
## t_companion_solve_files_follow_the_committed_lock; this file holds the
## WIRING, through the production procs (``{.all.}``, they are private):
##   1. ``applyCommittedLockRepin``, the write every commit-time re-pin, `repro
##      push --sync` and `repro lock refresh`'s sibling re-pin goes through,
##      writes repro.lock AND re-pins `locks/arm64-macosx.lock`, and names
##      that file in ``companions`` (which the hook stages);
##   2. a plan that changes nothing writes neither file;
##   3. ``gatherConsistencyInputs`` with the planned repro.lock as the
##      override hands the check the companion re-pinned onto it, so the
##      re-pin about to be written is not refused for the companion it is
##      about to fix;
##   4. without the override, the companion as committed is checked, and its
##      disagreement is an H2 violation;
##   5. CONTROL: a companion the plan does not touch keeps its bytes.

import std/[importutils, options, os, strutils, unittest]

import repro_lock
import repro_core
import repro_cli_support {.all.}
import repro_cli_support/lock_consistency
import repro_cli_support/companion_locks

privateAccess(CommittedLockRepinPlan)

proc vcsDep(name, rev: string; self = false): LockedDep =
  LockedDep(name: name,
    path: (if self: SelfLockedDepPath else: defaultLockedDepCheckoutPath(name)),
    coordinates: Coordinates(kind: ckVcs,
      url: "https://example.invalid/" & name & ".git", revision: rev),
    integrity: "git-sha1:" & rev)

proc lockOf(platform: string; deps: seq[LockedDep]): LockedDependencies =
  LockedDependencies(schema: SolvedGraphLockSchemaV3, platform: platform,
    optimal: true, inputsDigest: "fnv1a64:" & repeat('0', 16), deps: deps)

proc revIn(path, name: string): string =
  for d in parseLockedDependencies(readFile(path)).deps:
    if d.name == name: return d.coordinates.revision

let r1 = repeat('1', 40)
let r2 = repeat('2', 40)
let rs = repeat('5', 40)

proc project(): tuple[dir, lock, companion: string;
                      before, planned: LockedDependencies] =
  result.dir = getTempDir() / ("t_lock_writers_companions_" &
    $getCurrentProcessId())
  removeDir(result.dir)
  createDir(result.dir / CompanionLockDir)
  result.lock = result.dir / CommittedLockFileName
  result.companion = result.dir / CompanionLockDir / "arm64-macosx.lock"
  result.before = lockOf("amd64-linux", @[vcsDep("app", rs, self = true),
    vcsDep("lib-a", r1), vcsDep("lib-b", r1)])
  result.planned = lockOf("amd64-linux", @[vcsDep("app", rs, self = true),
    vcsDep("lib-a", r2), vcsDep("lib-b", r1)])
  writeFile(result.lock, serializeLockedDependencies(result.before))
  writeFile(result.companion, serializeLockedDependencies(lockOf(
    "arm64-macosx", @[vcsDep("app", rs, self = true), vcsDep("lib-a", r1),
      vcsDep("lib-b", r1)])))

proc planOf(p: tuple[dir, lock, companion: string;
                     before, planned: LockedDependencies];
            changed = true): CommittedLockRepinPlan =
  let text = readFile(p.lock)
  result.lockPath = p.lock
  result.text = text
  result.originalDeps = lockStatementSource(text, "deps")
  result.depsLine = committedLockDepsLine(
    if changed: p.planned else: p.before)
  result.changed = changed
  result.line = "repro-lock re-pinned lib-a"
  result.originalLd = p.before
  result.plannedLd = if changed: p.planned else: p.before

suite "the lock writers move the companion solve files":

  test "1. the commit-time write re-pins the companion and names it":
    let p = project()
    let applied = applyCommittedLockRepin(planOf(p))
    check applied.ok
    check revIn(p.lock, "lib-a") == r2
    check revIn(p.companion, "lib-a") == r2
    check applied.companions == @[p.companion]
    check "companion-lock locks/arm64-macosx.lock" in applied.line
    removeDir(p.dir)

  test "2. a plan that changes nothing writes neither file":
    let p = project()
    let companionBytes = readFile(p.companion)
    let applied = applyCommittedLockRepin(planOf(p, changed = false))
    check applied.ok
    check applied.companions.len == 0
    check readFile(p.companion) == companionBytes
    removeDir(p.dir)

  test "3. the planned check sees the companion re-pinned":
    let p = project()
    let inputs = gatherConsistencyInputs(p.dir, csWorktree,
      reproLockOverride = some(serializeLockedDependencies(p.planned)))
    check inputs.companionLocks.len == 1
    check "\"" & r2 & "\"" in inputs.companionLocks[0].text
    for v in checkRecipeLockConsistency(inputs).violations:
      check "arm64-macosx.lock" notin v.summary
    # Nothing was written by gathering.
    check revIn(p.companion, "lib-a") == r1
    removeDir(p.dir)

  test "4. without the override the committed disagreement is H2":
    let p = project()
    writeFile(p.lock, serializeLockedDependencies(p.planned))
    let report = checkRecipeLockConsistency(
      gatherConsistencyInputs(p.dir, csWorktree))
    var found = false
    for v in report.violations:
      if v.rule == crH2 and v.dependency == "lib-a" and
          "arm64-macosx.lock" in v.summary:
        found = true
    check found
    removeDir(p.dir)

  test "5. CONTROL: an untouched companion keeps its bytes":
    let p = project()
    let bytes = readFile(p.companion)
    discard gatherConsistencyInputs(p.dir, csWorktree)
    check readFile(p.companion) == bytes
    removeDir(p.dir)
