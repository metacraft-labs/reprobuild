## A ``uses:`` that names a tool found on PATH adds nothing to the develop set,
## even when a checkout of the tool's source sits where ``uses:`` discovery
## looks.
##
## THE DEFECT. A recipe declares ``defaultToolProvisioning "path"`` and lists
## a tool among its ``uses:`` next to ``grep`` and ``git``. ``uses:``
## discovery resolves a selector to ``<ancestor>/<selector>`` for every
## ancestor of the recipe's directory, so a checkout that happens to be called
## like the tool (a developer keeps the tool's source repository at
## ``~/<tool>``) was taken as a sibling producer: its recipe was folded into
## the solve, and ``repro lock refresh`` wrote its repository into the
## committed lock as a develop-set VCS entry. ``repro develop --all`` then
## cloned that repository on every machine that read the lock, which fails
## where the repository is private. A lock written that way could also carry
## the entry with no ``depends`` edge reaching it, and the pre-push set check
## called such a lock current.
##
## Fixture (the built ``./build/bin/repro``, black-box; real git):
##
##   <scratch>/workspace/
##     app/      repro.nim: path provisioning, ``uses: "ahtool"`` and
##               ``uses: "lib-b"``
##     lib-b/    a library recipe that also ``uses: "ahtool"`` (the
##               control: a sibling the recipe builds against)
##     ahtool/   the tool's source repository: a recipe that declares the
##               ``ahtool`` executable and nothing a consumer compiles against
##
## Asserts:
##   1. ``repro lock refresh`` in ``app`` writes no develop-set entry for the
##      tool's repository (not by the selector, not by the repository's name)
##      and no ``depends`` edge to it, from the root or from ``lib-b``; it
##      does pin ``lib-b``, which the root entry ``depends`` on. Unfixed: an
##      ``ahtool`` VCS entry pointing at the tool's origin, and edges to it.
##      Nor does anything of the tool's recipe reach the solve: no package
##      row for it, and none for the ``gh >=2`` its own ``uses:`` declares
##      (unfixed, that constraint is folded in and pinned).
##   2. ``developSetEdgeGaps`` on a planted lock shaped like the one the
##      defect wrote (an entry no ``depends`` edge reaches) names that entry,
##      and names nothing for a lock whose edges close.
##   3. The pre-push gate refuses that planted lock as
##      ``committed_lock_dependency_set_stale``, naming the entry. Unfixed:
##      the derivation pins the tool too, so the names agree and the gate
##      passes the lock.
##   4. With the tool's checkout moved away, ``repro lock refresh`` over that
##      planted lock exits 0 and drops the entry. Unfixed: exit 5, the pin
##      taken as a develop-set sibling whose recipe the solve cannot reach.
##
## Test-double policy: NO mocks, doubles, or fakes — real git repositories,
## the real built ``repro`` binary, real provider compiles and real solves.
##
## Hermetic: every repository lives in a fresh temp directory; nothing
## touches $HOME or the network.
## Skip rule: ``git`` missing on PATH, or ``repro`` unbuilt.

import std/[os, osproc, strutils, unittest]
import repro_lock
import repro_test_support
import repro_test_support/reasoned_skip
import repro_test_support/recipe_dependencies
import repro_workspace_manifests

const ReprobuildRepoRoot = currentSourcePath().parentDir().parentDir().parentDir()
const reproBinary = ReprobuildRepoRoot / "build/bin/repro".addFileExt(ExeExt)

const consumerRecipe = """
import repro_project_dsl

package app:
  defaultToolProvisioning "path"
  uses:
    # A tool the build finds on PATH, as it finds grep or git.
    "ahtool"
    # A sibling library the build compiles against.
    "lib-b"
  build:
    discard aggregate("app-aggregate", actions = @[])
"""

const toolSourceRecipe = """
import repro_project_dsl

package ahtoolWorkspace:
  defaultToolProvisioning "path"
  uses:
    "gh >=2"
  executable ahtool:
    discard
  build:
    discard aggregate("ahtool-aggregate", actions = @[])
"""
  ## The tool's own repository: it builds the ``ahtool`` executable, and
  ## exports no library, resource type, service or activity. Its own
  ## ``uses:`` must not reach the consumer's solve either.

proc q(value: string): string = quoteShell(value)

proc run(command: string; cwd = ""): tuple[code: int; output: string] =
  let res = execCmdEx(command, workingDir = cwd)
  (code: res.exitCode, output: res.output)

proc git(gitBin, repo, rest: string): tuple[code: int; output: string] =
  run(q(gitBin) & " -C " & q(repo) & " " & rest)

proc initRepo(gitBin, dir, origin: string) =
  ## A git repo at ``dir`` with a bare ``origin`` (a lockable VCS dependency
  ## needs a fetch URL). Commits nothing.
  createDir(dir)
  check git(gitBin, "", "init -q -b main " & q(dir)).code == 0
  check git(gitBin, "", "init -q --bare -b main " & q(origin)).code == 0
  check git(gitBin, dir, "remote add origin " & q(fileUrl(origin))).code == 0
  check git(gitBin, dir, "config user.email t@example.invalid").code == 0
  check git(gitBin, dir, "config user.name Tester").code == 0
  check git(gitBin, dir, "config commit.gpgsign false").code == 0

proc publish(gitBin, dir: string) =
  check git(gitBin, dir, "add -A").code == 0
  check git(gitBin, dir, "commit -q -m init").code == 0
  check git(gitBin, dir, "push -q -u origin main").code == 0

proc fragment(name: string): string =
  "schema = \"reprobuild.workspace.repo.v2\"\n\n[repo]\n" &
    "name = \"" & name & "\"\npath = \"" & name & "\"\n" &
    "remote = \"" & name & "-origin\"\nmainline = \"main\"\n"

proc vcsEntry(name, url, revision: string; depends: seq[string] = @[];
              self = false): LockedDep =
  LockedDep(name: name,
    path: (if self: SelfLockedDepPath else: "../" & name),
    coordinates: Coordinates(kind: ckVcs, url: url, revision: revision),
    integrity: "git-sha1:" & revision, visibility: "public",
    depends: depends)

suite "a path-provisioned tool use adds no develop-set entry":

  test "the closure check names an entry no depends edge reaches":
    const sha = "0123456789abcdef0123456789abcdef01234567"
    let unreached = developSetEdgeGaps([
      vcsEntry("app", "https://example.invalid/app", sha, @["lib-b"],
        self = true),
      vcsEntry("lib-b", "https://example.invalid/lib-b", sha),
      vcsEntry("ahtool", "https://example.invalid/ahtool", sha)])
    check unreached.notReached == @["ahtool"]
    check unreached.noEntry.len == 0
    let dangling = developSetEdgeGaps([
      vcsEntry("app", "https://example.invalid/app", sha, @["lib-b"],
        self = true),
      vcsEntry("lib-b", "https://example.invalid/lib-b", sha, @["lib-c"])])
    check dangling.notReached.len == 0
    check dangling.noEntry == @["lib-c"]
    # Control: a closed graph, reached through a sibling's own edge.
    let closed = developSetEdgeGaps([
      vcsEntry("app", "https://example.invalid/app", sha, @["lib-b"],
        self = true),
      vcsEntry("lib-b", "https://example.invalid/lib-b", sha, @["lib-c"]),
      vcsEntry("lib-c", "https://example.invalid/lib-c", sha)])
    check closed.notReached.len == 0
    check closed.noEntry.len == 0

  test "t_a_path_provisioned_tool_use_adds_no_develop_set_entry":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; this case needs real sibling repositories")
    elif not fileExists(reproBinary):
      skip("build/bin/repro is not built; this case drives the real CLI")
    else:
      let scratch = getTempDir() / ("path-tool-not-develop-set-" &
        $getCurrentProcessId())
      removeDir(scratch)
      createDir(scratch)
      defer: removeDir(scratch)
      let workspace = scratch / "workspace"
      createDir(workspace)
      let app = workspace / "app"
      let libB = workspace / "lib-b"
      let tool = workspace / "ahtool"
      let toolOrigin = scratch / "origin-ahtool.git"
      initRepo(gitBin, app, scratch / "origin-app.git")
      writeFile(app / "repro.nim", consumerRecipe)
      writeFile(app / ".gitignore", ".repro/\n")
      publish(gitBin, app)
      initRepo(gitBin, libB, scratch / "origin-lib-b.git")
      # lib-b uses the tool as well: the edge from a sibling that uses it
      # must not be written either.
      writeDependencyRecipe(libB, ["ahtool"])
      publish(gitBin, libB)
      initRepo(gitBin, tool, toolOrigin)
      writeFile(tool / "repro.nim", toolSourceRecipe)
      writeFile(tool / ".gitignore", ".repro/\n")
      publish(gitBin, tool)
      let toolHead = git(gitBin, tool, "rev-parse HEAD").output.strip()
      # The workspace declares the consumer and its library; the tool's
      # repository is not one of its repos, as on a developer's machine.
      createDir(workspace / "projects")
      createDir(workspace / "repos")
      var project = "schema = \"reprobuild.workspace.project.v1\"\n\n" &
        "[project]\nname = \"app\"\n\n"
      for name in ["app", "lib-b"]:
        project.add("[[remote]]\nname = \"" & name & "-origin\"\nfetch = \"" &
          fileUrl(scratch / ("origin-" & name & ".git")) & "\"\n\n")
      project.add("includes = [\n  \"repos/app.toml\",\n" &
        "  \"repos/lib-b.toml\",\n]\n")
      writeFile(workspace / "projects" / "app.toml", project)
      writeFile(workspace / "repos" / "app.toml", fragment("app"))
      writeFile(workspace / "repos" / "lib-b.toml", fragment("lib-b"))
      writeWorkspaceBranch(workspace, project = "app", branch = "main")
      let lockPath = app / "repro.lock"

      # ---- (1) the refresh records the library, not the tool. -------------
      let refresh = run("REPROBUILD_NO_RUNQUOTA=1 " & q(reproBinary) &
        " lock refresh " & q(app))
      checkpoint("refresh exit=" & $refresh.code)
      checkpoint(refresh.output)
      require refresh.code == 0
      let written = parseLockedDependencies(readFile(lockPath))
      checkpoint(readFile(lockPath))
      var rootDepends: seq[string] = @[]
      var pinsLibB = false
      for d in written.deps:
        if isSelfLockedDep(d):
          rootDepends = d.depends
          continue
        if d.coordinates.kind != ckVcs: continue
        check "ahtool" notin d.depends
        check d.name != "ahtool"
        check d.coordinates.url != fileUrl(toolOrigin)
        check d.coordinates.revision != toolHead
        if d.name == "lib-b": pinsLibB = true
      check pinsLibB
      check "lib-b" in rootDepends
      check "ahtool" notin rootDepends
      # Nothing of the tool's recipe enters the solve: not its package, not
      # the package its own `uses:` names, not that constraint.
      for p in written.packages:
        check p.name != "ahtoolWorkspace"
        check p.name != "gh"
      check "ahtoolWorkspace" notin readFile(lockPath)
      check "\"gh\"" notin readFile(lockPath)

      # ---- (2)/(3) a planted lock with the entry no edge reaches. ----------
      # The shape the defect wrote: the tool's repository pinned at its HEAD,
      # and no `depends` edge naming it.
      var planted = written
      var kept: seq[LockedDep] = @[]
      for d in planted.deps:
        if d.name == "ahtool": continue
        var entry = d
        entry.depends = @[]
        for name in d.depends:
          if name != "ahtool": entry.depends.add(name)
        kept.add(entry)
      kept.add(vcsEntry("ahtool", fileUrl(toolOrigin), toolHead))
      planted.deps = kept
      check developSetEdgeGaps(planted.deps).notReached == @["ahtool"]
      writeFile(lockPath, serializeLockedDependencies(planted))
      check git(gitBin, app, "add repro.lock").code == 0
      check git(gitBin, app, "commit -q -m lock").code == 0
      check git(gitBin, app, "push -q origin HEAD:main").code == 0
      let headSha = git(gitBin, app, "rev-parse HEAD").output.strip()
      let refsFile = scratch / "pushed-refs.txt"
      writeFile(refsFile, "refs/heads/main " & headSha &
        " refs/heads/main 0000000000000000000000000000000000000000\n")
      let plantedBytes = readFile(lockPath)
      let gate = run("REPROBUILD_NO_RUNQUOTA=1 " & q(reproBinary) &
        " check --mode=pre-push --workspace-root=" & q(workspace) &
        " --current-repo=" & q(app) & " --pushed-refs=" & q(refsFile) &
        " --json")
      checkpoint("gate exit=" & $gate.code)
      checkpoint(gate.output)
      check gate.code == 2
      check "committed_lock_dependency_set_stale" in gate.output
      check "extra=ahtool" in gate.output
      check "not-reached=ahtool" in gate.output
      # The gate reads; it never rewrites the lock it judges.
      check readFile(lockPath) == plantedBytes

      # ---- (4) the planted pin is not carried forward. ---------------------
      # The tool's checkout is gone from where discovery looks (as on a CI
      # runner, or any machine without it). An entry no edge reaches is not
      # evidence of a sibling: the refresh neither refuses over it nor keeps
      # it. Unfixed: exit 5, the committed pin named as a develop-set sibling
      # whose recipe the solve cannot reach.
      moveDir(tool, scratch / "ahtool-elsewhere")
      let dropped = run("REPROBUILD_NO_RUNQUOTA=1 " & q(reproBinary) &
        " lock refresh " & q(app))
      checkpoint("refresh over the planted pin exit=" & $dropped.code)
      checkpoint(dropped.output)
      check dropped.code == 0
      var stillPinned = false
      for d in parseLockedDependencies(readFile(lockPath)).deps:
        if d.name == "ahtool" and not isSelfLockedDep(d): stillPinned = true
      check not stillPinned
