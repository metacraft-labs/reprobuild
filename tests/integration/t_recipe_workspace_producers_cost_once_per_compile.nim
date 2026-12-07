## A recipe's `uses:` entries are resolved against the workspace while its
## one `package` expansion runs, and the Nim VM runs that expansion under a
## fixed loop budget (`--maxLoopIterationsVM`, 10 million by default). For
## every entry several parts of the DSL ask where the named workspace
## producer is (`workspaceProducerLocation` in `repro_project_dsl/macros_a`):
## the import emission, the resource-producer detection, the engine-skew
## check and the sibling-dependency record. Each answer walks the ancestors
## for a sibling directory, compares the sibling with the recipe being
## compiled (`isAnotherCheckoutOf`, which reads and parses both
## repositories' git `config`), and the resource-producer detection reads
## and line-scans the sibling's `repro.nim`. A name that no workspace
## project provides is looked up in the package catalog, whose selection
## walked the consumer's surroundings again for every name. None of those
## inputs changes within one compile, but each was recomputed for every
## asker, and codetracer's recipe (about 130 `uses:` entries, 35 of them
## siblings, a 4.5 KB `.git/config` with 37 submodule sections, a 220 KB
## sibling `repro.nim` from reprobuild) failed its provider compile with
## "interpretation requires too many iterations" in `remoteIdentitiesOf`.
##
## This test builds a workspace of that shape in a temporary directory, with
## real git repositories made by the `git` on PATH (no mocks): a consumer and
## `siblingCount` sibling projects, each repository's config carrying
## `submoduleSections` submodule sections, each sibling's `repro.nim` padded
## to `siblingRecipeBytes`. The consumer's recipe names every sibling, each
## twice (once as a tool and once as a `nativeBuildDeps:` entry), and
## `absentSelectors` names that are no workspace project. It compiles the
## recipe with the real DSL under a VM budget of two fifths of Nim's default
## (`lowVmBudget`). Answering each question once per compile fits that budget
## twice over (measured: under 2 million); repeating the work for every asker
## exceeds even the default budget of 10 million.
##
## It also pins the answers, so that keeping them cannot change them: every
## sibling is imported from its own `repro.nim` (the import record
## `-d:reproDebugProducerImports` prints), including the one whose
## `resourceModule` names a module without a `resourceType` block, and the
## absent names import nothing.

import std/[os, osproc, sets, strutils, tempfiles, unittest]

const
  repoRoot = currentSourcePath().parentDir.parentDir.parentDir
  siblingCount = 20
  submoduleSections = 37
  siblingRecipeBytes = 60_000
  absentSelectors = 100
  lowVmBudget = 4_000_000

proc git(dir: string; args: openArray[string]) =
  var cmd = "git -C " & quoteShell(dir)
  for arg in args: cmd.add(" " & quoteShell(arg))
  let (output, code) = execCmdEx(cmd)
  doAssert code == 0, cmd & "\n" & output

proc newRepository(dir, name: string) =
  ## A git repository at `dir` whose remote names `name`, with a config as
  ## large as one whose submodules have been initialised. The sections are
  ## appended as `git submodule init` writes them; `git config --list` is
  ## asked to read the result back, so the file is one git accepts.
  createDir(dir)
  git(dir, ["init", "-q"])
  git(dir, ["remote", "add", "origin",
    "https://example.invalid/acme/" & name & ".git"])
  var sections = ""
  for i in 0 ..< submoduleSections:
    let path = "libs/vendored-dependency-number-" & $i
    sections.add("[submodule \"" & path & "\"]\n" &
      "\tactive = true\n" &
      "\turl = https://example.invalid/upstream/vendored-dependency-number-" &
        $i & ".git\n")
  let config = dir / ".git" / "config"
  writeFile(config, readFile(config) & sections)
  git(dir, ["config", "--list"])

proc padding(bytes: int): string =
  ## Comment lines, as a large recipe's documentation and its many
  ## declarations look to a line scan.
  let line = "# This recipe line is here so the file is as long as a real one.\n"
  while result.len < bytes:
    result.add(line)

proc siblingRecipe(name: string; resourceModule = ""): string =
  result = "import repro_project_dsl\n\n" & padding(siblingRecipeBytes)
  if resourceModule.len > 0:
    result.add("\nresourceModule \"" & resourceModule & "\":\n  path \".\"\n")
  result.add("\npackage " & name & ":\n  executable placeholder:\n    discard\n")

proc siblingName(i: int): string = "sibling" & align($i, 2, '0')

proc consumerRecipe(): string =
  result = "import repro_project_dsl\n\npackage theconsumer:\n" &
    "  defaultToolProvisioning \"path\"\n\n  uses:\n"
  for i in 0 ..< siblingCount:
    result.add("    \"" & siblingName(i) & "\"\n")
  for i in 0 ..< absentSelectors:
    result.add("    \"absent-tool-" & $i & "\"\n")
  result.add("\n  nativeBuildDeps:\n")
  for i in 0 ..< siblingCount:
    result.add("    \"" & siblingName(i) & "\"\n")
  result.add("\n  build:\n    discard\n")

proc importedProducers(output: string): seq[tuple[selector, path: string]] =
  ## The `[producer-import]` records of a compile: which file each selector
  ## was imported from.
  for line in output.splitLines():
    let at = line.find("[producer-import]")
    if at < 0:
      continue
    let record = line[at .. ^1]
    let selectorAt = record.find(" selector=")
    let arrowAt = record.find(" -> ")
    if selectorAt < 0 or arrowAt < 0:
      continue
    let selectorEnd = record.find(' ', selectorAt + " selector=".len)
    result.add((selector: record[selectorAt + " selector=".len ..< selectorEnd],
      path: record[arrowAt + " -> ".len .. ^1].strip()))

proc dslSearchPaths(): string =
  ## The `--path` roots a recipe outside this checkout compiles the DSL
  ## with, as `t_ti2_separate_module_producer` gives its external consumer:
  ## this checkout's libraries, and the sibling sources the dev shell names.
  for kind, libDir in walkDir(repoRoot / "libs"):
    if kind == pcDir and dirExists(libDir / "src"):
      result.add(" --path:" & quoteShell(libDir / "src"))
  result.add(" --path:" & quoteShell(repoRoot / "libs" / "nimcrypto"))
  for envName in ["BEARSSL_SRC", "CLI_SPEC_SRC", "REPRO_CT_TEST_RUNNER_SRC",
      "REPRO_TEST_ADAPTERS_SRC", "SHM_GSET_SRC", "STACKABLE_HOOKS_SRC"]:
    let sourceRoot = getEnv(envName)
    if sourceRoot.len > 0 and dirExists(sourceRoot):
      result.add(" --path:" & quoteShell(sourceRoot))

suite "workspace producers of a recipe":
  test "are resolved once per compile, with unchanged answers":
    let base = createTempDir("recipe-workspace-producers-", "")
    defer: removeDir(base)
    # The consumer's recipe is at the top of its repository and every
    # sibling is a repository beside it, so each sibling is compared with
    # the consumer by its remotes (the two hold their projects at the same
    # path, and their git directories differ). An absent name is walked up
    # every ancestor of the workspace.
    let workspace = base / "workspace-of-a-recipe-with-many-producers"
    let recipeDir = workspace / "consumer"
    newRepository(recipeDir, "consumer")
    writeFile(recipeDir / "repro.nim", consumerRecipe())
    for i in 0 ..< siblingCount:
      let dir = workspace / siblingName(i)
      newRepository(dir, siblingName(i))
      if i == 0:
        # A `resourceModule` naming a module that declares no resource
        # type: the detection reads that module too, and still answers
        # "not a resource producer", so the sibling is imported.
        writeFile(dir / "plain.nim", "proc helper*() = discard\n")
        writeFile(dir / "repro.nim", siblingRecipe(siblingName(i), "plain.nim"))
      else:
        writeFile(dir / "repro.nim", siblingRecipe(siblingName(i)))

    let nimExe = findExe("nim")
    doAssert nimExe.len > 0, "nim compiler not on PATH"
    let cmd = quoteShell(nimExe) & " c --compileOnly --hints:off" &
      " --warnings:off -d:reproDebugProducerImports" &
      " --maxLoopIterationsVM:" & $lowVmBudget & dslSearchPaths() &
      " --nimcache:" & quoteShell(base / "nimcache") &
      " " & quoteShell(recipeDir / "repro.nim")
    let (output, code) = execCmdEx("cd " & quoteShell(repoRoot) & " && " & cmd)
    checkpoint output
    check "interpretation requires too many iterations" notin output
    check code == 0

    var expected = initHashSet[string]()
    for i in 0 ..< siblingCount:
      expected.incl(siblingName(i) & "\t" &
        (workspace / siblingName(i) / "repro.nim"))
    var imported = initHashSet[string]()
    for record in importedProducers(output):
      check not record.selector.startsWith("absent-tool-")
      imported.incl(record.selector & "\t" & record.path)
    check imported == expected
