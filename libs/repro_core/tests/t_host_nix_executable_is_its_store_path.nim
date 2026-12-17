## `hostNixExecutable` names the host's Nix by its real path, the file the
## kernel executes, however the `nix` on `PATH` reaches it.
##
## Edge-Derived-Identities.md §5.3, the amendment "the `nix-eval` edge as
## built", item 2: "the host's Nix runs, resolved to its real `/nix/store`
## path", and the engine accepts a pure flake's `nix-eval` edge only when
## "its image is the host's Nix, a `/nix/store` path". A multi-user install
## puts `/nix/var/nix/profiles/default/bin` on `PATH`, and on a host whose
## default profile is a LINK TO THE PACKAGE DIRECTORY (the Determinate Nix
## installer's layout; measured on the fleet's Linux host, where
## `/nix/var/nix/profiles/default/bin/nix` is a regular file reached through
## two directory links) no component of `bin/nix` itself is a link. Following
## only a link in the last component (`os.findExe`'s `followSymlinks`) then
## kept the profile path, every pure flake's edge named Nix outside the
## store, and the engine refused its own edge as "not the pure-flake edge".
##
## The cases build that shape in a temporary directory: a package directory
## holding `bin/nix` as a regular file, and a profile that links to the
## package. No Nix is run, so the cases run on every host.
##
## MOCK POLICY -- NO MOCKS. The resolution reads the real filesystem through
## the real `PATH` lookup; the "Nix" is an executable file that is never run.

import std/[os, strutils, tempfiles, unittest]

import repro_core/nix_store_roots
import repro_test_support/reasoned_skip

const NotPosixReason = "[platform N/A] Nix runs on POSIX hosts only; there is " &
  "no host Nix to resolve"

when defined(posix):
  proc withPath(path: string; body: proc ()) =
    ## Run `body` with `PATH` set to `path` alone and no
    ## `REPRO_FOREIGN_ENV_NIX`, both restored afterwards.
    let savedPath = getEnv("PATH")
    let hadForeign = existsEnv("REPRO_FOREIGN_ENV_NIX")
    let savedForeign = getEnv("REPRO_FOREIGN_ENV_NIX")
    putEnv("PATH", path)
    delEnv("REPRO_FOREIGN_ENV_NIX")
    try:
      body()
    finally:
      putEnv("PATH", savedPath)
      if hadForeign:
        putEnv("REPRO_FOREIGN_ENV_NIX", savedForeign)

  proc makePackage(root: string): string =
    ## A package directory whose `bin/nix` is a regular executable file.
    result = root / "store" / "0000000000000000000000000000000-nix-2.34.8"
    createDir(result / "bin")
    writeFile(result / "bin" / "nix", "#!/bin/sh\nexit 0\n")
    setFilePermissions(result / "bin" / "nix",
      {fpUserRead, fpUserWrite, fpUserExec})

suite "hostNixExecutable resolves to the real file":
  var root: string
  setup:
    # Resolved itself, so that a temporary directory under a link (macOS's
    # `/var` -> `/private/var`) does not stand in for the defect.
    root = expandFilename(createTempDir("repro-host-nix-", ""))
  teardown:
    removeDir(root)

  test "a nix reached through a linked profile DIRECTORY is the package's file":
    when not defined(posix):
      skip(NotPosixReason)
    else:
      let package = makePackage(root)
      # The default profile's shape: links to the package directory, two
      # deep as on the measured host, with `bin/nix` itself not a link.
      createSymlink(package, root / "profile-1-link")
      createSymlink(root / "profile-1-link", root / "default")
      let onPath = root / "default" / "bin" / "nix"
      check fileExists(onPath)
      check not symlinkExists(onPath)
      withPath(root / "default" / "bin", proc () =
        let found = hostNixExecutable()
        check found == package / "bin" / "nix"
        check not found.startsWith(root / "default")
        # Without `followSymlinks`, the name on PATH is kept (a caller
        # that must keep `argv[0]` asks for this).
        check hostNixExecutable(followSymlinks = false) == onPath)

  test "a nix whose bin DIRECTORY is a link, two profile links deep, is the package's file":
    when not defined(posix):
      skip(NotPosixReason)
    else:
      # The measured fleet host, exactly: `default` -> `per-user/root/profile`
      # -> `profile-1-link`, a real directory whose `bin` entry links to the
      # package's `bin`, where `nix` is a regular file. The link is in a
      # MIDDLE component, and the final file is not a link.
      let package = makePackage(root)
      let generation = root / "profiles" / "profile-1-link"
      createDir(generation)
      createSymlink(package / "bin", generation / "bin")
      createDir(root / "profiles" / "per-user" / "root")
      createSymlink(generation, root / "profiles" / "per-user" / "root" / "profile")
      createSymlink(root / "profiles" / "per-user" / "root" / "profile",
        root / "profiles" / "default")
      let onPath = root / "profiles" / "default" / "bin" / "nix"
      check fileExists(onPath)
      check not symlinkExists(onPath)
      check symlinkExists(generation / "bin")
      withPath(root / "profiles" / "default" / "bin", proc () =
        check hostNixExecutable() == package / "bin" / "nix")

  test "a store that is itself a link keeps its name; the path inside is resolved":
    when not defined(posix):
      skip(NotPosixReason)
    else:
      # A host whose store lives on another volume: the store directory
      # (here `NIX_STORE_DIR`, `/nix/store` on a real host) links elsewhere.
      # Resolving every link would leave the store's name, and the engine
      # accepts only a Nix named under it; the name must be kept while the
      # profile links in front of it are still resolved.
      let volume = root / "volume" / "store"
      let package = volume / "0000000000000000000000000000000-nix-2.34.8"
      createDir(package / "bin")
      writeFile(package / "bin" / "nix", "#!/bin/sh\nexit 0\n")
      setFilePermissions(package / "bin" / "nix",
        {fpUserRead, fpUserWrite, fpUserExec})
      let store = root / "store"
      createSymlink(volume, store)
      let inStore = store / lastPathPart(package)
      createSymlink(inStore, root / "default")
      let hadStoreDir = existsEnv("NIX_STORE_DIR")
      let savedStoreDir = getEnv("NIX_STORE_DIR")
      putEnv("NIX_STORE_DIR", store)
      try:
        withPath(root / "default" / "bin", proc () =
          check hostNixExecutable() == inStore / "bin" / "nix")
        check storeNamedExecutable(root / "default" / "bin" / "nix", store) ==
          inStore / "bin" / "nix"
        # Outside any store it is the resolved file, not renamed.
        check storeNamedExecutable(root / "default" / "bin" / "nix",
          root / "elsewhere") == package / "bin" / "nix"
      finally:
        if hadStoreDir: putEnv("NIX_STORE_DIR", savedStoreDir)
        else: delEnv("NIX_STORE_DIR")

  test "a nix that is itself a link is still followed to the package's file":
    # The NixOS shape, the control: `/run/current-system/sw/bin/nix` is
    # itself a link, which `os.findExe` already followed.
    when not defined(posix):
      skip(NotPosixReason)
    else:
      # A `nix-env` / `nix profile` profile: `bin/nix` links to the package.
      let package = makePackage(root)
      createDir(root / "env" / "bin")
      createSymlink(package / "bin" / "nix", root / "env" / "bin" / "nix")
      withPath(root / "env" / "bin", proc () =
        check hostNixExecutable() == package / "bin" / "nix")

  test "an explicit nix and REPRO_FOREIGN_ENV_NIX are kept as given":
    when not defined(posix):
      skip(NotPosixReason)
    else:
      # A test interposes a counting wrapper by these; it is not resolved.
      let package = makePackage(root)
      createSymlink(package, root / "default")
      let named = root / "default" / "bin" / "nix"
      check hostNixExecutable(named) == named
      withPath("", proc () =
        putEnv("REPRO_FOREIGN_ENV_NIX", named)
        try:
          check hostNixExecutable() == named
        finally:
          delEnv("REPRO_FOREIGN_ENV_NIX"))

  test "no nix on PATH is the empty string":
    when not defined(posix):
      skip(NotPosixReason)
    else:
      createDir(root / "empty")
      withPath(root / "empty", proc () =
        check hostNixExecutable() == "")
