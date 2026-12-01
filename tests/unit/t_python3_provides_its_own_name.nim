## A declared package must provide the command name it is declared under.
##
## A realized prefix reaches PATH as a DIRECTORY, so the name a consumer can
## invoke is a file's own name. When those two disagree the package still
## resolves, still realizes, still reports success — and the command a
## recipe actually runs comes from the HOST.
##
## ``python3`` is the case that showed it. The DSL package is named
## ``python3``, every recipe declares ``python3``, and the Linux and macOS
## entries ship ``python/bin/python3`` so the name is right there. The
## Windows entry is python.org's *embeddable* distribution, which ships
## ``python.exe`` and nothing else — so the prefix contributed
## ``python.exe`` and ``python3`` fell through to whatever the machine had.
## Measured against a clean store: the package realized correctly and
## ``command -v python3`` answered out of the user's Scoop shims.
##
## That failure is invisible in practice, which is why it needs a test
## rather than a comment: the host's python usually works, so nothing
## breaks until the two pythons differ in a version or a module.

import std/[sequtils, strutils, unittest]

import repro_project_dsl
import repro_interface_artifacts
import repro_tool_profiles

import repro_dsl_stdlib/packages/python3

proc slices(name: string): seq[TarballProvisioningDef] =
  let hits = registeredPackages().filterIt(it.packageName == name)
  doAssert hits.len == 1, "expected one package named " & name
  hits[0].tarballProvisioning

suite "python3 answers to the name it is declared under":

  test "every platform slice provides a `python3` command":
    # Either the declared executable IS `python3`, or an alias declares that
    # name beside it. A slice offering neither realizes a prefix whose
    # declared command nobody invokes.
    #
    # The POSIX archive arms declare the versioned regular file
    # `python/bin/python3.12` (realization refuses a declared executable
    # reached through a symlink, and in those archives `python/bin/python3`
    # IS the symlink). The archive does ship `python3` beside it, but that is
    # a fact about bytes no resolver opens: path mode reconciles only the
    # names a realization DECLARES, and an undeclared `python3` left the
    # archive arm naming `python3.12` while the Nix arm named `python3`, so
    # every `uses: "python3"` was refused on Linux x86_64 and macOS aarch64
    # as naming different programs. So an undeclared archive symlink is not
    # accepted here: the stable name must be declared, as `executableAlias`.
    for slice in slices("python3"):
      checkpoint(slice.os & "/" & slice.cpu & " -> " &
        slice.executablePath & " alias=" & slice.executableAlias)
      let declared = slice.executablePath.rsplit('/', 1)[^1]
      let provides =
        declared == "python3" or declared == "python3.exe" or
        slice.executableAlias == "python3" or
        slice.executableAlias == "python3.exe"
      check provides

  test "the Windows slice carries the alias specifically":
    # Pinned on its own because Windows is where this regressed, and a
    # loop that passes for the wrong reason would hide it: the POSIX
    # entries satisfy the rule above through `executablePath` alone.
    #
    # Every Windows slice, not one: the package lists the embeddable zip
    # and, since the catalog records became `tarball` statements, the full
    # installer for each Windows CPU. Both distributions ship `python.exe`
    # and nothing named `python3`, and a version pin selects any of them.
    let windows = slices("python3").filterIt(it.os == "windows")
    check windows.len > 0
    for slice in windows:
      checkpoint(slice.os & "/" & slice.cpu & " " & slice.packageId)
      check slice.executablePath == "python.exe"
      check slice.executableAlias == "python3.exe"

  test "path mode resolves `uses: \"python3\"` on this host":
    # The production lift and the production path-mode name: the tool use a
    # recipe declaring `uses: "python3"` gets, built from the registered
    # package with all of its realizations, must name one program for this
    # host. Before the POSIX archive arms declared their alias this refused
    # with "the realizations of python3 for this host name different
    # programs (python3, python3.12)", which stopped every build that uses
    # python3 on Linux x86_64 and macOS aarch64.
    let iface = toProjectInterface(PackageDef(packageName: "python3Consumer",
      nativeBuildDeps: @[PackageUseDef(rawConstraint: "python3",
        packageSelector: "python3", executableName: "python3",
        depKind: "native")]), registeredPackages())
    require iface.toolUses.len == 1
    let useDef = iface.toolUses[0]
    check pathModeExecutableName(useDef) == "python3"

    # Control: the same tool use with the archive aliases removed is refused
    # wherever this host has both a Nix arm and an archive arm, so the case
    # above really reconciled the two rather than seeing only one.
    var bare = useDef
    var stripped = 0
    for arm in bare.tarballProvisioning.mitems:
      if arm.executableAlias == "python3":
        arm.executableAlias = ""
        inc stripped
    when defined(linux) and defined(amd64) or defined(macosx) and defined(arm64):
      check stripped == 2  # the Linux x86_64 and macOS aarch64 archive arms
      try:
        discard pathModeExecutableName(bare)
        checkpoint("the alias-less control was not refused")
        check false
      except OSError as err:
        checkpoint(err.msg)
        check "name different programs" in err.msg
        check "python3.12" in err.msg
