## The libc a nixpkgs compiler wrapper records for itself.
##
## A nixpkgs cc-wrapper (and the binutils-wrapper it propagates) writes the
## store path of the libc it compiles and links against to
## ``nix-support/orig-libc``. The wrapper passes that libc to its own compiler
## and linker on every call: ``-B<libc>/lib`` through ``libc-crt1-cflags`` and
## ``-L<libc>/lib`` through the binutils wrapper's ``libc-ldflags``
## (https://github.com/NixOS/nixpkgs/blob/master/pkgs/build-support/cc-wrapper/default.nix,
## https://github.com/NixOS/nixpkgs/blob/master/pkgs/build-support/bintools-wrapper/default.nix).
##
## So this libc is the wrapper's private business. Placed on ``LIBRARY_PATH``,
## it is consulted by every compiler an action runs, including a host ``gcc``
## that keeps its own dynamic loader: that compiler then links against the Nix
## libc, and the binary fails on the host's older libc at run time
## (``version `GLIBC_2.xx' not found``). Readers here exist for the consumers
## that need the recorded libc for another purpose (install normalization, and
## the engine's check that refuses the libc on the shared link channel). Both
## the tool catalog and the build engine read it, and the engine does not
## import the catalog, so the reader lives here.

import std/[os, strutils]

from ./paths import extendedPath

const NixWrapperLibcManifest* = "orig-libc"
  ## The ``nix-support`` file in which a nixpkgs cc-wrapper or
  ## binutils-wrapper records the store path of its libc.

proc nixCompilerWrapperLibcs*(storePaths: openArray[string]): seq[string] =
  ## The libc store paths that the Nix compiler and binutils wrappers among
  ## ``storePaths`` record in ``nix-support/orig-libc``, in discovery order,
  ## without duplicates. A recorded path that does not exist is skipped, and
  ## so is a manifest that cannot be read.
  for path in storePaths:
    let manifest = path / "nix-support" / NixWrapperLibcManifest
    if not fileExists(extendedPath(manifest)):
      continue
    let text =
      try: readFile(extendedPath(manifest))
      except IOError, OSError: continue
    for candidate in text.splitWhitespace:
      if dirExists(extendedPath(candidate)) and candidate notin result:
        result.add(candidate)

proc nixCompilerWrapperLibcDirs*(storePaths: openArray[string]): seq[string] =
  ## The library directories (``lib``, ``lib64``, those that exist) of the
  ## libcs that the Nix wrappers among ``storePaths`` record
  ## (``nixCompilerWrapperLibcs``).
  for libc in nixCompilerWrapperLibcs(storePaths):
    for leaf in ["lib", "lib64"]:
      let dir = libc / leaf
      if dirExists(extendedPath(dir)) and dir notin result:
        result.add(dir)

const NixWrapperOrigCcManifest* = "orig-cc"
  ## The ``nix-support`` file in which a nixpkgs cc-wrapper records the store
  ## path of the compiler it wraps. Every cc-wrapper writes it
  ## (https://github.com/NixOS/nixpkgs/blob/master/pkgs/build-support/cc-wrapper/default.nix),
  ## and the compiler package it wraps (``clang-unwrapped``, ``gcc-unwrapped``)
  ## has no ``nix-support/orig-cc`` of its own.

const NixCCompilerDriverNames* = ["cc", "c++", "clang", "clang++", "gcc", "g++"]
  ## The executable names a recipe declares in ``uses:`` to get a C or C++
  ## compiler driver. Only these are checked by
  ## ``unwrappedNixCompilerStoreEntry``'s callers: a tool like ``clang-format``
  ## lives in the same unwrapped store entry and runs fine from it.

proc unwrappedNixCompilerStoreEntry*(path, storeDir: string): string =
  ## The store entry (``<storeDir>/<hash>-<name>``) holding ``path``, when
  ## ``path`` -- after following every symlink -- is an executable inside a
  ## Nix store entry that is NOT a cc-wrapper; "" otherwise (not in the store,
  ## or in a wrapper).
  ##
  ## An unwrapped Nix compiler (``/nix/store/…-clang-21.1.7/bin/clang``, the
  ## ``clang-unwrapped`` a dev shell gets from listing ``libclang`` whole)
  ## injects no libc, crt or SDK paths: the wrapper does that, through the
  ## ``nix-support`` flag files it reads on every call. Its ``bin/`` has no
  ## ``cc`` either, and rustc runs its linker as ``cc`` by bare name. So it
  ## cannot be anyone's C compiler, and the caller refuses it by name instead
  ## of letting a compile or link fail at a distance (cargo's "linker `cc`
  ## not found" in every build script, naming neither the compiler nor the
  ## directory it came from).
  ##
  ## The symlinks are followed first because a profile or ``buildEnv``
  ## (``…-profile/bin/clang``) is a farm of links into the real entries: the
  ## entry that decides is the one holding the file the link ends at. A
  ## wrapper's ``bin/clang`` is a script inside the wrapper's own entry, so it
  ## resolves to that entry, which carries ``nix-support/orig-cc``.
  if storeDir.len == 0 or path.len == 0:
    return ""
  var real = path
  try:
    real = expandFilename(extendedPath(path))
  except OSError:
    return ""
  # The store directory is resolved too, so a store reached through a
  # symlinked directory still prefixes the resolved executable.
  var store = storeDir
  try:
    store = expandFilename(extendedPath(storeDir))
  except OSError:
    discard
  let prefix = store & "/"
  if not real.startsWith(prefix):
    return ""
  let rest = real[prefix.len .. ^1]
  let slash = rest.find('/')
  if slash <= 0:
    return ""
  let entry = prefix & rest[0 ..< slash]
  if fileExists(extendedPath(entry / "nix-support" / NixWrapperOrigCcManifest)):
    return ""
  entry
