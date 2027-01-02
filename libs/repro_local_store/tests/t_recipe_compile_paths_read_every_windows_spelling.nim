## How the store reads a recipe-compile path, for every spelling Windows
## allows, held on every host.
##
## `repro store gc` deletes a computation directory under
## `<R>/recipe-compiles/<kind>/<identity>/` when no live record names it.
## So the reading of a record's output path decides what is deleted. A
## reading that misses one spelling of a live directory deletes live data:
## on Windows `os.normalizedPath` writes `\`, the sweep compared on `/`
## alone, and every computation directory counted as an orphan.
##
## The reading is lexical: links, junctions, `subst` and mapped drives are
## not resolved, so they are not cases here. Where a lexical reading of a
## Windows name may be wrong, the path is unparseable, which the sweep
## treats as live: a possible short name, a trailing dot or space, two
## names NTFS may upcase alike, and any non-ASCII difference under a UNC
## root, whose server may not compare names as NTFS does.
##
## The readers take `windowsPaths` (the host's by default), so the Windows
## rules run here on any host. The paths are strings: nothing below
## touches a filesystem, and nothing is mocked. The sweep itself, on real
## directories and records, is held by `t_per_computation_output_dirs.nim`.

import std/unittest

import repro_local_store

const Root = "C:\\cache\\recipe-compiles"

proc classify(path: string; root = Root): RecipeCompilePath =
  classifyRecipeCompilePath(root, path, windowsPaths = true)

proc entry(key: string): RecipeCompilePath =
  RecipeCompilePath(kind: rcpEntry, key: key)

proc ancestor(key: string): RecipeCompilePath =
  RecipeCompilePath(kind: rcpAncestor, key: key)

suite "recipe-compile paths on Windows":

  test "backslashes and forward slashes both separate":
    check classify("C:\\cache\\recipe-compiles\\provider\\0123\\abcd\\out.bin") ==
      entry("provider/0123/abcd")
    check classify("C:\\cache/recipe-compiles\\provider/0123\\abcd/out.bin") ==
      entry("provider/0123/abcd")
    check classify("C:/cache/recipe-compiles/provider/0123/abcd") ==
      entry("provider/0123/abcd")

  test "case is ignored, the drive letter included":
    check classify("c:\\CACHE\\Recipe-Compiles\\Provider\\0123\\ABCD\\x") ==
      entry("provider/0123/abcd")
    check classify("C:\\cache\\recipe-compiles\\provider\\0123\\abcd",
      root = "c:\\Cache\\RECIPE-COMPILES") == entry("provider/0123/abcd")

  test "trailing and doubled separators change nothing":
    check classify("C:\\cache\\\\recipe-compiles\\provider\\0123\\abcd\\") ==
      entry("provider/0123/abcd")
    check classify("C:\\cache\\recipe-compiles\\provider\\0123\\abcd",
      root = "C:\\cache\\recipe-compiles\\") == entry("provider/0123/abcd")
    check classify("C:\\cache\\recipe-compiles\\provider\\0123\\",
      root = "C:\\cache\\recipe-compiles\\\\") == ancestor("provider/0123")

  test "an extended-length path is the path it prefixes":
    check classify("\\\\?\\C:\\cache\\recipe-compiles\\provider\\0123\\abcd\\x") ==
      entry("provider/0123/abcd")
    check classify(
      "\\\\?\\UNC\\srv\\share\\cache\\recipe-compiles\\interface\\9\\e\\f",
      root = "\\\\srv\\share\\cache\\recipe-compiles") ==
      entry("interface/9/e")

  test "a path that cannot be read is unparseable, never outside":
    # Rooted with no drive: on whichever drive is current.
    check classify("\\cache\\recipe-compiles\\provider\\0123\\abcd").kind ==
      rcpUnparseable
    # No filesystem path holds a NUL byte, on either platform.
    check classify("C:\\cache\\recipe-compiles\\provider\\0\x00\\e").kind ==
      rcpUnparseable
    check classifyRecipeCompilePath("/r/recipe-compiles",
      "/r/recipe-compiles/provider/0\x00/e", windowsPaths = false).kind ==
      rcpUnparseable

  test "a name that may differ only in case outside ASCII is unparseable":
    check classify("C:\\CACH\xC3\x89\\recipe-compiles\\provider\\0\\e",
      root = "C:\\cach\xC3\xA9\\recipe-compiles").kind == rcpUnparseable
    check classify("C:\\cache\\recipe-compiles\\provider\\0\\\xC3\xA9").kind ==
      rcpUnparseable

  test "names that cannot be one NTFS name are different, even outside ASCII":
    # A store under an ASCII path, and a record output under a non-ASCII one:
    # different, so gc is not stopped by every such record.
    check classify("C:\\Users\\u\\\xD0\x9F\xD1\x80\xD0\xBE\xD0\xB5\xD0\xBA\xD1\x82\xD1\x8B\\x",
      root = "C:\\Users\\u\\AppData\\recipe-compiles").kind == rcpOutside
    # Different UTF-16 lengths can never be one name.
    check classify("C:\\Users\\u\\\xD0\x9F\xD1\x80\xD0\xBE\xD0\xB5\xD0\xBA\xD1\x82\\x",
      root = "C:\\Users\\u\\AppData\\recipe-compiles").kind == rcpOutside
    # Dotless i upcases to I: `B\u0131n` may be `bin`.
    check classify("C:\\B\xC4\xB1n\\recipe-compiles\\provider\\0\\e",
      root = "C:\\bin\\recipe-compiles").kind == rcpUnparseable
    # Bytes past U+10FFFF are no name the OS would store as written.
    check classify("C:\\\xF4\x90\x80\x80\\recipe-compiles\\provider\\0\\e",
      root = "C:\\ab\\recipe-compiles").kind == rcpUnparseable
    # Nor is a lone surrogate.
    check classify("C:\\\xED\xA0\x80\\recipe-compiles\\provider\\0\\e",
      root = "C:\\a\\recipe-compiles").kind == rcpUnparseable

  test "under a UNC root any non-ASCII difference is uncertain":
    # The server may fold case and normalise as NTFS does not.
    check classify("\\\\srv\\share\\\xD0\x9F\xD1\x80\xD0\xBE\xD0\xB5\xD0\xBA\xD1\x82\xD1\x8B\\recipe-compiles\\provider\\0\\e",
      root = "\\\\srv\\share\\AppData\\recipe-compiles").kind == rcpUnparseable
    # ASCII names that differ are still different there.
    check classify("\\\\srv\\share\\other\\recipe-compiles\\provider\\0\\e",
      root = "\\\\srv\\share\\cache\\recipe-compiles").kind == rcpOutside

  test "a possible short name or a trailing dot or space is unparseable":
    # `RUNNER~1` may be the short name of `runneradmin`: one directory.
    check classify("C:\\Users\\RUNNER~1\\cache\\recipe-compiles\\provider\\0\\e",
      root = "C:\\Users\\runneradmin\\cache\\recipe-compiles").kind ==
      rcpUnparseable
    check classify("C:\\Users\\runneradmin\\cache\\recipe-compiles\\provider\\0\\e",
      root = "C:\\Users\\RUNNER~1\\cache\\recipe-compiles").kind ==
      rcpUnparseable
    check classify("C:\\cache\\recipe-compiles\\provider\\0123\\ABCDEF~1\\x").kind ==
      rcpUnparseable
    # Win32 opens `cache.` and `cache ` as `cache`.
    check classify("C:\\cache.\\recipe-compiles\\provider\\0\\e").kind ==
      rcpUnparseable
    check classify("C:\\cache\\recipe-compiles\\provider\\0\\e \\x").kind ==
      rcpUnparseable
    # A tilde not followed by a digit is an ordinary name.
    check classify("C:\\cache~x\\recipe-compiles\\provider\\0\\e").kind ==
      rcpOutside

  test "a device or volume path and a climb out of a UNC share are unparseable":
    check classify("\\\\.\\C:\\cache\\recipe-compiles\\provider\\0\\e").kind ==
      rcpUnparseable
    check classify("\\\\?\\Volume{0b1c2d3e-0000-0000-0000-000000000000}\\cache\\recipe-compiles\\provider\\0\\e").kind ==
      rcpUnparseable
    check classify("\\\\?\\GLOBALROOT\\Device\\HarddiskVolume3\\cache\\recipe-compiles\\provider\\0\\e").kind ==
      rcpUnparseable
    check classify("\\\\srv\\share\\..\\..\\other\\recipe-compiles\\provider\\0\\e",
      root = "\\\\srv\\share\\cache\\recipe-compiles").kind == rcpUnparseable

  test "a relative path names nothing, even one that climbs or holds a NUL":
    # Relative outputs are resolved against an action's directory; they
    # never name a computation directory, and must not stop the sweep.
    check classify("..\\..\\build\\tool.bin").kind == rcpOutside
    check classify("../x\x00y").kind == rcpOutside
    check classifyRecipeCompilePath("/r/recipe-compiles",
      "../../build/tool.bin", windowsPaths = false).kind == rcpOutside
    check classifyRecipeCompilePath("/r/recipe-compiles",
      "../a\x00b", windowsPaths = false).kind == rcpOutside

  test "a directory above computation directories names every one under it":
    check classify("C:\\cache\\recipe-compiles\\provider\\0123") ==
      ancestor("provider/0123")
    check classify("C:\\cache\\recipe-compiles\\provider") ==
      ancestor("provider")
    check classify("C:\\cache\\recipe-compiles") == ancestor("")
    check classify("C:\\cache") == ancestor("")

  test "outside, relative and beside-the-kinds paths name nothing":
    check classify("D:\\cache\\recipe-compiles\\provider\\0\\e").kind ==
      rcpOutside
    check classify("cache\\recipe-compiles\\provider\\0\\e").kind == rcpOutside
    check classify("C:\\cache\\recipe-compiles\\cache-home\\a\\b").kind ==
      rcpOutside
    # `..` is resolved, and stays at the root above it.
    check classify("C:\\cache\\recipe-compiles\\provider\\x\\..\\0123\\abcd") ==
      entry("provider/0123/abcd")
    check classify("C:\\..\\cache\\recipe-compiles\\provider\\0\\e") ==
      entry("provider/0/e")

  test "on POSIX a backslash is part of a name, and case matters":
    let root = "/r/recipe-compiles"
    check classifyRecipeCompilePath(root, "/r/recipe-compiles/provider/0/e/x",
      windowsPaths = false) == entry("provider/0/e")
    check classifyRecipeCompilePath(root, "/r/recipe-compiles/provider\\0\\e",
      windowsPaths = false).kind == rcpOutside
    check classifyRecipeCompilePath(root, "/r/Recipe-Compiles/provider/0/e",
      windowsPaths = false).kind == rcpOutside

  test "binding staging outputs reads both separators and ignores case on Windows":
    check rebindComputationOutputs([
        "C:\\c\\id\\staging\\provider\\out",
        "c:/C/ID/Staging/x.rbsz",
        "C:\\c\\other\\y",
        "C:\\c\\id\\staging"],
      "C:\\c\\id\\staging", "C:\\c\\id\\abcd", windowsPaths = true) == @[
        "C:\\c\\id\\abcd\\provider\\out",
        "C:\\c\\id\\abcd\\x.rbsz",
        "C:\\c\\other\\y",
        "C:\\c\\id\\abcd"]

  test "binding staging outputs on POSIX is as before":
    check rebindComputationOutputs(["/s/staging/a/b", "/s/stagingX/c",
        "/s/staging"], "/s/staging", "/s/abcd", windowsPaths = false) ==
      @["/s/abcd/a/b", "/s/stagingX/c", "/s/abcd"]
