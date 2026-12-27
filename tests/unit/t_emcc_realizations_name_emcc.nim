## Every realization of the ``emcc`` package must realize emcc.
##
## The defect: beside its Nix arm (``nixpkgs#emscripten``, ``bin/emcc``), ``emcc.nim``
## declared a Scoop arm and three tarball arms that unpacked the emsdk
## SOURCE archive and named its installer driver (``emsdk`` /
## ``emsdk.bat``) as the executable. That driver is not emcc: emcc exists
## only after an operator runs ``emsdk install latest`` and ``emsdk
## activate latest``, a mutable download nothing declares. Under path tool
## provisioning the resolver also saw both arms for this host, found that
## they name different programs, and refused every ``uses: "emcc"`` with
## "the realizations of emcc for this host name different programs
## (emcc, emsdk)".
##
## The rule: a realization's
## ``executablePath`` names the tool's own executable or a launcher that
## runs it, never a build or source driver, and a package with no prebuilt
## archive for a host declares no tarball realization for it.
##
## No mocks: the cases read the package the stdlib module really registers,
## lift it with the production ``toProjectInterface``, and ask the
## production ``pathModeExecutableName``. The control in the last case
## appends one record to that real tool use; it is never downloaded, only
## selected and named.

import std/[sequtils, strutils, unittest]

import repro_project_dsl
import repro_interface_artifacts
import repro_tool_profiles

import repro_dsl_stdlib/packages/emcc

proc programName(executablePath: string): string =
  ## The name a realized executable is invoked by from PATH: its file name
  ## without a Windows executable extension (the rule path mode applies).
  result = executablePath.replace('\\', '/').rsplit('/', 1)[^1]
  for ext in [".exe", ".cmd", ".bat"]:
    if result.toLowerAscii.endsWith(ext):
      return result[0 ..< result.len - ext.len]

proc emccPackage(): PackageDef =
  let hits = registeredPackages().filterIt(it.packageName == "emcc")
  doAssert hits.len == 1, "expected one registered package named emcc"
  hits[0]

proc liftedEmccUse(): InterfaceToolUse =
  ## The tool use a recipe declaring ``uses: "emcc"`` gets, built by the
  ## production lift from the registered package with all its realizations.
  let iface = toProjectInterface(PackageDef(packageName: "emccConsumer",
    nativeBuildDeps: @[PackageUseDef(rawConstraint: "emcc",
      packageSelector: "emcc", executableName: "emcc",
      depKind: "native")]), registeredPackages())
  doAssert iface.toolUses.len == 1, "expected one lifted tool use"
  iface.toolUses[0]

suite "emcc's realizations realize emcc":

  test "every realization names the program emcc, none names emsdk":
    let pkg = emccPackage()
    # Not vacuous: the Nix arm is the realization that is known to provide
    # emcc, and the loop below must see it.
    check pkg.nixProvisioning.len >= 1
    for arm in pkg.nixProvisioning:
      checkpoint("nix " & arm.executablePath)
      check programName(arm.executablePath) == "emcc"
    for arm in pkg.tarballProvisioning:
      checkpoint("tarball " & arm.os & "/" & arm.cpu & " " &
        arm.executablePath & " alias=" & arm.executableAlias)
      let declared = programName(arm.executablePath)
      check declared != "emsdk"
      check declared == "emcc" or
        (arm.executableAlias.len > 0 and
         programName(arm.executableAlias) == "emcc")
    for arm in pkg.scoopProvisioning:
      checkpoint("scoop " & arm.executablePath)
      check programName(arm.executablePath) != "emsdk"
      check programName(arm.executablePath) == "emcc"

  test "path mode resolves `uses: \"emcc\"` on this host":
    # Before the fix this raised "the realizations of emcc for this host
    # name different programs (emcc, emsdk)" on Linux x86_64 and macOS
    # aarch64 (Nix arm against the emsdk tarball arm).
    check pathModeExecutableName(liftedEmccUse()) == "emcc"

  test "control: an emsdk archive arm for this host is refused":
    # Proves the case above can fail: the same tool use with one archive
    # record for this host that names `emsdk` is refused as naming two
    # programs, wherever the host also has the Nix arm (every POSIX host).
    var control = liftedEmccUse()
    let host = hostRealizationTarget()
    control.tarballProvisioning.add(InterfaceTarballProvisioning(
      packageName: "emcc",
      url: "https://example.invalid/emsdk-control.tar.gz",
      sha256: repeat('0', 64),
      archiveType: "tar.gz",
      executablePath: "emsdk",
      cpu: $host.platform.family,
      os: $host.os))
    let appended = control.tarballProvisioning.len - 1
    # The appended record must be the one selected for this host, or the
    # refusal below would not be about it.
    let choice = selectTarballRecord(control.tarballProvisioning, host)
    checkpoint(choice.detail)
    check choice.status == kcSelected
    check choice.index == appended
    when not defined(windows):
      try:
        let name = pathModeExecutableName(control)
        checkpoint("the emsdk control was not refused; it named " & name)
        check false
      except OSError as err:
        checkpoint(err.msg)
        check "name different programs" in err.msg
        check "emsdk" in err.msg
