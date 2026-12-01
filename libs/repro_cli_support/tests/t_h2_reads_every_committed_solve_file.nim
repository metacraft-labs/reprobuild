## H2 holds for every committed solve file, not only `repro.lock`: a
## companion lock that pins another revision of a shared dependency makes a
## build on its platform compile other source, and exit 0.
##
## ``checkRecipeLockConsistency`` reads ``ConsistencyInputs.companionLocks``,
## the project's `locks/*.lock` of other platforms:
##   1. a companion that pins a shared dependency at another revision is an H2
##      violation that names the dependency, both files and both revisions,
##      and offers `repro lock update`;
##   2. a companion in agreement, an entry only the companion names, and the
##      self entry are not violations;
##   3. a companion that does not parse is a diagnostic, not a violation;
##   4. CONTROL: with no companion passed, the same lock has no violation.

import std/[strutils, unittest]

import repro_lock
import repro_cli_support/lock_consistency

proc vcsDep(name, rev: string; self = false): LockedDep =
  LockedDep(name: name,
    path: (if self: SelfLockedDepPath else: defaultLockedDepCheckoutPath(name)),
    coordinates: Coordinates(kind: ckVcs,
      url: "https://example.invalid/" & name & ".git", revision: rev),
    integrity: "git-sha1:" & rev)

proc lockText(platform: string; deps: seq[LockedDep]): string =
  serializeLockedDependencies(LockedDependencies(
    schema: SolvedGraphLockSchemaV3, platform: platform, optimal: true,
    inputsDigest: "fnv1a64:" & repeat('0', 16), deps: deps))

let r1 = repeat('1', 40)
let r2 = repeat('2', 40)

proc inputsWith(companions: seq[ConsistencyText]): ConsistencyInputs =
  result.repoRoot = "/project"
  result.reproLock = ConsistencyText(present: true, path: "/project/repro.lock",
    text: lockText("amd64-linux", @[vcsDep("app", r1, self = true),
      vcsDep("lib-a", r2), vcsDep("lib-b", r1)]))
  result.companionLocks = companions

proc companion(text: string): ConsistencyText =
  ConsistencyText(present: true, path: "/project/locks/arm64-macosx.lock",
    text: text)

suite "H2 reads every committed solve file":

  test "1. a companion pinning other source is a violation":
    let r = checkRecipeLockConsistency(inputsWith(@[companion(lockText(
      "arm64-macosx", @[vcsDep("app", r2, self = true), vcsDep("lib-a", r1),
        vcsDep("lib-b", r1), vcsDep("darwin-only", r1)]))]))
    check r.violations.len == 1
    let v = r.violations[0]
    check v.rule == crH2
    check v.dependency == "lib-a"
    check "/project/repro.lock" in v.summary
    check "/project/locks/arm64-macosx.lock" in v.summary
    check r2 in v.summary and r1 in v.summary
    check v.remedies.len == 1 and "repro lock update" in v.remedies[0]

  test "2. agreement, a companion-only entry and the self entry are fine":
    let r = checkRecipeLockConsistency(inputsWith(@[companion(lockText(
      "arm64-macosx", @[vcsDep("app", r2, self = true), vcsDep("lib-a", r2),
        vcsDep("darwin-only", r1)]))]))
    check r.violations.len == 0

  test "3. an unreadable companion is a diagnostic":
    let r = checkRecipeLockConsistency(inputsWith(@[companion("not a lock")]))
    check r.violations.len == 0
    check r.diagnostics.len == 1
    check "arm64-macosx.lock" in r.diagnostics[0]

  test "4. CONTROL: without the companion there is nothing to disagree with":
    let r = checkRecipeLockConsistency(inputsWith(@[]))
    check r.violations.len == 0
