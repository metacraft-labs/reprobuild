## Re-running a materializing workspace verb RECREATES a checkout that was
## deleted since the last run, and never reports a repo as cloned when no
## checkout exists afterwards.
##
## Contract: ``repro workspace init`` and ``repro workspace pull`` are
## resumable. Re-running the identical command skips the repos already on
## disk and (re-)clones the missing ones, and the report says exactly how far
## the run got, so a repo listed under ``cloned`` has a checkout on disk.
##
## The regression it pins: ``init`` ran its per-repo clone through the build
## engine with a CACHEABLE ``gitCloneAction``, whose only declared output is a
## small receipt. After ``rm -rf <checkout>`` a second ``init`` had the same
## action id, inputs and receipt path, so the engine served the receipt from
## the action cache and never ran ``git clone``. ``init`` then listed the repo
## under ``cloned`` with exit 0 while the checkout did not exist. ``pull``
## built its clone the same way. ``repro sync`` was unaffected because its
## clone is non-cacheable.
##
## Fixture (hermetic, real git, no mocks): one local bare upstream ``parent``
## with one commit on ``main``; project ``beta`` includes it. Each case
## materializes the workspace, deletes the checkout, re-runs the SAME verb in
## the SAME workspace (so the action cache from the first run is present),
## and checks that the checkout is back at the upstream's head.

import std/[json, os, osproc, strutils, tempfiles, unittest]

import repro_test_support
import repro_workspace_manifests

proc q(value: string): string = quoteShell(value)

proc requireGit(command: string): string =
  let res = execCmdEx(command)
  if res.exitCode != 0:
    checkpoint("command failed: " & command & "\nexit=" & $res.exitCode &
      "\n" & res.output)
    quit 1
  res.output.strip()

proc repoRoot(): string =
  result = currentSourcePath().parentDir.parentDir.parentDir

proc reproBinary(): string =
  requireBinary(repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt),
    "reprobuild.apps.repro")

type
  Fixture = object
    scratch: string
    reproBin: string
    gitBin: string
    workspaceRoot: string
    upstreamHead: string

proc setupFixture(gitBin, slug: string): Fixture =
  result.scratch = createTempDir("repro-init-recreates-" & slug & "-", "")
  result.reproBin = reproBinary()
  result.gitBin = gitBin
  let origin = result.scratch / "origin-parent.git"
  let seed = result.scratch / "seed-parent"
  discard requireGit(q(gitBin) & " init -q --bare -b main " & q(origin))
  discard requireGit(q(gitBin) & " init -q -b main " & q(seed))
  discard requireGit(q(gitBin) & " -C " & q(seed) &
    " config user.email tester@example.invalid")
  discard requireGit(q(gitBin) & " -C " & q(seed) &
    " config user.name \"Init Tester\"")
  writeFile(seed / "README.md", "init-recreates fixture\n")
  discard requireGit(q(gitBin) & " -C " & q(seed) & " add README.md")
  discard requireGit(q(gitBin) & " -C " & q(seed) & " commit -q -m fixture")
  discard requireGit(q(gitBin) & " -C " & q(seed) &
    " remote add origin " & q(origin))
  discard requireGit(q(gitBin) & " -C " & q(seed) & " push -q origin main")
  result.upstreamHead = requireGit(q(gitBin) & " -C " & q(seed) &
    " rev-parse HEAD")

  let ws = result.scratch / "workspace"
  createDir(ws / "projects")
  createDir(ws / "repos")
  writeFile(ws / "repos" / "parent.toml",
    "schema = \"reprobuild.workspace.repo.v2\"\n\n" &
    "[repo]\nname = \"parent\"\npath = \"parent\"\n" &
    "remote = \"parent-origin\"\nmainline = \"main\"\n")
  writeFile(ws / "projects" / "beta.toml",
    "schema = \"reprobuild.workspace.project.v1\"\n\n" &
    "[project]\nname = \"beta\"\n\n" &
    "[[remote]]\nname = \"parent-origin\"\nfetch = \"" & fileUrl(origin) &
    "\"\n\nincludes = [\n  \"repos/parent.toml\",\n]\n")
  writeWorkspaceProjects(ws, @["beta"])
  result.workspaceRoot = ws

proc runReproSplit(fx: Fixture; args: openArray[string]): CmdSplitResult =
  var argv = @[fx.reproBin]
  for a in args: argv.add(a)
  argv.add("--workspace-root=" & fx.workspaceRoot)
  runShellSplit(shellCommand(argv))

proc checkoutHead(fx: Fixture): string =
  ## The checkout's HEAD, or "" when there is no usable checkout.
  let path = fx.workspaceRoot / "parent"
  if not dirExists(path / ".git"):
    return ""
  let res = execCmdEx(q(fx.gitBin) & " -C " & q(path) & " rev-parse HEAD")
  if res.exitCode != 0: "" else: res.output.strip()

proc jsonDocument(stdoutText: string): JsonNode =
  let lines = stdoutText.splitLines()
  for i, line in lines:
    if line.startsWith("{"):
      return parseJson(lines[i .. ^1].join("\n"))
  checkpoint("no JSON document on stdout:\n" & stdoutText)
  raise newException(ValueError, "no JSON document on stdout")

proc clonedPaths(doc: JsonNode): seq[string] =
  if doc.hasKey("cloned"):
    for entry in doc["cloned"]:
      result.add(entry["path"].getStr())

suite "a re-run recreates a checkout deleted since the last run":

  test "workspace init re-clones a deleted checkout and reports it cloned":
    let gitBin = findExe("git")
    require gitBin.len > 0
    let fx = setupFixture(gitBin, "init")
    defer: removeDir(fx.scratch)

    let first = runReproSplit(fx, ["workspace", "init", "beta", "--json"])
    checkpoint(first.stdout)
    checkpoint(first.stderr)
    check first.code == 0
    check clonedPaths(jsonDocument(first.stdout)) == @["parent"]
    check checkoutHead(fx) == fx.upstreamHead

    removeDir(fx.workspaceRoot / "parent")
    check not dirExists(fx.workspaceRoot / "parent")

    let again = runReproSplit(fx, ["workspace", "init", "beta", "--json"])
    checkpoint(again.stdout)
    checkpoint(again.stderr)
    check again.code == 0
    # The repo is reported cloned AND the checkout exists: the report must
    # describe what is on disk, not what an action-cache entry remembers.
    check clonedPaths(jsonDocument(again.stdout)) == @["parent"]
    check checkoutHead(fx) == fx.upstreamHead

  test "workspace pull re-clones a deleted checkout":
    let gitBin = findExe("git")
    require gitBin.len > 0
    let fx = setupFixture(gitBin, "pull")
    defer: removeDir(fx.scratch)

    let first = runReproSplit(fx, ["workspace", "pull"])
    checkpoint(first.stdout)
    checkpoint(first.stderr)
    check first.code == 0
    check checkoutHead(fx) == fx.upstreamHead

    removeDir(fx.workspaceRoot / "parent")

    let again = runReproSplit(fx, ["workspace", "pull"])
    checkpoint(again.stdout)
    checkpoint(again.stderr)
    check again.code == 0
    check checkoutHead(fx) == fx.upstreamHead
