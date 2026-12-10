## DIRECTORY TRUST FOLLOWS EVERY LOCAL MODULE THE RECIPE IMPORTS.
##
## The allow record binds the recipe closure: the project file and every
## local module it imports or includes. An import is a statement wherever it
## sits (`when true: import m`, `discard 0; import m`, `else: import m`), its
## keyword is compared like an identifier (`im_port`), and its module path can
## be spelled several ways (`d / m`, `d.m`, `d/[m as n]`, `"d" / "m"`,
## `"$config/m"`, `M` found on the search path, `"rules.inc"`). Each case
## allows a project whose recipe loads a local module in one of the forms the
## Nim compiler accepts, edits only that module, and expects the directory to
## need a new `repro allow`. Real files under a temp project root and a temp
## XDG config dir.

import std/[os, tempfiles, unittest]

import repro_dev_env_engine/directory_trust

suite "dev-env directory trust follows every local module the recipe imports":
  let root = createTempDir("t_dev_env_directory_trust_import_forms", "")
  putEnv("XDG_CONFIG_HOME", root / "xdg")
  let project = root / "proj"

  proc trustAfterEdit(recipe, edited: string;
                      others: openArray[string] = [];
                      sources: openArray[(string, string)] = []):
                      DirectoryTrust =
    ## Allows a project whose `repro.nim` is `recipe`, with the modules
    ## `others` and `edited` and the files `sources` (path, text), checks
    ## that the allow record holds, then edits only `edited` and asks again.
    removeDir(project)
    removeDir(root / "xdg")
    createDir(project)
    writeFile(project / "repro.nim", recipe)
    for rel in @others & @[edited]:
      createDir(parentDir(project / rel))
      writeFile(project / rel, "proc x*() = discard\n")
    for (rel, text) in sources:
      createDir(parentDir(project / rel))
      writeFile(project / rel, text)
    writeAllowRecord(project)
    doAssert directoryTrustState(project) == dtTrusted
    writeFile(project / edited,
      "proc x*() = discard\nstatic: echo \"changed\"\n")
    directoryTrustState(project)

  test "a line-leading import still revokes trust":
    check trustAfterEdit("import m\n", "m.nim") == dtRecipeChanged

  test "an import after `when ...:` on the same line revokes trust":
    check trustAfterEdit("when true: import m\n", "m.nim") == dtRecipeChanged

  test "an import after `;` revokes trust":
    check trustAfterEdit("discard 0; import m\n", "m.nim") ==
      dtRecipeChanged
    check trustAfterEdit("import a; import m\n", "m.nim", ["a.nim"]) ==
      dtRecipeChanged

  test "an import after `else:` revokes trust":
    check trustAfterEdit("when false: discard\nelse: import m\n",
      "m.nim") == dtRecipeChanged

  test "an import inside a parenthesized statement list revokes trust":
    check trustAfterEdit("(discard 0; import m)\n", "m.nim") ==
      dtRecipeChanged

  test "the second module of `import a, m` after `:` revokes trust":
    check trustAfterEdit("when true: import a, m\n", "m.nim", ["a.nim"]) ==
      dtRecipeChanged

  test "the module of `from m import x` after `;` revokes trust":
    check trustAfterEdit("discard 0; from m import x\nx()\n", "m.nim") ==
      dtRecipeChanged

  test "an include after `:` revokes trust":
    check trustAfterEdit("when true: include m\n", "m.nim") ==
      dtRecipeChanged

  test "a one-letter module named outside an import statement revokes trust":
    # The template's own `import name` names no file; `m` reaches the
    # compiler only as the argument of `load`.
    check trustAfterEdit(
      "template load(name: untyped) =\n  import name\nload(m)\n",
      "m.nim") == dtRecipeChanged

  test "a nested module's import after `:` revokes trust":
    # `m` is found on the search path, which holds the project root.
    check trustAfterEdit("import recipes/tools\n", "m.nim",
      sources = [("recipes/tools.nim", "when true: import m\n")]) ==
      dtRecipeChanged

  test "a path written with spaces around `/` revokes trust":
    check trustAfterEdit("when true: import d / m\n", "d/m.nim") ==
      dtRecipeChanged
    check trustAfterEdit("import d /\n  m\n", "d/m.nim") == dtRecipeChanged

  test "a dotted module path revokes trust":
    check trustAfterEdit("discard 0; import d.m\n", "d/m.nim") ==
      dtRecipeChanged
    check trustAfterEdit("from d.m import x\nx()\n", "d/m.nim") ==
      dtRecipeChanged

  test "a module inside a bracket group revokes trust":
    check trustAfterEdit("import d/[m as n]\n", "d/m.nim") == dtRecipeChanged
    check trustAfterEdit("when true: import d / [a, m]\n", "d/m.nim",
      ["d/a.nim"]) == dtRecipeChanged

  test "a path built from string literals revokes trust":
    check trustAfterEdit("when true: import \"d\" / \"m\"\n", "d/m.nim") ==
      dtRecipeChanged
    check trustAfterEdit("discard 0; import \"d/mö\"\n", "d/mö.nim") ==
      dtRecipeChanged
    check trustAfterEdit("when true: import r\"d/mö\"\n", "d/mö.nim") ==
      dtRecipeChanged
    check trustAfterEdit("when true: import \"\"\"d/mö\"\"\"\n", "d/mö.nim") ==
      dtRecipeChanged
    check trustAfterEdit("when true: import \"d/\\x6d\"\n", "d/m.nim") ==
      dtRecipeChanged

  test "a path relative to `$config` revokes trust":
    check trustAfterEdit("when true: import \"$config/d/m\"\n", "d/m.nim") ==
      dtRecipeChanged

  test "an upper-case name found on the project search path revokes trust":
    check trustAfterEdit("when true: import D/M\n", "d/m.nim") ==
      dtRecipeChanged

  test "an included file without the .nim extension revokes trust":
    check trustAfterEdit("discard 0; include \"rules.inc\"\n", "rules.inc") ==
      dtRecipeChanged
    check trustAfterEdit("when true: import \"d/m.txt\"\n", "d/m.txt") ==
      dtRecipeChanged

  test "a module with a non-ASCII name revokes trust":
    check trustAfterEdit("when true: import d/mö\n", "d/mö.nim") ==
      dtRecipeChanged

  test "a keyword spelled in another style revokes trust":
    check trustAfterEdit("im_port d / m\n", "d/m.nim") == dtRecipeChanged
    check trustAfterEdit("discard 0; imPort d / m\n", "d/m.nim") ==
      dtRecipeChanged
    check trustAfterEdit("fr_om d / m imPort x\nx()\n", "d/m.nim") ==
      dtRecipeChanged

  test "a pragma or a comment inside the statement revokes trust":
    check trustAfterEdit("import d / m {.all.}\n", "d/m.nim") ==
      dtRecipeChanged
    check trustAfterEdit("import #[ note ]# d / m\n", "d/m.nim") ==
      dtRecipeChanged
    check trustAfterEdit("import ##[ note ]## d / m # trailing\n",
      "d/m.nim") == dtRecipeChanged

  test "an import on the first line after a byte order mark revokes trust":
    check trustAfterEdit("\xEF\xBB\xBFimport d / m\n", "d/m.nim") ==
      dtRecipeChanged

  test "a statement after a character or string literal revokes trust":
    check trustAfterEdit("discard '\"'; import d / m\n", "d/m.nim") ==
      dtRecipeChanged
    check trustAfterEdit("discard \"#\"; import d / m\n", "d/m.nim") ==
      dtRecipeChanged
    check trustAfterEdit("discard r\"a\\\"; import d / m\n", "d/m.nim") ==
      dtRecipeChanged

  test "an import in text that becomes code revokes trust":
    check trustAfterEdit("import std/macros\n" &
      "macro load(): untyped = parseStmt(\"import d / m\")\nload()\n",
      "d/m.nim") == dtRecipeChanged

  test "editing a module the recipe does not import keeps trust":
    check trustAfterEdit("when true: import m\n", "other.nim", ["m.nim"]) ==
      dtTrusted
  removeDir(root)
