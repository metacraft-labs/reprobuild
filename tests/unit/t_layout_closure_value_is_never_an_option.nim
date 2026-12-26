## A ``--closure`` value of ``repro graph --view=sections|duplication``
## reaches ``nix-store -qR`` as an absolute path, so a value that starts
## with ``-`` names a file and is never parsed as a nix-store option
## (``layout_views.nixClosurePaths``).
##
## WHY. The value is the invoking user's own argument, so this is no
## privilege boundary, but ``nix-store -qR --version`` printed nix-store's
## version, which the view then listed as a store path of the closure.
##
## WHAT THIS CHECKS:
##   * ``--version`` is looked up as ``<cwd>/--version``: no store path comes
##     back and the gap names that absolute path;
##   * the vacuity guard, where nix-store is on PATH: the closure of a real
##     store path (the one holding ``nix-store`` itself) lists that path, so
##     the call above really reached nix-store.
##
## NO MOCKS: the shipped function and the host's nix-store.

import std/[os, strutils, unittest]

import repro_cli_support/layout_views
import repro_test_support/reasoned_skip

suite "closure values":

  test "t_a_closure_value_starting_with_a_dash_is_a_path":
    var gaps: seq[string]
    let paths = nixClosurePaths("--version", gaps)
    checkpoint $paths & " " & $gaps
    check paths.len == 0
    check gaps.len == 1
    check absolutePath("--version") in gaps[0]

  test "t_a_real_store_path_has_its_closure_listed":
    # `findExe` follows symlinks: the file inside the store path.
    let nixStore = findExe("nix-store")
    if not nixStore.startsWith("/nix/store/"):
      skip("nix-store is not on PATH as a /nix/store path; the vacuity guard needs a real store path")
    else:
      var storePath = nixStore
      while storePath.parentDir != "/nix/store":
        storePath = storePath.parentDir
      var gaps: seq[string]
      let paths = nixClosurePaths(storePath, gaps)
      checkpoint storePath & " " & $gaps
      check gaps.len == 0
      check storePath in paths
