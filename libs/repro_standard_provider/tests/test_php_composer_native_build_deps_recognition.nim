## A package that cross-builds declares its build tools in
## ``nativeBuildDeps:``, because a cross build refuses a tool in ``uses:``. The
## PHP Composer convention's recognition must read both lists, so a package
## declaring its interpreter (``php``) in ``nativeBuildDeps:`` is claimed
## exactly like one declaring it in ``uses:``. The control is the same package
## with it in ``uses:``.
##
## Recognition also probes PATH for ``php`` and ``composer``; a stub answers
## the probe, so the result does not depend on what the host has installed.
## Nothing runs the stub.
import std/[os, unittest]
import repro_provider_runtime
import repro_standard_provider/conventions/php_composer as php_convention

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
  createDir(scratch / "bin")
  writeFile(scratch / "bin" / "hello.php",
    "<?php\n" &
    "echo \"hello\\n\";\n")
  writeFile(scratch / "composer.json",
    "{\n" &
    "  \"name\": \"example/hello\",\n" &
    "  \"type\": \"project\",\n" &
    "  \"require\": {\"php\": \">=8.0\"}\n" &
    "}\n")
  writeFile(scratch / "composer.lock",
    "{\n" &
    "  \"content-hash\": \"00000000000000000000000000000000\",\n" &
    "  \"packages\": [],\n" &
    "  \"packages-dev\": []\n" &
    "}\n")
  writeFile(scratch / "reprobuild.nim",
    "import repro_project_dsl\n" &
    "package crossHello:\n" &
    "  " & toolList & ":\n" &
    "    \"php >=8.0\"\n" &
    "\n" &
    "  executable hello:\n" &
    "    discard\n")

proc putStubToolsOnPath(dir: string) =
  ## Prepend ``dir`` holding a stub for each tool recognition probes.
  if dirExists(dir): removeDir(dir)
  createDir(dir)
  for tool in ["php", "composer"]:
    when defined(windows):
      writeFile(dir / (tool & ".cmd"), "@exit /b 1\r\n")
    else:
      writeFile(dir / tool, "#!/bin/sh\nexit 1\n")
      setFilePermissions(dir / tool,
        {fpUserRead, fpUserWrite, fpUserExec})
  putEnv("PATH", dir & $PathSep & getEnv("PATH"))

proc claims(name, toolList: string): bool =
  let scratch = getTempDir() / ("test_php_composer_" & name)
  writeProject(scratch, toolList)
  defer: removeDir(scratch)
  let stubDir = getTempDir() / ("test_php_composer_stub_bin_" & name)
  let savedPath = getEnv("PATH")
  putStubToolsOnPath(stubDir)
  defer:
    putEnv("PATH", savedPath)
    removeDir(stubDir)
  php_convention.phpComposerConvention().recognize(
    scratch, dummyRequest(scratch))

suite "php-composer recognition reads nativeBuildDeps":
  test "control: php in uses: is claimed":
    check claims("uses", "uses")

  test "php in nativeBuildDeps: is claimed":
    check claims("native_build_deps", "nativeBuildDeps")
