## A package that cross-builds declares its build tools in
## ``nativeBuildDeps:``, because a cross build refuses a tool in ``uses:``. The
## C/C++ direct (Mode 3) convention's recognition must read both lists, so a
## package declaring its compiler (``gcc``) in ``nativeBuildDeps:`` is claimed
## exactly like one declaring it in ``uses:``. The control is the same package
## with it in ``uses:``.
import std/[os, strutils, unittest]
import repro_provider_runtime
import repro_standard_provider/conventions/c_cpp_direct as c_cpp_direct_convention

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
  createDir(scratch / "hello" / "src")
  writeFile(scratch / "hello" / "src" / "hello.c", "int main(void){return 0;}\n")
  writeFile(scratch / "reprobuild.nim",
    "import repro_project_dsl\n" &
    "package crossHello:\n" &
    "  " & toolList & ":\n" &
    "    \"gcc >=11\"\n" &
    "\n" &
    "  executable hello:\n" &
    "    discard\n")

proc claims(name, toolList: string): bool =
  let scratch = getTempDir() / ("test_c_cpp_direct_" & name)
  writeProject(scratch, toolList)
  defer: removeDir(scratch)
  c_cpp_direct_convention.cCppDirectConvention().recognize(
    scratch, dummyRequest(scratch))

suite "c-cpp-direct recognition reads nativeBuildDeps":
  test "control: gcc in uses: is claimed":
    check claims("uses", "uses")

  test "gcc in nativeBuildDeps: is claimed":
    check claims("native_build_deps", "nativeBuildDeps")

  test "gcc and gfortran in nativeBuildDeps: are left to fortran-direct":
    # A package that also names a Fortran compiler is fortran-direct's, which
    # reads both lists; c-cpp-direct's deferral reads the same lists, so it
    # does not claim the package either.
    let scratch = getTempDir() / "test_c_cpp_direct_with_gfortran"
    writeProject(scratch, "nativeBuildDeps")
    defer: removeDir(scratch)
    let recipe = scratch / "reprobuild.nim"
    writeFile(recipe, readFile(recipe).replace(
      "    \"gcc >=11\"\n", "    \"gcc >=11\"\n    \"gfortran\"\n"))
    check not c_cpp_direct_convention.cCppDirectConvention().recognize(
      scratch, dummyRequest(scratch))
