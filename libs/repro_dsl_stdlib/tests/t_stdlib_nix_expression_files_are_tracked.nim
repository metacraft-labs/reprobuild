## The stdlib Nix expressions' files are all tracked by git.
##
## Moved unchanged out of ``t_smoke_catalog_audit_m29.nim``, which runs in
## the pure-unit bundle ``bundle_repro_dsl_stdlib_catalogs_pure_unit``: this
## case asks git itself (``git check-ignore``) and so starts a process, which
## a test sharing that bundle's process must not do. Its suite name is kept,
## so the case keeps its qualified name.

import std/[os, osproc, strutils, unittest]

import repro_test_support/reasoned_skip

const
  PackagesRel = "libs" / "repro_dsl_stdlib" / "src" / "repro_dsl_stdlib" /
    "packages"

proc repoRoot(): string =
  ## Locate the reprobuild repo root by walking up from this test
  ## file's location until we hit the directory that contains both
  ## ``libs/`` and ``apps/``. The test file lives at
  ## ``libs/repro_dsl_stdlib/tests/`` so ``../../..`` is the answer on
  ## the canonical layout, but resolve dynamically to stay robust against
  ## relocations.
  result = currentSourcePath.parentDir
  for _ in 0 ..< 8:
    if dirExists(result / "libs") and dirExists(result / "apps"):
      return result
    result = result.parentDir
  raiseAssert("could not locate reprobuild repo root from " & currentSourcePath)

proc packagesDir(): string =
  repoRoot() / PackagesRel

suite "M29 Part B — catalog audit":
  test "every file of a stdlib Nix expression is tracked, not git-ignored":
    # `.gitignore` ignores everything under `libs/*/src/` that it does not
    # re-allow by extension. An expression's own files beside its
    # `default.nix` (the patches `nix/nim-2.2.10` applies, for instance)
    # then evaluate and build in the checkout that wrote them and are
    # silently left out of the commit, so every other checkout fails to
    # instantiate the package. Asked of git itself, so a new extension
    # cannot slip past a list kept here.
    let git = findExe("git")
    if git.len == 0 or not dirExists(repoRoot() / ".git") and
        not fileExists(repoRoot() / ".git"):
      skip("not a git checkout, or no git on PATH: nothing can be ignored")
    else:
      var files: seq[string] = @[]
      for path in walkDirRec(packagesDir() / "nix"):
        files.add(path.relativePath(repoRoot()))
      check files.len > 0
      # `check-ignore` names every ignored path it is given and exits 0 when
      # it names one, 1 when it names none, 128 on an error.
      let (output, code) = execCmdEx(quoteShellCommand(
        @[git, "-C", repoRoot(), "check-ignore", "--no-index", "--"] & files))
      checkpoint "git check-ignore exit " & $code & ":\n" & output
      check code == 1
      check output.strip().len == 0
