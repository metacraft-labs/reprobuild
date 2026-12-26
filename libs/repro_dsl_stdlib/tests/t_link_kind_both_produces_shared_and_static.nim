## A library whose ``api:`` block declares ``linkKind both`` gets both
## variants from ``c_library``: the shared library and the static archive,
## two edges over the same compile edges. The implicit target name
## ``lib<n>`` stays with the shared library and the archive edge is
## anonymous, so the two do not collide.
##
## Before this was fixed, ``c_library`` treated ``both`` as ``shared`` and
## registered one link edge, so no ``lib<n>.a`` was ever written. A plain
## ``archive(...)`` beside it does not fix that: the basename rule names
## ``lib/libdual.a`` and ``lib/libdual.so.2`` both ``libdual``, and two
## edges of one package may not share a name, so the build raised
## "duplicate implicit target name 'libdual'". The archive is emitted
## inside ``withoutImplicitTargetNames``.
##
## WHAT IS EXERCISED, AND WHAT IS MOCKED. Nothing is mocked. Each case opens
## a real ``build:`` frame for a registered package whose ``library`` block
## declares the ``api:``, calls ``c_library`` as a recipe does, and reads the
## edges it registered: once under the host's gcc (the archive is binutils
## ``ar``), once under a zig cross target (``zig ar``). The last case also
## runs the gcc edges: their argv is rendered by the engine's own
## ``argvForCall``, executed with the host's gcc and ar, and a program is
## linked against the archive and started. It is skipped, by name, on a
## host without ``gcc`` and ``ar`` on ``PATH``.

import std/[os, osproc, sequtils, strutils, unittest]

import repro_project_dsl
import repro_cli_support
import repro_tool_profiles
import repro_core/ambient_execution
import repro_test_support/reasoned_skip
import repro_dsl_stdlib/types/library
import repro_dsl_stdlib/operations/toolchain
import repro_dsl_stdlib/constructors/c_library

const
  Recipe = "linkKindBothFixture"
  HostIsElf = not (defined(macosx) or defined(windows))
  ZigTriple = "armv7-unknown-linux-musleabihf"

package linkKindBothFixture:
  nativeBuildDeps:
    "zig >=0.13 <0.15"
  library dual:
    api:
      soname "dual"
      sover "2"
      linkKind both
  library onlyShared:
    api:
      soname "onlyshared"
      sover "1"
      linkKind shared

proc withTarget(value: string; body: proc()) =
  ## Run ``body`` with the ``--target`` variant set as the CLI sets it.
  let saved = getEnv("REPRO_VARIANTS")
  if value.len > 0: putEnv("REPRO_VARIANTS", "targetTriple=" & value)
  else: delEnv("REPRO_VARIANTS")
  try: body()
  finally:
    if saved.len > 0: putEnv("REPRO_VARIANTS", saved)
    else: delEnv("REPRO_VARIANTS")

proc inBuild(body: proc()) =
  ## One ``build:`` frame for ``Recipe``, with an empty action registry.
  ## The recipe package owns the edges' implicit target names, as in a
  ## real build (the engine sets the override around ``buildProc``).
  resetBuildActionRegistry()
  resetTargetExportRegistry()
  setCurrentOwningPackageOverride(Recipe)
  let state = beginBuildBlock(Recipe)
  try: body()
  finally:
    endBuildBlock(state)
    clearCurrentOwningPackageOverride()

proc args(a: BuildActionDef): seq[string] =
  for arg in a.call.arguments:
    result.add(arg.name & "=" & arg.encodedValue.replace("\x1f", " "))

proc registeredWriting(path: string): seq[BuildActionDef] =
  registeredBuildActions().filterIt(path in it.outputs)

template checkBoth(lib: Library; libDir: string) =
  ## Both variants are written, each by a registered edge, and the two
  ## link edges are fed by the same compile edges. A template, not a proc:
  ## ``check`` marks the enclosing ``test`` failed only where that test's
  ## status is in scope; in a proc it sets the exit code alone and the
  ## test still reports ``[OK]``.
  let sharedFile =
    if HostIsElf or libDir != "lib": libDir / "libdual.so.2"
    else: libDir / "libdual.so"
  let archiveFile = libDir / "libdual.a"
  checkpoint("install: " & $args(lib.install) & " outputs=" &
    $lib.install.outputs)
  checkpoint("staticArchive: " & $args(lib.staticArchive) & " outputs=" &
    $lib.staticArchive.outputs)
  checkpoint("registered: " & $registeredBuildActions().mapIt(
    it.id & " -> " & $it.outputs))
  # The shared library is ``install``, as for ``linkKind shared``.
  check lib.install.outputs == @[sharedFile]
  check registeredWriting(sharedFile).len == 1
  # The static archive is a second, registered edge.
  check lib.staticArchive.id.len > 0
  check lib.staticArchive.id != lib.install.id
  check lib.staticArchive.outputs == @[archiveFile]
  check registeredWriting(archiveFile).len == 1
  check registeredBuildActions().anyIt(it.id == lib.staticArchive.id)
  # An archive carries no SONAME.
  check args(lib.staticArchive).allIt(not it.startsWith("soname="))
  # The same compile edges feed both edges: one compile per source, and
  # both the shared link and the archive depend on each. (Under a zig
  # target an object is ``a.c.o@<triple>``, and the shared link also
  # depends on the cross-wrapper edge, which ``zig ar`` does not use.)
  let compiles = registeredBuildActions().filterIt(
    it.outputs.anyIt(".c.o" in it)).mapIt(it.id)
  check compiles.len == 2
  for id in compiles:
    check id in lib.install.deps
    check id in lib.staticArchive.deps
  # ``libdual`` names the shared library only; the archive edge has no
  # implicit target name.
  let exports = registeredTargetExports().entries
  checkpoint("exports: " & $exports.mapIt(it.name & " -> " & it.actionId))
  check exports.filterIt(it.name == "libdual").mapIt(it.actionId) ==
    @[lib.install.id]
  check exports.allIt(it.actionId != lib.staticArchive.id)

suite "linkKind both produces a shared library and a static archive":

  test "gcc: two link edges over the same compile edges":
    setCompilerOverride("gcc")
    defer: setCompilerOverride("")
    withTarget("", proc() =
      inBuild(proc() =
        let lib = c_library(into = "dual",
                            sources = @["a.c", "b.c"])
        checkBoth(lib, "lib")
        # A real archive: the ``ar`` tool, not a second gcc link.
        check lib.install.call.packageName == "gcc"
        check lib.staticArchive.call.packageName == "ar"))

  test "zig target: the archive is a second edge, zig ar":
    withTarget(ZigTriple, proc() =
      inBuild(proc() =
        let lib = c_library(into = "dual",
                            sources = @["a.c", "b.c"])
        checkBoth(lib, "lib@" & ZigTriple)
        check lib.staticArchive.call.packageName == "zig"
        check "ar" in lib.staticArchive.call.subcommand))

  test "linkKind shared writes no static archive":
    setCompilerOverride("gcc")
    defer: setCompilerOverride("")
    withTarget("", proc() =
      inBuild(proc() =
        let lib = c_library(into = "onlyShared", sources = @["s.c"])
        check lib.staticArchive.id.len == 0
        check registeredBuildActions().allIt(
          it.outputs.allIt(not it.endsWith(".a")))))

  test "the suppression ends with the archive edge":
    # A ``both`` library, then a ``shared`` one: the second still gets its
    # implicit name, so ``withoutImplicitTargetNames`` did not leak.
    setCompilerOverride("gcc")
    defer: setCompilerOverride("")
    withTarget("", proc() =
      inBuild(proc() =
        discard c_library(into = "dual", sources = @["a.c"])
        let lib = c_library(into = "onlyShared", sources = @["s.c"])
        check registeredTargetExports().entries.anyIt(
          it.name == "libonlyshared" and it.actionId == lib.install.id)))

  test "the generated edges write both files, and the archive links":
    let gcc = uncontrolledFindExe("gcc")
    let ar = uncontrolledFindExe("ar")
    if not HostIsElf or gcc.len == 0 or ar.len == 0:
      skip("needs an ELF host with gcc and ar on PATH (gcc='" & gcc &
        "', ar='" & ar & "')")
    else:
      let root = getTempDir() / ("t_link_kind_both_" & $getCurrentProcessId())
      removeDir(root)
      createDir(root / "lib")
      defer: removeDir(root)
      writeFile(root / "a.c", "int first(void) { return 40; }\n")
      writeFile(root / "b.c", "int second(void) { return 2; }\n")
      writeFile(root / "main.c", "int first(void);\nint second(void);\n" &
        "int main(void) { return first() + second() == 42 ? 0 : 1; }\n")
      proc run(argv: seq[string]): (string, int) =
        checkpoint("$ " & argv.join(" "))
        result = uncontrolledExecCmdEx(quoteShellCommand(argv), workingDir = root)
        checkpoint(result[0])
      var lib: Library
      var compiles: seq[BuildActionDef]
      setCompilerOverride("gcc")
      defer: setCompilerOverride("")
      withTarget("", proc() =
        inBuild(proc() =
          lib = c_library(into = "dual", sources = @["a.c", "b.c"])
          compiles = registeredBuildActions().filterIt(
            it.outputs.anyIt(it.endsWith(".c.o")))))
      check compiles.len == 2
      let gccProfile = PathOnlyToolProfile(resolvedExecutablePath: gcc)
      let arProfile = PathOnlyToolProfile(resolvedExecutablePath: ar)
      for compileEdge in compiles:
        check run(argvForCall(compileEdge.call, gccProfile))[1] == 0
      check run(argvForCall(lib.install.call, gccProfile))[1] == 0
      check run(argvForCall(lib.staticArchive.call, arProfile))[1] == 0
      check fileExists(root / "lib/libdual.so.2")
      check fileExists(root / "lib/libdual.a")
      # Both objects are members, so a program that calls into each links
      # against the archive by path and runs with no shared library.
      check run(@[gcc, "-o", "main", "main.c", "lib/libdual.a"])[1] == 0
      check run(@[root / "main"])[1] == 0
