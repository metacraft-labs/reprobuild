## A package that cross-builds declares its build tools in
## ``nativeBuildDeps:``, because a cross build refuses a tool in ``uses:``. The
## C/C++ Make convention's recognition must read both lists, so a package
## declaring ``make`` and its compiler (``gcc`` and ``make``) in
## ``nativeBuildDeps:`` is claimed exactly like one declaring them in
## ``uses:``. The control is the same package with the tools in ``uses:``.
import std/[os, unittest]
import repro_provider_runtime
import repro_standard_provider/conventions/c_cpp_make as make_convention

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
  writeFile(scratch / "Makefile",
    "CC ?= cc\n" &
    "\n" &
    "all: hello\n" &
    "\n" &
    "hello: src/main.o\n" &
    "\t$(CC) -o $@ $^\n" &
    "\n" &
    "src/main.o: src/main.c\n" &
    "\t$(CC) -c -o $@ $<\n")
  writeFile(scratch / "reprobuild.nim",
    "import repro_project_dsl\n" &
    "package crossHello:\n" &
    "  " & toolList & ":\n" &
    "    \"gcc >=11\"\n" &
    "    \"make >=4\"\n" &
    "\n" &
    "  executable hello:\n" &
    "    discard\n")

proc claims(name, toolList: string): bool =
  let scratch = getTempDir() / ("test_c_cpp_make_" & name)
  writeProject(scratch, toolList)
  defer: removeDir(scratch)
  make_convention.cCppMakeConvention().recognize(
    scratch, dummyRequest(scratch))

suite "c-cpp-make recognition reads nativeBuildDeps":
  test "control: gcc and make in uses: are claimed":
    check claims("uses", "uses")

  test "gcc and make in nativeBuildDeps: are claimed":
    check claims("native_build_deps", "nativeBuildDeps")
