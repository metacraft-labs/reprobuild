## A native re-solve that writes the project's committed `repro.lock` re-pins
## the project's companion solve files onto it (Locking-And-Solver.md,
## "Companion solve files for other platforms").
##
## WHY. A project may commit a second solved-graph lock for a platform this
## host cannot solve for: codetracer commits `locks/arm64-macosx.lock` beside
## its amd64-linux `repro.lock`. Every writer of the committed lock has to keep
## the revisions the two share equal, because a revision is a source fact,
## not a platform fact. The commit-time re-pin, `repro push --sync`,
## `repro lock update` and the foreign-platform sibling re-pin did; the
## ordinary native refresh on a host of the lock's own platform did not. So on
## Linux `repro lock refresh .` moved a pin in `repro.lock` and left the darwin
## lock on the old revision, and a macOS build compiled other source than every
## Linux build and exited 0.
##
## Fixture: `committed_lock_siblings_fixture.nim` — a real manifest workspace
## (app → lib-b → lib-c) of real git repositories cloned from real bare
## origins, its lock refreshed with the built `repro`. The companion is the
## committed lock with its `platform` set to one this host is not, which is the
## shape a re-solve on that platform leaves.
##
## Cases:
##   * `repro lock refresh <app>` on this host's lock moves lib-b in
##     `repro.lock` and in the companion to the same revision and integrity;
##     every other byte of the companion (platform, packages, its own self
##     entry, lib-c) is unchanged. CONTROL in the same run: a `locks/*.lock`
##     solved for THIS host's platform and a `locks/*.lock` that does not read
##     as a lock are not companions and stay byte-identical;
##   * `repro lock solve --write <app>`, the other native writer, does the same;
##   * CONTROL: a refresh that writes a lock selected with `--lock` elsewhere
##     is not a write of the committed lock, and re-pins no companion;
##   * a refresh of the companion itself with `--lock`, on this host of another
##     platform, is refused (exit 2, nothing written) and says the companion
##     is re-pinned with the committed lock and that a native re-solve of it
##     needs a host of its platform.
##
## NO MOCKS: the resolver, the solve, the git repositories and the `repro`
## binary are all real.

import std/[envvars, os, strutils, unittest]
import repro_lock
import repro_test_support
import ./committed_lock_siblings_fixture

const AllowEnv = "REPRO_ALLOW_PIN_REGRESSION"

const HostPlatform = hostCPU & "-" & hostOS
  ## What `repro_lock/identity.currentPlatformId` records for this host.

const ForeignPlatform =
  if HostPlatform == "amd64-linux": "arm64-macosx" else: "amd64-linux"
  ## A platform this host is not: the darwin companion codetracer commits,
  ## unless this host IS darwin-like, then the Linux one.

proc field(entry, key: string): string =
  let k = key & " = \""
  let at = entry.find(k)
  if at < 0: return "<absent>"
  let stop = entry.find('"', at + k.len)
  entry[at + k.len ..< stop]

proc pinOf(lockBody, name: string): string =
  field(depEntry(lockBody, name), "revision")

proc integrityOf(lockBody, name: string): string =
  field(depEntry(lockBody, name), "integrity")

proc platformOf(lockBody: string): string =
  field(linePrefixed(lockBody, "platform = "), "platform")

proc withPlatform(lockBody, platform: string): string =
  let hostLine = "platform = \"" & HostPlatform & "\""
  doAssert hostLine in lockBody,
    "the fixture's lock is not solved for this host:\n" & lockBody
  lockBody.replace(hostLine, "platform = \"" & platform & "\"")

type Started = object
  fx: SiblingFixture
  companion: string     ## locks/<foreign>.lock
  companionBefore: string
  samePlatform: string  ## locks/<host>.lock — not a companion
  samePlatformBefore: string
  notALock: string      ## locks/notes.lock — not a companion
  notALockBefore: string

proc start(label: string): Started =
  ## app's lock refreshed and published, then three files committed under
  ## `locks/`: a companion (the lock retargeted to ``ForeignPlatform``), a
  ## copy solved for this host, and a file that is not a lock.
  delEnv(AllowEnv)
  var fx = setupSiblingFixture(label)
  fx.refreshAndPublishLock()
  let body = readFile(fx.app / "repro.lock")
  doAssert pinOf(body, "lib-b").len == 40, "no lib-b pin:\n" & body
  createDir(fx.app / "locks")
  result.companion = fx.app / "locks" / (ForeignPlatform & ".lock")
  result.companionBefore = body.withPlatform(ForeignPlatform)
  writeFile(result.companion, result.companionBefore)
  result.samePlatform = fx.app / "locks" / (HostPlatform & ".lock")
  result.samePlatformBefore = body
  writeFile(result.samePlatform, result.samePlatformBefore)
  result.notALock = fx.app / "locks" / "notes.lock"
  result.notALockBefore = "this file is not a lock\n"
  writeFile(result.notALock, result.notALockBefore)
  discard fx.git(fx.app, "add locks")
  discard fx.git(fx.app, "commit -q -m companions")
  discard fx.git(fx.app, "push -q origin main")
  doAssert platformOf(readFile(result.companion)) == ForeignPlatform
  result.fx = fx

proc checkCompanionFollows(s: Started; moved: string) =
  ## The companion pins ``moved`` exactly as `repro.lock` now does, and is
  ## otherwise the file it was.
  let lock = readFile(s.fx.app / "repro.lock")
  let after = readFile(s.companion)
  checkpoint("repro.lock:\n" & lock & "\ncompanion:\n" & after)
  check pinOf(lock, "lib-b") == moved
  check pinOf(after, "lib-b") == moved
  check integrityOf(after, "lib-b") == integrityOf(lock, "lib-b")
  check integrityOf(after, "lib-b") !=
    integrityOf(s.companionBefore, "lib-b")
  # Everything else, byte for byte: the platform, the packages, the self
  # entry (which repro.lock's refresh DID move, to app's new HEAD) and lib-c.
  let oldEntry = depEntry(s.companionBefore, "lib-b")
  let newEntry = depEntry(after, "lib-b")
  check newEntry.len > 0
  check after == s.companionBefore.replace(oldEntry, newEntry)
  check platformOf(after) == ForeignPlatform
  check depEntry(after, ".") == depEntry(s.companionBefore, ".")
  check depEntry(lock, ".") != depEntry(s.companionBefore, ".")
  # CONTROL: neither a lock for this host's platform nor a file that does not
  # read as a lock is a companion.
  check readFile(s.samePlatform) == s.samePlatformBefore
  check readFile(s.notALock) == s.notALockBefore

suite "a native write of the committed lock re-pins its companion solve files":

  test "t_lock_refresh_re_pins_the_companion":
    let s = start("companion-refresh")
    defer: removeDir(s.fx.scratch)
    let moved = s.fx.advance("lib-b")
    check pinOf(s.companionBefore, "lib-b") != moved
    let r = runCmd(q(s.fx.repro) & " lock refresh " & q(s.fx.app) & " 2>&1")
    checkpoint(r.output)
    check r.code == 0
    checkCompanionFollows(s, moved)
    check "companion-lock" in r.output
    check (ForeignPlatform & ".lock") in r.output

  test "t_lock_solve_write_re_pins_the_companion":
    let s = start("companion-solve")
    defer: removeDir(s.fx.scratch)
    let moved = s.fx.advance("lib-b")
    let r = runCmd(q(s.fx.repro) & " lock solve --write " & q(s.fx.app) &
      " 2>&1")
    checkpoint(r.output)
    check r.code == 0
    checkCompanionFollows(s, moved)

  test "t_a_lock_written_elsewhere_with_lock_re_pins_no_companion":
    # CONTROL: the same refresh, landing at a `--lock` path that is not the
    # committed lock. It writes that file, moves lib-b in it, and touches
    # neither repro.lock nor the companion.
    let s = start("companion-elsewhere")
    defer: removeDir(s.fx.scratch)
    let moved = s.fx.advance("lib-b")
    let committed = readFile(s.fx.app / "repro.lock")
    let elsewhere = s.fx.scratch / "elsewhere.lock"
    writeFile(elsewhere, committed)
    let r = runCmd(q(s.fx.repro) & " lock refresh " & q(s.fx.app) &
      " --lock " & q(elsewhere) & " 2>&1")
    checkpoint(r.output)
    check r.code == 0
    check pinOf(readFile(elsewhere), "lib-b") == moved
    check readFile(s.fx.app / "repro.lock") == committed
    check readFile(s.companion) == s.companionBefore
    check "companion-lock" notin r.output

  test "t_refreshing_the_companion_itself_names_both_remedies":
    let s = start("companion-direct")
    defer: removeDir(s.fx.scratch)
    discard s.fx.advance("lib-b")
    let r = runCmd(q(s.fx.repro) & " lock refresh " & q(s.fx.app) &
      " --lock " & q(s.companion) & " 2>&1")
    checkpoint(r.output)
    check r.code == 2
    check readFile(s.companion) == s.companionBefore
    check "re-pinned with the committed lock" in r.output
    check "repro lock refresh" in r.output
    check ("needs a host whose platform is " & ForeignPlatform) in r.output
    check ("--platform=" & ForeignPlatform) in r.output
    check ("--platform=" & HostPlatform) in r.output
    check "nothing was written" in r.output
