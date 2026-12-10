## The lock-file NAME registry, its diagnostics and the designation stack, at
## the edges the scenario tests do not reach.
##
## Each case pins one promise the `declarations` module states in its own doc
## comments:
##
##   * a PRIVATE declaration belongs to its owning package: it is visible to
##     that package only, does not collide with a same-named private one
##     elsewhere, and is neither listed nor suggested to anybody else;
##   * a duplicate workspace declaration is an error naming the first site,
##     while re-declaring a well-known name UPDATES it, so
##     `lockFile default, path = "…"` retargets the whole graph;
##   * the `in scope here:` listing and `repro lock list` are aligned,
##     carry the origin (a recorded site wins over `stdlib, predeclared`),
##     the committed path, and the description;
##   * the undeclared-name diagnostic quotes `file(line, column)` and offers a
##     case-insensitive Levenshtein `did you mean` inside a tight bound;
##   * the designation stack's top is the narrowest rung, popping restores the
##     outer one, and nothing designated means `""`, not `default`;
##   * an artifact designation outranks its package's default.
##
## ## Test-double policy: NO mocks, doubles, or fakes
##
## Every call below is the real registry, the real renderer and the real
## resolution the CLI and the DSL call.

import std/[strutils, tables, unittest]

import repro_lock_files

const
  TargetRuntime = "targetRuntime"
  Vendored = "vendoredZlib"

proc noBindings(): Table[string, string] = initTable[string, string]()

suite "lock-file names: private declarations belong to their package":

  setup:
    resetLockFileDeclarations()

  teardown:
    resetLockFileDeclarations()

  test "a private name is declared for its owner and for nobody else":
    discard declareLockFile(Vendored, ownerPackage = "libpng")
    check isDeclaredLockFile(Vendored, "libpng")
    check not isDeclaredLockFile(Vendored, "libjpeg")
    check not isDeclaredLockFile(Vendored)

  test "two packages may each declare the same private name":
    discard declareLockFile(Vendored, ownerPackage = "libpng")
    discard declareLockFile(Vendored, ownerPackage = "libjpeg")
    check isDeclaredLockFile(Vendored, "libpng")
    check isDeclaredLockFile(Vendored, "libjpeg")
    check not isDeclaredLockFile(Vendored, "zlib")

  test "another package's private name is neither listed nor suggested":
    discard declareLockFile(Vendored, ownerPackage = "libpng",
      description = "The zlib libpng vendors.")
    let diag = undeclaredLockFileDiagnostic("vendoredZlb", "", 0, 0,
      ownerPackage = "libjpeg")
    checkpoint(diag)
    check Vendored notin diag
    check suggestLockFileName("vendoredZlb", "libjpeg") == ""
    var listed = false
    for line in inScopeListingLines("libjpeg"):
      if Vendored in line: listed = true
    check not listed

  test "the owner sees its private name listed and suggested":
    discard declareLockFile(Vendored, ownerPackage = "libpng",
      description = "The zlib libpng vendors.")
    let diag = undeclaredLockFileDiagnostic("vendoredZlb", "", 0, 0,
      ownerPackage = "libpng")
    checkpoint(diag)
    check "did you mean `" & Vendored & "`?" in diag
    check "\n    " & Vendored & "  (declared)\n" in diag
    check suggestLockFileName("vendoredZlb", "libpng") == Vendored

suite "lock-file names: duplicates and the well-known names":

  setup:
    resetLockFileDeclarations()

  teardown:
    resetLockFileDeclarations()

  test "a second workspace declaration is an error naming the first site":
    discard declareLockFile(TargetRuntime, sourceFile = "workspace.nim",
      sourceLine = 16, sourceColumn = 3)
    var message = ""
    try:
      discard declareLockFile(TargetRuntime, sourceFile = "other.nim",
        sourceLine = 4)
    except LockFileError as e:
      message = e.msg
    checkpoint(message)
    check "duplicate lock file declaration `" & TargetRuntime & "`" in message
    check "already declared at workspace.nim:16" in message

  test "`lockFile default, path = …` retargets every unbound name":
    discard declareLockFile(DefaultLockFileName, path = "locks/aarch64.lock")
    check resolveLockFilePath(DefaultLockFileName, noBindings()) ==
      "locks/aarch64.lock"
    check resolveLockFilePath(HostToolsLockFileName, noBindings()) ==
      "locks/aarch64.lock"
    check lockFileDeclarations().len == predeclaredLockFiles().len

  test "re-declaring a well-known name with a path only keeps its description":
    discard declareLockFile(DefaultLockFileName, path = "locks/aarch64.lock")
    let stdlib = predeclaredLockFiles()[0].description
    check lockFileDeclarations()[0].description == stdlib
    check "(stdlib, predeclared)" in inScopeListingLines()[0]

  test "re-declaring with a description reports the workspace's site":
    discard declareLockFile(DefaultLockFileName, path = "locks/aarch64.lock",
      description = "Retargeted to aarch64.", sourceFile = "workspace.nim",
      sourceLine = 4, sourceColumn = 1)
    let first = inScopeListingLines()[0]
    checkpoint(first)
    check "(workspace.nim:4)" in first
    check "stdlib, predeclared" notin first
    check "Retargeted to aarch64." in first

  test "a reset drops the workspace's declarations and keeps the well-known":
    discard declareLockFile(TargetRuntime)
    check isDeclaredLockFile(TargetRuntime)
    resetLockFileDeclarations()
    check not isDeclaredLockFile(TargetRuntime)
    check lockFileDeclarations().len == 2
    check isDeclaredLockFile(DefaultLockFileName)
    check isDeclaredLockFile(HostToolsLockFileName)

suite "lock-file names: the in-scope listing and `repro lock list`":

  setup:
    resetLockFileDeclarations()
    discard declareLockFile(TargetRuntime, path = "locks/target.lock",
      description = "Everything we ship.\n\nPinned to the target graph.",
      sourceFile = "workspace.nim", sourceLine = 16)

  teardown:
    resetLockFileDeclarations()

  test "the in-scope listing aligns the origins under the longest name":
    let lines = inScopeListingLines()
    let pad = TargetRuntime.len - DefaultLockFileName.len
    check lines[0].startsWith("    default" & spaces(pad) &
      "  (stdlib, predeclared)\n")
    check lines[2].startsWith("    " & TargetRuntime & "  (workspace.nim:16)")

  test "the in-scope listing carries only the description's first line":
    let line = inScopeListingLines()[2]
    check line.endsWith("\n      Everything we ship.")
    check "Pinned to the target graph." notin line

  test "the listing prints the committed path and every description line":
    let text = lockFileListingText()
    checkpoint(text)
    check (TargetRuntime & "  (workspace.nim:16)\n" &
      "    path: locks/target.lock\n" &
      "    Everything we ship.\n" &
      "    Pinned to the target graph.\n") in text

  test "the listing skips a description's blank lines":
    check "    \n" notin lockFileListingText()

  test "the listing aligns the origins under the longest name":
    let pad = TargetRuntime.len - DefaultLockFileName.len
    check lockFileListingText().startsWith(
      "default" & spaces(pad) & "  (stdlib, predeclared)\n")

suite "lock-file names: the undeclared-name diagnostic and its suggestion":

  setup:
    resetLockFileDeclarations()

  teardown:
    resetLockFileDeclarations()

  test "the diagnostic quotes the site as file(line, column) with a caret":
    let diag = undeclaredLockFileDiagnostic("hostTool",
      "packages/mytool/repro.nim", 28, 14)
    checkpoint(diag)
    check diag.startsWith("undeclared lock file `hostTool`\n" &
      "  packages/mytool/repro.nim(28, 14)\n" &
      "      lockFile hostTool\n" &
      "               ^\n")
    check "\n  did you mean `hostTools`?\n" in diag

  test "a suggestion ignores the typo's letter case":
    check suggestLockFileName("HOSTTOOLS") == HostToolsLockFileName

  test "a typo exactly at the bound is still suggested":
    # Three substitutions in nine letters: the bound is `len div 3` = 3.
    check suggestLockFileName("hostTxxxs") == HostToolsLockFileName

  test "a typo past the bound is not suggested":
    # Four substitutions in nine letters.
    check suggestLockFileName("hoXXXXols") == ""

  test "equally close candidates resolve alphabetically, whatever their order":
    discard declareLockFile("toolsB")
    discard declareLockFile("toolsA")
    check suggestLockFileName("toolsC") == "toolsA"

suite "lock-file names: the designation stack and the declaration rungs":

  setup:
    resetLockFileScopes()
    resetArtifactDesignations()

  teardown:
    resetLockFileScopes()
    resetArtifactDesignations()

  test "nothing designated is `\"\"`, and its effective name is `default`":
    check activeLockFileName() == ""
    check effectiveLockFileName() == DefaultLockFileName

  test "the narrowest rung wins and popping restores the outer one":
    pushLockFileScope(lskPackage, HostToolsLockFileName)
    pushLockFileScope(lskBlock, TargetRuntime)
    check activeLockFileName() == TargetRuntime
    check effectiveLockFileName() == TargetRuntime
    popLockFileScope()
    check activeLockFileName() == HostToolsLockFileName
    popLockFileScope()
    check activeLockFileName() == ""

  test "popping an empty stack is harmless":
    popLockFileScope()
    check activeLockFileScopes().len == 0
    check activeLockFileName() == ""

  test "a reset empties the stack":
    pushLockFileScope(lskCall, TargetRuntime)
    resetLockFileScopes()
    check activeLockFileScopes().len == 0

  test "an artifact designation outranks its package's default":
    registerArtifactLockFile("mytool", "codegen", HostToolsLockFileName,
      sourceFile = "packages/mytool/repro.nim", sourceLine = 12)
    registerArtifactLockFile("mytool", "", TargetRuntime)
    check designationFor("mytool", "codegen") == HostToolsLockFileName
    check designationFor("mytool", "app") == TargetRuntime
    check designationFor("mytool", "") == TargetRuntime
    check designationFor("other", "codegen") == ""

  test "a designation keeps its source site, and a reset drops it":
    registerArtifactLockFile("mytool", "codegen", HostToolsLockFileName,
      sourceFile = "packages/mytool/repro.nim", sourceLine = 12)
    let d = artifactDesignations()
    check d.len == 1
    check d[0].sourceFile == "packages/mytool/repro.nim"
    check d[0].sourceLine == 12
    resetArtifactDesignations()
    check artifactDesignations().len == 0
    check designationFor("mytool", "codegen") == ""

suite "lock-file names: path resolution":

  setup:
    resetLockFileDeclarations()

  teardown:
    resetLockFileDeclarations()

  test "an unbound `default` has no explicit path: the workspace lock":
    check resolveLockFilePath(DefaultLockFileName, noBindings()) == ""

  test "an unbound declared name follows `default`'s binding":
    discard declareLockFile(TargetRuntime)
    var b = noBindings()
    b[DefaultLockFileName] = "locks/whole.lock"
    check resolveLockFilePath(TargetRuntime, b) == "locks/whole.lock"
