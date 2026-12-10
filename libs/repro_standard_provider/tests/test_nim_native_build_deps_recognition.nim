## A package that cross-builds declares its build tools in
## ``nativeBuildDeps:``, because a cross build refuses a tool in ``uses:``. The
## Nim convention's recognition must read both lists, so a package declaring
## its compiler (``nim``) in ``nativeBuildDeps:`` is claimed exactly like one
## declaring it in ``uses:``. The control is the same package with it in
## ``uses:``.
##
## Recognition also probes PATH for ``nim``; a stub answers the probe, so the
## result does not depend on what the host has installed. Nothing runs the
## stub.
import std/[os, unittest]
import repro_provider_runtime
import repro_standard_provider/conventions/nim as nim_convention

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
  writeFile(scratch / "src" / "hello.nim", "echo \"hello\"\n")
  writeFile(scratch / "reprobuild.nim",
    "import repro_project_dsl\n" &
    "package crossHello:\n" &
    "  " & toolList & ":\n" &
    "    \"nim >=2.2\"\n" &
    "\n" &
    "  executable hello:\n" &
    "    discard\n")

proc putStubToolsOnPath(dir: string) =
  ## Prepend ``dir`` holding a stub for each tool recognition probes.
  if dirExists(dir): removeDir(dir)
  createDir(dir)
  for tool in ["nim"]:
    when defined(windows):
      writeFile(dir / (tool & ".cmd"), "@exit /b 1\r\n")
    else:
      writeFile(dir / tool, "#!/bin/sh\nexit 1\n")
      setFilePermissions(dir / tool,
        {fpUserRead, fpUserWrite, fpUserExec})
  putEnv("PATH", dir & $PathSep & getEnv("PATH"))

proc claims(name, toolList: string): bool =
  let scratch = getTempDir() / ("test_nim_" & name)
  writeProject(scratch, toolList)
  defer: removeDir(scratch)
  let stubDir = getTempDir() / ("test_nim_stub_bin_" & name)
  let savedPath = getEnv("PATH")
  putStubToolsOnPath(stubDir)
  defer:
    putEnv("PATH", savedPath)
    removeDir(stubDir)
  nim_convention.nimConvention().recognize(
    scratch, dummyRequest(scratch))

suite "nim recognition reads nativeBuildDeps":
  test "control: nim in uses: is claimed":
    check claims("uses", "uses")

  test "nim in nativeBuildDeps: is claimed":
    check claims("native_build_deps", "nativeBuildDeps")

  test "a package's declared tools list nativeBuildDeps: first":
    let tools = nim_convention.extractPackageUses(
      "package crossHello:\n" &
      "  uses:\n" &
      "    \"gcc >=11\"\n" &
      "    \"nim >=2.2\"\n" &
      "  nativeBuildDeps: [\"nim >=2.2\", \"zig\"]\n" &
      "\n" &
      "  executable hello:\n" &
      "    discard\n")
    check tools.len == 1
    check nim_convention.packageUsesToken(tools, "crossHello") ==
      @["nim", "zig", "gcc"]
