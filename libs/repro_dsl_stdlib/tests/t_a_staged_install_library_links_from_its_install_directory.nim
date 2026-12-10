## A ``Library`` sliced from a ``meson_package``, ``cmake_package`` or
## ``autotools_package`` result tells a link where the staged install left
## it: its ``linkDir`` is the library component (``installPrefix``) under the
## package's install destdir, and a link that names it passes that directory
## as ``-L`` ahead of the ``-l`` that finds the library there.
##
## Before this was fixed the three ``library`` slices returned a ``Library``
## with an empty ``linkDir``. ``gccLink`` and ``clangLink`` add a ``-L`` only
## for a dep with a ``linkDir`` (never for ``installPrefix``, which is
## relative to a destdir and not to the link's working directory), so a
## recipe that built ``foo`` with ``meson_package`` and linked an executable
## against ``r.library("foo")`` got ``-lfoo`` with no directory to find it
## in. The link then failed with "cannot find -lfoo", or, worse, the linker
## found an unrelated ``libfoo`` on the host's default search path.
##
## WHAT IS EXERCISED, AND WHAT IS MOCKED. Nothing is mocked. Each case opens
## a real ``build:`` frame, calls the constructor as a recipe does, slices
## the library and links an executable against it with the generic ``link``
## operation under the gcc and clang adapters, then reads the argv of the
## link edge the engine would run. The slices carry no ``api:`` of their
## own, so the test gives the sliced library the ``links "foo"`` a recipe
## would declare; that is what makes the link pass ``-lfoo`` at all. A
## ``c_library`` dep is the control: it has always carried its ``-L``.
##
## Outside a provider (this test's frames) the constructors keep their
## destdir relative to the recipe root, where edges run, and ``linkDir`` is
## that destdir joined with ``installPrefix``. In a provider the meson and
## cmake destdirs are absolute paths under the project root; the last case
## checks that ``linkDir`` then names the same directory relative to that
## root, so the link's argv carries no path of the evaluating host.

import std/[os, strutils, unittest]

import repro_project_dsl
import repro_dsl_stdlib/types/library
import repro_dsl_stdlib/types/options
import repro_dsl_stdlib/types/package_result
import repro_dsl_stdlib/operations/toolchain
import repro_dsl_stdlib/operations/link
import repro_dsl_stdlib/constructors/c_library
import repro_dsl_stdlib/constructors/meson_package
import repro_dsl_stdlib/constructors/cmake_package
import repro_dsl_stdlib/constructors/autotools_package

const Recipe = "stagedLinkDirFixture"

proc argvOf(act: BuildActionDef): seq[string] =
  ## The recorded call rendered as the engine renders it (the shape of
  ## ``packaging_test_support.argvOf``): what the linker receives, which is
  ## what can be wrong, rather than the parameters the adapter was given.
  for arg in act.call.arguments:
    var values = @[arg.encodedValue]
    if arg.nimType == "seq[string]":
      values = arg.encodedValue.split('\x1f')
      if values.len == 1 and values[0].len == 0:
        values = @[]
    for value in values:
      case arg.format
      of cafConcat:
        result.add(arg.alias & value)
      else:
        if arg.alias.len == 0:
          result.add(value)
        elif arg.nimType == "bool":
          result.add(arg.alias)
        else:
          result.add(arg.alias)
          result.add(value)

proc searchDirs(argv: seq[string]): seq[string] =
  ## Every directory the link searches, whether the adapter spelled the
  ## flag ``-L<dir>`` or ``-L <dir>``.
  var i = 0
  while i < argv.len:
    if argv[i] == "-L" and i + 1 < argv.len:
      result.add(argv[i + 1])
      inc i
    elif argv[i].startsWith("-L"):
      result.add(argv[i][2 .. ^1])
    inc i

proc indexOfSearch(argv: seq[string]; dir: string): int =
  for i, a in argv:
    if a == "-L" & dir or (a == "-L" and i + 1 < argv.len and
                           argv[i + 1] == dir):
      return i
  -1

proc fooApi(): LibraryApi =
  LibraryApi(declared: true, links: @["foo"])

# Templates, not procs: a ``check`` that fails inside a top-level proc sees
# no ``testStatusIMPL``, so the enclosing ``test`` would still print ``[OK]``.
template inBuild(compiler: string; body: untyped) =
  setCompilerOverride(compiler)
  let savedVariants = getEnv("REPRO_VARIANTS")
  delEnv("REPRO_VARIANTS")
  resetBuildActionRegistry()
  let state = beginBuildBlock(Recipe)
  try: body
  finally:
    endBuildBlock(state)
    setCompilerOverride("")
    if savedVariants.len > 0: putEnv("REPRO_VARIANTS", savedVariants)

template checkLinksFrom(sliced: Library; expectedDir, linkTarget: string) =
  var lib = sliced
  checkpoint("linkDir=" & lib.linkDir & " expected=" & expectedDir &
             " installPrefix=" & lib.installPrefix)
  check lib.installPrefix == "usr/lib"
  check lib.linkDir.len > 0
  check lib.linkDir == expectedDir
  lib.api = fooApi()
  let obj = buildAction(id = "obj-main", call = inlineExecCall(@["true"]),
                        outputs = ["main.o"])
  # A target name per case: the implicit-target registry outlives
  # ``resetBuildActionRegistry``, and one name on two different links is a
  # collision.
  let exe = link(LinkOptions(objects: @[obj], deps: @[lib],
                             kind: lokExecutable, target: linkTarget))
  let argv = argvOf(exe)
  checkpoint("argv=" & $argv)
  check expectedDir in searchDirs(argv)
  check "-lfoo" in argv
  let searchAt = indexOfSearch(argv, expectedDir)
  check searchAt >= 0
  check searchAt < argv.find("-lfoo")
  # The staged install path on its own is relative to a destdir, never to
  # the link's working directory, so the link must not search it.
  check lib.installPrefix notin searchDirs(argv)

suite "a library sliced from a staged install links from its install directory":

  test "meson_package: linkDir is the library dir under destdir (gcc)":
    inBuild("gcc"):
      let r = meson_package("src")
      let lib = r.library("foo")
      check lib.linkDir == r.destdir / "usr/lib"
      checkLinksFrom(lib, r.destdir / "usr/lib", "bin/meson-gcc")

  test "meson_package: linkDir is the library dir under destdir (clang)":
    inBuild("clang"):
      let r = meson_package("src")
      let lib = r.library("foo")
      check lib.linkDir == r.destdir / "usr/lib"
      checkLinksFrom(lib, r.destdir / "usr/lib", "bin/meson-clang")

  test "cmake_package: linkDir is the library dir under destdir":
    inBuild("gcc"):
      let r = cmake_package("src")
      let lib = r.library("foo")
      check lib.linkDir == r.destdir / "usr/lib"
      checkLinksFrom(lib, r.destdir / "usr/lib", "bin/cmake")

  test "autotools_package: linkDir is the library dir under buildDir/destdir":
    inBuild("gcc"):
      let r = autotools_package("src")
      # ``make install DESTDIR=<destdir>`` runs from ``buildDir``, so the
      # staged tree is ``<buildDir>/<destdir>`` from the recipe root.
      check r.buildDir.len > 0
      checkLinksFrom(r.library("foo"), r.buildDir / r.destdir / "usr/lib",
                     "bin/autotools")

  test "autotools_package: libraryAlias carries the same linkDir":
    inBuild("gcc"):
      let r = autotools_package("src")
      let lib = r.libraryAlias("foo", "foo-1.0")
      check lib.linkDir == r.buildDir / r.destdir / "usr/lib"
      checkLinksFrom(lib, r.buildDir / r.destdir / "usr/lib", "bin/alias")

  test "control: a c_library dep carries the -L of its own output dir":
    inBuild("gcc"):
      var lib = c_library(into = "foo", sources = @["foo.c"])
      check lib.linkDir.len > 0
      lib.api = fooApi()
      let obj = buildAction(id = "obj-main", call = inlineExecCall(@["true"]),
                            outputs = ["main.o"])
      let exe = link(LinkOptions(objects: @[obj], deps: @[lib],
                                 kind: lokExecutable, target: "bin/control"))
      let argv = argvOf(exe)
      checkpoint("argv=" & $argv)
      check lib.linkDir in searchDirs(argv)
      check indexOfSearch(argv, lib.linkDir) < argv.find("-lfoo")

  test "in a provider, an absolute destdir under the root links relative to it":
    let root = "/work/recipes/foo"
    check stagedLinkDir(root / "build/out", "usr/lib", root) ==
      "build/out/usr/lib"
    # Outside a provider the destdir is already relative to the recipe root.
    check stagedLinkDir("build/out", "usr/lib", "") == "build/out/usr/lib"
    check stagedLinkDir("out", "usr/lib", root) == "out/usr/lib"
    # A destdir outside the root cannot be named relative to it.
    check stagedLinkDir("/elsewhere/out", "usr/lib", root) ==
      "/elsewhere/out/usr/lib"
