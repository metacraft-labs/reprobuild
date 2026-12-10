## Each canonical import name carries the vocabulary its documentation lists.
##
## WHAT IS UNDER TEST. ``libs/reprobuild`` is the canonical import surface of
## the DSL, and its README and module docs say what each name provides:
##
## * ``import reprobuild`` -- the umbrella: the core project DSL (``package``,
##   ``target``, ``aggregate``, ``collect``, ``defaultBuildAction``,
##   ``shell``) together with the standard prelude (the typed filesystem
##   operations ``writeText``, ``copyFile``, ``ensureDir``, ``stamp``; the
##   configurables, ``config`` and ``configurable``; the active build context,
##   ``currentBuildContext``; lock-file declarations, ``lockFile``).
## * ``import reprobuild/dsl`` -- the core runtime alone: ``package``,
##   ``target``, ``aggregate``, ``collect``, ``defaultBuildAction``, ``shell``.
## * ``import reprobuild/home`` and ``import reprobuild/system`` -- the
##   profile DSL (``profile``, ``activity``, the standard predicate set with
##   its ``host`` sugar and ``predicate`` escape hatch, the resource
##   constructors such as ``fsSystemDirectory``), and the SAME symbols under
##   both names.
## * every umbrella exports ``reproDslMode`` in every mode, and a program's
##   own compile (no mode define, a main file that is not a DSL file) gets
##   the thin mode: the form names and nothing of the engine
##   (``repro_project_dsl/mode``).
##
## ``t_ux_m1_reprobuild_module_hierarchy_and_lsp`` proves that each name
## resolves and that a fixture using a few of its symbols compiles. It cannot
## see a re-export that narrows the surface (``export repro_dsl_stdlib except
## target``): every fixture there still compiles. Each case here names every
## documented symbol of one import, so a name that stops being provided fails
## the case and is named in its output.
##
## NO MOCKS. The real ``nim check`` on ``PATH`` runs against fixture files in
## a scratch directory whose ``nim.cfg`` carries the engine's own
## consumer-compile ``--path`` set (``consumerCompilePathFlags``), the same
## discovery a recipe outside this repository gets.

import std/[os, osproc, strutils, tempfiles, unittest]

# Running `nim` from PATH is the point: it is the compiler a recipe author
# runs on their recipe.
from repro_core/ambient_execution import uncontrolledExecCmdEx,
  uncontrolledFindExe
import repro_interface_artifacts

const
  RepoRoot = currentSourcePath().parentDir.parentDir.parentDir
  LibsRoot = RepoRoot / "libs"

  UmbrellaVocabulary = ["package", "target", "aggregate", "collect",
    "defaultBuildAction", "shell", "writeText", "copyFile", "ensureDir",
    "stamp", "config", "configurable", "currentBuildContext", "lockFile"]
    ## ``reprobuild.nim``'s and the README's list for ``import reprobuild``.
  CoreVocabulary = ["package", "target", "aggregate", "collect",
    "defaultBuildAction", "shell"]
    ## ``reprobuild/dsl.nim``'s list: the core runtime.
  ProfileVocabulary = ["profile", "activity", "host", "predicate",
    "fsSystemDirectory"]
    ## ``repro_profile``'s list, which ``reprobuild/home`` and
    ## ``reprobuild/system`` both re-export.

  EvalNims = "switch(\"define\", \"reproEvalMode\")\n"
    ## What gives a helper module (not named like a DSL file) the full DSL
    ## when it is checked on its own (``repro_project_dsl/mode``).

proc nimExe(): string =
  result = uncontrolledFindExe("nim")
  if result.len == 0:
    raise newException(IOError, "no `nim` on PATH; run inside the dev shell")

proc pathCfg(workDir: string): string =
  ## The project ``nim.cfg``: the engine's consumer-compile ``--path`` set,
  ## with ``$REPROBUILD_LIBS_DIR`` naming THIS checkout's libraries.
  let saved = getEnv("REPROBUILD_LIBS_DIR")
  putEnv("REPROBUILD_LIBS_DIR", LibsRoot)
  try:
    for flag in consumerCompilePathFlags(workDir):
      if flag.startsWith("--path:"):
        result.add("--path:\"" & flag["--path:".len .. ^1] & "\"\n")
  finally:
    if saved.len > 0: putEnv("REPROBUILD_LIBS_DIR", saved)
    else: delEnv("REPROBUILD_LIBS_DIR")

proc nimCheck(dir, file: string): tuple[output: string, exitCode: int] =
  ## ``nim check`` run FROM ``dir`` with no ``--path`` on the command line:
  ## everything comes from the directory's ``nim.cfg``.
  let parts = @[nimExe().quoteShell, "check", "--hints:off", "--colors:off",
    ("--nimcache:" & dir / "nimcache" / file.splitFile.name).quoteShell,
    file.quoteShell]
  uncontrolledExecCmdEx(parts.join(" "), options = {poStdErrToStdOut},
    workingDir = dir)

proc requireDeclared(importName: string; names: openArray[string]): string =
  ## One compile-time refusal per documented name the import does not
  ## provide, each naming the import and the symbol.
  for name in names:
    result.add("when not declared(" & name & "):\n" &
      "  {.error: \"MISSING `" & name & "` from `import " & importName &
      "`\".}\n")

proc missingNames(output: string): seq[string] =
  for line in output.splitLines:
    let at = line.find("MISSING `")
    if at >= 0:
      result.add(line[at .. ^1])


let scratch = createTempDir("reprobuild-vocabulary-", "")
let cfg = pathCfg(scratch)

proc fixtureDir(name: string): string =
  result = scratch / name
  createDir(result)
  writeFile(result / "nim.cfg", cfg)

suite "each canonical import name provides the symbols its docs list":
  test "import reprobuild: the core DSL and the standard prelude":
    let dir = fixtureDir("umbrella")
    writeFile(dir / "vocabulary.nim", "import reprobuild\n\n" &
      requireDeclared("reprobuild", UmbrellaVocabulary))
    writeFile(dir / "vocabulary.nims", EvalNims)
    let (output, exitCode) = nimCheck(dir, "vocabulary.nim")
    checkpoint output
    check missingNames(output).len == 0
    check exitCode == 0

  test "import reprobuild/dsl: the core runtime":
    let dir = fixtureDir("core")
    writeFile(dir / "vocabulary.nim", "import reprobuild/dsl\n\n" &
      requireDeclared("reprobuild/dsl", CoreVocabulary))
    writeFile(dir / "vocabulary.nims", EvalNims)
    let (output, exitCode) = nimCheck(dir, "vocabulary.nim")
    checkpoint output
    check missingNames(output).len == 0
    check exitCode == 0

  # Profiles under their own file names, which is what gives them the full
  # DSL. The same body under both names: they export the same symbols.
  for (name, file) in [("reprobuild/home", "home.nim"),
                       ("reprobuild/system", "system.nim")]:
    test "the profile DSL through " & name & ", the same under both names":
      let dir = fixtureDir(file.changeFileExt(""))
      writeFile(dir / file, "import " & name & "\n\n" &
        requireDeclared(name, ProfileVocabulary) & "\n" &
        "let onDemoHost = host == \"demo\"\n" &
        "let custom = predicate(\"isLinux\")\n" &
        "discard onDemoHost\ndiscard custom\n\n" &
        "profile \"vocabulary\":\n" &
        "  activity default:\n    git\n" &
        "  resources:\n" &
        "    fsSystemDirectory(path = \"/etc/demo.d\", address = \"demoDir\")\n")
      let (output, exitCode) = nimCheck(dir, file)
      checkpoint output
      check missingNames(output).len == 0
      check exitCode == 0

suite "every umbrella exports reproDslMode, and a program's compile is thin":
  # The full DSL (a helper module with the eval define): the mode test that
  # `repro_project_dsl/mode` tells code to write must compile.
  for name in ["reprobuild", "reprobuild/dsl"]:
    test "the full DSL through " & name & ": reproDslMode names the eval mode":
      let dir = fixtureDir("full-" & name.replace('/', '-'))
      writeFile(dir / "mode.nim", "import " & name & "\n\n" &
        "static:\n  doAssert reproDslMode == rdmEval, $reproDslMode\n" &
        "when reproDslMode != rdmThin:\n" &
        "  when not declared(Package):\n" &
        "    {.error: \"MISSING `Package` from the full DSL\".}\n")
      writeFile(dir / "mode.nims", EvalNims)
      let (output, exitCode) = nimCheck(dir, "mode.nim")
      checkpoint output
      check missingNames(output).len == 0
      check exitCode == 0

  # A program's own module: no define, not named like a DSL file, no .nims.
  # It gets every form name and nothing of the engine.
  for name in ["reprobuild", "reprobuild/dsl"]:
    test "a program's compile through " & name & ": thin, form names only":
      let dir = fixtureDir("thin-" & name.replace('/', '-'))
      writeFile(dir / "app.nim", "import " & name & "\n\n" &
        "static:\n  doAssert reproDslMode == rdmThin, $reproDslMode\n" &
        requireDeclared(name, ["package", "lockFile"]) &
        "when declared(Package):\n" &
        "  {.error: \"ENGINE `Package` reached a thin compile of `import " &
        name & "`\".}\n")
      let (output, exitCode) = nimCheck(dir, "app.nim")
      checkpoint output
      check missingNames(output).len == 0
      check "ENGINE `" notin output
      check exitCode == 0

removeDir(scratch)
