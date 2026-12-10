## The catalog's ``ghc`` Nix arm realizes a GHC that Haskell recipes'
## declared compiler floor admits.
##
## A Haskell source recipe states the compiler it needs as a ``uses:`` range
## (``ghc >=9.12``), and the catalog advertises GHC 9.12.1 through its archive
## arms. On Linux the Nix arm is the default channel. It named the bare
## ``nixpkgs#ghc`` attribute, which is nixpkgs' default GHC: 9.10.3 at the
## canonical snapshot. Every recipe with a 9.12 floor therefore realized a
## compiler below that floor, and provisioning, which holds a realized tool to
## its declared range by the version the tool reports
## (``enforceUsesVersionRange``), refuses it. The arm now selects the 9.12
## series by name (``haskell.compiler.ghc912``) from the same snapshot.
##
## WHAT IS EXERCISED, AND WHAT IS MEASURED. Nothing is mocked: the real
## registered package definition, the real pin constants, and the production
## admission check. Nix is not run here, because evaluating the snapshot needs
## it fetched. What each attribute realizes at that snapshot was measured on
## 2026-12-10, and the cases below look it up by the arm's own selector and
## pin:
##
##   nix-instantiate --eval --strict -E 'let p = import <nixpkgs@addf7cf5> {};
##     in [ p.ghc.version p.haskell.compiler.ghc912.version ]'
##   => [ "9.10.3" "9.12.2" ]
##
## over a checkout whose NAR hash is ``CanonicalNixpkgsNarHash``; both store
## paths below were substituted from cache.nixos.org and their ``bin/ghc
## --version`` recorded. A pin bump that leaves this table behind fails the
## first case rather than passing on a stale measurement.
import std/[strutils, unittest]

import repro_interface_artifacts
import repro_dsl_stdlib/nixpkgs_pin
import repro_dsl_stdlib/packages/ghc
import repro_home_apply/package_catalog
import repro_tool_profiles

type MeasuredRealization = object
  nixpkgsRev, selector, storePath, versionOutput: string

const MeasuredRealizations = [
  MeasuredRealization(
    nixpkgsRev: "addf7cf5f383a3101ecfba091b98d0a1263dc9b8",
    selector: "nixpkgs#ghc",
    storePath: "/nix/store/6xdv0kj7ycq56l9sqip2hmxp237j78h4-ghc-9.10.3",
    versionOutput: "The Glorious Glasgow Haskell Compilation System, version 9.10.3\n"),
  MeasuredRealization(
    nixpkgsRev: "addf7cf5f383a3101ecfba091b98d0a1263dc9b8",
    selector: "nixpkgs#haskell.compiler.ghc912",
    storePath: "/nix/store/h9k9g4l9sq4y59jh5hnizhww0ing5a0a-ghc-9.12.2",
    versionOutput: "The Glorious Glasgow Haskell Compilation System, version 9.12.2\n")]

const RecipeCompilerFloor = "ghc >=9.12"
  ## The floor Haskell source recipes declare for the compiler.

proc measured(arm: InterfaceNixProvisioning): MeasuredRealization =
  for m in MeasuredRealizations:
    if m.nixpkgsRev == arm.nixpkgsRev and m.selector == arm.selector:
      return m

proc realizedProfile(arm: InterfaceNixProvisioning;
                     m: MeasuredRealization): PathOnlyToolProfile =
  ## The profile ``resolveNixTool`` records for this arm: the realized store
  ## path and the answer of the version probe.
  result = PathOnlyToolProfile(installMethod: "nix", nixSelector: arm.selector,
    selectedStorePath: m.storePath,
    resolvedExecutablePath: m.storePath & "/" & arm.executablePath)
  result.probes.add(ToolProbeResult(
    spec: ToolProbeSpec(kind: tpkVersion, name: "version",
      args: @["--version"]),
    exitCode: 0, output: m.versionOutput))

proc floorUse(): InterfaceToolUse =
  InterfaceToolUse(packageSelector: "ghc", executableName: "ghc",
    rawConstraint: RecipeCompilerFloor)

proc majorMinor(version: string): string =
  let parts = version.split('.')
  if parts.len < 2: return ""
  parts[0] & "." & parts[1]

proc ghcUse(): InterfaceToolUse =
  ## ``uses: "ghc"`` exactly as interface extraction projects it.
  profileToolUse("ghc").useDef

suite "catalog ghc Nix arm":
  test "it is pinned to the canonical snapshot its release was measured at":
    let arms = ghcUse().nixProvisioning
    check arms.len == 1
    if arms.len != 1: return
    check arms[0].executablePath == "bin/ghc"
    check arms[0].nixpkgsRev == CanonicalNixpkgsRev
    check arms[0].nixpkgsNarHash == CanonicalNixpkgsNarHash
    checkpoint arms[0].selector
    check measured(arms[0]).storePath.len > 0

  test "the GHC it realizes is admitted by the recipes' compiler floor":
    let arms = ghcUse().nixProvisioning
    if arms.len != 1: return
    let m = measured(arms[0])
    if m.storePath.len == 0: return
    let profile = realizedProfile(arms[0], m)
    checkpoint arms[0].selector & " realizes " & realizedVersionOf(profile)
    try:
      enforceUsesVersionRange(profile, floorUse())
    except UsesVersionOutOfRange as err:
      checkpoint err.msg
      check false

  test "it realizes the release series the archive arms advertise":
    let use = ghcUse()
    let arms = use.nixProvisioning
    if arms.len != 1: return
    let m = measured(arms[0])
    if m.storePath.len == 0: return
    let realized = realizedVersionOf(realizedProfile(arms[0], m))
    check use.tarballProvisioning.len > 0
    for arm in use.tarballProvisioning:
      checkpoint arm.url
      check majorMinor(arm.detail.version) == majorMinor(realized)

  test "nixpkgs' default ghc at the snapshot is refused against the floor":
    # Why the bare attribute cannot serve: the admission check is what
    # refuses it, by name and version.
    let bare = InterfaceNixProvisioning(selector: "nixpkgs#ghc",
      executablePath: "bin/ghc", nixpkgsRev: CanonicalNixpkgsRev)
    let m = measured(bare)
    check m.storePath.len > 0
    try:
      enforceUsesVersionRange(realizedProfile(bare, m), floorUse())
      check false
    except UsesVersionOutOfRange as err:
      check RecipeCompilerFloor in err.msg
      check "9.10.3" in err.msg
      check "nixpkgs#ghc" in err.msg
