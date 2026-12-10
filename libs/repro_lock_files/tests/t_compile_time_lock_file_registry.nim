## The COMPILE-TIME registry: what a recipe's macros record and check while
## the recipe compiles.
##
## The `ct_registry` module promises that:
##
##   * a lock file referenced but never declared fails at recipe COMPILE
##     time, never as a run-time lookup miss;
##   * a PRIVATE declaration satisfies only its owning package;
##   * a duplicate workspace declaration is a compile error, while
##     re-declaring a well-known name (`lockFile default, path = "…"`) is
##     accepted and updates it, keeping its description unless a new one is
##     given;
##   * `lockFileDescriptionInScope` returns the FULL captured description, not
##     only its first line.
##
## The compile errors are observed with `compiles(...)`: a macro's `error`
## makes the expression fail to compile, which is exactly the property.
##
## ## Test-double policy: NO mocks, doubles, or fakes
##
## The macros below are the ones the stdlib's `lockFile` declaration and the
## project DSL's `package` macro expand to.

import std/[sequtils, unittest]

import repro_lock_files
import repro_lock_files/ct_registry

recordLockFileDeclaration("ctShipped", "locks/shipped.lock",
  "Everything we ship.\nPinned to the target graph.", "workspace.nim", 16, 1,
  "")
recordLockFileDeclaration("ctVendored", "", "The zlib libpng vendors.",
  "packages/libpng/repro.nim", 3, 1, "libpng")
# The retargeting spelling: a well-known name re-declared with a path and
# no description. Under a duplicate check that forgot the well-known names this
# line would not compile.
recordLockFileDeclaration("default", "locks/aarch64.lock", "", "workspace.nim",
  20, 1, "")

const
  ShippedDescription = lockFileDescriptionInScope("ctShipped")
  DefaultDescription = lockFileDescriptionInScope("default")
  NamesInScope = lockFileNamesInScope()

suite "compile-time lock-file registry":

  test "a recorded declaration is in scope at compile time":
    check "ctShipped" in NamesInScope
    check "ctVendored" in NamesInScope
    check NamesInScope.count("default") == 1

  test "the captured description is the whole text, every line":
    check ShippedDescription ==
      "Everything we ship.\nPinned to the target graph."

  test "re-declaring a well-known name keeps its description":
    check DefaultDescription == predeclaredLockFiles()[0].description

  test "a declared name passes the check":
    check compiles(requireDeclaredLockFile("ctShipped", "", "x.nim", 1, 1))
    check compiles(requireDeclaredLockFile("hostTools", "", "x.nim", 1, 1))

  test "an undeclared name is a compile error":
    check not compiles(requireDeclaredLockFile("ctNeverDeclared", "",
      "x.nim", 1, 1))

  test "a private name satisfies its owner and nobody else":
    check compiles(requireDeclaredLockFile("ctVendored", "libpng",
      "x.nim", 1, 1))
    check not compiles(requireDeclaredLockFile("ctVendored", "libjpeg",
      "x.nim", 1, 1))

  test "a duplicate workspace declaration is a compile error":
    check not compiles(recordLockFileDeclaration("ctShipped", "", "", "y.nim",
      2, 1, ""))
