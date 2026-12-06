## `repro hooks ensure --vcs` never writes hooks through a link.
##
## The workspace sweep (`ensureWorkspaceHooks`, also run by `repro health
## --fix`, `repro branch` and the hook wiring of a `repro sync` clone) walks
## every participating repo, rewrites a relative `core.hooksPath` and writes
## `.git/hooks/<hook>` and `<hook>.repro-managed`. It found each repo with
## `git rev-parse --show-toplevel`, which resolves links, so:
##
##   * a member whose path is a link to a repository elsewhere
##     (`lib-b -> /elsewhere/repo`), and
##   * a member reached through a link above it (a committed
##     `vendor -> ../elsewhere` above `vendor/lib-c`)
##
## had the managed hooks written into, and `core.hooksPath` repaired in, the
## repository outside the workspace, at exit 0. And a `core.hooksPath` that
## names a directory in the work tree (`.husky`) wrote the hooks wherever a
## committed link at that directory pointed.
##
## Refused now, as `repro sync` refuses the same checkouts
## (`checkoutLinkRefusal`) and with the same remedy; the hooks directory by
## `hooksDirLinkRefusal`. The rest of the workspace is still wired, the
## invocation exits 1, and each refused repo carries one
## `refused-checkout-through-link` entry in the report.
##
## A hook FILE that is a link is never written or chmod'ed through either:
## `chmod(2)` follows a link, so a managed body or dispatcher that was a link
## to a byte-identical file had its target made executable, and so did a
## foreign hook chained to `<hook>.repro-local`. A managed name that is a link
## is replaced with the managed file (the names are Reprobuild's in the hooks
## directory, and the rename replaces the link itself); a chained foreign hook
## keeps its link, unchanged. `repro health`'s `vcs-hooks` row reports the
## refused members as refused, without reading their hooks.
##
## Kept working: a member that is a linked worktree of a repository outside
## the workspace (its `.git` is a gitfile and its hooks directory is the main
## repository's), which is what Git itself runs hooks from.
##
## Skip rule: `git` missing on PATH.

import std/[json, os, osproc, sequtils, strutils, tempfiles, unittest]

import repro_test_support
import repro_test_support/reasoned_skip
import repro_workspace_manifests

proc q(value: string): string = quoteShell(value)

proc mustRun(command: string) =
  let res = execCmdEx(command)
  if res.exitCode != 0:
    checkpoint("command failed: " & command & "\nexit=" & $res.exitCode &
      "\n" & res.output)
    quit 1

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

proc reproBinary(): string =
  requireBinary(repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt),
    "reprobuild.apps.repro")

proc fragment(name, path: string): string =
  "schema = \"reprobuild.workspace.repo.v2\"\n\n[repo]\nname = \"" & name &
    "\"\npath = \"" & path & "\"\nremote = \"origin\"\nmainline = \"main\"\n"

type Fixture = object
  scratch, git, origin, workspace: string
  outsideB, outsideC, outsideHusky, outsideMainE: string

proc gitIn(fx: Fixture; dir: string; args: string) =
  mustRun(q(fx.git) & " -C " & q(dir) & " " & args)

proc cloneTo(fx: Fixture; target: string) =
  mustRun(q(fx.git) & " clone -q " & q(fileUrl(fx.origin)) & " " & q(target))

proc managedBodies(hooksDir: string): int =
  if not dirExists(hooksDir): return 0
  for kind, path in walkDir(hooksDir):
    if path.endsWith(".repro-managed"): inc result

proc setupFixture(slug: string): Fixture =
  result.git = findExe("git")
  result.scratch = createTempDir("repro-hooks-link-" & slug & "-", "")
  let fx = result
  let seed = fx.scratch / "seed"
  result.origin = fx.scratch / "origin.git"
  mustRun(q(fx.git) & " init -q --bare -b main " & q(result.origin))
  mustRun(q(fx.git) & " init -q -b main " & q(seed))
  writeFile(seed / "README.md", "fixture\n")
  for args in ["config user.email tester@example.invalid",
               "config user.name Tester", "add README.md",
               "commit -q -m fixture",
               "remote add origin " & q(result.origin),
               "push -q origin main"]:
    mustRun(q(fx.git) & " -C " & q(seed) & " " & args)
  let ws = fx.scratch / "workspace"
  result.workspace = ws
  createDir(ws / "projects")
  createDir(ws / "repos")
  writeFile(ws / "projects" / "linked.toml",
    "schema = \"reprobuild.workspace.project.v1\"\n\n[project]\n" &
    "name = \"linked\"\n\n[[remote]]\nname = \"origin\"\nfetch = \"" &
    fileUrl(result.origin) & "\"\n\nincludes = [\"repos/lib-a.toml\", " &
    "\"repos/lib-b.toml\", \"repos/lib-c.toml\", \"repos/lib-d.toml\", " &
    "\"repos/lib-e.toml\"]\n")
  writeFile(ws / "repos" / "lib-a.toml", fragment("lib-a", "lib-a"))
  writeFile(ws / "repos" / "lib-b.toml", fragment("lib-b", "lib-b"))
  writeFile(ws / "repos" / "lib-c.toml", fragment("lib-c", "vendor/lib-c"))
  writeFile(ws / "repos" / "lib-d.toml", fragment("lib-d", "lib-d"))
  writeFile(ws / "repos" / "lib-e.toml", fragment("lib-e", "lib-e"))
  writeWorkspaceBranch(ws, project = "linked", branch = "main")
  let r = result
  # lib-a: an ordinary checkout, the control.
  cloneTo(r, ws / "lib-a")
  # lib-b: the member path is a link to a repository outside.
  result.outsideB = fx.scratch / "outside-b"
  cloneTo(r, result.outsideB)
  createSymlink(result.outsideB, ws / "lib-b")
  # vendor/lib-c: a link above the member path.
  result.outsideC = fx.scratch / "outside-vendor"
  cloneTo(r, result.outsideC / "lib-c")
  createSymlink(result.outsideC, ws / "vendor")
  # lib-d: core.hooksPath names `.husky`, which is a link out of the tree.
  cloneTo(r, ws / "lib-d")
  result.outsideHusky = fx.scratch / "outside-husky"
  createDir(result.outsideHusky)
  createSymlink(result.outsideHusky, ws / "lib-d" / ".husky")
  gitIn(r, ws / "lib-d", "config core.hooksPath .husky")
  # lib-e: a linked worktree of a repository outside (legitimate).
  result.outsideMainE = fx.scratch / "outside-main-e"
  cloneTo(r, result.outsideMainE)
  gitIn(r, result.outsideMainE, "worktree add -q -b wt-e " & q(ws / "lib-e"))

proc ensure(fx: Fixture): CmdResult =
  runShell(shellCommand(@[reproBinary(), "hooks", "ensure", "--vcs",
    "--write-report", "--workspace-root=" & fx.workspace]))

proc report(fx: Fixture): JsonNode =
  parseFile(fx.workspace / ".repro" / "build" / "reports" /
    "hooks-report.json")

proc outcomes(report: JsonNode; repo: string): seq[string] =
  for entry in report["entries"]:
    if entry["repo"].getStr() == repo:
      result.add(entry["outcome"].getStr())

proc gitConfig(fx: Fixture; dir, key: string): string =
  let res = execCmdEx(q(fx.git) & " -C " & q(dir) & " config --get " & key)
  if res.exitCode == 0: res.output.strip() else: ""

proc vcsHooksRow(fx: Fixture): JsonNode =
  ## The `vcs-hooks` row of `repro health --json`. stdout alone: health
  ## writes progress to stderr.
  let output = execProcess(reproBinary(), args = @["health", "--json",
    "--workspace-root=" & fx.workspace], options = {})
  checkpoint("health --json output:\n" & output)
  for entry in parseJson(output)["checks"]:
    if entry["name"].getStr() == "vcs-hooks":
      return entry
  doAssert false, "health emitted no vcs-hooks row"

proc isExecutable(path: string): bool =
  fpUserExec in getFilePermissions(path)

suite "repro hooks ensure --vcs never writes hooks through a link":

  test "a member reached through a link, and a hooks path through one, are refused":
    if findExe("git").len == 0:
      skip("git is not on PATH; this case needs real git repositories")
    else:
      let fx = setupFixture("sweep")
      defer: removeDir(fx.scratch)
      # A relative hooks path in the outside repositories: the sweep used to
      # rewrite it (`ensureWorktreeSafeHooksPath`) in the repository outside.
      gitIn(fx, fx.outsideB, "config core.hooksPath .git/hooks")
      gitIn(fx, fx.outsideC / "lib-c", "config core.hooksPath .git/hooks")
      let res = ensure(fx)
      checkpoint("output: " & res.output)
      check res.code == 1
      # Nothing was written outside the workspace.
      check managedBodies(fx.outsideB / ".git" / "hooks") == 0
      check managedBodies(fx.outsideC / "lib-c" / ".git" / "hooks") == 0
      check gitConfig(fx, fx.outsideB, "core.hooksPath") == ".git/hooks"
      check gitConfig(fx, fx.outsideC / "lib-c", "core.hooksPath") ==
        ".git/hooks"
      check managedBodies(fx.outsideHusky) == 0
      check toSeq(walkDir(fx.outsideHusky)).len == 0
      # Refused before the path repair: a refused repo's relative
      # `core.hooksPath` is not rewritten either.
      check gitConfig(fx, fx.workspace / "lib-d", "core.hooksPath") == ".husky"
      # Each refusal names the link and the remedy.
      check res.output.contains("REFUSED: not installing the managed hooks " &
        "into " & fx.workspace / "lib-b")
      check res.output.contains(fx.workspace / "vendor" &
        " is a symbolic link (or junction)")
      check res.output.contains(fx.workspace / "lib-d" / ".husky" &
        " is a symbolic link (or junction)")
      check res.output.contains("Remedy: remove or replace the link yourself")
      let rep = report(fx)
      for repo in ["lib-b", "lib-c", "lib-d"]:
        check outcomes(rep, repo) == @["refused-checkout-through-link"]
        for entry in rep["entries"]:
          if entry["repo"].getStr() == repo:
            check entry["remedy"].getStr().startsWith("REFUSED:")
      # The rest of the workspace is still wired: the control, and the
      # worktree, whose hooks are its main repository's.
      check outcomes(rep, "lib-a").len == 5
      check "refused-checkout-through-link" notin outcomes(rep, "lib-a")
      check managedBodies(fx.workspace / "lib-a" / ".git" / "hooks") == 5
      check outcomes(rep, "lib-e").len == 5
      check "refused-checkout-through-link" notin outcomes(rep, "lib-e")
      check managedBodies(fx.outsideMainE / ".git" / "hooks") == 5
      # `repro health` reports the same members as refused, reads nothing
      # through their links, and offers no `--fix` for them: the rest is
      # wired, so there is nothing a sweep would change.
      let row = vcsHooksRow(fx)
      let detail = row["detail"].getStr()
      check row["status"].getStr() == "fail"
      check "REFUSED-THROUGH-LINK" in detail
      check "lib-b (checkout: " & fx.workspace / "lib-b" &
        " is a symbolic link (or junction))" in detail
      check "lib-c (checkout: " & fx.workspace / "vendor" &
        " is a symbolic link (or junction))" in detail
      check "lib-d (hooks directory: " in detail
      check "lib-a" notin detail
      check row["remedy"].getStr().startsWith(
        "remove or replace the link yourself")
      check row["fixable"].getBool() == false
      check managedBodies(fx.outsideB / ".git" / "hooks") == 0
      check toSeq(walkDir(fx.outsideHusky)).len == 0

  test "a single-repo ensure refuses a hooks path through a committed link":
    if findExe("git").len == 0:
      skip("git is not on PATH; this case needs real git repositories")
    else:
      let fx = setupFixture("single")
      defer: removeDir(fx.scratch)
      let res = runShell(shellCommand(@[reproBinary(), "hooks", "ensure",
        "--vcs", fx.workspace / "lib-d"]))
      checkpoint("output: " & res.output)
      check res.code != 0
      check res.output.contains(fx.workspace / "lib-d" / ".husky" &
        " is a symbolic link (or junction)")
      check toSeq(walkDir(fx.outsideHusky)).len == 0
      check gitConfig(fx, fx.workspace / "lib-d", "core.hooksPath") == ".husky"
      # `uninstall` deletes and moves hook files, so it is refused too: a
      # managed body in the directory outside is left where it is.
      let planted = fx.outsideHusky / "pre-push.repro-managed"
      writeFile(planted, "#!/bin/sh\n# reprobuild managed pre-push hook\n")
      let un = runShell(shellCommand(@[reproBinary(), "hooks", "uninstall",
        "--vcs", fx.workspace / "lib-d"]))
      checkpoint("output: " & un.output)
      check un.code != 0
      check un.output.contains(fx.workspace / "lib-d" / ".husky" &
        " is a symbolic link (or junction)")
      check fileExists(planted)
      removeFile(planted)
      # A hooks path that is a REAL directory in the tree is still installed
      # into: the refusal is about the link, not about `core.hooksPath`.
      removeFile(fx.workspace / "lib-d" / ".husky")
      createDir(fx.workspace / "lib-d" / ".husky")
      let again = runShell(shellCommand(@[reproBinary(), "hooks", "ensure",
        "--vcs", fx.workspace / "lib-d"]))
      checkpoint("output: " & again.output)
      check again.code == 0
      check managedBodies(fx.workspace / "lib-d" / ".husky") == 5

  test "a managed or chained hook FILE that is a link is never written or chmod'ed through":
    if findExe("git").len == 0:
      skip("git is not on PATH; this case needs real git repositories")
    else:
      let fx = setupFixture("hookfile")
      defer: removeDir(fx.scratch)
      let lib = fx.workspace / "lib-a"
      let hooks = lib / ".git" / "hooks"
      let first = runShell(shellCommand(@[reproBinary(), "hooks", "ensure",
        "--vcs", lib]))
      checkpoint("output: " & first.output)
      check first.code == 0
      check managedBodies(hooks) == 5
      # Three link shapes, each to a mode-644 file outside the repository:
      #   pre-push.repro-managed -> a byte-identical managed body
      #   post-commit            -> a byte-identical dispatcher
      #   post-merge             -> a foreign user hook (chained)
      let outside = fx.scratch / "outside-hook-files"
      createDir(outside)
      var targets: seq[(string, string)]
      for (name, body) in [
          ("pre-push.repro-managed",
           readFile(hooks / "pre-push.repro-managed")),
          ("post-commit", readFile(hooks / "post-commit")),
          ("post-merge", "#!/bin/sh\necho user post-merge\n")]:
        let target = outside / name
        writeFile(target, body)
        setFilePermissions(target, {fpUserRead, fpUserWrite, fpGroupRead,
          fpOthersRead})
        removeFile(hooks / name)
        createSymlink(target, hooks / name)
        targets.add((target, body))
      let res = runShell(shellCommand(@[reproBinary(), "hooks", "ensure",
        "--vcs", lib]))
      checkpoint("output: " & res.output)
      check res.code == 0
      # No target was written or made executable.
      for (target, body) in targets:
        checkpoint("target " & target)
        check readFile(target) == body
        check not isExecutable(target)
      # The managed names hold real, executable files again, with the
      # managed content; the foreign hook is chained as the link it was.
      for name in ["pre-push.repro-managed", "post-commit"]:
        checkpoint("managed " & name)
        check not symlinkExists(hooks / name)
        check fileExists(hooks / name)
        check isExecutable(hooks / name)
      check readFile(hooks / "pre-push.repro-managed") == targets[0][1]
      check readFile(hooks / "post-commit") == targets[1][1]
      check symlinkExists(hooks / "post-merge.repro-local")
      check expandSymlink(hooks / "post-merge.repro-local") == targets[2][0]
      check not symlinkExists(hooks / "post-merge")
      check isExecutable(hooks / "post-merge")
      check managedBodies(hooks) == 5
