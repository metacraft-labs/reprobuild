## A package that cross-builds declares its build tools in
## ``nativeBuildDeps:``, because a cross build refuses a tool in ``uses:``. The
## C/C++ Autotools convention's recognition must read both lists, so a package
## declaring the autotools and its compiler (``gcc`` and ``autoconf`` and
## ``automake`` and ``make``) in ``nativeBuildDeps:`` is claimed exactly like
## one declaring them in ``uses:``. The control is the same package with the
## tools in ``uses:``.
import std/[os, unittest]
import repro_provider_runtime
import repro_standard_provider/conventions/c_cpp_autotools as autotools_convention

proc dummyRequest(projectRoot: string): ProviderGraphRequest =
  ProviderGraphRequest(
    kind: prkGraphInvocation,
    providerArtifactId: "test-provider",
    entryPointId: "standardProvider.root",
    entryPointBodyHash: "test-body-hash",
    reason: girExplicitUserRequest,
    arguments: projectRoot,
    namespace: "project")

proc writeProject(scratch, toolList: string) =
  if dirExists(scratch): removeDir(scratch)
  createDir(scratch / "src")
  writeFile(scratch / "src" / "main.c", "int main(void){return 0;}\n")
  writeFile(scratch / "configure.ac",
    "AC_INIT([hello], [0.1.0])\n" &
    "AC_CONFIG_SRCDIR([src/main.c])\n" &
    "AM_INIT_AUTOMAKE([foreign subdir-objects])\n" &
    "AC_PROG_CC\n" &
    "AC_CONFIG_FILES([Makefile])\n" &
    "AC_OUTPUT\n")
  writeFile(scratch / "Makefile.am",
    "bin_PROGRAMS = hello\n" &
    "hello_SOURCES = src/main.c\n")
  writeFile(scratch / "reprobuild.nim",
    "import repro_project_dsl\n" &
    "package crossHello:\n" &
    "  " & toolList & ":\n" &
    "    \"gcc >=11\"\n" &
    "    \"autoconf >=2.71\"\n" &
    "    \"automake >=1.16\"\n" &
    "    \"make >=4\"\n" &
    "\n" &
    "  executable hello:\n" &
    "    discard\n")

proc claims(name, toolList: string): bool =
  let scratch = getTempDir() / ("test_c_cpp_autotools_" & name)
  writeProject(scratch, toolList)
  defer: removeDir(scratch)
  autotools_convention.cCppAutotoolsConvention().recognize(
    scratch, dummyRequest(scratch))

suite "c-cpp-autotools recognition reads nativeBuildDeps":
  test "control: gcc and autoconf and automake and make in uses: are claimed":
    check claims("uses", "uses")

  test "gcc and autoconf and automake and make in nativeBuildDeps: are claimed":
    check claims("native_build_deps", "nativeBuildDeps")
