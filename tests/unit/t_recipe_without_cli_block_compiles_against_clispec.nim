## A recipe that declares no `cli:` block compiles against the clispec this
## checkout builds on.
##
## WHY. `repro_project_dsl` builds every `cli:` block on the clispec library,
## and it imports clispec whether or not a recipe has such a block: its own
## code calls clispec's generators (`cliModelTypeChecks` for
## `defineCliInterface`, `cliConfigTableCode` for a `cli:` block's
## configuration keys) in non-generic procs that are compiled with the module.
## So a change to those generators' signatures breaks the compile of EVERY
## recipe, including one that never mentions a command line. That happened
## with nim-cli-spec f1abde5 (the generators take a `CliLocatedModel`): the
## three-line `repro.nim` of a project that only declares a flake dev shell
## failed to compile with
##
##   repro_project_dsl/cli_extension.nim(603, 21) Error: type mismatch
##   Expression: cliModelTypeChecks(CliModel[ReproCliCommandExt,
##   ReproCliParamExt](commands: commands))
##
## and the pre-push gate, which compiles every recipe it locks, refused every
## push from a workspace whose nim-cli-spec sibling had that commit. The CS-M6
## tests compile recipes with a `cli:` block only, so they did not say that
## the breakage reaches a recipe without one.
##
## HOW. The fixture is a recipe of that shape (a package whose only statement
## is `devEnv: useFlakeDevShell()`). It is compiled with the real compiler
## from the repo root, so the repo-root `config.nims` chooses the clispec the
## way it does for every build of this checkout: the `../nim-cli-spec`
## sibling when it is at or ahead of the pin, else `$CLI_SPEC_SRC` (the pin
## the development shell exports).
##
## The compile is `nim c --compileOnly`, not `nim check`, for the reason
## `t_cs_m6_cli_model_type_checks_in_reprobuild_macros` gives: `nim check`
## does not run `gorgeEx`, so `config.nims` cannot compare a sibling with the
## pin. The compile is the subject of the test, so no build edge produces it.
##
## Falsifiability: against reprobuild d48c3e67b with nim-cli-spec 4b25b3f
## (which carries f1abde5) the compile fails with the error quoted above.
##
## No mocks: the real compiler runs on a real source file under this
## checkout, with the repo-root `config.nims` supplying the paths.

import std/[os, osproc, strutils, tempfiles, unittest]

const Fixture = "tests/unit/fixtures/recipe_without_cli_block/dev_env_only.nim"

proc repoRoot(): string =
  var dir = currentSourcePath().parentDir
  while not fileExists(dir / "repro_tests.nim"):
    let parent = dir.parentDir
    doAssert parent != dir, "cannot locate the reprobuild repository root"
    dir = parent
  dir

suite "a recipe without a cli: block compiles against clispec":
  test "a package that only declares a flake dev shell compiles":
    let root = repoRoot()
    let nim = findExe("nim")
    doAssert nim.len > 0, "no `nim` on PATH; this test runs the real compiler"
    createDir(root / "build")
    let dir = createTempDir("recipe-without-cli-", "", root / "build")
    defer: removeDir(dir)
    let cmd = quoteShell(nim) & " c --compileOnly --hints:off " &
      "--warnings:off --nimcache:" & quoteShell(dir / "nimcache") & " " &
      quoteShell(root / Fixture)
    checkpoint(cmd)
    let (output, exitCode) = execCmdEx(cmd, workingDir = root)
    checkpoint(output)
    check exitCode == 0
    check "Error:" notin output
