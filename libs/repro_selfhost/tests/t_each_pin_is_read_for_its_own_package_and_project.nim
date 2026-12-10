## Pin resolution answers for the project it was NAMED and the package it was
## ASKED about, and says why when it cannot resolve.
##
## `t_the_pin_lives_in_the_lock` covers the four states on lock bytes. This
## file covers what surrounds them: which directory counts as "the project"
## when none is named, what `projectPinsFor` reports for each of its two pins
## when the lock is absent, unreadable or present, the coordinate shapes that
## are not addressable rather than tampered, and the parts of a pin a caller
## acts on besides its state (the archive it realizes from, the remedy it is
## told to apply).

import std/[os, strutils, tables, tempfiles, unittest]

import repro_lock
import repro_selfhost

const Platform = "amd64-linux"

proc lockBytes(packages: openArray[(string, string, string)];
               archives: openArray[(string, LockedArchive)] = []): string =
  ## A lock solved by `solutionToLock` and lifted by
  ## `lockedDepsFromPackages`, the two steps `repro lock refresh` takes.
  ## `archives` attaches an upstream archive pin to the named lifted entry,
  ## as `repro lock refresh` does for a store-sourced `nim`.
  var sol = UnifiedSolution(
    variants: initTable[string, string](),
    packages: initTable[string, string](),
    optimal: true)
  for (name, version, _) in packages:
    sol.packages[name] = version
  var ld = lockedDepsFromSolved(solutionToLock(sol, Platform, ""))
  for i in 0 ..< ld.packages.len:
    for (name, _, source) in packages:
      if ld.packages[i].name == name:
        ld.packages[i].source = source
  ld.deps = lockedDepsFromPackages(ld.packages, Platform)
  for i in 0 ..< ld.deps.len:
    for (name, archive) in archives:
      if ld.deps[i].name == name:
        ld.deps[i].archive = archive
  serializeLockedDependencies(ld)

template inDir(dir: string; body: untyped) =
  let saved = getCurrentDir()
  setCurrentDir(dir)
  try:
    body
  finally:
    setCurrentDir(saved)

suite "an empty project root is no project, wherever the process runs":

  test "no start directory is not the working directory, even inside a project":
    # The launcher passes the directory it resolves from. An empty one is a
    # caller that has none, and the answer is "no project", not whatever
    # lock happens to enclose the process's working directory.
    let ws = createTempDir("repro-selfhost-emptyroot-", "")
    defer: removeDir(ws)
    writeFile(ws / "repro.lock", lockBytes([("reprobuild", "0.1.4", "store")]))
    inDir(ws):
      check selfPinForProject(ws).state == spsPinned
      check findProjectRoot("") == ""
      check selfPinFrom("").state == spsNoProject
      check selfPinForProject("").state == spsNoProject
      check selfPinForProject("", providerNimPin()).state == spsNoProject
      let pins = projectPinsFor("")
      check pins.reprobuild.state == spsNoProject
      check pins.providerNim.state == spsNoProject
      check projectPinsFrom("").reprobuild.state == spsNoProject

suite "projectPinsFor reports each pin for its own package":

  test "a project with no lock: both pins are no project, each its own package":
    let ws = createTempDir("repro-selfhost-nolock-", "")
    defer: removeDir(ws)
    let pins = projectPinsFor(ws)
    check pins.projectRoot == ws
    check pins.lockPath == ""
    check pins.reprobuild.state == spsNoProject
    check pins.providerNim.state == spsNoProject
    check pins.reprobuild.package == SelfPackageName
    check pins.providerNim.package == ProviderNimPackageName
    check pinnedPackageOf(pins.providerNim) == providerNimPin()
    check pins.providerNim.detail.contains("repro lock refresh")

  test "an unreadable lock: both pins refuse, each its own package":
    let ws = createTempDir("repro-selfhost-badlock-", "")
    defer: removeDir(ws)
    writeFile(ws / "repro.lock", "not a lock at all\n")
    let pins = projectPinsFor(ws)
    check pins.projectRoot == ws
    check pins.lockPath == ws / "repro.lock"
    for pin in [pins.reprobuild, pins.providerNim]:
      check pin.state == spsNoProject
      check pin.lockPath == ws / "repro.lock"
      check pin.detail.contains("could not be read")
    check pins.reprobuild.package == SelfPackageName
    check pins.providerNim.package == ProviderNimPackageName

  test "a readable lock: the pins say which lock and project they came from":
    let ws = createTempDir("repro-selfhost-pins-", "")
    defer: removeDir(ws)
    writeFile(ws / "repro.lock", lockBytes([("nim", "2.2.10", "store"),
                                            ("reprobuild", "0.2.9", "store")]))
    let pins = projectPinsFor(ws)
    check pins.projectRoot == ws
    check pins.lockPath == ws / "repro.lock"
    check pins.reprobuild.lockPath == pins.lockPath
    check pins.providerNim.lockPath == pins.lockPath
    check pins.reprobuild.projectRoot == ws
    check pins.providerNim.projectRoot == ws
    check pins.providerNim.package == ProviderNimPackageName
    check pins.reprobuild.package == SelfPackageName

suite "a store coordinate with nothing to address is not a tampered one":

  proc honest(): string =
    lockBytes([("reprobuild", "0.1.4", "store")])

  test "an empty store hash is not addressable, with the remedy named":
    let real = solvedPackageStoreHash("reprobuild", "0.1.4", Platform)
    let text = honest().replace("store_hash = \"" & real & "\"",
                                "store_hash = \"\"")
    check text != honest()
    let pin = pinFromLockText(text, "/w/repro.lock", "/w")
    check pin.state == spsNotAddressable
    check pin.version == "0.1.4"
    check pin.detail.contains("version or store hash is empty")
    check pin.detail.contains("repro lock refresh")

  test "an empty version is not addressable either":
    let text = honest().replace("version = \"0.1.4\"", "version = \"\"")
    check text != honest()
    let pin = pinFromLockText(text, "/w/repro.lock", "/w")
    check pin.state == spsNotAddressable
    check pin.detail.contains("version or store hash is empty")

suite "only a STORE coordinate is a pin":

  test "the repository's own VCS entry named reprobuild is not a pin":
    # The shape this repository's own lock has: a `self` VCS entry named
    # `reprobuild` beside a bare `reprobuild` package. The VCS entry is a
    # checkout, not a store coordinate, so the answer comes from the bare
    # package: not addressable, with the remedy that would make it so.
    var sol = UnifiedSolution(
      variants: initTable[string, string](),
      packages: initTable[string, string](),
      optimal: true)
    sol.packages["reprobuild"] = "1.0.0"
    var ld = lockedDepsFromSolved(solutionToLock(sol, Platform, ""))
    ld.deps.add(LockedDep(name: "reprobuild", path: SelfLockedDepPath,
      coordinates: Coordinates(kind: ckVcs,
        url: "https://example.invalid/reprobuild",
        revision: repeat('b', 40)),
      integrity: "git-sha1:" & repeat('b', 40)))
    let text = serializeLockedDependencies(ld)
    check text.contains("coord_kind = \"vcs\"")
    let pin = pinFromLockText(text, "/w/repro.lock", "/w")
    check pin.state == spsNotAddressable
    check pin.version == "1.0.0"
    check pin.detail.contains("packageSource \"reprobuild\", \"store\"")

    # And with no bare package beside it, nothing pins reprobuild at all.
    var onlyVcs = ld
    onlyVcs.packages = @[]
    let none = pinFromLockText(serializeLockedDependencies(onlyVcs),
      "/w/repro.lock", "/w")
    check none.state == spsNoPin

suite "what a pin carries besides its state":

  test "the upstream archive the lock pins travels with the pin":
    let archive = LockedArchive(
      url: "https://example.invalid/nim-2.2.10-linux_x64.tar.xz",
      sha256: repeat('a', 64), archiveType: "tar.xz", build: "binary")
    let text = lockBytes([("nim", "2.2.10", "store")], [("nim", archive)])
    check text.contains("archive_url")
    let pin = pinFromLockText(text, "/w/repro.lock", "/w", providerNimPin())
    check pin.state == spsPinned
    check pin.archive.url == archive.url
    check pin.archive.sha256 == archive.sha256
    check pin.archive.archiveType == archive.archiveType
    check pin.archive.build == archive.build

  test "a lock with no reprobuild names a floor constraint for it":
    # A reprobuild pin names a floor; a compiler pin names the exact version
    # (`t_the_provider_compiler_pin_lives_in_the_lock` checks the `==`).
    let pin = pinFromLockText(lockBytes([("nim", "2.2.0", "nim")]),
      "/w/repro.lock", "/w")
    check pin.state == spsNoPin
    check pin.detail.contains("reprobuild >=<version>")
    check not pin.detail.contains("==<version>")

  test "the tamper diagnosis names the integrity the lock's identity has":
    let h4 = solvedPackageStoreHash("reprobuild", "0.1.4", Platform)
    let h9 = solvedPackageStoreHash("reprobuild", "0.1.9", Platform)
    let text = lockBytes([("reprobuild", "0.1.4", "store")]).replace(
      "version = \"0.1.4\"", "version = \"0.1.9\"")
    let pin = pinFromLockText(text, "/w/repro.lock", "/w")
    check pin.state == spsTampered
    check pin.detail.contains("store address " & h4 & " (integrity blake3:" &
      h4 & ")")
    check pin.detail.contains("addresses " & h9 & " (integrity blake3:" &
      h9 & ")")

  test "only reprobuild and nim are pinnable packages":
    check pinnedPackageNamed(SelfPackageName) == reprobuildPin()
    check pinnedPackageNamed(ProviderNimPackageName) == providerNimPin()
    expect ValueError:
      discard pinnedPackageNamed("gcc")
    expect ValueError:
      discard pinnedPackageNamed("")
