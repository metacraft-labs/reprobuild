## Path mode refuses a C compiler driver that resolves to an unwrapped Nix
## compiler.
##
## The defect: a dev shell that listed `libclang` whole propagated the
## UNWRAPPED clang (`/nix/store/…-clang-21.1.7/bin`, no `cc`) ahead of the
## wrapper. Path mode took the first `clang` on PATH, and the cargo edge then
## failed in every build script with cargo's "linker `cc` not found", far from
## the cause and without naming it.
##
## Not a mock: the store is a real directory tree laid out exactly as nixpkgs
## lays out the two packages (the unwrapped `bin/clang -> clang-21` symlink
## with no `nix-support/`; the wrapper's script `bin/clang`, `bin/cc` and
## `nix-support/orig-cc`), and `NIX_STORE_DIR` points the resolver at it, as
## Nix itself honours that variable. Only the store's location is substituted
## -- this host's real store holds whichever compilers happen to be there, and
## the test must not depend on that. The executables are shell scripts that
## answer a version probe, because the resolver probes what it finds; whether
## the file is ELF or a script is not what the check keys on.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, strutils, tempfiles, unittest]

import repro_interface_artifacts
import repro_tool_profiles
import repro_test_support/process_fixtures

proc writeExe(path, versionOutput: string) =
  createDir(path.parentDir)
  writeFile(path, "#!/bin/sh\necho '" & versionOutput & "'\n")
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec,
    fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})

proc compilerUse(name: string): InterfaceToolUse =
  InterfaceToolUse(packageSelector: name, executableName: name,
    rawConstraint: name)

proc pathModeProfile(useDef: InterfaceToolUse;
                     pathValue, store: string): PathOnlyToolProfile =
  ## The profile the build's own path-mode resolution produces.
  let artifact = ProjectInterfaceArtifact(projectInterface: ProjectInterface(
    projectName: "unwrapped-cc-fixture", packageName: "unwrapped-cc-fixture",
    toolUses: @[useDef]))
  let identity = toolBuildIdentity(artifact, tpmPathOnly,
    pathValue = pathValue, storeRoot = store)
  require identity.profiles.len == 1
  identity.profiles[0]

type Fixture = object
  root, nixStore, toolStore: string
  unwrapped, unwrappedBin: string   # …-clang-21.1.7 and its bin/
  wrapper, wrapperBin: string       # …-clang-wrapper-21.1.7 and its bin/
  gccUnwrappedBin: string           # …-gcc-14.3.0/bin
  profileToWrapperBin: string       # a buildEnv linking the wrapper's clang
  profileToUnwrappedBin: string     # a buildEnv linking the unwrapped clang
  hostBin: string                   # a clang outside any store

proc makeFixture(): Fixture =
  result.root = createTempDir("repro-unwrapped-cc-", "")
  releaseDirAtProcessExit(result.root)
  result.nixStore = result.root / "nix" / "store"
  result.toolStore = result.root / "tool-store"
  let clangVersion = "clang version 21.1.7"

  result.unwrapped = result.nixStore /
    "0aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-clang-21.1.7"
  result.unwrappedBin = result.unwrapped / "bin"
  writeExe(result.unwrappedBin / "clang-21", clangVersion)
  createSymlink("clang-21", result.unwrappedBin / "clang")
  writeExe(result.unwrappedBin / "clang++", clangVersion)
  writeExe(result.unwrappedBin / "clang-format", clangVersion)

  result.wrapper = result.nixStore /
    "0bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-clang-wrapper-21.1.7"
  result.wrapperBin = result.wrapper / "bin"
  for name in ["clang", "clang++", "cc", "c++"]:
    writeExe(result.wrapperBin / name, clangVersion)
  createDir(result.wrapper / "nix-support")
  writeFile(result.wrapper / "nix-support" / "orig-cc", result.unwrapped)

  result.gccUnwrappedBin = result.nixStore /
    "0ccccccccccccccccccccccccccccccc-gcc-14.3.0" / "bin"
  writeExe(result.gccUnwrappedBin / "gcc", "gcc (GCC) 14.3.0")

  result.profileToWrapperBin = result.nixStore /
    "0ddddddddddddddddddddddddddddddd-profile" / "bin"
  createDir(result.profileToWrapperBin)
  createSymlink(result.wrapperBin / "clang",
    result.profileToWrapperBin / "clang")

  result.profileToUnwrappedBin = result.nixStore /
    "0fffffffffffffffffffffffffffffff-profile" / "bin"
  createDir(result.profileToUnwrappedBin)
  createSymlink(result.unwrappedBin / "clang",
    result.profileToUnwrappedBin / "clang")

  result.hostBin = result.root / "usr" / "bin"
  writeExe(result.hostBin / "clang", clangVersion)

proc refusal(useDef: InterfaceToolUse; pathValue: string;
             fx: Fixture): string =
  ## The message path mode refuses ``useDef`` with, through the build's
  ## resolution; "" and a failed check when it is taken instead.
  try:
    let profile = pathModeProfile(useDef, pathValue, fx.toolStore)
    checkpoint("expected a refusal, got " & profile.resolvedExecutablePath)
    check false
  except UnwrappedNixCompilerOnPath as err:
    result = err.msg
  checkpoint("message: " & result)

when defined(posix):
  suite "path mode refuses an unwrapped Nix compiler":
    setup:
      let fx = makeFixture()
      let savedStoreDir = getEnv("NIX_STORE_DIR")
      let hadStoreDir = existsEnv("NIX_STORE_DIR")
      let savedCacheDisable = getEnv("REPRO_CACHE_DISABLE")
      putEnv("NIX_STORE_DIR", fx.nixStore)
      putEnv("REPRO_CACHE_DISABLE", "1")

    teardown:
      if hadStoreDir: putEnv("NIX_STORE_DIR", savedStoreDir)
      else: delEnv("NIX_STORE_DIR")
      if savedCacheDisable.len > 0:
        putEnv("REPRO_CACHE_DISABLE", savedCacheDisable)
      else:
        delEnv("REPRO_CACHE_DISABLE")

    test "the issue's PATH: the unwrapped clang ahead of the wrapper is refused by name":
      # The dev shell's order at codetracer-ruby-recorder 63645d0: the
      # unwrapped clang's bin/ (propagated by libclang's dev output) first.
      let pathValue = fx.unwrappedBin & $PathSep & fx.wrapperBin
      let message = refusal(compilerUse("clang"), pathValue, fx)
      check (fx.unwrappedBin / "clang") in message   # where it resolved
      check fx.unwrapped in message                  # the store entry
      check "unwrapped Nix compiler" in message      # what it is
      check "no `cc`" in message                     # why cargo would fail
      check "clang-wrapper-*" in message             # what to use instead
      check "ahead of it on PATH" in message         # the remedy
      check "libclang" in message                    # the usual cause
      check "--tool-provisioning=path takes tools from PATH only" in message

    test "the direct resolver refuses it too":
      expect UnwrappedNixCompilerOnPath:
        discard resolvePathOnlyTool(compilerUse("clang"), fx.unwrappedBin)

    test "a C++ driver and an unwrapped gcc are refused the same way":
      check (fx.unwrappedBin / "clang++") in
        refusal(compilerUse("clang++"), fx.unwrappedBin, fx)
      check (fx.gccUnwrappedBin / "gcc") in
        refusal(compilerUse("gcc"), fx.gccUnwrappedBin, fx)

    test "a profile link that ends in the unwrapped entry is refused":
      let message = refusal(compilerUse("clang"), fx.profileToUnwrappedBin, fx)
      check (fx.profileToUnwrappedBin / "clang") in message
      check fx.unwrapped in message

    test "a profile sidecar naming the unwrapped clang is refused":
      let sidecarBin = fx.root / "sidecar" / "bin"
      createDir(sidecarBin)
      writeFile(sidecarBin / "clang.repro-tool-profile",
        "resolvedExecutablePath=" & (fx.unwrappedBin / "clang") & "\n")
      check (fx.unwrappedBin / "clang") in
        refusal(compilerUse("clang"), sidecarBin, fx)

    test "controls: the wrapper, a link to it, a host clang and clang-format are taken":
      # The wrapper first on PATH: what the dev shell should have produced.
      let wrapped = pathModeProfile(compilerUse("clang"),
        fx.wrapperBin & $PathSep & fx.unwrappedBin, fx.toolStore)
      check wrapped.resolvedExecutablePath == fx.wrapperBin / "clang"
      check wrapped.installMethod == "path"
      check pathModeProfile(compilerUse("cc"), fx.wrapperBin,
        fx.toolStore).resolvedExecutablePath == fx.wrapperBin / "cc"
      # A buildEnv whose clang links to the wrapper.
      check pathModeProfile(compilerUse("clang"), fx.profileToWrapperBin,
        fx.toolStore).resolvedExecutablePath ==
          fx.profileToWrapperBin / "clang"
      # A compiler outside the store is not a Nix compiler at all.
      check pathModeProfile(compilerUse("clang"), fx.hostBin,
        fx.toolStore).resolvedExecutablePath == fx.hostBin / "clang"
      # Not a compiler driver: runs fine from the unwrapped entry.
      check pathModeProfile(compilerUse("clang-format"), fx.unwrappedBin,
        fx.toolStore).resolvedExecutablePath ==
          fx.unwrappedBin / "clang-format"
