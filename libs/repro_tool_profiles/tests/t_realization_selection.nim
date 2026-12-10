## `realization_selection` — the one selection a recipe's `uses:` and a home
## profile's `package` reference share (GM4b; Provisioning-Contributions.md
## §"Profile Package References" → Selection, rules 1–5).
##
## Each case states the rule it pins and is falsifiable by the mutation named
## beside it. Inputs are `InterfaceToolUse` records built in the test: the
## selection is a pure function of records, a target, a policy and the host
## inventory the caller passes, so no definition needs to be compiled and
## nothing is downloaded. The PATH / Scoop inventories are closures over
## fixture data rather than the machine's PATH — not a mock of a dependency,
## but the documented injection point (`HostInventory`) through which every
## caller supplies its inventory, used so the cases are identical on every
## host.

import std/[options, strutils, unittest]

import repro_interface_artifacts
import repro_tool_profiles/realization_selection

proc tarball(url: string; cpu = ""; os = ""; version = "";
             contributor = ""; lockIdentity = ""; sha256 = "";
             cpuLevel = ""; cpuFeatures = ""): InterfaceTarballProvisioning =
  result = InterfaceTarballProvisioning(packageName: "demo",
    contributor: contributor, url: url, archiveType: "tar.gz",
    executablePath: "bin/demo", cpu: cpu, os: os,
    lockIdentity: lockIdentity,
    sha256: if sha256.len > 0: sha256 else: repeat('a', 64))
  result.detail.version = version
  result.detail.cpuLevel = cpuLevel
  result.detail.cpuFeatures = cpuFeatures

proc nixRecord(selector: string; contributor = ""; version = ""):
    InterfaceNixProvisioning =
  InterfaceNixProvisioning(packageName: "demo", contributor: contributor,
    selector: selector, executablePath: "bin/demo", version: version)

proc scoopRecord(app: string; version = "1.0"; contributor = ""):
    InterfaceScoopProvisioning =
  InterfaceScoopProvisioning(packageName: "demo", contributor: contributor,
    bucket: "main", app: app, version: version,
    executablePath: app & ".exe")

proc request(target: RealizationTarget; policy: SelectionPolicy;
             version = ""; contributor = none(string);
             availability = PackageAvailability();
             inventory = HostInventory()): SelectionRequest =
  SelectionRequest(packageName: "demo", target: target, policy: policy,
    version: version, contributor: contributor, availability: availability,
    probeNames: @["demo"], definitionKnown: true, inventory: inventory)

let linux = realizationTargetFor(pcX86_64, poLinux, mlX86_64_v1)
let macArm = realizationTargetFor(pcAArch64, poMacos)
let windows = realizationTargetFor(pcX86_64, poWindows, mlX86_64_v1)

proc pathInventory(found: string): HostInventory =
  result.probePath = proc(names: seq[string]): string = found

suite "realization_selection: lock-identity pin":
  # Provisioning-Contributions.md §"The home-profile lock": a recorded
  # selection pins its lock identity, so exactly that realization is
  # eligible.

  test "a pinned identity selects the locked record over a newer default":
    # Mutation: ignoring ``request.lockIdentity`` selects "new" (declaration
    # order), which is what an unpinned request does.
    let use = InterfaceToolUse(packageSelector: "demo", tarballProvisioning: @[
      tarball("new", os = "linux", version = "2.0", sha256 = repeat('b', 64)),
      tarball("old", os = "linux", version = "1.0", sha256 = repeat('c', 64))])
    check selectRealization(use, request(linux, @[rkTarball])).tarball.url ==
      "new"
    var req = request(linux, @[rkTarball], contributor = some(""))
    req.lockIdentity = "sha256:" & repeat('c', 64)
    let sel = selectRealization(use, req)
    check sel.tarball.url == "old"
    check sel.version == "1.0"
    check sel.lockIdentity == req.lockIdentity

  test "a pinned contributor identity matches the contributor form":
    let use = InterfaceToolUse(packageSelector: "demo", tarballProvisioning: @[
      tarball("canonical", os = "linux"),
      tarball("contrib", os = "linux", contributor = "github:x/y")])
    var req = request(linux, @[rkTarball])
    req.lockIdentity = "contributor:github:x/y\nsha256:" & repeat('a', 64)
    # Same digest, two contributors: the identity alone disambiguates.
    check selectRealization(use, req).tarball.url == "contrib"

  test "a withdrawn identity is a miss naming it and what is offered, " &
      "never a re-selection":
    let use = InterfaceToolUse(packageSelector: "demo",
      tarballProvisioning: @[
        tarball("new", os = "linux", version = "2.0", sha256 = repeat('b', 64))],
      nixProvisioning: @[nixRecord("nixpkgs#demo")])
    var req = request(linux, @[rkTarball, rkNix, rkPath],
      contributor = some(""), inventory = pathInventory("/usr/bin/demo"))
    req.lockIdentity = "sha256:" & repeat('c', 64)
    req.target.isHost = true
    try:
      discard selectRealization(use, req)
      check false
    except EMissingRealization as err:
      check err.steps.len == 3
      check err.steps[0].reason.contains("sha256:" & repeat('c', 64))
      check err.steps[0].reason.contains("no longer offered")
      check err.steps[0].reason.contains("sha256:" & repeat('b', 64))
      # Neither another nix record nor PATH substitutes for the locked one.
      check not err.steps[1].selected
      check not err.steps[2].selected

  test "nix and scoop records are pinned by their lock identity too":
    let nixUse = InterfaceToolUse(packageSelector: "demo", nixProvisioning: @[
      nixRecord("nixpkgs#demo-next"), nixRecord("nixpkgs#demo")])
    var nixReq = request(linux, @[rkNix])
    nixReq.lockIdentity = "nixpkgs#demo"
    check selectRealization(nixUse, nixReq).nix.selector == "nixpkgs#demo"
    let scoopUse = InterfaceToolUse(packageSelector: "demo",
      scoopProvisioning: @[scoopRecord("demo-next", "2.0"),
        scoopRecord("demo", "1.0")])
    var scoopReq = request(windows, @[rkScoop])
    scoopReq.lockIdentity = "scoop:main/demo"
    let scoopSel = selectRealization(scoopUse, scoopReq)
    check scoopSel.scoop.app == "demo"
    check scoopSel.version == "1.0"

suite "realization_selection: tarball":

  test "the most specific (cpu, os) coordinate wins over a catch-all":
    # Mutation: dropping the arm tier (taking the first applicable record)
    # selects the catch-all declared first.
    let use = InterfaceToolUse(packageSelector: "demo", tarballProvisioning: @[
      tarball("any"), tarball("exact", cpu = "aarch64", os = "macos")])
    let choice = selectTarballRecord(use.tarballProvisioning, macArm)
    check choice.status == kcSelected
    check use.tarballProvisioning[choice.index].url == "exact"

  test "equal coordinates fall to declaration order":
    let use = InterfaceToolUse(packageSelector: "demo", tarballProvisioning: @[
      tarball("first", os = "linux", version = "2.0"),
      tarball("second", os = "linux", version = "1.0")])
    let sel = selectRealization(use, request(linux, @[rkTarball]))
    check sel.tarball.url == "first"
    check sel.version == "2.0"

  test "a version pin selects that version and names what is offered " &
      "when it is absent":
    let use = InterfaceToolUse(packageSelector: "demo", tarballProvisioning: @[
      tarball("new", os = "linux", version = "2.0"),
      tarball("old", os = "linux", version = "1.0")])
    check selectRealization(use,
      request(linux, @[rkTarball], version = "1.0")).tarball.url == "old"
    let choice = selectTarballRecord(use.tarballProvisioning, linux, "3.0")
    check choice.status == kcVersionNotOffered
    check "2.0" in choice.detail and "1.0" in choice.detail

  test "no record for the target names the coverage and the target":
    let use = InterfaceToolUse(packageSelector: "demo", tarballProvisioning: @[
      tarball("win", cpu = "x86_64", os = "windows")])
    let choice = selectTarballRecord(use.tarballProvisioning, macArm)
    check choice.status == kcNoneForTarget
    check "aarch64-macos" in choice.detail
    check "x86_64-windows" in choice.detail

  test "two eligible contributors are ambiguous; a pin selects":
    # Mutation: picking the first eligible record regardless of contributor
    # (import order as a selection rule) makes the first check fail.
    let use = InterfaceToolUse(packageSelector: "demo", tarballProvisioning: @[
      tarball("canonical", os = "linux"),
      tarball("contrib", os = "linux", contributor = "github:x/y")])
    expect EAmbiguousRealization:
      discard selectRealization(use, request(linux, @[rkTarball, rkNix]))
    let pinned = selectRealization(use,
      request(linux, @[rkTarball], contributor = some("github:x/y")))
    check pinned.tarball.url == "contrib"
    check pinned.contributor == "github:x/y"
    check pinned.lockIdentity == "contributor:github:x/y\nsha256:" &
      repeat('a', 64)
    let canonical = selectRealization(use,
      request(linux, @[rkTarball], contributor = some("")))
    check canonical.tarball.url == "canonical"
    check canonical.lockIdentity == "sha256:" & repeat('a', 64)

  test "ambiguity does not fall through to the next kind":
    let use = InterfaceToolUse(packageSelector: "demo",
      tarballProvisioning: @[tarball("a", os = "linux"),
        tarball("b", os = "linux", contributor = "c")],
      nixProvisioning: @[nixRecord("nixpkgs#demo")])
    try:
      discard selectRealization(use, request(linux, @[rkTarball, rkNix]))
      check false
    except EAmbiguousRealization as err:
      check err.kind == rkTarball
      check err.steps.len == 1  # nix was never consulted

  test "a floor the target cannot meet is a capability shortfall":
    let use = InterfaceToolUse(packageSelector: "demo", tarballProvisioning: @[
      tarball("v3", cpu = "x86_64", os = "linux", cpuLevel = "x86-64-v3")])
    let v2 = realizationTargetFor(pcX86_64, poLinux, mlX86_64_v2)
    let choice = selectTarballRecord(use.tarballProvisioning, v2)
    check choice.status == kcCapabilityShortfall
    check "x86-64-v3" in choice.detail
    let v3 = realizationTargetFor(pcX86_64, poLinux, mlX86_64_v3)
    check selectTarballRecord(use.tarballProvisioning, v3).status ==
      kcSelected

  test "the highest satisfied floor wins among one coordinate":
    let use = InterfaceToolUse(packageSelector: "demo", tarballProvisioning: @[
      tarball("v1", cpu = "x86_64", os = "linux"),
      tarball("v3", cpu = "x86_64", os = "linux", cpuLevel = "x86-64-v3"),
      tarball("v4", cpu = "x86_64", os = "linux", cpuLevel = "x86-64-v4")])
    let v3 = realizationTargetFor(pcX86_64, poLinux, mlX86_64_v3)
    let choice = selectTarballRecord(use.tarballProvisioning, v3)
    check use.tarballProvisioning[choice.index].url == "v3"

  test "an unreadable floor is refused, never read as floorless or skipped":
    # Mutation: `continue` on an unparseable record (skip it) turns this into
    # a quiet "no record for the target" and lets nix select.
    let use = InterfaceToolUse(packageSelector: "demo",
      tarballProvisioning: @[tarball("typo", os = "linux",
        cpuLevel = "x86-64-v9")],
      nixProvisioning: @[nixRecord("nixpkgs#demo")])
    let choice = selectTarballRecord(use.tarballProvisioning, linux)
    check choice.status == kcInvalidRecord
    check "x86-64-v9" in choice.detail
    expect EInvalidRealization:
      discard selectRealization(use, request(linux, @[rkTarball, rkNix]))

suite "realization_selection: nix, scoop, path":

  test "nix serves linux and macos targets, never windows":
    let use = InterfaceToolUse(packageSelector: "demo",
      nixProvisioning: @[nixRecord("nixpkgs#demo")])
    check selectRealization(use, request(macArm, @[rkNix])).kind == rkNix
    expect EMissingRealization:
      discard selectRealization(use, request(windows, @[rkNix]))

  test "a version pin makes nix ineligible (a nixPackage names no version)":
    let use = InterfaceToolUse(packageSelector: "demo",
      nixProvisioning: @[nixRecord("nixpkgs#demo")])
    let choice = selectNixRecord(use.nixProvisioning, linux, "1.0")
    check choice.status == kcVersionNotOffered

  test "an unversioned nix record stays eligible under a range (checked " &
      "after realization)":
    # Falsified by filtering unversioned records out under a range, which is
    # the tarball rule: a nixpkgs attribute's release is known only once it
    # is built, and ``enforceUsesVersionRange`` holds it to the range then.
    let records = @[nixRecord("nixpkgs#demo")]
    check selectNixRecord(records, linux, versionRange = ">=99").status ==
      kcSelected

  test "a range selects among versioned nix records, first eligible in " &
      "declaration order":
    # Falsified by ignoring ``versionRange`` (the 1.0 record would win every
    # range) or by preferring the highest version (">=1" would take 2.0).
    let records = @[nixRecord("expr-1", version = "1.0.0"),
                    nixRecord("expr-2", version = "2.0.0")]
    check selectNixRecord(records, linux).index == 0
    check selectNixRecord(records, linux, versionRange = ">=1").index == 0
    check selectNixRecord(records, linux, versionRange = ">=1.5").index == 1
    let miss = selectNixRecord(records, linux, versionRange = ">=3")
    check miss.status == kcVersionNotOffered
    check "1.0.0, 2.0.0" in miss.detail
    check "'>=3'" in miss.detail

  test "a versioned nix record satisfies an exact pin, and selection " &
      "reports its version":
    let records = @[nixRecord("expr-1", version = "1.0.0"),
                    nixRecord("expr-2", version = "2.0.0")]
    check selectNixRecord(records, linux, "2.0.0").index == 1
    check selectNixRecord(records, linux, "3.0.0").status ==
      kcVersionNotOffered
    let use = InterfaceToolUse(packageSelector: "demo",
      nixProvisioning: records)
    let sel = selectRealization(use, request(linux, @[rkNix],
      version = "2.0.0"))
    check sel.kind == rkNix
    check sel.nix.selector == "expr-2"
    check sel.version == "2.0.0"

  test "scoop serves windows only and honours an exact version":
    let use = InterfaceToolUse(packageSelector: "demo",
      scoopProvisioning: @[scoopRecord("demo", "1.0")])
    check selectRealization(use, request(windows, @[rkScoop])).scoop.app ==
      "demo"
    expect EMissingRealization:
      discard selectRealization(use, request(linux, @[rkScoop]))
    check selectScoopRecord(use.scoopProvisioning, windows, "2.0").status ==
      kcVersionNotOffered

  test "path is consulted only for the host, and is ambient":
    let use = InterfaceToolUse(packageSelector: "demo")
    var hostTarget = linux
    hostTarget.isHost = true
    let sel = selectRealization(use,
      request(hostTarget, @[rkPath], inventory = pathInventory("/usr/bin/demo")))
    check sel.kind == rkPath
    check sel.ambient
    check sel.pathExecutable == "/usr/bin/demo"
    check sel.lockIdentity == "path:/usr/bin/demo"
    # The same inventory is never asked about a target that is not the host.
    expect EMissingRealization:
      discard selectRealization(use,
        request(linux, @[rkPath], inventory = pathInventory("/usr/bin/demo")))

  test "a host's Scoop inventory realizes an undeclared app, ambiently":
    let use = InterfaceToolUse(packageSelector: "demo")
    var hostWin = windows
    hostWin.isHost = true
    var inventory: HostInventory
    inventory.probeScoop = proc(app: string): ScoopInventoryHit =
      ScoopInventoryHit(found: true, installed: true, bucket: "extras",
        app: app, version: "3.1", executableName: app & ".exe")
    let sel = selectRealization(use,
      request(hostWin, @[rkScoop], inventory = inventory))
    check sel.kind == rkScoop
    check sel.ambient
    check sel.scoopInventory.bucket == "extras"
    check sel.lockIdentity == "scoop:extras/demo"

suite "realization_selection: policy, availability, diagnostics":

  test "policy order decides; the first kind that selects wins":
    let use = InterfaceToolUse(packageSelector: "demo",
      tarballProvisioning: @[tarball("t", os = "macos")],
      nixProvisioning: @[nixRecord("nixpkgs#demo")])
    check selectRealization(use, request(macArm, @[rkTarball, rkNix])).kind ==
      rkTarball
    check selectRealization(use, request(macArm, @[rkNix, rkTarball])).kind ==
      rkNix

  test "a declared platform constraint refuses before any kind, PATH included":
    # Mutation: moving the availability gate after the policy loop lets the
    # planted PATH executable resolve the package.
    let use = InterfaceToolUse(packageSelector: "demo")
    var hostTarget = linux
    hostTarget.isHost = true
    let windowsOnly = PackageAvailability(declared: true,
      platforms: @[PackagePlatform(cpu: pcAny, os: poWindows)],
      message: "a Windows tool")
    try:
      discard selectRealization(use, request(hostTarget, @[rkPath],
        availability = windowsOnly, inventory = pathInventory("/bin/demo")))
      check false
    except EPlatformUnavailable as err:
      check "windows only" in err.msg
      check "a Windows tool" in err.msg
      check err.steps.len == 0
    # Control: without the declaration the planted executable resolves.
    check selectRealization(use, request(hostTarget, @[rkPath],
      inventory = pathInventory("/bin/demo"))).kind == rkPath

  test "a capability refusal does not fall through to PATH (PMC-4)":
    # Mutation: deleting the capabilityRefusal guard on the path step
    # resolves the same-named PATH executable.
    let use = InterfaceToolUse(packageSelector: "demo", tarballProvisioning: @[
      tarball("v3", cpu = "x86_64", os = "linux", cpuLevel = "x86-64-v3")])
    var v2host = realizationTargetFor(pcX86_64, poLinux, mlX86_64_v2)
    v2host.isHost = true
    try:
      discard selectRealization(use, request(v2host, @[rkTarball, rkPath],
        inventory = pathInventory("/bin/demo")))
      check false
    except EMissingRealization as err:
      check err.steps.len == 2
      check err.steps[0].capabilityShortfall
      check err.steps[1].capabilityShortfall
      check "refused" in err.steps[1].reason

  test "a defined package with nothing for the target is a missing " &
      "realization naming the target":
    let use = InterfaceToolUse(packageSelector: "demo",
      tarballProvisioning: @[tarball("w", cpu = "x86_64", os = "windows")])
    try:
      discard selectRealization(use, request(macArm, DefaultSelectionPolicy))
      check false
    except EMissingRealization as err:
      check err.definitionKnown
      check "no realization of package 'demo' for aarch64-macos" in err.msg
      check "unknown package" notin err.msg

  test "an undefined name with no inventory hit is an unknown package, " &
      "and the target is still named":
    let use = InterfaceToolUse(packageSelector: "ghost")
    var req = request(macArm, DefaultSelectionPolicy)
    req.packageName = "ghost"
    req.definitionKnown = false
    try:
      discard selectRealization(use, req)
      check false
    except EMissingRealization as err:
      check not err.definitionKnown
      check "unknown package 'ghost'" in err.msg
      check "aarch64-macos" in err.msg

  test "the default policy is the same on every platform":
    check DefaultSelectionPolicy == @[rkTarball, rkNix, rkScoop, rkPath]

  test "builtin is accepted as the former spelling of tarball":
    check parseRealizationKind("builtin") == (true, rkTarball)
    check parseRealizationKind("tarball") == (true, rkTarball)
    check not parseRealizationKind("homebrew").ok

suite "realization_selection: realizer routing":

  test "installer-class work belongs to the home archive realizer":
    var rec = tarball("x", os = "windows")
    check archiveInstallerFeatures(rec).len == 0
    rec.detail.installMethod = "installer-msi"
    check archiveInstallerFeatures(rec) == @["installMethod installer-msi"]
    var sfx = tarball("y", os = "windows")
    sfx.archiveType = "7z-sfx"
    check "archiveType 7z-sfx" in archiveInstallerFeatures(sfx)
    var sha512Only = tarball("z")
    sha512Only.sha256 = ""
    sha512Only.detail.sha512 = repeat('b', 128)
    check "a digest other than sha256" in archiveInstallerFeatures(sha512Only)
    check tarballRealizationLockIdentity(sha512Only) ==
      "sha512:" & repeat('b', 128)

  test "strip, alias, prune, launcher and closure belong to the uses: edge":
    var rec = tarball("x")
    check extractRealizerFeatures(rec).len == 0
    rec.stripComponents = 1
    rec.executableAlias = "demo2"
    check extractRealizerFeatures(rec) == @["stripComponents",
      "executableAlias"]

suite "realization_selection: lock identities":
  # The identity a lock records is compared byte for byte against a pin, so
  # two spellings of one digest, or of one nixpkgs revision, must produce one
  # identity.

  test "an archive digest pins in verification precedence, lower-cased " &
      "and prefixed once":
    # Mutations: dropping the lower-casing or the prefix strip in
    # ``normalizedHexDigest`` gives a second identity for the same archive;
    # dropping the sha1 arm leaves a sha1-only record with no identity.
    let spelled = tarball("x", sha256 = "SHA256:" & repeat('A', 64))
    check tarballRealizationLockIdentity(spelled) == "sha256:" & repeat('a', 64)
    var sha1Only = tarball("y")
    sha1Only.sha256 = ""
    sha1Only.detail.sha1 = "sha1:" & repeat('D', 40)
    check tarballRealizationLockIdentity(sha1Only) == "sha1:" & repeat('d', 40)
    var both = tarball("z")
    both.detail.sha512 = repeat('b', 128)
    check tarballRealizationLockIdentity(both) == "sha256:" & repeat('a', 64)
    check tarballRealizationLockIdentity(tarball("w",
      lockIdentity = "fixture:w@1")) == "fixture:w@1"
    var undigested = tarball("u")
    undigested.sha256 = ""
    check tarballRealizationLockIdentity(undigested) == ""

  test "a nixpkgs attribute's identity names the locked revision and its " &
      "narHash exactly once":
    # Mutations: never substituting ``nixpkgsRef`` (in the selector or the
    # identity), appending a narHash the ref already carries, or starting a
    # second query parameter with ``?``.
    let locked = InterfaceNixProvisioning(selector: "nixpkgs#hello",
      nixpkgsRef: "github:NixOS/nixpkgs/0123abc",
      nixpkgsNarHash: "sha256-NAR")
    check effectiveNixSelector(locked) ==
      "github:NixOS/nixpkgs/0123abc?narHash=sha256-NAR#hello"
    check nixRealizationLockIdentity(locked) ==
      "github:NixOS/nixpkgs/0123abc?narHash=sha256-NAR#hello"
    check lockedNixpkgsRef("path:/src?rev=1", "sha256-N") ==
      "path:/src?rev=1&narHash=sha256-N"
    check lockedNixpkgsRef("github:a/b?narHash=sha256-OLD", "sha256-NEW") ==
      "github:a/b?narHash=sha256-OLD"
    check lockedNixpkgsRef("github:a/b", "") == "github:a/b"
    # A selector that is not a nixpkgs attribute is its own identity.
    let flake = InterfaceNixProvisioning(selector: "github:x/y#z",
      nixpkgsRef: "github:NixOS/nixpkgs/0123abc")
    check effectiveNixSelector(flake) == "github:x/y#z"
    check nixRealizationLockIdentity(nixRecord("nixpkgs#hello")) ==
      "nixpkgs#hello"

  test "a withdrawn contributor identity is named on one line, with only " &
      "what that contributor offers":
    # Mutations: keeping the newline of the contributor form in the
    # diagnostic, or listing another contributor's identity as "offered".
    let use = InterfaceToolUse(packageSelector: "demo", tarballProvisioning: @[
      tarball("canonical", os = "linux", sha256 = repeat('b', 64)),
      tarball("contrib", os = "linux", contributor = "github:x/y",
        sha256 = repeat('c', 64))])
    var req = request(linux, @[rkTarball], contributor = some("github:x/y"))
    req.lockIdentity = "contributor:github:x/y\nsha256:" & repeat('d', 64)
    try:
      discard selectRealization(use, req)
      check false
    except EMissingRealization as err:
      let reason = err.steps[0].reason
      check "\n" notin reason
      check ("contributor:github:x/y sha256:" & repeat('d', 64)) in reason
      check ("(offered: contributor:github:x/y sha256:" & repeat('c', 64) &
        ")") in reason
      check repeat('b', 64) notin reason

  test "the canonical provider is named, never left blank, in a refusal":
    # Mutation: ``contributorLabel`` returning "" for the canonical provider.
    let records = @[tarball("canonical", os = "linux"),
      tarball("contrib", os = "linux", contributor = "github:x/y")]
    let ambiguous = selectTarballRecord(records, linux)
    check ambiguous.status == kcAmbiguous
    check ambiguous.detail ==
      "eligible tarball contributors: canonical-package, github:x/y"
    let onlyContrib = @[records[1]]
    let miss = selectTarballRecord(onlyContrib, linux, contributor = some(""))
    check miss.status == kcContributorNotOffered
    check "contributor canonical-package offers no tarball" in miss.detail

suite "realization_selection: records, kinds and triples":

  test "every unreadable platform token of a record is refused by name":
    # Mutations: accepting an unknown cpu or an unknown cpu feature (the
    # floor is pinned above) turns a typo into "no record for the target".
    let cpuTypo = selectTarballRecord(@[tarball("c", cpu = "sparc99",
      os = "linux")], linux)
    check cpuTypo.status == kcInvalidRecord
    check "unknown cpu 'sparc99'" in cpuTypo.detail
    let featureTypo = selectTarballRecord(@[tarball("f", cpu = "x86_64",
      os = "linux", cpuFeatures = "avx2,avx9000")], linux)
    check featureTypo.status == kcInvalidRecord
    check "unknown cpu feature 'avx9000'" in featureTypo.detail

  test "a capability shortfall names the version it refused":
    # Mutation: dropping the refused versions from the detail.
    var rec = tarball("v3", cpu = "x86_64", os = "linux",
      cpuLevel = "x86-64-v3", version = "1.2.0")
    let v2 = realizationTargetFor(pcX86_64, poLinux, mlX86_64_v2)
    let choice = selectTarballRecord(@[rec], v2)
    check choice.status == kcCapabilityShortfall
    check "(version 1.2.0)" in choice.detail

  test "an unversioned nix record refuses a pin and says why; a " &
      "contributor miss is not a version miss":
    # Mutations: dropping the hint, or reporting a contributor pin no record
    # matches as a version that is not offered.
    let pinned = selectNixRecord(@[nixRecord("nixpkgs#demo")], linux, "1.0")
    check pinned.status == kcVersionNotOffered
    check "a record that names no version cannot satisfy a pin" in
      pinned.detail
    let missing = selectNixRecord(@[nixRecord("nixpkgs#demo")], linux,
      contributor = some("github:nobody/here"))
    check missing.status == kcContributorNotOffered
    check "github:nobody/here offers no nix realization" in missing.detail

  test "policy tokens read case- and space-insensitively, each to its kind":
    # Mutations: no normalisation of the token, or a token read as the wrong
    # kind.
    check parseRealizationKind("  NIX ") == (true, rkNix)
    check parseRealizationKind("Scoop") == (true, rkScoop)
    check parseRealizationKind("path") == (true, rkPath)
    check parseRealizationKind("nix") == (true, rkNix)

  test "a trace names each kind with its reason, in policy order":
    # Mutation: rendering the reasons without their kinds.
    check renderTrace([KindOutcome(kind: rkNix, reason: "r1"),
      KindOutcome(kind: rkPath, reason: "r2")]) == "nix: r1; path: r2"

  test "a recipe's uses: carries the declared platforms to the same gate":
    # Mutation: ``availabilityOf`` ignoring the artifact's declaration, which
    # lets a recipe use a package on a platform its author excluded.
    var use = InterfaceToolUse(packageSelector: "demo",
      platformsDeclared: true, platformsMessage: "a Windows tool",
      declaredPlatforms: @[InterfaceDeclaredPlatform(cpu: "any",
        os: "windows")])
    let availability = availabilityOf(use)
    check availability.declared
    check availability.platforms.len == 1
    expect EPlatformUnavailable:
      refuseUnavailablePlatform(use, linux)
    refuseUnavailablePlatform(use, windows)
    use.platformsDeclared = false
    check not availabilityOf(use).declared
    refuseUnavailablePlatform(use, linux)

  test "a target triple names its platform; an unknown OS fails open":
    # Mutations: not reading ``mingw`` as Windows, reading the ``apple``
    # vendor as macOS, or reading an unrecognised OS as a platform.
    let mingw = platformOfTriple("x86_64-pc-mingw32")
    check mingw.isSome and mingw.get.os == poWindows
    let msvc = platformOfTriple("x86_64-pc-windows-msvc")
    check msvc.isSome and msvc.get.os == poWindows
    let mac = platformOfTriple("arm64-apple-darwin")
    check mac.isSome and mac.get.os == poMacos and
      mac.get.platform.family == pcAArch64
    let gnu = platformOfTriple("aarch64-unknown-linux-gnu")
    check gnu.isSome and gnu.get.os == poLinux
    check platformOfTriple("aarch64-apple-ios").isNone
    check platformOfTriple("x86_64-unknown-freebsd").isNone
    check platformOfTriple("riscv64-unknown-linux-gnu").isNone
    check platformOfTriple("linux").isNone

suite "realization_selection: the host inventory under a pin":
  # Provisioning-Contributions.md §"Host inventory": an ambient selection is
  # never pinned, so any pin a request carries keeps PATH and Scoop
  # discovery out.

  test "a pinned contributor, lock identity or version is never served " &
      "from PATH":
    # Mutations: dropping any one of the three refusals on the path step.
    let use = InterfaceToolUse(packageSelector: "demo")
    var hostTarget = linux
    hostTarget.isHost = true
    let contributorPinned = request(hostTarget, @[rkPath],
      contributor = some(""), inventory = pathInventory("/usr/bin/demo"))
    var lockPinned = request(hostTarget, @[rkPath],
      inventory = pathInventory("/usr/bin/demo"))
    lockPinned.lockIdentity = "sha256:" & repeat('a', 64)
    let versionPinned = request(hostTarget, @[rkPath], version = "1.0",
      inventory = pathInventory("/usr/bin/demo"))
    for (req, said) in [(contributorPinned, "a contributor is pinned"),
                        (lockPinned, "a lock identity is pinned"),
                        (versionPinned, "names no version")]:
      try:
        discard selectRealization(use, req)
        check false
      except EMissingRealization as err:
        check err.steps.len == 1
        check said in err.steps[0].reason

  test "PATH is probed for the request's executable names, not the " &
      "package name":
    # Mutation: probing the package name when probe names are given.
    let use = InterfaceToolUse(packageSelector: "demo")
    var hostTarget = linux
    hostTarget.isHost = true
    var inventory: HostInventory
    inventory.probePath = proc(names: seq[string]): string =
      if names == @["demo-cli"]: "/usr/bin/demo-cli" else: ""
    var req = request(hostTarget, @[rkPath], inventory = inventory)
    req.probeNames = @["demo-cli"]
    check selectRealization(use, req).pathExecutable == "/usr/bin/demo-cli"

  test "the Scoop inventory honours a version pin and is not consulted " &
      "under a contributor pin":
    # Mutations: accepting an inventory hit at another version, or asking
    # the inventory while a contributor is pinned.
    let use = InterfaceToolUse(packageSelector: "demo")
    var hostWin = windows
    hostWin.isHost = true
    var asked = 0
    var inventory: HostInventory
    inventory.probeScoop = proc(app: string): ScoopInventoryHit =
      inc asked
      ScoopInventoryHit(found: true, installed: true, bucket: "extras",
        app: app, version: "3.1", executableName: app & ".exe")
    try:
      discard selectRealization(use,
        request(hostWin, @[rkScoop], version = "2.0", inventory = inventory))
      check false
    except EMissingRealization as err:
      check "at version '2.0'" in err.steps[0].reason
    check asked == 1
    expect EMissingRealization:
      discard selectRealization(use, request(hostWin, @[rkScoop],
        contributor = some(""), inventory = inventory))
    check asked == 1

  test "a package with declared records is a known package, and a " &
      "missing pinned version is named":
    # Mutations: reading "known" from the request flag alone, or leaving the
    # pin out of the message.
    let use = InterfaceToolUse(packageSelector: "demo",
      nixProvisioning: @[nixRecord("nixpkgs#demo", version = "1.0")])
    var req = request(linux, @[rkNix], version = "9.9")
    req.definitionKnown = false
    try:
      discard selectRealization(use, req)
      check false
    except EMissingRealization as err:
      check err.definitionKnown
      check "no realization of package 'demo'" in err.msg
      check "at version '9.9'" in err.msg

suite "realization_selection: realizer routing reads each request":

  test "each operation a record asks for is named, and nothing it does " &
      "not ask for":
    # Mutations: counting ``installMethod "extract"`` (the default) as
    # installer work, a case-sensitive installer archive type, dropping
    # ``nested7z`` or ``prune``, or reporting "a digest other than sha256"
    # for a record that also carries sha256.
    var plain = tarball("x")
    plain.detail.installMethod = "extract"
    plain.detail.sha512 = repeat('b', 128)
    check archiveInstallerFeatures(plain).len == 0
    var dmg = tarball("d")
    dmg.archiveType = "DMG"
    check archiveInstallerFeatures(dmg) == @["archiveType DMG"]
    var nested = tarball("n")
    nested.detail.nested7z = true
    check archiveInstallerFeatures(nested) == @["nested7z"]
    var pruned = tarball("p")
    pruned.prunePaths = @["share/doc"]
    check extractRealizerFeatures(pruned) == @["prune"]
