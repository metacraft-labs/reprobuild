## ``repro lock refresh`` always writes the lock, so it declares no
## ``--write``.
##
## The lock specification decides it: a refresh is the explicit door that
## re-solves and records the lock, and ``--write`` belongs to ``repro lock
## solve`` and ``repro lock validate``, whose default is to write nothing.
## ``repro lock refresh --write`` is a usage error, exit 2, and writes
## nothing. The read-only check of whether the committed lock still matches
## a fresh solve is ``repro lock validate`` without ``--write``.
##
## The defect this guards against: the three verbs were declared from one
## shared flag set, so ``refresh`` advertised ``--write`` ("Write the solved
## lock") and ignored it. A reader who took the flag at its word ran
## ``repro lock refresh`` without it as a read-only check and had the
## committed lock rewritten each time.
##
## Drives the built ``build/bin/repro`` of this checkout against a fixture
## project that carries a ``repro.solver`` sidecar, the way
## ``t_lock_refresh_and_validate_without_building.nim`` does. No mocks: the
## real engine, the real parser generated from the real command-line
## description, the real solver and the real filesystem.
##
## Falsifiability: against a build whose ``refresh`` still declares
## ``--write``, the help check fails (``--write`` is listed) and the
## usage-error check fails (the command exits 0 and rewrites the lock). The
## positive controls keep the test from passing because a whole flag set or
## the write path disappeared: ``solve`` and ``validate`` still list
## ``--write``, ``solve --write`` still writes and a plain ``solve`` does not,
## and a plain refresh still writes.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, osproc, strutils, unittest]

const ReprobuildRepoRoot = currentSourcePath().parentDir().parentDir().parentDir()
  ## The reprobuild checkout root, from this source file's path, so the
  ## binary the test drives does not depend on the working directory.
const reproBinary = ReprobuildRepoRoot / "build/bin/repro".addFileExt(ExeExt)

const solverInputs = """
package app
versions: 0.1.0
depends: nim >=2.2.0 <3.0.0

package nim
versions: 2.2.0
"""

const newerNim = """

package nim
versions: 2.3.0
"""
  ## Appended to the inputs so a fresh solve no longer matches the lock: the
  ## lock records the inputs' digest, so any change to them makes it stale.

proc run(args: string): tuple[output: string, exitCode: int] =
  ## ``execCmdEx`` merges stderr into the output and runs no shell, so every
  ## argument is quoted by the caller.
  execCmdEx(quoteShell(reproBinary) & " " & args)

proc freshProject(name: string): string =
  ## A project whose committed lock was written by a plain refresh.
  result = getTempDir() / name & "-" & $getCurrentProcessId()
  removeDir(result)
  createDir(result)
  writeFile(result / "repro.solver", solverInputs)
  let (output, rc) = run("lock refresh " & quoteShell(result))
  checkpoint(output)
  doAssert rc == 0, "the fixture's first refresh failed:\n" & output
  doAssert fileExists(result / "repro.lock")

proc makeStale(dir: string) =
  writeFile(dir / "repro.solver", solverInputs & newerNim)

suite "repro lock refresh takes no --write":

  setup:
    # Not a skip: a missing binary would make every case pass vacuously or
    # be recorded as not run, and either hides the regression.
    require fileExists(reproBinary)

  test "refresh's help offers no --write; solve's and validate's do":
    let (refreshHelp, refreshRc) = run("lock refresh --help")
    checkpoint(refreshHelp)
    check refreshRc == 0
    check "--repin" in refreshHelp # the page is refresh's own
    check "--write" notin refreshHelp
    for verb in ["solve", "validate"]:
      let (help, rc) = run("lock " & verb & " --help")
      checkpoint(help)
      check rc == 0
      check "--write" in help

  test "refresh --write is a usage error and leaves the lock byte-identical":
    let dir = freshProject("refresh-no-write-flag")
    defer: removeDir(dir)
    makeStale(dir)
    let before = readFile(dir / "repro.lock")
    let (output, rc) = run("lock refresh --write " & quoteShell(dir))
    checkpoint(output)
    check rc == 2
    check "--write" in output
    check readFile(dir / "repro.lock") == before

  test "a plain refresh writes the stale lock":
    let dir = freshProject("refresh-writes")
    defer: removeDir(dir)
    makeStale(dir)
    let before = readFile(dir / "repro.lock")
    let (output, rc) = run("lock refresh " & quoteShell(dir))
    checkpoint(output)
    check rc == 0
    check "wrote" in output
    check readFile(dir / "repro.lock") != before

  test "solve writes only under --write":
    # `lockVerbInputsOf` reads `--write` only where a verb declares it, so
    # this guards against the flag being dropped from `solve`'s inputs too.
    let dir = freshProject("refresh-solve-write")
    defer: removeDir(dir)
    makeStale(dir)
    let before = readFile(dir / "repro.lock")
    let (plain, plainRc) = run("lock solve " & quoteShell(dir))
    checkpoint(plain)
    check plainRc == 0
    check readFile(dir / "repro.lock") == before
    let (written, writtenRc) = run("lock solve --write " & quoteShell(dir))
    checkpoint(written)
    check writtenRc == 0
    check "wrote" in written
    check readFile(dir / "repro.lock") != before

  test "validate without --write reports a stale lock and writes nothing":
    let dir = freshProject("refresh-validate-read-only")
    defer: removeDir(dir)
    makeStale(dir)
    let before = readFile(dir / "repro.lock")
    let (output, rc) = run("lock validate " & quoteShell(dir))
    checkpoint(output)
    check rc != 0
    check "INVALID" in output
    check readFile(dir / "repro.lock") == before
