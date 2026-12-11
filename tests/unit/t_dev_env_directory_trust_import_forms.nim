## DIRECTORY TRUST FOLLOWS EVERY LOCAL MODULE THE RECIPE IMPORTS.
##
## The allow record binds the recipe closure: the project file and every
## local module it imports or includes. An import is a statement wherever it
## sits (`when true: import m`, `discard 0; import m`, `else: import m`), its
## keyword is compared like an identifier (`im_port`), and its module path can
## be spelled several ways (`d / m`, `d.m`, `d/[m as n]`, `"d" / "m"`,
## `"$config/m"`, `M` found on the search path, `"rules.inc"`). The compiler
## configuration next to the recipe counts too: what it imports or includes,
## and the modules on the search path it adds. Each case allows a project
## whose recipe loads a local module in one of the forms the Nim compiler
## accepts, edits only that module, and expects the directory to need a new
## `repro allow`. The scan stays linear in its input, and a recipe that names
## more modules than it follows is never trusted. Real files under a temp
## project root and a temp XDG config dir.

import std/[os, strutils, tempfiles, unittest]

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

  test "a module the project configuration imports or includes revokes trust":
    check trustAfterEdit("discard 0\n", "nimble.paths", sources = [
      ("config.nims",
       "when withDir(thisDir(), system.fileExists(\"nimble.paths\")):\n" &
       "  include \"nimble.paths\"\n")]) == dtRecipeChanged
    check trustAfterEdit("discard 0\n", "tools/helpers.nim", sources = [
      ("config.nims", "import \"tools/helpers\"\n")]) == dtRecipeChanged

  test "a module on a search path the configuration adds revokes trust":
    check trustAfterEdit("import m\n", "src/m.nim", sources = [
      ("config.nims", "switch(\"path\", \"src\")\n")]) == dtRecipeChanged
    check trustAfterEdit("import m\n", "lib/m.nim", sources = [
      ("nim.cfg", "--path:\"$projectdir/lib\"\n")]) == dtRecipeChanged
    check trustAfterEdit("import m\n", "lib/m.nim", sources = [
      ("config.nims", "switch(\"path\", thisDir() & \"/lib\")\n")]) ==
      dtRecipeChanged

  test "the recipe's own configuration file revokes trust":
    check trustAfterEdit("discard 0\n", "repro.nim.cfg") == dtRecipeChanged
    check trustAfterEdit("discard 0\n", "repro.nimcfg") == dtRecipeChanged
    check trustAfterEdit("discard 0\n", "helpers.nim", sources = [
      ("repro.nim.cfg", "--import:\"helpers\"\n")]) == dtRecipeChanged

  test "a `pkg/` module and an absolute include path revoke trust":
    check trustAfterEdit("import pkg/helpers\n", "helpers.nim") ==
      dtRecipeChanged
    check trustAfterEdit("include \"/rules.inc\"\n", "rules.inc") ==
      dtRecipeChanged

  test "a chained bracket group is read in time linear in its length":
    # The compiler expands one group per item. A line that chains four
    # must not make the scan spell every combination of their elements.
    let group = "[" & repeat("x,", 200) & "x]"
    check trustAfterEdit("import d / m\n# import d/" & group & group &
      group & group & "\n", "d/m.nim") == dtRecipeChanged

  test "blank lines inside an import statement are read in linear time":
    check trustAfterEdit("import a\n" & repeat("\n", 300_000) & ", m\n",
      "m.nim", ["a.nim"]) == dtRecipeChanged

  test "a recipe that names more modules than the scan follows is never trusted":
    var recipe = "import d/["
    for n in 0 ..< 30_000: recipe.add "m" & $n & ", "
    recipe.add "m]\n"
    removeDir(project)
    removeDir(root / "xdg")
    createDir(project / "d")
    writeFile(project / "repro.nim", recipe)
    writeFile(project / "d" / "m.nim", "proc x*() = discard\n")
    writeAllowRecord(project)
    check directoryTrustState(project) == dtRecipeChanged

  test "editing a module the recipe does not import keeps trust":
    check trustAfterEdit("when true: import m\n", "other.nim", ["m.nim"]) ==
      dtTrusted
  removeDir(root)
