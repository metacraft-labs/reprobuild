## A package that cross-builds declares its build tools in `nativeBuildDeps:`,
## because a cross build refuses a tool in `uses:`. The C/C++ CMake
## convention's recognition must read both lists, so a package declaring
## `cmake` and its compiler in `nativeBuildDeps:` is claimed exactly like one
## declaring them in `uses:`. The control is the same package with the tools
## in `uses:`, which recognition already claims.
##
## Expected to fail until recognition reads `nativeBuildDeps:`.
import std/[os, unittest]
import repro_provider_runtime
import repro_standard_provider/conventions/c_cpp_cmake as cmake_convention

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
  writeFile(scratch / "CMakeLists.txt",
    "cmake_minimum_required(VERSION 3.20)\n" &
    "project(hello LANGUAGES C)\n" &
    "add_executable(hello src/main.c)\n")
  writeFile(scratch / "reprobuild.nim",
    "import repro_project_dsl\n" &
    "package crossHello:\n" &
    "  " & toolList & ":\n" &
    "    \"cmake >=3.28\"\n" &
    "    \"gcc >=11\"\n" &
    "\n" &
    "  executable hello:\n" &
    "    discard\n")

suite "c-cpp-cmake recognition reads nativeBuildDeps":
  test "control: cmake and gcc in uses: are claimed":
    let scratch = getTempDir() / "test_c_cpp_cmake_tools_in_uses"
    writeProject(scratch, "uses")
    defer: removeDir(scratch)
    check cmake_convention.cCppCMakeConvention().recognize(scratch, dummyRequest(scratch))

  test "cmake and gcc in nativeBuildDeps: are claimed":
    let scratch = getTempDir() / "test_c_cpp_cmake_tools_in_native_build_deps"
    writeProject(scratch, "nativeBuildDeps")
    defer: removeDir(scratch)
    check cmake_convention.cCppCMakeConvention().recognize(scratch, dummyRequest(scratch))
