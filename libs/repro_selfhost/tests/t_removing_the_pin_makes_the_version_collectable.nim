## M5 SELF-HOST — two reprobuild versions live in ONE store, each held by the
## project that pins it, and removing a pin is what makes its version
## collectable.
##
## THE FOUR CLAUSES OF THE MILESTONE GATE, AS PROPERTIES OF THE STORE:
##
##   1. two projects pinning different versions resolve to different prefixes;
##   2. both prefixes are resident in one store at the same time;
##   3. the pin that holds each one is derived from that project's committed
##      `repro.lock` — edit the lock, and the root follows;
##   4. remove a pin, re-derive the roots, and the version it held becomes
##      unreachable, so `gc` quarantines it and names the reclaimed path.
##
## EVERY CLAUSE IS ALSO SHOWN ABLE TO FAIL. Clause 1 would pass by accident if
## both projects resolved the same way, so the two prefixes are required to
## DIFFER before anything else is asserted. Clause 4 would pass vacuously
## against a gc that collects everything, so the case that removes ONE pin
## also asserts the OTHER version survives — and a control case asserts that
## with BOTH pins in place gc collects NOTHING.
##
## A LOCK THAT IS THERE BUT CANNOT BE READ OR PARSED says nothing about the
## pin (docs/user-guide/pinning-reprobuild-itself.md, "Removing a pin"): its
## root is kept as it was and reported, and the other roots are still
## re-derived. A pass that read such a lock as "no longer pinned" drops the
## root, and gc then reclaims a version the project still pins. Each case's
## control re-writes the lock without the pin and sees the root dropped, so
## the keep is the unreadable lock's and not a prune that keeps everything.
## A PROJECT DIRECTORY THAT IS NOT THERE keeps its root as well: a deleted
## project and a volume that is not mounted look the same to the pass. Its
## control puts the directory back without a lock, which pins nothing, and
## sees the root dropped. A lock
## with merge-conflict markers whose sides do not collide parses, so it is
## recognised by the markers; a
## write torn exactly at a line boundary parses as a shorter lock and is not
## recognised (the format has no end marker), so no case claims it.
##
## Test-double policy: no mocks and no fakes of the store. A real
## `repro_local_store` on a real temp directory, real `repro.lock` documents
## written by the real `repro_lock` writer, real `installSelfImage` /
## `attachPinRoot` / `prunePinRoots` / `Store.gc`. The reprobuild "images"
## are directory trees with a `bin/repro` AND a `bin/reprobuild` file in them:
## this suite never executes one, so their CONTENT is irrelevant and inventing
## a build here would test the Nim compiler rather than the store. The two
## NAMES are not irrelevant — see `makeImage`.

import std/[os, strutils, tables, tempfiles, unittest]

import repro_core/cli_images
import repro_lock
import repro_local_store
import repro_selfhost
import repro_selfhost/install
import repro_test_support/reasoned_skip

const Platform = "amd64-linux"

proc lockPinning(version: string): string =
  ## A committed lock pinning `reprobuild <version>` with a store coordinate,
  ## produced by the real writer + the real MO-11 lift.
  var sol = UnifiedSolution(
    variants: initTable[string, string](),
    packages: initTable[string, string](),
    optimal: true)
  sol.packages["reprobuild"] = version
  var ld = lockedDepsFromSolved(solutionToLock(sol, Platform, ""))
  for i in 0 ..< ld.packages.len:
    if ld.packages[i].name == "reprobuild":
      ld.packages[i].source = "store"
  ld.deps = lockedDepsFromPackages(ld.packages, Platform)
  serializeLockedDependencies(ld)

proc lockPinningNothing(): string =
  var sol = UnifiedSolution(
    variants: initTable[string, string](),
    packages: initTable[string, string](),
    optimal: true)
  sol.packages["nim"] = "2.2.0"
  let ld = lockedDepsFromSolved(solutionToLock(sol, Platform, ""))
  serializeLockedDependencies(ld)

proc makeImage(dir, marker: string): string =
  ## A minimal reprobuild image tree: BOTH `<dir>/bin/repro[.exe]` and
  ## `<dir>/bin/reprobuild[.exe]`, plus a file whose bytes differ per version,
  ## so two images are genuinely two trees.
  ##
  ## BOTH, because the CLI is two images and `installSelfImage` REFUSES a tree
  ## carrying only one of them: `bin/repro` is the thin daemon client and
  ## `bin/reprobuild` is the engine it hands every non-routable invocation to,
  ## so a prefix with only the first realizes cleanly and then cannot run a
  ## single command. A fixture planting only `bin/repro` therefore does not
  ## test a tolerated layout — it makes this whole suite raise out of
  ## `newScenario`, which is exactly what it did until this line named the
  ## second image.
  createDir(dir / "bin")
  for name in [selfExecutableName(), reprobuildEngineExeName(),
                 reprobuildHelperExeName()]:
    writeFile(dir / "bin" / name, "image " & marker & " " & name & "\n")
  writeFile(dir / "VERSION", marker & "\n")
  dir

proc residentVersions(storeRoot: string): seq[string] =
  for row in listSelfPrefixes(storeRoot):
    result.add(row.version)

proc prefixDirs(storeRoot: string): seq[string] =
  for row in listSelfPrefixes(storeRoot):
    result.add(row.realizedPath)

type Scenario = object
  root: string
  store: string
  projA: string
  projB: string

proc newScenario(): Scenario =
  result.root = createTempDir("repro-m5-store-", "")
  result.store = result.root / "store"
  result.projA = result.root / "projA"
  result.projB = result.root / "projB"
  createDir(result.store)
  createDir(result.projA)
  createDir(result.projB)
  writeFile(result.projA / "repro.lock", lockPinning("0.1.4"))
  writeFile(result.projB / "repro.lock", lockPinning("0.1.5"))
  discard installSelfImage(result.store, "0.1.4", Platform,
    makeImage(result.root / "img-0.1.4", "0.1.4"))
  discard installSelfImage(result.store, "0.1.5", Platform,
    makeImage(result.root / "img-0.1.5", "0.1.5"))
  doAssert attachPinRoot(result.store, result.projA,
    selfPrefixId(selfPinForProject(result.projA)))
  doAssert attachPinRoot(result.store, result.projB,
    selfPrefixId(selfPinForProject(result.projB)))

suite "two pinned versions, one store":

  test "two projects pinning different versions resolve to different prefixes":
    let s = newScenario()
    defer: removeDir(s.root)
    let pinA = selfPinForProject(s.projA)
    let pinB = selfPinForProject(s.projB)
    check pinA.state == spsPinned
    check pinB.state == spsPinned
    check pinA.version == "0.1.4"
    check pinB.version == "0.1.5"
    # The clause-1 failure mode: two projects that happen to resolve the same
    # way would satisfy "each got its pin" by accident.
    check selfPrefixRelativePath(pinA) != selfPrefixRelativePath(pinB)
    # Each prefix holds the image installed for THAT version, so the
    # resolution is not merely to two distinct names.
    check readFile(s.store / selfPrefixRelativePath(pinA) / "VERSION").strip() ==
      "0.1.4"
    check readFile(s.store / selfPrefixRelativePath(pinB) / "VERSION").strip() ==
      "0.1.5"

  test "both versions are resident in one store at the same time":
    let s = newScenario()
    defer: removeDir(s.root)
    let resident = residentVersions(s.store)
    check resident.len == 2
    check "0.1.4" in resident
    check "0.1.5" in resident
    # One store: both realized paths sit under the same root, and the index
    # that lists them is one index.
    for path in prefixDirs(s.store):
      check dirExists(s.store / path)

  test "with both pins in place, gc collects nothing":
    ## The control for clause 4. A gc that reclaims regardless of roots would
    ## pass the removal case below and fail here.
    let s = newScenario()
    defer: removeDir(s.root)
    discard prunePinRoots(s.store)
    var store = openStore(s.store)
    let report = store.gc(graceSeconds = 0)
    store.close()
    check report.quarantined.len == 0
    check residentVersions(s.store).len == 2

suite "removing a pin makes its version collectable":

  test "dropping one project's pin reclaims exactly that version":
    let s = newScenario()
    defer: removeDir(s.root)
    let pinB = selfPinForProject(s.projB)
    let bPath = selfPrefixRelativePath(pinB)
    let aPath = selfPrefixRelativePath(selfPinForProject(s.projA))
    check dirExists(s.store / bPath)

    # THE PIN IS REMOVED THE ONLY WAY A PROJECT CAN REMOVE IT: by editing
    # its committed lock. Nothing tells the store; the store finds out by
    # re-reading the lock.
    writeFile(s.projB / "repro.lock", lockPinningNothing())

    let outcomes = prunePinRoots(s.store)
    var droppedForB = false
    var keptForA = false
    for o in outcomes:
      if o.rootId == pinRootIdFor(s.projB):
        check o.action == praDropped
        droppedForB = true
      elif o.rootId == pinRootIdFor(s.projA):
        check o.action == praKept
        keptForA = true
    check droppedForB
    check keptForA

    var store = openStore(s.store)
    let report = store.gc(graceSeconds = 0)
    store.close()
    # Exactly one prefix moved, and it is B's.
    check report.quarantined.len == 1
    check report.quarantined[0].version == "0.1.5"
    check report.reclaimed.len == 1
    check report.reclaimed[0].contains("0.1.5")
    check not dirExists(s.store / bPath)
    # ... and A's survived, so the sweep was selective rather than total.
    check dirExists(s.store / aPath)
    check residentVersions(s.store) == @["0.1.4"]

  test "moving a pin to another version repoints the root":
    let s = newScenario()
    defer: removeDir(s.root)
    # B switches from 0.1.5 to the version A already uses.
    writeFile(s.projB / "repro.lock", lockPinning("0.1.4"))
    let outcomes = prunePinRoots(s.store)
    var repointed = false
    for o in outcomes:
      if o.rootId == pinRootIdFor(s.projB):
        check o.action == praRepointed
        check o.prefixIdHex ==
          prefixIdHex(selfPrefixId(selfPinForProject(s.projA)))
        repointed = true
    check repointed
    var store = openStore(s.store)
    let report = store.gc(graceSeconds = 0)
    store.close()
    # 0.1.5 is now held by nobody; 0.1.4 is held by both.
    check report.quarantined.len == 1
    check report.quarantined[0].version == "0.1.5"
    check residentVersions(s.store) == @["0.1.4"]

proc outcomesFor(outcomes: seq[PinRootOutcome];
                 rootId: string): seq[PinRootOutcome] =
  ## Every outcome for ``rootId``; a case checks there is exactly one, so a
  ## missing outcome is not read as the enum's first value.
  for o in outcomes:
    if o.rootId == rootId:
      result.add(o)

template checkAction(outcomes: seq[PinRootOutcome]; rootId: string;
                     expected: PinRootAction) =
  let hits = outcomesFor(outcomes, rootId)
  check hits.len == 1
  if hits.len == 1:
    check hits[0].action == expected

template checkDroppedOnceItReadsAgain(s: Scenario) =
  ## The control: the same root IS dropped once the lock reads again and no
  ## longer pins, and gc then reclaims exactly that version.
  writeFile(s.projB / "repro.lock", lockPinningNothing())
  checkAction(prunePinRoots(s.store), pinRootIdFor(s.projB), praDropped)
  block:
    var store = openStore(s.store)
    let report = store.gc(graceSeconds = 0)
    store.close()
    check report.quarantined.len == 1
    if report.quarantined.len == 1:
      check report.quarantined[0].version == "0.1.5"

suite "a lock that cannot be read or parsed keeps its pin root":

  test "a torn lock keeps its root, and the version it holds survives gc":
    let s = newScenario()
    defer: removeDir(s.root)
    let pinB = selfPinForProject(s.projB)
    let bPrefix = selfPrefixId(pinB)
    let bPath = selfPrefixRelativePath(pinB)
    # A write torn after the truncation and before the new bytes.
    writeFile(s.projB / "repro.lock", "")
    # Anti-vacuity: the fixture really is a lock that is there and does not
    # parse, not one that parses to "no pin".
    let torn = selfPinForProject(s.projB)
    require torn.lockUnreadable
    require torn.state == spsNoProject

    let outcomes = prunePinRoots(s.store)
    checkAction(outcomes, pinRootIdFor(s.projB), praKeptUnreadable)
    for b in outcomesFor(outcomes, pinRootIdFor(s.projB)):
      check b.reason.contains("could not be read")
      # The path is spelled as the root names it (normalised on Windows).
      check b.reason.contains("repro.lock")
      check b.prefixIdHex == prefixIdHex(bPrefix)
    # The other project's root is re-derived as usual.
    checkAction(outcomes, pinRootIdFor(s.projA), praKept)

    var store = openStore(s.store)
    check store.prefixesHeldByRoot(pinRootIdFor(s.projB)) == @[bPrefix]
    let report = store.gc(graceSeconds = 0)
    store.close()
    check report.quarantined.len == 0
    check dirExists(s.store / bPath)
    check residentVersions(s.store).len == 2

    checkDroppedOnceItReadsAgain(s)

  test "a lock left with merge-conflict markers keeps its root":
    let s = newScenario()
    defer: removeDir(s.root)
    let pinB = selfPinForProject(s.projB)
    let bPrefix = selfPrefixId(pinB)
    # Ours pins reprobuild 0.1.4 (installed, A's); theirs pins nothing. The
    # two sides do not collide, so the document parses -- as 0.1.4, which
    # would repoint B's root.
    let conflicted = "<<<<<<< HEAD\n" & lockPinning("0.1.4") &
      "\n=======\n" & lockPinningNothing() & "\n>>>>>>> theirs\n"
    writeFile(s.projB / "repro.lock", conflicted)
    # Anti-vacuity: such a lock PARSES (the parser skips the markers) and
    # reads as a pin of 0.1.4, so the keep is the marker check's, not a
    # parse failure's.
    let parsed = selfPinForProject(s.projB)
    check not parsed.lockUnreadable
    check parsed.state == spsPinned
    check parsed.version == "0.1.4"
    check hasMergeConflictMarkers(conflicted)
    check not hasMergeConflictMarkers(lockPinning("0.1.5"))

    let outcomes = prunePinRoots(s.store)
    checkAction(outcomes, pinRootIdFor(s.projB), praKeptUnreadable)
    for b in outcomesFor(outcomes, pinRootIdFor(s.projB)):
      check b.reason.contains("merge-conflict markers")
    var store = openStore(s.store)
    check store.prefixesHeldByRoot(pinRootIdFor(s.projB)) == @[bPrefix]
    let report = store.gc(graceSeconds = 0)
    store.close()
    check report.quarantined.len == 0
    check residentVersions(s.store).len == 2

    checkDroppedOnceItReadsAgain(s)

  test "a lock that cannot be read is this root's outcome, not the pass's":
    when defined(windows):
      skip("Windows: this case needs POSIX file modes")
    else:
      let s = newScenario()
      defer:
        setFilePermissions(s.projB / "repro.lock",
          {fpUserRead, fpUserWrite})
        removeDir(s.root)
      let pinB = selfPinForProject(s.projB)
      let bPrefix = selfPrefixId(pinB)
      setFilePermissions(s.projB / "repro.lock", {})
      var readable = true
      try:
        discard readFile(s.projB / "repro.lock")
      except IOError:
        readable = false
      if readable:
        # A superuser reads it anyway; there is no read error to test.
        skip("run as a superuser, who reads the lock anyway: no read error to test")
      else:
        var outcomes: seq[PinRootOutcome]
        var raised = ""
        try:
          outcomes = prunePinRoots(s.store)
        except CatchableError as err:
          raised = err.msg
        check raised == ""
        checkAction(outcomes, pinRootIdFor(s.projB), praKeptUnreadable)
        for b in outcomesFor(outcomes, pinRootIdFor(s.projB)):
          check b.reason.contains("could not be read")
        checkAction(outcomes, pinRootIdFor(s.projA), praKept)
        var store = openStore(s.store)
        check store.prefixesHeldByRoot(pinRootIdFor(s.projB)) == @[bPrefix]
        store.close()
        setFilePermissions(s.projB / "repro.lock", {fpUserRead, fpUserWrite})
        checkDroppedOnceItReadsAgain(s)

suite "a pin root whose project directory is not there":

  test "a project directory that is not there keeps its root and its version":
    let s = newScenario()
    defer: removeDir(s.root)
    let pinB = selfPinForProject(s.projB)
    let bPrefix = selfPrefixId(pinB)
    let bPath = selfPrefixRelativePath(pinB)
    # A deleted project, or a volume that is not mounted: the same to gc.
    removeDir(s.projB)
    require not dirExists(s.projB)

    let outcomes = prunePinRoots(s.store)
    checkAction(outcomes, pinRootIdFor(s.projB), praKeptProjectAbsent)
    for b in outcomesFor(outcomes, pinRootIdFor(s.projB)):
      check b.reason.contains("is not there")
      check b.prefixIdHex == prefixIdHex(bPrefix)
    # The other project's root is re-derived as usual.
    checkAction(outcomes, pinRootIdFor(s.projA), praKept)

    var store = openStore(s.store)
    check store.prefixesHeldByRoot(pinRootIdFor(s.projB)) == @[bPrefix]
    let report = store.gc(graceSeconds = 0)
    store.close()
    check report.quarantined.len == 0
    check dirExists(s.store / bPath)
    check residentVersions(s.store).len == 2

    # The control: the directory is back and pins nothing, and the same
    # root is dropped, so the keep above is the absent directory's.
    createDir(s.projB)
    checkDroppedOnceItReadsAgain(s)

  test "a project directory that is there with no lock drops its root":
    let s = newScenario()
    defer: removeDir(s.root)
    removeFile(s.projB / "repro.lock")
    require dirExists(s.projB)
    require not fileExists(s.projB / "repro.lock")
    let outcomes = prunePinRoots(s.store)
    checkAction(outcomes, pinRootIdFor(s.projB), praDropped)
    checkAction(outcomes, pinRootIdFor(s.projA), praKept)
    var store = openStore(s.store)
    let report = store.gc(graceSeconds = 0)
    store.close()
    check report.quarantined.len == 1
    if report.quarantined.len == 1:
      check report.quarantined[0].version == "0.1.5"
    check residentVersions(s.store) == @["0.1.4"]

  # Only "not found" is a lock that is not there. A lock whose presence
  # cannot be checked keeps its root, like a lock that cannot be read:
  # otherwise the next sweep reclaims a version the project still pins.

  test "a lock behind a directory that cannot be searched keeps its root":
    when defined(windows):
      skip("Windows: this case needs POSIX file modes")
    else:
      let s = newScenario()
      defer:
        setFilePermissions(s.projB,
          {fpUserRead, fpUserWrite, fpUserExec})
        removeDir(s.root)
      let pinB = selfPinForProject(s.projB)
      let bPrefix = selfPrefixId(pinB)
      # Read and write stay, search goes: the directory is there, and
      # ``stat`` of anything inside it fails with EACCES.
      setFilePermissions(s.projB, {fpUserRead, fpUserWrite})
      var searchable = true
      try:
        discard getFileInfo(s.projB / "repro.lock")
      except OSError:
        searchable = false
      if searchable:
        # A superuser searches it anyway; there is no failed check to test.
        skip("run as a superuser, who searches the directory anyway: no failed check to test")
      else:
        require dirExists(s.projB)
        let outcomes = prunePinRoots(s.store)
        checkAction(outcomes, pinRootIdFor(s.projB), praKeptUnreadable)
        for b in outcomesFor(outcomes, pinRootIdFor(s.projB)):
          check b.reason.contains("could not be checked")
          check b.prefixIdHex == prefixIdHex(bPrefix)
        checkAction(outcomes, pinRootIdFor(s.projA), praKept)
        var store = openStore(s.store)
        check store.prefixesHeldByRoot(pinRootIdFor(s.projB)) == @[bPrefix]
        let report = store.gc(graceSeconds = 0)
        store.close()
        check report.quarantined.len == 0
        check residentVersions(s.store).len == 2
        # The control: searchable again and pinning nothing, the same root
        # is dropped, so the keep above is the failed check's.
        setFilePermissions(s.projB, {fpUserRead, fpUserWrite, fpUserExec})
        checkDroppedOnceItReadsAgain(s)

  test "a lock that is a link onto a volume that is not there keeps its root":
    when defined(windows):
      skip("Windows: this case needs a POSIX symbolic link")
    else:
      let s = newScenario()
      defer: removeDir(s.root)
      let pinB = selfPinForProject(s.projB)
      let bPrefix = selfPrefixId(pinB)
      # The lock lives on a volume that is not mounted: the link is there,
      # its target is not.
      let gone = s.root / "unmounted-volume" / "repro.lock"
      require not dirExists(s.root / "unmounted-volume")
      removeFile(s.projB / "repro.lock")
      createSymlink(gone, s.projB / "repro.lock")
      require symlinkExists(s.projB / "repro.lock")
      require not fileExists(s.projB / "repro.lock")

      let outcomes = prunePinRoots(s.store)
      checkAction(outcomes, pinRootIdFor(s.projB), praKeptUnreadable)
      for b in outcomesFor(outcomes, pinRootIdFor(s.projB)):
        check b.reason.contains("cannot be reached")
        check b.prefixIdHex == prefixIdHex(bPrefix)
      checkAction(outcomes, pinRootIdFor(s.projA), praKept)
      var store = openStore(s.store)
      check store.prefixesHeldByRoot(pinRootIdFor(s.projB)) == @[bPrefix]
      let report = store.gc(graceSeconds = 0)
      store.close()
      check report.quarantined.len == 0
      check residentVersions(s.store).len == 2
      # The control: the link replaced by a lock that pins nothing drops the
      # same root.
      removeFile(s.projB / "repro.lock")
      checkDroppedOnceItReadsAgain(s)

suite "an installed image is refused when it is not an image":

  test "a source tree with no bin/repro is refused, not realized":
    let root = createTempDir("repro-m5-badimage-", "")
    defer: removeDir(root)
    let store = root / "store"
    createDir(store)
    createDir(root / "empty")
    var refused = false
    try:
      discard installSelfImage(store, "0.1.4", Platform, root / "empty")
    except ValueError as err:
      refused = true
      check err.msg.contains("bin/")
    check refused
    check listSelfPrefixes(store).len == 0
