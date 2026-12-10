## A package that cross-builds declares its build tools in
## ``nativeBuildDeps:``, because a cross build refuses a tool in ``uses:``. The
## Ruby Bundler convention's recognition must read both lists, so a package
## declaring its interpreter (``ruby``) in ``nativeBuildDeps:`` is claimed
## exactly like one declaring it in ``uses:``. The control is the same package
## with it in ``uses:``.
##
## Recognition also probes PATH for ``ruby`` and ``bundle``; a stub answers the
## probe, so the result does not depend on what the host has installed. Nothing
## runs the stub.
import std/[os, unittest]
import repro_provider_runtime
import repro_standard_provider/conventions/ruby_bundler as ruby_convention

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
  writeFile(scratch / "bin" / "hello.rb", "puts 'hello'\n")
  writeFile(scratch / "Gemfile", "source 'https://rubygems.org'\n")
  writeFile(scratch / "Gemfile.lock",
    "GEM\n" &
    "  remote: https://rubygems.org/\n" &
    "  specs:\n" &
    "\n" &
    "PLATFORMS\n" &
    "  ruby\n" &
    "\n" &
    "DEPENDENCIES\n")
  writeFile(scratch / "reprobuild.nim",
    "import repro_project_dsl\n" &
    "package crossHello:\n" &
    "  " & toolList & ":\n" &
    "    \"ruby >=3.0\"\n" &
    "\n" &
    "  executable hello:\n" &
    "    discard\n")

proc putStubToolsOnPath(dir: string) =
  ## Prepend ``dir`` holding a stub for each tool recognition probes.
  if dirExists(dir): removeDir(dir)
  createDir(dir)
  for tool in ["ruby", "bundle"]:
    when defined(windows):
      writeFile(dir / (tool & ".cmd"), "@exit /b 1\r\n")
    else:
      writeFile(dir / tool, "#!/bin/sh\nexit 1\n")
      setFilePermissions(dir / tool,
        {fpUserRead, fpUserWrite, fpUserExec})
  putEnv("PATH", dir & $PathSep & getEnv("PATH"))

proc claims(name, toolList: string): bool =
  let scratch = getTempDir() / ("test_ruby_bundler_" & name)
  writeProject(scratch, toolList)
  defer: removeDir(scratch)
  let stubDir = getTempDir() / ("test_ruby_bundler_stub_bin_" & name)
  let savedPath = getEnv("PATH")
  putStubToolsOnPath(stubDir)
  defer:
    putEnv("PATH", savedPath)
    removeDir(stubDir)
  ruby_convention.rubyBundlerConvention().recognize(
    scratch, dummyRequest(scratch))

suite "ruby-bundler recognition reads nativeBuildDeps":
  test "control: ruby in uses: is claimed":
    check claims("uses", "uses")

  test "ruby in nativeBuildDeps: is claimed":
    check claims("native_build_deps", "nativeBuildDeps")
