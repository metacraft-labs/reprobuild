## A package that cross-builds declares its build tools in
## ``nativeBuildDeps:``, because a cross build refuses a tool in ``uses:``. The
## Fortran direct convention's recognition must read both lists, so a package
## declaring its compiler (``gfortran``) in ``nativeBuildDeps:`` is claimed
## exactly like one declaring it in ``uses:``. The control is the same package
## with it in ``uses:``.
##
## Recognition also probes PATH for ``gfortran``; a stub answers the probe, so
## the result does not depend on what the host has installed. Nothing runs the
## stub.
import std/[os, unittest]
import repro_provider_runtime
import repro_standard_provider/conventions/fortran_direct as fortran_direct_convention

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
  writeFile(scratch / "hello" / "src" / "main.f90",
    "program hello\n" &
    "end program hello\n")
  writeFile(scratch / "reprobuild.nim",
    "import repro_project_dsl\n" &
    "package crossHello:\n" &
    "  " & toolList & ":\n" &
    "    \"gfortran\"\n" &
    "\n" &
    "  executable hello:\n" &
    "    discard\n")

proc putStubToolsOnPath(dir: string) =
  ## Prepend ``dir`` holding a stub for each tool recognition probes.
  if dirExists(dir): removeDir(dir)
  createDir(dir)
  for tool in ["gfortran"]:
    when defined(windows):
      writeFile(dir / (tool & ".cmd"), "@exit /b 1\r\n")
    else:
      writeFile(dir / tool, "#!/bin/sh\nexit 1\n")
      setFilePermissions(dir / tool,
        {fpUserRead, fpUserWrite, fpUserExec})
  putEnv("PATH", dir & $PathSep & getEnv("PATH"))

proc claims(name, toolList: string): bool =
  let scratch = getTempDir() / ("test_fortran_direct_" & name)
  writeProject(scratch, toolList)
  defer: removeDir(scratch)
  let stubDir = getTempDir() / ("test_fortran_direct_stub_bin_" & name)
  let savedPath = getEnv("PATH")
  putStubToolsOnPath(stubDir)
  defer:
    putEnv("PATH", savedPath)
    removeDir(stubDir)
  fortran_direct_convention.fortranDirectConvention().recognize(
    scratch, dummyRequest(scratch))

suite "fortran-direct recognition reads nativeBuildDeps":
  test "control: gfortran in uses: is claimed":
    check claims("uses", "uses")

  test "gfortran in nativeBuildDeps: is claimed":
    check claims("native_build_deps", "nativeBuildDeps")
