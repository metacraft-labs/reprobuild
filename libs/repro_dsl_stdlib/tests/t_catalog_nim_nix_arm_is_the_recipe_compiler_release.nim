## The catalog's `nim` Nix arm provisions the Nim release recipe compilation
## requires (operator decision of 2026-11-24: Nim 2.2.10), built by the
## stdlib's canonical nixpkgs.
##
## The canonical nixpkgs snapshot carries Nim 2.2.4, whose generated C file
## names grow with a recipe's depth until the compile dies with
## `cannot open`. From 2026-11-24 the catalog therefore took `nixpkgs#nim`
## from the snapshot the engine's own Linux bootstrap uses for its Nim, which
## carries 2.2.10. That snapshot's Nim wrapper defaults `CC` to that
## snapshot's gcc over glibc 2.42, while every other catalog tool is glibc
## 2.40, so a library Nim built could not be preloaded into the action's own
## tools (`version 'GLIBC_ABI_DT_X86_64_PLT' not found`). The arm is now the stdlib expression `nix/nim-2.2.10`, which
## builds the same release with the canonical snapshot's own Nim recipe.
## `tests/integration/t_catalog_nim_backend_shares_the_catalog_glibc.nim`
## realizes it and runs what it builds; this file holds the declarations.
##
## No mocks: the real registered package definition and the real constants.
## Nothing is evaluated by Nix here.
import std/[os, strutils, unittest]

import repro_interface_artifacts
import repro_core/recipe_compiler_requirement
import repro_dsl_stdlib/nixpkgs_pin
import repro_dsl_stdlib/packages/nim
import repro_home_apply/package_catalog
import repro_tool_profiles

suite "catalog nim Nix arm":
  test "it is the stdlib's 2.2.10 expression over the canonical snapshot":
    let arms = profileToolUse("nim").useDef.nixProvisioning
    check arms.len == 1
    if arms.len != 1: return
    check arms[0].executablePath == "bin/nim"
    # Not `nixpkgs#nim` at another snapshot: its wrapper's backend compiler
    # would be that snapshot's.
    check not arms[0].selector.startsWith("nixpkgs#")
    check arms[0].nixpkgsRev.len == 0
    check arms[0].expressionFile.endsWith(
      "nix" / "nim-2.2.10" / "default.nix")
    check fileExists(arms[0].expressionFile)
    check arms[0].version == BootstrapNimVersion
    # The expression's flake locks the canonical snapshot, and its
    # `default.nix` imports the canonical `nixpkgs.nix`; the catalog audit
    # holds both for every stdlib expression. Here: the release it builds is
    # the one declared.
    let dir = arms[0].expressionFile.parentDir
    check readFile(dir / "flake.lock").contains(CanonicalNixpkgsRev)
    let package = readFile(dir / "package.nix")
    check ("version = \"" & BootstrapNimVersion & "\"") in package
    check "pkgs.nim-2_2.override" in package

  test "the bootstrap's release is the recipe compiler floor":
    check BootstrapNimVersion == RecipeCompilerMinimumVersion
