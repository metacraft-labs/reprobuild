## The catalog's ``piper`` realizes on Linux x86_64, through Nix, and its
## Windows archive stays exactly as it was.
##
## Agent Harbor's local voice backends need the Piper engine on every host
## they run on, Linux as well as Windows. The package used to carry only
## upstream's Windows x86_64 zip, so selecting it for a Linux host found
## nothing and the voice requirement could not be met there.
##
## The Linux route is nixpkgs' ``piper-tts`` at the catalog's canonical pin,
## not upstream's generic Linux archive: that archive's executable and the
## shared libraries beside it name the FHS dynamic loader, so it does not
## start on NixOS. The Nix arm runs on any Linux host with a Nix store.
##
## No mocks: the real registered package definition, projected as a recipe's
## ``uses:`` and a home profile read it, and the real realization selector.
## Nothing is downloaded or built here; running the realized ``bin/piper`` is
## the Nix realization's job.

import std/[strutils, unittest]

import repro_interface_artifacts
import repro_dsl_stdlib/nixpkgs_pin
# Aliased: the ``package piper:`` block emits a const named ``piper``, which a
# plain import would shadow with the module name (see t_nim_c_cpu_flag.nim).
import repro_dsl_stdlib/packages/piper as piper_pkg
import repro_home_apply/package_catalog

const
  WindowsArchiveSha256 =
    "f3c58906402b24f3a96d92145f58acba6d86c9b5db896d207f78dc80811efcea"
  WindowsArchiveUrl = "https://github.com/rhasspy/piper/releases/download/" &
    "2023.11.14-2/piper_windows_amd64.zip"

proc select(target: RealizationTarget; policy: SelectionPolicy):
    RealizationSelection =
  let useDef = profileToolUse("piper").useDef
  selectRealization(useDef, SelectionRequest(packageName: "piper",
    target: target, policy: policy,
    availability: useDef.availabilityOf(), definitionKnown: true))

proc linuxX64(): RealizationTarget =
  realizationTargetFor(pcX86_64, poLinux, baselineMicroarchLevel(pcX86_64))

proc windowsX64(): RealizationTarget =
  realizationTargetFor(pcX86_64, poWindows, baselineMicroarchLevel(pcX86_64))

suite "catalog piper realizes on Linux x86_64":

  test "selecting piper for x86_64-linux finds a realization":
    # The whole default order a Linux recipe or profile could use: nothing
    # declared for this target is a missing realization, never PATH.
    var found = false
    var message = ""
    try:
      let selection = select(linuxX64(), @[rkNix, rkTarball, rkScoop])
      found = true
      check selection.kind == rkNix
    except EMissingRealization as e:
      message = e.msg
    checkpoint message
    check found

  test "the Linux realization is nixpkgs piper-tts at the canonical pin":
    let arms = profileToolUse("piper").useDef.nixProvisioning
    check arms.len == 1
    if arms.len != 1: return
    check arms[0].selector == "nixpkgs#piper-tts"
    check arms[0].executablePath == "bin/piper"
    # An unpinned nixpkgs would be the ambient-version defect the catalog
    # exists to prevent.
    check arms[0].nixpkgsRev == CanonicalNixpkgsRev
    check arms[0].nixpkgsNarHash == CanonicalNixpkgsNarHash
    let selected = select(linuxX64(), @[rkNix]).nix
    check selected.selector == "nixpkgs#piper-tts"
    check effectiveNixSelector(selected).contains(CanonicalNixpkgsRev)

  test "the Windows x86_64 archive is unchanged and still selected there":
    let records = profileToolUse("piper").useDef.tarballProvisioning
    check records.len == 1
    let selection = select(windowsX64(), @[rkTarball])
    check selection.kind == rkTarball
    let arm = selection.tarball
    check arm.url == WindowsArchiveUrl
    check arm.sha256 == WindowsArchiveSha256
    check arm.executablePath == "piper.exe"
    check arm.detail.version == "1.2.0"
    check selection.realizationLockIdentity ==
      "tarball:piper@2023.11.14-2:windows-x86_64:sha256:" &
      WindowsArchiveSha256

  test "no Linux realization comes from the Windows archive":
    # A Windows executable on a Linux host is not a realization; the
    # tarball kind alone must still find nothing for x86_64-linux.
    expect EMissingRealization:
      discard select(linuxX64(), @[rkTarball])
