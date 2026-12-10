## A package that cross-builds declares its build tools in
## ``nativeBuildDeps:``, because a cross build refuses a tool in ``uses:``. The
## C/C++ Meson convention's recognition must read both lists, so a package
## declaring ``meson`` and its compiler (``meson`` and ``gcc``) in
## ``nativeBuildDeps:`` is claimed exactly like one declaring them in
## ``uses:``. The control is the same package with the tools in ``uses:``.
import std/[os, unittest]
import repro_provider_runtime
import repro_standard_provider/conventions/c_cpp_meson as meson_convention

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
  writeFile(scratch / "meson.build",
    "project('hello', 'c')\n" &
    "executable('hello', 'src/main.c')\n")
  writeFile(scratch / "reprobuild.nim",
    "import repro_project_dsl\n" &
    "package crossHello:\n" &
    "  " & toolList & ":\n" &
    "    \"meson >=1.0\"\n" &
    "    \"gcc >=11\"\n" &
    "\n" &
    "  executable hello:\n" &
    "    discard\n")

proc claims(name, toolList: string): bool =
  let scratch = getTempDir() / ("test_c_cpp_meson_" & name)
  writeProject(scratch, toolList)
  defer: removeDir(scratch)
  meson_convention.cCppMesonConvention().recognize(
    scratch, dummyRequest(scratch))

suite "c-cpp-meson recognition reads nativeBuildDeps":
  test "control: meson and gcc in uses: are claimed":
    check claims("uses", "uses")

  test "meson and gcc in nativeBuildDeps: are claimed":
    check claims("native_build_deps", "nativeBuildDeps")
