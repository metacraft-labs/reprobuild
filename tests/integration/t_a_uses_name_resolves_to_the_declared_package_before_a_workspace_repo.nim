## A ``uses:`` name resolves to the package the consumer's own project
## declares before any workspace repository of that name, and sibling
## discovery never reaches a checkout outside the workspace.
##
## The defects this pins:
##   * a consumer that declares ``package foo:`` in its own ``foo_tools.nim``
##     and names it with ``uses: "foo"``, in a workspace that registers a
##     ``foo`` repository (``repos/foo.toml``, the tool's upstream source,
##     not checked out): the lock writer took ``foo`` for that repository, a
##     develop-set sibling expected at ``<ws>/foo``, and refused (exit 5)
##     because it was not checked out;
##   * the walk that finds ``<ancestor>/<name>`` went past the workspace
##     root, so a checkout kept in the home directory beside the workspace
##     (``~/tool``) became the producer of a recipe's ``uses: "tool"`` and its
##     own version ranges reached the workspace's solve;
##   * a sibling that is only a NAMESAKE (``packages/source/libffi`` declares
##     ``libffiSource``) shadowed the catalog interface ``libffi``.
##
## Fixture (built ``./build/bin/repro``, black-box). One workspace, with a
## state file (``writeWorkspaceBranch``) that makes ``<scratch>/ws`` its root:
##
##   <scratch>/
##     ws/
##       repos/{consumer,mid,foo}.toml   foo is registered (path ``foo``)
##       consumer/  repro.nim       package consumer  uses: "foo", "mid",
##                                         "outside", "bar", "baz"
##                  foo_tools.nim   package foo   (imported by repro.nim)
##       mid/       package mid_pkg   a sibling inside the workspace
##       foo/       (case 2 only) a checkout of the registered ``foo`` repo,
##                  whose recipe declares ``package fooWorkspace``
##       bar/       package barSource -- a namesake of the catalog's ``bar``
##       baz/       package baz -- the develop checkout of the catalog's ``baz``
##     outside/     package outside_pkg -- beside ``ws``, OUTSIDE it
##     catalog/     packages/interfaces/{bar,baz}/repro.nim, the catalog
##                  (``REPROBUILD_PACKAGES_ROOT``)
##
## Asserts:
##   1. ``foo`` registered and NOT checked out: ``repro lock refresh``
##      exits 0, writes a lock with no ``foo`` entry, and says nothing about a
##      sibling not checked out. Unfixed: exit 5, "develop-set sibling 'foo'
##      is not checked out" (the issue's refusal), and no lock.
##   2. ``foo`` checked out with a recipe of its own: the refresh still exits
##      0, the lock has no ``foo`` entry and no ``fooWorkspace`` package --
##      the sibling's recipe was not read. Unfixed: its recipe is folded and
##      ``foo`` is pinned as a sibling.
##   3. ``outside`` (beside the workspace) is never a sibling: no lock entry,
##      no ``outside_pkg`` package, in both runs. Unfixed: pinned as a
##      sibling, its package in the lock.
##   4. ``bar``: the catalog defines ``bar`` and the sibling ``bar`` declares
##      only ``barSource``, so the catalog's interface is taken and ``bar`` is
##      not pinned as a sibling. Unfixed: pinned, and ``barSource`` read.
##   5. Positive controls (each checked on the lock's ``deps`` entries, which
##      carry ``coord_kind``; the solver's ``packages`` list names every
##      ``uses:`` target whether it is a sibling or not). ``mid``, a sibling inside the workspace that
##      nothing else defines, IS discovered and pinned (its ``mid`` entry);
##      ``baz``, whose sibling recipe declares ``package baz`` itself, is the
##      develop checkout of the catalog's package and stays a pinned sibling.
##      ``qux``, a namesake (its recipe declares ``quxWorkspace``) that the
##      catalog does not define, also stays the sibling: nothing above a
##      sibling declares the name. Without them, a fix that stopped all
##      sibling discovery, put every catalog interface ahead of every
##      sibling, or dropped every namesake, would pass 1-4.
##   6. Ambiguity: the consumer's own project declares ``baz`` too, while the
##      sibling ``baz`` declares ``package baz``. The refresh fails and the
##      diagnostic names both declarations; it never resolves either way in
##      silence. Unfixed: the sibling is taken without a word.
##   7. Declaration order: an earlier ``package`` block names ``mid`` (the
##      sibling), and a module of the consumer's own project declares
##      ``package mid`` afterwards. The refresh fails naming both. Unfixed:
##      accepted, so one name meant two things in one compile.
##   8. ``ahx``: a checkout named like a tool a PATH-provisioned consumer
##      uses, whose recipe declares ``ahxWorkspace`` and exports nothing. Only
##      the ``package`` macro decides this case (the engine's fold already
##      left such a namesake out), so the recipe is poisoned with a
##      compile-time assertion: the refresh succeeds and pins no ``ahx`` only
##      if the macro never imports it. Unfixed: the import fails the compile.
##   9. A forged sidecar entry: a module of the consumer calls
##      ``registerUseResolvedWithoutSibling("baz")`` although the sibling
##      ``baz`` declares ``package baz``. The fold must not honour it: ``baz``
##      stays pinned. (The registrar does not exist before this change, so an
##      unfixed engine fails this case at compile time.)
##
## Test-double policy: NO mocks, doubles, or fakes -- real git repositories,
## the real built ``repro`` binary, real provider compiles and real solves.
## Hermetic: every repo lives in a fresh tempdir; nothing touches $HOME.
## Skip rule: ``git`` missing on PATH, or repro unbuilt.
## Baseline: ``REPRO_TEST_REPRO_BINARY=<an installed repro>`` runs every case
## against that engine instead of this checkout's build.

import std/[os, osproc, strutils, unittest]
import repro_test_support
import repro_test_support/reasoned_skip
import repro_workspace_manifests

const ReprobuildRepoRoot = currentSourcePath().parentDir().parentDir().parentDir()
  ## The reprobuild checkout root, from this source file's path rather than
  ## the working directory.
const builtReproBinary =
  ReprobuildRepoRoot / "build/bin/repro".addFileExt(ExeExt)
let reproBinary = getEnv("REPRO_TEST_REPRO_BINARY", builtReproBinary)
  ## The CLI under test: this checkout's build, or the binary
  ## ``REPRO_TEST_REPRO_BINARY`` names -- set it to an installed engine to
  ## show which of these assertions that engine fails (the baseline). Not a
  ## double: it is the real CLI either way.

const consumerRecipe = """
import repro_project_dsl
import foo_tools

package consumer:
  defaultToolProvisioning "path"
  uses:
    "foo"
    "mid"
    "outside"
    "bar"
    "baz"
    "qux"
  build:
    discard aggregate("consumer-aggregate", actions = @[])
"""

const catalogInterface = """
import repro_project_dsl

package $1:
  discard
"""

const ahxRecipe = """
import repro_project_dsl

static:
  doAssert false, "the namesake recipe of ahx was imported into a consumer"

package ahxWorkspace:
  defaultToolProvisioning "path"
  build:
    discard aggregate("ahx-workspace-aggregate", actions = @[])
"""
  ## Any compile that imports this recipe fails: case 8 passes only when the
  ## ``package`` macro leaves the namesake out.

const ahxConsumerRecipe = """
import repro_project_dsl

package consumer:
  defaultToolProvisioning "path"
  uses:
    "ahx"
  build:
    discard aggregate("consumer-aggregate", actions = @[])
"""

const forgeModule = """
## Lists ``baz`` as resolved without its sibling, as no macro would: the
## sibling ``baz`` declares ``package baz``.
import repro_dsl_stdlib/configurables
registerUseResolvedWithoutSibling("baz")
"""

proc siblingRecipe(package: string): string =
  "import repro_project_dsl\n\npackage " & package & ":\n" &
    "  library " & package & "\n  defaultToolProvisioning \"path\"\n" &
    "  build:\n    discard aggregate(\"" & package &
    "-aggregate\", actions = @[])\n"

const fooToolsModule = """
## The consumer's own declaration of the ``foo`` tool, in a module of its
## own, beside the recipe.
import repro_project_dsl

package foo:
  discard
"""

const fooRepoRecipe = """
import repro_project_dsl

package fooWorkspace:
  defaultToolProvisioning "path"
  build:
    discard aggregate("foo-workspace-aggregate", actions = @[])
"""

const midRecipe = """
import repro_project_dsl

package mid_pkg:
  library mid
  defaultToolProvisioning "path"
  build:
    discard aggregate("mid-aggregate", actions = @[])
"""

const outsideRecipe = """
import repro_project_dsl

package outside_pkg:
  library outside
  defaultToolProvisioning "path"
  build:
    discard aggregate("outside-aggregate", actions = @[])
"""

proc q(value: string): string = quoteShell(value)

proc run(command: string; cwd = ""): tuple[code: int; output: string] =
  let res = execCmdEx(command, workingDir = cwd)
  (code: res.exitCode, output: res.output)

proc git(gitBin, repo, rest: string): tuple[code: int; output: string] =
  run(q(gitBin) & " -C " & q(repo) & " " & rest)

proc initRepoWith(gitBin, dir: string; files: openArray[(string, string)];
    origin: string) =
  ## A git repo at ``dir`` whose single commit carries ``files``, pushed to a
  ## bare ``origin`` (a lockable sibling needs a fetch URL).
  createDir(dir)
  check git(gitBin, "", "init -q -b main " & q(dir)).code == 0
  check git(gitBin, "", "init -q --bare -b main " & q(origin)).code == 0
  check git(gitBin, dir, "remote add origin " & q(fileUrl(origin))).code == 0
  check git(gitBin, dir, "config user.email t@example.invalid").code == 0
  check git(gitBin, dir, "config user.name Tester").code == 0
  for (name, body) in files:
    writeFile(dir / name, body)
  check git(gitBin, dir, "add -A").code == 0
  check git(gitBin, dir, "commit -q -m init").code == 0
  check git(gitBin, dir, "push -q -u origin main").code == 0

proc fragment(name: string): string =
  ## A workspace repo fragment for ``name`` at ``<workspace>/<name>``.
  "schema = \"reprobuild.workspace.repo.v2\"\n\n[repo]\n" &
    "name = \"" & name & "\"\npath = \"" & name & "\"\n" &
    "remote = \"" & name & "-origin\"\nmainline = \"main\"\n"

proc depEntry(lockBody, name: string): bool =
  ## Whether the lock's ``deps`` table records a repository named ``name``.
  ## Only a ``deps`` entry carries ``coord_kind``: the solver's ``packages``
  ## list spells every ``uses:`` target ``{ name = "<x>", version = ...``,
  ## sibling or not, so matching the name alone proves nothing.
  ("{ name = \"" & name & "\", coord_kind = ") in lockBody

proc checkDiscovery(lockBody: string) =
  ## Assertions 2-4, over one written lock.
  check not depEntry(lockBody, "foo")
  check "fooWorkspace" notin lockBody
  check not depEntry(lockBody, "outside")
  check "outside_pkg" notin lockBody
  check depEntry(lockBody, "mid")
  check not depEntry(lockBody, "bar")
  check "barSource" notin lockBody
  check depEntry(lockBody, "baz")
  # A namesake the catalog does not define stays the sibling when it exports
  # a library: nothing above a workspace sibling declares ``qux``.
  check depEntry(lockBody, "qux")

suite "a uses: name resolves to the declared package before a workspace repo":

  test "t_a_uses_name_resolves_to_the_declared_package_before_a_workspace_repo":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; this case needs real sibling repositories")
    elif not fileExists(reproBinary):
      skip("build/bin/repro is not built; this case drives the real CLI")
    else:
      let scratch = getTempDir() / ("uses-declared-before-repo-" &
        $getCurrentProcessId())
      removeDir(scratch)
      createDir(scratch)
      defer: removeDir(scratch)
      let workspace = scratch / "ws"
      createDir(workspace)
      let consumer = workspace / "consumer"
      initRepoWith(gitBin, consumer,
        [("repro.nim", consumerRecipe), ("foo_tools.nim", fooToolsModule)],
        origin = scratch / "origin-consumer.git")
      initRepoWith(gitBin, workspace / "mid", [("repro.nim", midRecipe)],
        origin = scratch / "origin-mid.git")
      initRepoWith(gitBin, workspace / "bar",
        [("repro.nim", siblingRecipe("barSource"))],
        origin = scratch / "origin-bar.git")
      initRepoWith(gitBin, workspace / "baz",
        [("repro.nim", siblingRecipe("baz"))],
        origin = scratch / "origin-baz.git")
      initRepoWith(gitBin, workspace / "qux",
        [("repro.nim", siblingRecipe("quxWorkspace"))],
        origin = scratch / "origin-qux.git")
      let catalog = scratch / "catalog"
      for name in ["bar", "baz"]:
        createDir(catalog / "packages" / "interfaces" / name)
      initRepoWith(gitBin, catalog,
        [("packages/interfaces/bar/repro.nim", catalogInterface % "bar"),
         ("packages/interfaces/baz/repro.nim", catalogInterface % "baz")],
        origin = scratch / "origin-catalog.git")
      let hadCatalogEnv = existsEnv("REPROBUILD_PACKAGES_ROOT")
      let oldCatalogEnv = getEnv("REPROBUILD_PACKAGES_ROOT")
      putEnv("REPROBUILD_PACKAGES_ROOT", catalog)
      defer:
        if hadCatalogEnv: putEnv("REPROBUILD_PACKAGES_ROOT", oldCatalogEnv)
        else: delEnv("REPROBUILD_PACKAGES_ROOT")
      # Beside the workspace root, not in it: discovery from ``consumer``
      # used to probe ``<scratch>/outside`` one level above the workspace.
      initRepoWith(gitBin, scratch / "outside",
        [("repro.nim", outsideRecipe)],
        origin = scratch / "origin-outside.git")

      createDir(workspace / "projects")
      createDir(workspace / "repos")
      var project = "schema = \"reprobuild.workspace.project.v1\"\n\n" &
        "[project]\nname = \"app\"\n\n"
      for name in ["consumer", "mid", "foo"]:
        project.add("[[remote]]\nname = \"" & name & "-origin\"\nfetch = \"" &
          fileUrl(scratch / ("origin-" & name & ".git")) & "\"\n\n")
      project.add("includes = [\n  \"repos/consumer.toml\",\n" &
        "  \"repos/mid.toml\",\n  \"repos/foo.toml\",\n]\n")
      writeFile(workspace / "projects" / "app.toml", project)
      for name in ["consumer", "mid", "foo"]:
        writeFile(workspace / "repos" / (name & ".toml"), fragment(name))
      writeWorkspaceBranch(workspace, project = "app", branch = "main")
      let lockPath = consumer / "repro.lock"

      # ---- (1) foo registered, not checked out: the declared package. -----
      let absent = run(q(reproBinary) & " lock refresh " & q(consumer))
      checkpoint("foo absent: refresh exit=" & $absent.code)
      checkpoint(absent.output)
      check absent.code == 0
      check "not checked out" notin absent.output
      check "'foo'" notin absent.output
      check fileExists(lockPath)
      if fileExists(lockPath):
        let absentLock = readFile(lockPath)
        checkpoint(absentLock)
        checkDiscovery(absentLock)

      # ---- (2) foo checked out with a recipe: still the declared package. --
      initRepoWith(gitBin, workspace / "foo", [("repro.nim", fooRepoRecipe)],
        origin = scratch / "origin-foo.git")
      removeFile(lockPath)
      let present = run(q(reproBinary) & " lock refresh " & q(consumer))
      checkpoint("foo present: refresh exit=" & $present.code)
      checkpoint(present.output)
      check present.code == 0
      check fileExists(lockPath)
      if fileExists(lockPath):
        let presentLock = readFile(lockPath)
        checkpoint(presentLock)
        checkDiscovery(presentLock)

      # ---- (6) own `baz` beside a sibling that declares `baz`: ambiguous. --
      writeFile(consumer / "baz_tools.nim", catalogInterface % "baz")
      writeFile(consumer / "repro.nim",
        consumerRecipe.replace("import foo_tools\n",
          "import foo_tools\nimport baz_tools\n"))
      removeFile(lockPath)
      let ambiguous = run(q(reproBinary) & " lock refresh " & q(consumer))
      checkpoint("ambiguous: refresh exit=" & $ambiguous.code)
      checkpoint(ambiguous.output)
      check ambiguous.code != 0
      check "ambiguous" in ambiguous.output
      check "baz_tools.nim" in ambiguous.output
      check (workspace / "baz" / "repro.nim") in ambiguous.output

      # ---- (7) a package declared after its name went to a sibling. --------
      # An earlier block of the consumer's recipe names ``mid`` (resolved to
      # the sibling), then a module of the consumer's own project declares
      # ``package mid``: one name would mean two things in one compile.
      writeFile(consumer / "late_mid.nim", catalogInterface % "mid")
      writeFile(consumer / "repro.nim", """
import repro_project_dsl

package early:
  defaultToolProvisioning "path"
  uses:
    "mid"
  build:
    discard aggregate("early-aggregate", actions = @[])

import late_mid
""")
      removeFile(lockPath)
      let late = run(q(reproBinary) & " lock refresh " & q(consumer))
      checkpoint("late declaration: refresh exit=" & $late.code)
      checkpoint(late.output)
      check late.code != 0
      check "after `uses: \"mid\"`" in late.output
      check "late_mid.nim" in late.output

      # ---- (8) a PATH tool's namesake is never imported. -------------------
      initRepoWith(gitBin, workspace / "ahx", [("repro.nim", ahxRecipe)],
        origin = scratch / "origin-ahx.git")
      writeFile(consumer / "repro.nim", ahxConsumerRecipe)
      removeFile(lockPath)
      let pathTool = run(q(reproBinary) & " lock refresh " & q(consumer))
      checkpoint("path-tool namesake: refresh exit=" & $pathTool.code)
      checkpoint(pathTool.output)
      check pathTool.code == 0
      check "namesake recipe of ahx was imported" notin pathTool.output
      check fileExists(lockPath)
      if fileExists(lockPath):
        check not depEntry(readFile(lockPath), "ahx")

      # ---- (9) a forged sidecar entry does not drop a real sibling. --------
      writeFile(consumer / "forge.nim", forgeModule)
      writeFile(consumer / "repro.nim",
        consumerRecipe.replace("import foo_tools\n",
          "import foo_tools\nimport forge\n"))
      removeFile(lockPath)
      let forged = run(q(reproBinary) & " lock refresh " & q(consumer))
      checkpoint("forged sidecar: refresh exit=" & $forged.code)
      checkpoint(forged.output)
      check forged.code == 0
      check fileExists(lockPath)
      if fileExists(lockPath):
        let forgedLock = readFile(lockPath)
        checkpoint(forgedLock)
        check depEntry(forgedLock, "baz")
