## A foreign project's DSL compile finds `shm_gset`.
##
## WHY. `repro_local_store/action_index` imports `shm_gset` directly, so every
## compile of a project's `repro.nim` reaches it through `repro_project_dsl`.
## Such a compile runs outside reprobuild's tree, where `config.nims` is not
## evaluated, and `consumerCompilePathFlags` replays its package paths. That
## replay did not list the package. With the environment allowlisted and no
## sibling checkout, interface extraction of any other project failed:
##
##   repro_local_store/action_index.nim(39, 8) Error: cannot open file: shm_gset
##
## (observed 2026-10-20 building reproos `unattended-iso` with reprobuild
## c89e624e54 built from a checkout).
##
## HOW. Both arms drive the real `consumerCompilePathFlags`. The first points
## the environment variable at a real marker tree and expects exactly that
## directory. The second removes the variable and uses a work dir with no
## `../nim-shm-gset` sibling, the shape of the allowlisted provider edge, and
## expects the source root captured when this library was built (the dev
## shell exports it), so the compile still resolves.
##
## Falsifiability: before the fix neither arm finds any `--path` holding
## `shm_gset.nim`.
##
## No mocks: real directories and the real flag assembly. The process
## environment is mutated and restored.

import std/[os, strutils, tempfiles, unittest]

import repro_interface_artifacts
import repro_test_support/reasoned_skip

proc pathsWithMarker(flags: seq[string]; marker: string): seq[string] =
  for flag in flags:
    if flag.startsWith("--path:"):
      let dir = flag["--path:".len .. ^1]
      if fileExists(dir / marker):
        result.add(dir)

const
  builtGset = static(getEnv("SHM_GSET_SRC"))

suite "consumer compile paths carry shm_gset":
  test "the environment variable is honoured":
    let root = createTempDir("shm-paths-", "")
    defer: removeDir(root)
    let gset = root / "gset"
    createDir(gset)
    writeFile(gset / "shm_gset.nim", "")
    let savedGset = getEnv("SHM_GSET_SRC")
    putEnv("SHM_GSET_SRC", gset)
    # The package is sibling-first (Unified-Locking-And-Hooks.md §13.5,
    # "The sources a recipe compile reads", amended 2026-11-22): a sibling
    # checkout at or ahead of the SDK's pin outranks the variable, exactly as
    # in `config.nims`. Pinning the package asks for the named tree
    # whatever siblings the host workspace carries.
    # Scoped to the package(s) under test with `REPRO_SIBLING_PINNED`, not the
    # global `REPRO_SIBLING_POLICY=pin`: the SDK here is the host checkout, so
    # a global `=pin` would also judge every OTHER host sibling (gosti, ...)
    # against its pin and refuse whenever one is merely ahead of it -- a
    # failure that follows the host workspace, not the code under test.
    let savedPolicy = getEnv("REPRO_SIBLING_POLICY")
    let savedPinned = getEnv("REPRO_SIBLING_PINNED")
    delEnv("REPRO_SIBLING_POLICY")
    putEnv("REPRO_SIBLING_PINNED", "SHM_GSET_SRC")
    defer:
      putEnv("SHM_GSET_SRC", savedGset)
      if savedPolicy.len > 0: putEnv("REPRO_SIBLING_POLICY", savedPolicy)
      else: delEnv("REPRO_SIBLING_POLICY")
      if savedPinned.len > 0: putEnv("REPRO_SIBLING_PINNED", savedPinned)
      else: delEnv("REPRO_SIBLING_PINNED")
    let flags = consumerCompilePathFlags(root / "work")
    check gset in pathsWithMarker(flags, "shm_gset.nim")

  test "a scrubbed environment beside no sibling falls back to the build pin":
    if builtGset.len == 0:
      skip("this test was compiled without SHM_GSET_SRC, " &
           "so the library has no build pin to fall back to")
    else:
      let root = createTempDir("shm-paths-", "")
      defer: removeDir(root)
      let savedGset = getEnv("SHM_GSET_SRC")
      delEnv("SHM_GSET_SRC")
      defer:
        putEnv("SHM_GSET_SRC", savedGset)
      let flags = consumerCompilePathFlags(root / "work")
      check pathsWithMarker(flags, "shm_gset.nim").len > 0
