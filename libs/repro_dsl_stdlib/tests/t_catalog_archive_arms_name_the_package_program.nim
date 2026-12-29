## A catalog package's archive arms name the program its other arms name.
##
## A `uses:` entry means one program, whichever realization serves the host. An
## archive arm that names another one breaks that in two ways. Where a host has
## both arms, path mode refuses the `uses:` ("the realizations of <package> for
## this host name different programs"). Where only the archive serves the host, the
## build runs the other program with this one's command line. `stylus` did both: its
## archive arms unpacked Node.js and named `node`, so that something would answer
## to the name. Such a package declares no archive arm.
##
## WHAT IS COMPARED. Each archive arm of each registered package with
##
## - the Nix arm, also when the archive is for Windows, where there is no Nix:
##   the Nix arm says what the program is called;
## - the other archive arms and the Scoop arms that serve a host it serves.
##
## Two arms agree when they share a name. A name is the file name of
## `executablePath`, without `.exe`, `.cmd` or `.bat`, or the declared
## `executableAlias`. This reads the declarations only; whether an archive holds
## the file is what the conformance sweeps check.
##
## THE LIST. `OtherProgramPackages` holds the packages that differ today, with
## what each arm names. Entries that do not say "Deliberate" are defects still to
## be repaired. A package that starts to differ fails the first case, and one that
## no longer does fails the second.
##
## NO MOCKS: the real registered catalog, the production lift and the production
## path-mode name. Nothing is downloaded or built. The records in the last case are
## made up, because they test the comparison itself.
##
## FALSIFYING MUTATIONS: giving stylus an archive or a Scoop arm that names `node`,
## renaming the program of another package's arm, dropping python3's or ghc's
## alias, and repairing a listed package each fail a case.

import std/[algorithm, sequtils, strutils, tables, unittest]

import repro_project_dsl
import repro_interface_artifacts
import repro_tool_profiles
import repro_dsl_stdlib/catalog_tarball_packages
import repro_dsl_stdlib/packages/stylus

const OtherProgramPackages = {
  "automake": "the Windows archive names aclocal",
  "libtoolize": "the Windows archive names libtool",
  "make": "the Windows archive names mingw32-make. Deliberate: that is what " &
    "the archive with a 64-bit GNU Make calls it",
  "meson": "the archive for any host names meson.py",
  "playwright": "the Windows archives name cli.js and playwright-core. " &
    "Deliberate: that is another command line than the Nix arm's",
  "python-dev": "the archives name python3.12, and python on Windows",
  "rustup": "the archives name cargo; they do not contain rustup",
}.toTable
  ## Package name -> which arms name another program.

proc programName(path: string): string =
  ## The name a file is invoked by from PATH. Empty for a directory.
  result = path.replace('\\', '/').rsplit('/', 1)[^1]
  for ext in [".exe", ".cmd", ".bat"]:
    if result.toLowerAscii.endsWith(ext):
      return result[0 ..< result.len - ext.len]

proc names(paths: varargs[string]): seq[string] =
  for path in paths:
    let name = programName(path)
    if name.len > 0:
      result.add(name)

proc overlap(a, b: string): bool =
  ## Whether two arms' `os` or `cpu` select a common host; an empty one is "any".
  a == b or a in ["", "any"] or b in ["", "any"]

proc disagreements(pkg: PackageDef): seq[string] =
  ## The archive arms of ``pkg`` that share no name with another arm they are
  ## compared with, each as "<package> <cpu>-<os> archive: <names>; <arm>: <names>".
  let arms = pkg.tarballProvisioning
  for i, arm in arms:
    let mine = names(arm.executablePath, arm.executableAlias)
    if mine.len == 0:
      continue
    let label = pkg.packageName & " " & arm.cpu & "-" & arm.os & " archive: " &
      mine.join("/")
    template compare(kind: string; theirs: seq[string]) =
      if theirs.len > 0 and not theirs.anyIt(it in mine):
        result.add(label & "; " & kind & ": " & theirs.join("/"))
    for nix in pkg.nixProvisioning:
      compare("Nix", names(nix.executablePath))
    if overlap(arm.os, "windows"):
      for scoop in pkg.scoopProvisioning:
        compare("Scoop", names(scoop.executablePath))
    for j in i + 1 ..< arms.len:
      if overlap(arm.os, arms[j].os) and overlap(arm.cpu, arms[j].cpu):
        compare("other archive", names(arms[j].executablePath,
          arms[j].executableAlias))
  result = result.deduplicate()
  result.sort()

proc catalogDisagreements(): Table[string, seq[string]] =
  for pkg in registeredPackages():
    let found = disagreements(pkg)
    if found.len > 0:
      result[pkg.packageName] = found

proc registered(name: string): PackageDef =
  let hits = registeredPackages().filterIt(it.packageName == name)
  doAssert hits.len == 1, "expected one package named " & name
  hits[0]

proc toolUse(pkg: PackageDef): InterfaceToolUse =
  ## What a recipe that declares ``uses: "<package>"`` gets.
  let iface = toProjectInterface(PackageDef(packageName: "consumer",
    nativeBuildDeps: @[PackageUseDef(rawConstraint: pkg.packageName,
      packageSelector: pkg.packageName, executableName: pkg.packageName,
      depKind: "native")]), [pkg])
  doAssert iface.toolUses.len == 1, "expected one tool use"
  iface.toolUses[0]

proc pathModeName(pkg: PackageDef): string =
  ## The program path mode looks up on this host, or its refusal.
  try: pathModeExecutableName(toolUse(pkg))
  except OSError as err: err.msg

proc archive(os, cpu, path: string; alias = ""): TarballProvisioningDef =
  TarballProvisioningDef(url: "https://example.org/a.tar.xz",
    sha256: repeat('0', 64), archiveType: "tar.xz", os: os, cpu: cpu,
    executablePath: path, executableAlias: alias, packageId: "a@1",
    lockIdentity: "tarball:a@1:" & os & "-" & cpu)

proc made(nix = ""; scoop = ""; arms: seq[TarballProvisioningDef]): PackageDef =
  result = PackageDef(packageName: "made", tarballProvisioning: arms)
  if nix.len > 0:
    result.nixProvisioning.add(NixPackageProvisioningDef(executablePath: nix))
  if scoop.len > 0:
    result.scoopProvisioning.add(ScoopProvisioningDef(executablePath: scoop))

suite "a package's archive arms name the program the package is about":

  test "an archive arm that names another program belongs to a listed package":
    var arms = 0
    for pkg in registeredPackages():
      arms.inc pkg.tarballProvisioning.len
    # A registry that enumerated nothing would pass vacuously.
    check arms >= 200
    var unlisted: seq[string] = @[]
    for name, found in catalogDisagreements():
      # Every difference is printed, so that the run lists them.
      echo "differs: " & found.join("\n         ")
      if name notin OtherProgramPackages:
        unlisted.add(found)
    unlisted.sort()
    check unlisted == newSeq[string]()

  test "every listed package still has such an arm":
    let found = catalogDisagreements()
    var repaired = toSeq(OtherProgramPackages.keys).filterIt(it notin found)
    repaired.sort()
    # Remove these from OtherProgramPackages.
    check repaired == newSeq[string]()

  test "every arm of stylus names stylus":
    let pkg = registered("stylus")
    var programs: seq[string] = @[]
    for arm in pkg.nixProvisioning:
      programs.add("Nix: " & names(arm.executablePath).join("/"))
    for arm in pkg.tarballProvisioning:
      programs.add(arm.cpu & "-" & arm.os & " archive: " &
        names(arm.executablePath, arm.executableAlias).join("/"))
    for arm in pkg.scoopProvisioning:
      programs.add("Scoop: " & names(arm.executablePath).join("/"))
    check programs == @["Nix: stylus"]

  test "path mode looks up stylus for `uses: \"stylus\"` on this host":
    let pkg = registered("stylus")
    check pathModeName(pkg) == "stylus"
    # Control: with a Node.js archive for this host the same use is refused, so
    # the line above does compare the arms.
    when defined(linux) or defined(macosx):
      var withNode = pkg
      withNode.tarballProvisioning = @[archive("any", "any", "bin/node")]
      check "name different programs (stylus, node)" in pathModeName(withNode)

  test "path mode looks up ghc for `uses: \"ghc\"` on this host":
    # ghc's Linux archive names its versioned ELF and declares `ghc` as the
    # alias; without the alias this was refused as naming two programs. Only
    # on x86_64 Linux is that archive one of this host's realizations, so
    # elsewhere the line below compares nothing.
    let pkg = registered("ghc")
    check pathModeName(pkg) == "ghc"
    when defined(linux) and defined(amd64):
      # Control: the same arms without the alias are refused, so the line
      # above does compare the Linux archive with the Nix arm.
      var unaliased = pkg
      for arm in unaliased.tarballProvisioning.mitems:
        if arm.os == "linux":
          arm.executableAlias = ""
      check "name different programs (ghc, ghc-9.12.1)" in
        pathModeName(unaliased)

  test "the comparison sees each kind of arm":
    const none: seq[string] = @[]
    # The same program under each of its spellings.
    check disagreements(made(nix = "bin/a", scoop = "a.cmd", arms = @[
      archive("windows", "x86_64", "bin\\a.EXE"),
      archive("linux", "x86_64", "a-1.2/bin/a-1.2", alias = "a")])) == none
    # A directory names no program.
    check disagreements(made(nix = "bin/", arms = @[
      archive("linux", "x86_64", "b")])) == none
    # Without a Nix arm, archives for different hosts are not compared.
    check disagreements(made(arms = @[archive("linux", "x86_64", "lib/a.a"),
      archive("windows", "x86_64", "lib/a.o"),
      archive("linux", "aarch64", "lib/b.a")])) == none
    check disagreements(made(nix = "bin/a", arms = @[
      archive("windows", "x86_64", "b.exe")])) ==
      @["made x86_64-windows archive: b; Nix: a"]
    check disagreements(made(scoop = "a.exe", arms = @[
      archive("windows", "x86_64", "b.exe"),
      archive("linux", "x86_64", "b")])) ==
      @["made x86_64-windows archive: b; Scoop: a"]
    check disagreements(made(arms = @[archive("any", "any", "a.py"),
      archive("linux", "x86_64", "a")])) ==
      @["made any-any archive: a.py; other archive: a"]
