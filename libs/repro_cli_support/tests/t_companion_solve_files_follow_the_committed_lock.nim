## A project's other committed solve files follow the committed lock's
## dependency revisions: a revision is a source fact, so a companion lock that
## names another one makes its platform's build compile other source.
##
## Every writer of `repro.lock` (the commit-time re-pin, `repro lock update`,
## the sibling re-pin of `repro lock refresh`) now re-pins `locks/*.lock`
## through ``repinCompanionLocks``. This file holds that proc to its
## contract over real writer output:
##   1. ``companionSolveFiles`` finds a `locks/*.lock` of another platform, and
##      leaves out one of the committed lock's own platform, a file that is
##      not a lock, and a file that is not `.lock`;
##   2. a shared entry whose revision moved in the committed lock takes the
##      committed revision and integrity, and nothing else in the companion
##      changes: the self entry, an entry only the companion names, the
##      packages, the platform or the digest;
##   3. the re-pin is idempotent: a second run writes nothing;
##   4. a companion already in agreement is not rewritten;
##   5. a companion in the old one-line `deps` layout is re-pinned too;
##   6. CONTROL: without the call the companion keeps the old revision, so
##      cases 2-5 show the proc's effect and not the fixture's.

import std/[os, strutils, unittest]

import repro_lock
import repro_cli_support/companion_locks

proc vcsDep(name, rev: string; self = false): LockedDep =
  LockedDep(name: name,
    path: (if self: SelfLockedDepPath else: defaultLockedDepCheckoutPath(name)),
    coordinates: Coordinates(kind: ckVcs,
      url: "https://example.invalid/" & name & ".git", revision: rev),
    integrity: "git-sha1:" & rev)

proc lockOf(platform: string; deps: seq[LockedDep];
            pkg = "pkg-a"): LockedDependencies =
  LockedDependencies(schema: SolvedGraphLockSchemaV3, platform: platform,
    optimal: true, inputsDigest: "fnv1a64:" & repeat('0', 16),
    packages: @[LockedPackage(name: pkg, version: "1.0.0", source: pkg,
      selection: ssSelected)],
    deps: deps)

proc revOf(ld: LockedDependencies; name: string): string =
  for d in ld.deps:
    if d.name == name: return d.coordinates.revision

let r1 = repeat('1', 40)
let r2 = repeat('2', 40)
let r3 = repeat('3', 40)
let rs = repeat('5', 40)
let rn = repeat('7', 40)

proc project(): string =
  result = getTempDir() / ("t_companion_locks_" & $getCurrentProcessId())
  removeDir(result)
  createDir(result / CompanionLockDir)

suite "companion solve files follow the committed lock":

  test "1. companions are the other platforms' locks/*.lock":
    let dir = project()
    writeFile(dir / CompanionLockDir / "arm64-macosx.lock",
      serializeLockedDependencies(lockOf("arm64-macosx", @[vcsDep("lib-a", r1)])))
    writeFile(dir / CompanionLockDir / "same-platform.lock",
      serializeLockedDependencies(lockOf("amd64-linux", @[vcsDep("lib-a", r1)])))
    writeFile(dir / CompanionLockDir / "notes.lock", "this is not a lock\n")
    writeFile(dir / CompanionLockDir / "arm64-macosx.toml",
      serializeLockedDependencies(lockOf("arm64-macosx", @[vcsDep("lib-a", r1)])))
    check companionSolveFiles(dir, "amd64-linux") ==
      @[dir / CompanionLockDir / "arm64-macosx.lock"]
    removeDir(dir)

  test "2. a moved shared pin follows, and nothing else changes":
    let dir = project()
    let native = lockOf("arm64-macosx", @[vcsDep("app", rs, self = true),
      vcsDep("lib-a", r1), vcsDep("lib-b", r1), vcsDep("native-only", rn)],
      pkg = "darwin-tool")
    let path = dir / CompanionLockDir / "arm64-macosx.lock"
    writeFile(path, serializeLockedDependencies(native))
    let committed = lockOf("amd64-linux", @[vcsDep("app", r3, self = true),
      vcsDep("lib-a", r2), vcsDep("lib-b", r1)])
    let res = repinCompanionLocks(dir, committed)
    check res.written == @[path]
    check res.lines.len == 1
    check "lib-a " & r1[0 ..< 12] & " -> " & r2[0 ..< 12] in res.lines[0]
    let back = parseLockedDependencies(readFile(path))
    check back.revOf("lib-a") == r2
    for d in back.deps:
      if d.name == "lib-a": check d.integrity == "git-sha1:" & r2
    check back.revOf("lib-b") == r1
    check back.revOf("app") == rs          # the self entry is its own
    check back.revOf("native-only") == rn  # only the companion names it
    check back.packages.len == native.packages.len and
      back.packages[0].name == "darwin-tool"
    check back.platform == "arm64-macosx"
    check back.inputsDigest == native.inputsDigest

    # 3. idempotent
    let again = repinCompanionLocks(dir, committed)
    check again.written.len == 0
    check again.lines.len == 0
    removeDir(dir)

  test "4. a companion in agreement is not rewritten":
    let dir = project()
    let path = dir / CompanionLockDir / "arm64-macosx.lock"
    let text = serializeLockedDependencies(lockOf("arm64-macosx",
      @[vcsDep("lib-a", r2)]))
    writeFile(path, text)
    let res = repinCompanionLocks(dir, lockOf("amd64-linux",
      @[vcsDep("lib-a", r2)]))
    check res.written.len == 0
    check readFile(path) == text
    removeDir(dir)

  test "5. the old one-line deps layout is re-pinned":
    let dir = project()
    let path = dir / CompanionLockDir / "arm64-macosx.lock"
    var text = serializeLockedDependencies(lockOf("arm64-macosx",
      @[vcsDep("app", rs, self = true), vcsDep("lib-a", r1)]))
    let stmt = lockStatementSource(text, "deps")
    var records: seq[string]
    for line in stmt.splitLines:
      let s = line.strip()
      if s.startsWith("{"): records.add(s.strip(chars = {','}))
    text = text.replace(stmt, "deps = [" & records.join(", ") & "]")
    check parseLockedDependencies(text).revOf("lib-a") == r1
    writeFile(path, text)
    let res = repinCompanionLocks(dir, lockOf("amd64-linux",
      @[vcsDep("lib-a", r2)]))
    check res.written == @[path]
    check parseLockedDependencies(readFile(path)).revOf("lib-a") == r2
    removeDir(dir)

  test "6. CONTROL: without the re-pin the companion keeps the old pin":
    let dir = project()
    let path = dir / CompanionLockDir / "arm64-macosx.lock"
    writeFile(path, serializeLockedDependencies(lockOf("arm64-macosx",
      @[vcsDep("lib-a", r1)])))
    discard lockOf("amd64-linux", @[vcsDep("lib-a", r2)])
    check parseLockedDependencies(readFile(path)).revOf("lib-a") == r1
    removeDir(dir)
