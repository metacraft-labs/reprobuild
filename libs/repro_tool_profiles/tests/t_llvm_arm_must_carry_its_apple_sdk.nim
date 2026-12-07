## An LLVM arm is selected on macOS only when it carries its own Apple SDK.
##
## The rule: an LLVM toolchain archive (`packageId` `llvm@<version>`) that
## supplies no Apple SDK is not selected for a macOS target, because every C
## or C++ compile there includes the SDK's libc headers and the arm's
## realization is the toolchain and the SDK together, so an LLVM compile on
## macOS reads no Xcode or Command Line Tools SDK. An arm carries an SDK by an
## `SDKROOT=${prefix}/<sdk>` environment binding naming an SDK inside its own
## prefix. The rule is part of the one tarball selection
## (`realization_selection.selectTarballRecord`), so a recipe's `uses:` and a
## home profile agree, and it never touches another target or another
## archive.
##
## The selection is a pure function of records and a target, so the macOS
## cases run on every host with a macOS TARGET built in the test; no
## definition is compiled and nothing is downloaded. The last suite selects
## through the real catalog `clang` package.

import std/[strutils, unittest]

import repro_interface_artifacts
import repro_tool_profiles
import repro_tool_profiles/realization_selection
# Imported for its registration side effect: the catalog's `clang`.
{.push warning[UnusedImport]: off.}
import repro_dsl_stdlib/packages/clang
{.pop.}
import repro_project_dsl

proc llvm(url: string; os = "macos"; cpu = "aarch64"; env: seq[string] = @[];
          packageId = "llvm@21.1.8"): InterfaceTarballProvisioning =
  result = InterfaceTarballProvisioning(packageName: "clang", url: url,
    archiveType: "tar.xz", executablePath: "bin/clang", cpu: cpu, os: os,
    packageId: packageId, sha256: repeat('a', 64))
  result.detail.version = "21.1.8"
  result.detail.env = env

let macArm = realizationTargetFor(pcAArch64, poMacos)
let linuxArm = realizationTargetFor(pcAArch64, poLinux)

suite "an LLVM arm on macOS carries its own Apple SDK":
  test "an SDK-less LLVM arm is not selected for macOS, and is named":
    let choice = selectTarballRecord([llvm("sdkless")], macArm)
    check choice.status == kcAppleSdkMissing
    checkpoint(choice.detail)
    check "llvm@21.1.8" in choice.detail
    check "carries no Apple SDK" in choice.detail
    check "aarch64-macos" in choice.detail

  test "an LLVM arm with an SDK inside its prefix is selected":
    let choice = selectTarballRecord([llvm("with-sdk",
      env = @["SDKROOT=${prefix}/sdk/MacOSX15.2.sdk"])], macArm)
    check choice.status == kcSelected
    check llvmArmAppleSdk(llvm("x", env = @["SDKROOT=${prefix}/sdk/A.sdk"])) ==
      "${prefix}/sdk/A.sdk"

  test "an SDK outside the prefix does not count":
    for binding in ["SDKROOT=/Applications/Xcode.app/Contents/Developer/" &
                      "Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk",
                    "SDKROOT=/Library/Developer/CommandLineTools/SDKs/" &
                      "MacOSX.sdk",
                    "SDKROOT=${prefix}/", "SDKROOT=", "OTHER=${prefix}/sdk"]:
      checkpoint(binding)
      check selectTarballRecord([llvm("outside", env = @[binding])],
        macArm).status == kcAppleSdkMissing

  test "an SDK-carrying arm is chosen over an SDK-less one declared first":
    let choice = selectTarballRecord([llvm("sdkless"),
      llvm("with-sdk", env = @["SDKROOT=${prefix}/sdk/MacOSX15.2.sdk"])],
      macArm)
    check choice.status == kcSelected
    check choice.index == 1

  test "another target, and another archive, are unaffected":
    check selectTarballRecord([llvm("linux", os = "linux")],
      linuxArm).status == kcSelected
    check selectTarballRecord([llvm("not-llvm",
      packageId = "just@1.40.0")], macArm).status == kcSelected
    check selectTarballRecord([llvm("mingw",
      packageId = "llvm-mingw@20251104")], macArm).status == kcSelected

suite "the catalog clang package":
  proc clangUse(): InterfaceToolUse =
    toProjectInterface(PackageDef(packageName: "clangConsumer",
      toolUses: @[PackageUseDef(rawConstraint: "clang",
        packageSelector: "clang", executableName: "clang",
        depKind: DepKindNative)]), registeredPackages()).toolUses[0]

  test "its macOS archive carries no SDK, so it is refused by name there":
    var refusal = ""
    try:
      discard selectTarballProvisioning(clangUse(), target = macArm)
    except ValueError as e:
      refusal = e.msg
    checkpoint(refusal)
    check "carries no Apple SDK" in refusal
    check "\"clang\"" in refusal

  test "its Windows archives are still selected":
    let windows = realizationTargetFor(pcX86_64, poWindows, mlX86_64_v1)
    check selectTarballProvisioning(clangUse(),
      target = windows).os == "windows"
