## ``repro switch --mainline`` and the ``--fetch`` / ``--no-fetch`` axis.
##
## Drives the compiled ``repro`` binary against hermetic three-repo workspaces
## whose fragments declare DIFFERENT tracking branches, which is the whole
## point of ``--mainline``: in a real workspace the mainline is `dev` for
## product repos, `latest` for spec repos and `live` for infra, so a single
## branch name cannot express "put me back on trunk".
##
## Sub-cases (each its own ``test_switch_*`` block):
##
##   1. ``test_switch_mainline_sends_each_repo_to_its_declared_branch``
##      Three fragments declaring `dev` / `latest` / `live`; every repo lands
##      on its own, the report's per-entry ``targetBranch`` and role fields
##      (``role``, ``resolvedRole``, ``roleBranch``, ``fallbackPath``) record
##      which, and ``[workspace].branch`` is deliberately NOT rewritten because
##      no single branch describes the workspace.
##   2. ``test_switch_mainline_refuses_fragment_without_branch``
##      A revision-only fragment declares no mainline, so it does not load:
##      the switch is refused before anything moves, naming the fragment and
##      ``repo.mainline`` — not reported per repo under a refusal tag.
##   3. ``test_switch_mainline_rejects_branch_positional``
##      ``--mainline dev`` is a usage error, not a precedence question.
##   4. ``test_switch_fetch_by_default_fast_forwards_behind_branch``
##      The remote moved after cloning; the default fetch picks it up and the
##      repo is reported ``fast_forwarded`` with HEAD at the new tip.
##   5. ``test_switch_no_fetch_leaves_behind_branch_untouched``
##      Same fixture with ``--no-fetch``: the switch succeeds but HEAD stays
##      at the stale commit, proving the axis actually controls something.
##   6. ``test_switch_refuses_diverged_branch_instead_of_repointing``
##      Local and remote both moved. `switch` REFUSES (exit 2) and leaves the
##      local commit reachable — it must never `checkout -B` the branch to the
##      remote tip the way the ungated `pull` path once did.
##   7. ``test_switch_prefetch_refetches_an_advanced_tcp_upstream_after_a_warm_switch``
##      The ``--fetch`` pre-pass reaches the remote on EVERY run: a first
##      ``switch --mainline`` leaves its fetch receipt and the engine cache
##      behind, the remote then advances, and the second switch must fetch the
##      new tip and fast-forward rather than let that receipt answer for the
##      fetch (CLI/switch.md §"Fetching").
##   8. ``test_switch_fetch_and_track_refetches_an_advanced_tcp_upstream``
##      The same for the fetch-and-track step of a branch that exists only on
##      the remote: run twice under ``--no-fetch`` (so it is the only fetch),
##      with the local branch deleted and the remote branch advanced in
##      between, the second run must create the branch at the NEW tip.
##
## Cases 7 and 8 serve the origin with ``git daemon`` on a loopback port, so
## the remote advancing changes nothing on the local filesystem that the
## engine could notice: only actually running ``git fetch`` sees the new tip.
##
## No mocks: real git repositories on the real filesystem, driven through the
## real `repro` binary, and a real ``git daemon`` for cases 7 and 8. Skip rule:
## ``git`` missing on PATH; cases 7 and 8 also require ``git daemon``.

import std/[json, net, options, os, osproc, strutils, tempfiles, unittest]

import repro_test_support
import repro_workspace_manifests

proc q(value: string): string = quoteShell(value)

proc runCmd(command: string; cwd = ""): tuple[code: int; output: string] =
  let res = execCmdEx(command, workingDir = cwd)
  (code: res.exitCode, output: res.output)

proc removeDirEventually(path: string) =
  for attempt in 0 ..< 20:
    if not dirExists(path):
      return
    try:
      removeDir(path)
      return
    except OSError:
      if attempt == 19:
        raise
      sleep(100)

proc requireGit(command: string; cwd = ""): string =
  let res = runCmd(command, cwd)
  if res.code != 0:
    checkpoint("command failed: " & command & "\nexit=" & $res.code &
      "\n" & res.output)
    quit 1
  res.output

proc repoRoot(): string =
  result = currentSourcePath().parentDir.parentDir.parentDir

proc reproBinary(): string =
  requireBinary(repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt),
    "reprobuild.apps.repro")

# ---- fixture ---------------------------------------------------------------

type
  RepoSeed = object
    name: string
    origin: string
    seedPath: string

  Fixture = object
    scratch: string
    reproBin: string
    workspaceRoot: string
    seeds: seq[RepoSeed]

proc seedOrigin(gitBin, originPath, workPath, branch: string) =
  ## Seed a bare origin whose primary branch is ``branch``, with one commit.
  discard requireGit(q(gitBin) & " init --bare -b " & branch & " " &
    q(originPath))
  discard requireGit(q(gitBin) & " init -b " & branch & " " & q(workPath))
  discard requireGit(q(gitBin) & " -C " & q(workPath) &
    " config user.email tester@example.invalid")
  discard requireGit(q(gitBin) & " -C " & q(workPath) &
    " config user.name \"Switch Tester\"")
  writeFile(workPath / "README.md", "fixture\n")
  discard requireGit(q(gitBin) & " -C " & q(workPath) & " add README.md")
  discard requireGit(q(gitBin) & " -C " & q(workPath) & " commit -m fixture")
  discard requireGit(q(gitBin) & " -C " & q(workPath) &
    " remote add origin " & q(originPath))
  discard requireGit(q(gitBin) & " -C " & q(workPath) &
    " push origin " & branch)

proc advanceOrigin(gitBin, seedPath, branch, marker: string): string =
  ## Add a commit on ``branch`` in the seed tree and push it. Returns the SHA.
  discard requireGit(q(gitBin) & " -C " & q(seedPath) & " switch " & branch)
  writeFile(seedPath / (marker & ".txt"), marker & "\n")
  discard requireGit(q(gitBin) & " -C " & q(seedPath) & " add -A")
  discard requireGit(q(gitBin) & " -C " & q(seedPath) &
    " commit -m " & q("advance " & marker))
  discard requireGit(q(gitBin) & " -C " & q(seedPath) &
    " push origin " & branch)
  requireGit(q(gitBin) & " -C " & q(seedPath) & " rev-parse HEAD").strip()

proc cloneInto(gitBin, originPath, targetPath: string) =
  discard requireGit(q(gitBin) & " clone " &
    q(fileUrl(originPath)) & " " & q(targetPath))
  discard requireGit(q(gitBin) & " -C " & q(targetPath) &
    " config user.email tester@example.invalid")
  discard requireGit(q(gitBin) & " -C " & q(targetPath) &
    " config user.name \"Switch Tester\"")

proc currentBranch(gitBin, repoPath: string): string =
  let res = runCmd(q(gitBin) & " -C " & q(repoPath) &
    " symbolic-ref --short -q HEAD")
  if res.code != 0: "" else: res.output.strip()

proc headSha(gitBin, repoPath: string): string =
  requireGit(q(gitBin) & " -C " & q(repoPath) & " rev-parse HEAD").strip()

proc commitReachable(gitBin, repoPath, sha: string): bool =
  ## Is ``sha`` still reachable from SOME ref? The divergence case turns on
  ## this: a repoint would orphan the local commit.
  runCmd(q(gitBin) & " -C " & q(repoPath) &
    " merge-base --is-ancestor " & sha & " HEAD").code == 0

proc projectToml(seeds: seq[RepoSeed]): string =
  result =
    "schema = \"reprobuild.workspace.project.v1\"\n\n" &
    "[project]\n" &
    "name = \"mainline-fixture\"\n" &
    "\n"
  for s in seeds:
    result.add("[[remote]]\nname = \"" & s.name & "-origin\"\nfetch = \"" &
      fileUrl(s.origin) & "\"\n\n")
  result.add("includes = [\n")
  for s in seeds:
    result.add("  \"repos/" & s.name & ".toml\",\n")
  result.add("]\n")

proc fragmentToml(name, branch: string; useBranchField: bool): string =
  ## ``useBranchField = false`` writes a revision-only fragment: it declares no
  ## mainline, which no fragment may omit (Workspace-Branch-Roles.md §3.3), so
  ## the manifest does not load.
  result =
    "schema = \"reprobuild.workspace.repo.v2\"\n\n" &
    "[repo]\n" &
    "name = \"" & name & "\"\n" &
    "path = \"" & name & "\"\n" &
    "remote = \"" & name & "-origin\"\n"
  if useBranchField:
    result.add("mainline = \"" & branch & "\"\n")
  else:
    result.add("revision = \"" & branch & "\"\n")

proc setupFixture(gitBin, slug: string;
                  specs: seq[tuple[name, branch: string;
                                   useBranchField: bool]]): Fixture =
  result.scratch = createTempDir("repro-switch-mainline-" & slug & "-", "")
  result.reproBin = reproBinary()
  for spec in specs:
    var seed = RepoSeed(name: spec.name)
    seed.origin = result.scratch / ("origin-" & spec.name & ".git")
    seed.seedPath = result.scratch / ("seed-" & spec.name)
    seedOrigin(gitBin, seed.origin, seed.seedPath, spec.branch)
    result.seeds.add(seed)

  let workspaceRoot = result.scratch / "workspace"
  createDir(workspaceRoot)
  createDir(workspaceRoot / "projects")
  createDir(workspaceRoot / "repos")
  writeFile(workspaceRoot / "projects" / "mainline-fixture.toml",
    projectToml(result.seeds))
  for i, spec in specs:
    writeFile(workspaceRoot / "repos" / (spec.name & ".toml"),
      fragmentToml(spec.name, spec.branch, spec.useBranchField))
  result.workspaceRoot = workspaceRoot

proc cloneAll(gitBin: string; fx: Fixture) =
  for s in fx.seeds:
    cloneInto(gitBin, s.origin, fx.workspaceRoot / s.name)

proc seedMetadata(fx: Fixture; branch: string) =
  writeWorkspaceBranch(fx.workspaceRoot,
    project = "mainline-fixture", branch = branch)

proc invokeSwitch(fx: Fixture; extra: seq[string]): CmdResult =
  var argv = @[fx.reproBin, "switch", "--write-report", "--yes",
    "--workspace-root=" & fx.workspaceRoot]
  argv.add(extra)
  runShell(shellCommand(argv))

proc readReport(fx: Fixture): JsonNode =
  let reportPath = fx.workspaceRoot / ".repro" / "build" / "reports" /
    "switch-report.json"
  check fileExists(reportPath)
  parseFile(reportPath)

proc entryByName(report: JsonNode; name: string): JsonNode =
  for entry in report["repos"]:
    if entry["name"].getStr() == name:
      return entry
  newJNull()

proc gitRev(gitBin, repoPath, rev: string): string =
  let res = runCmd(q(gitBin) & " -C " & q(repoPath) &
    " rev-parse --verify -q " & q(rev))
  if res.code != 0: "" else: res.output.strip()

type GitDaemon = object
  process: Process
  url: string  ## ``git://`` URL of ``origin-<name>.git`` under the scratch dir

proc startGitDaemon(gitBin: string; fx: Fixture; repoName: string): GitDaemon =
  ## Serve the fixture's bare origins over TCP on a free loopback port and
  ## point both the manifest and (via ``cloneOverTcp``) the checkout at it.
  ## A ``file://`` origin would let a cache key that hashed the origin's files
  ## notice the advance; a TCP remote leaves nothing local to notice.
  let execPath = requireGit(q(gitBin) & " --exec-path").strip()
  require fileExists(execPath / "git-daemon")
  let port = block:
    let s = newSocket()
    s.bindAddr(Port(0), "127.0.0.1")
    let p = int(s.getLocalAddr()[1])
    s.close()
    p
  result.process = startProcess(gitBin, args = @["daemon", "--reuseaddr",
    "--export-all", "--listen=127.0.0.1", "--port=" & $port,
    "--base-path=" & fx.scratch, fx.scratch],
    options = {poStdErrToStdOut})
  result.url = "git://127.0.0.1:" & $port & "/origin-" & repoName & ".git"
  var listening = false
  for attempt in 0 ..< 100:
    if runCmd(q(gitBin) & " ls-remote " & q(result.url)).code == 0:
      listening = true
      break
    sleep(100)
  require listening
  let manifest = fx.workspaceRoot / "projects" / "mainline-fixture.toml"
  for s in fx.seeds:
    if s.name == repoName:
      writeFile(manifest, readFile(manifest).replace(fileUrl(s.origin),
        result.url))

proc stop(d: GitDaemon) =
  d.process.terminate()
  discard d.process.waitForExit()
  d.process.close()

proc cloneOverTcp(gitBin, url, targetPath: string) =
  discard requireGit(q(gitBin) & " clone " & q(url) & " " & q(targetPath))
  discard requireGit(q(gitBin) & " -C " & q(targetPath) &
    " config user.email tester@example.invalid")
  discard requireGit(q(gitBin) & " -C " & q(targetPath) &
    " config user.name \"Switch Tester\"")

proc receiptsMatching(fx: Fixture; pattern: string): seq[string] =
  for path in walkFiles(fx.workspaceRoot / ".repro" / "workspace" /
      "receipts" / pattern):
    result.add(path)

# ---- the suite -------------------------------------------------------------

suite "repro switch --mainline / --fetch":

  test "test_switch_mainline_sends_each_repo_to_its_declared_branch":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      # The heterogeneous case this flag exists for: three repos, three
      # different mainlines, one command.
      let fx = setupFixture(gitBin, "heterogeneous", @[
        (name: "prod", branch: "dev", useBranchField: true),
        (name: "specs", branch: "latest", useBranchField: true),
        (name: "infra", branch: "live", useBranchField: true)])
      defer: removeDirEventually(fx.scratch)

      cloneAll(gitBin, fx)
      seedMetadata(fx, "some-feature-branch")

      let res = invokeSwitch(fx, @["--mainline"])
      if res.code != 0:
        checkpoint("output: " & res.output)
      check res.code == 0

      let report = readReport(fx)
      check report["exitCode"].getInt() == 0
      # No single requested branch under --mainline.
      check report["branch"].getStr() == ""

      check entryByName(report, "prod")["targetBranch"].getStr() == "dev"
      check entryByName(report, "specs")["targetBranch"].getStr() == "latest"
      check entryByName(report, "infra")["targetBranch"].getStr() == "live"
      # §4.4's role fields name the role each target came from.
      check report["role"].getStr() == "mainline"
      for (name, branch) in [("prod", "dev"), ("specs", "latest"),
                             ("infra", "live")]:
        let entry = entryByName(report, name)
        check entry["role"].getStr() == "mainline"
        check entry["resolvedRole"].getStr() == "mainline"
        check entry["roleBranch"].getStr() == branch
        check entry["fallbackPath"].len == 0

      # Each repo was already on its own mainline (that is what `git clone`
      # leaves you on), so this is the no-op arm — the value under test is
      # that each repo was aimed at the RIGHT branch, not that it moved.
      for entry in report["repos"]:
        check entry["outcome"].getStr() == "already_on_branch"

      check currentBranch(gitBin, fx.workspaceRoot / "prod") == "dev"
      check currentBranch(gitBin, fx.workspaceRoot / "specs") == "latest"
      check currentBranch(gitBin, fx.workspaceRoot / "infra") == "live"

      # No single branch describes this workspace, so the metadata is left
      # alone rather than being given a name that fits none of the repos.
      let recorded = readWorkspaceBranch(fx.workspaceRoot)
      check recorded.isSome
      check recorded.get() == "some-feature-branch"

  test "test_switch_mainline_refuses_fragment_without_branch":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      # ``specs`` is revision-only, so it declares no branch to aim at.
      let fx = setupFixture(gitBin, "no-branch-field", @[
        (name: "prod", branch: "dev", useBranchField: true),
        (name: "specs", branch: "latest", useBranchField: false)])
      defer: removeDirEventually(fx.scratch)

      cloneAll(gitBin, fx)
      seedMetadata(fx, "main")
      let prodBefore = currentBranch(gitBin, fx.workspaceRoot / "prod")

      let res = invokeSwitch(fx, @["--mainline"])
      checkpoint(res.output)
      check res.code != 0
      # Principle 2: the diagnostic must name the offending FRAGMENT and the
      # key it lacks, since that is the file and the line the operator has to
      # edit.
      check (fx.workspaceRoot / "repos" / "specs.toml") in res.output
      check "repo.mainline" in res.output
      # The retired per-repo refusal tag is gone with the shape it reported.
      check "no_mainline_branch_refused" notin res.output

      # Refused before anything moved.
      check currentBranch(gitBin, fx.workspaceRoot / "prod") == prodBefore

  test "test_switch_mainline_rejects_branch_positional":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "usage", @[
        (name: "prod", branch: "dev", useBranchField: true)])
      defer: removeDirEventually(fx.scratch)
      cloneAll(gitBin, fx)
      seedMetadata(fx, "dev")

      let res = invokeSwitch(fx, @["--mainline", "dev"])
      check res.code != 0
      check res.output.contains("takes no branch positional")

  test "test_switch_fetch_by_default_fast_forwards_behind_branch":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "ff-default", @[
        (name: "prod", branch: "dev", useBranchField: true)])
      defer: removeDirEventually(fx.scratch)

      cloneAll(gitBin, fx)
      seedMetadata(fx, "dev")
      let staleSha = headSha(gitBin, fx.workspaceRoot / "prod")

      # The remote moves AFTER the clone — the situation the default exists
      # for. Without a fetch the workspace would look current and build old
      # code.
      let advancedSha = advanceOrigin(gitBin, fx.seeds[0].seedPath,
        "dev", "newer")
      check advancedSha != staleSha

      let res = invokeSwitch(fx, @["--mainline"])
      if res.code != 0:
        checkpoint("output: " & res.output)
      check res.code == 0

      let report = readReport(fx)
      check report["exitCode"].getInt() == 0
      check entryByName(report, "prod")["outcome"].getStr() == "fast_forwarded"

      # HEAD actually advanced to the remote tip.
      check headSha(gitBin, fx.workspaceRoot / "prod") == advancedSha
      check currentBranch(gitBin, fx.workspaceRoot / "prod") == "dev"

  test "test_switch_no_fetch_leaves_behind_branch_untouched":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "no-fetch", @[
        (name: "prod", branch: "dev", useBranchField: true)])
      defer: removeDirEventually(fx.scratch)

      cloneAll(gitBin, fx)
      seedMetadata(fx, "dev")
      let staleSha = headSha(gitBin, fx.workspaceRoot / "prod")
      let advancedSha = advanceOrigin(gitBin, fx.seeds[0].seedPath,
        "dev", "newer")
      check advancedSha != staleSha

      let res = invokeSwitch(fx, @["--mainline", "--no-fetch"])
      if res.code != 0:
        checkpoint("output: " & res.output)
      check res.code == 0

      let report = readReport(fx)
      check report["exitCode"].getInt() == 0
      # No fetch, so no fast-forward: the repo is simply already on `dev`.
      check entryByName(report, "prod")["outcome"].getStr() ==
        "already_on_branch"
      # The axis controls something real: HEAD is STILL the stale commit.
      check headSha(gitBin, fx.workspaceRoot / "prod") == staleSha

  test "test_switch_refuses_diverged_branch_instead_of_repointing":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "diverged", @[
        (name: "prod", branch: "dev", useBranchField: true)])
      defer: removeDirEventually(fx.scratch)

      cloneAll(gitBin, fx)
      seedMetadata(fx, "dev")
      let repoPath = fx.workspaceRoot / "prod"

      # Local commit the remote does not carry...
      writeFile(repoPath / "local-work.txt", "precious\n")
      discard requireGit(q(gitBin) & " -C " & q(repoPath) & " add -A")
      discard requireGit(q(gitBin) & " -C " & q(repoPath) &
        " commit -m " & q("unpublished local work"))
      let localSha = headSha(gitBin, repoPath)

      # ...and a remote commit the local branch does not carry. Both moved:
      # this is genuine divergence, not a fast-forward in either direction.
      discard advanceOrigin(gitBin, fx.seeds[0].seedPath, "dev", "remote-side")

      let res = invokeSwitch(fx, @["--mainline"])
      check res.code == 2

      let report = readReport(fx)
      check report["exitCode"].getInt() == 2
      let entry = entryByName(report, "prod")
      check entry["outcome"].getStr() == "diverged_refused"
      check entry["diagnostic"].getStr().contains("diverged")

      # The whole point: the local commit SURVIVED. A `checkout -B` to the
      # remote tip would have orphaned it.
      check headSha(gitBin, repoPath) == localSha
      check commitReachable(gitBin, repoPath, localSha)
      check fileExists(repoPath / "local-work.txt")

  test "test_switch_prefetch_refetches_an_advanced_tcp_upstream_after_a_warm_switch":
    let gitBin = findExe("git")
    require gitBin.len > 0
    let fx = setupFixture(gitBin, "tcp-prefetch", @[
      (name: "prod", branch: "dev", useBranchField: true)])
    defer: removeDirEventually(fx.scratch)
    let daemon = startGitDaemon(gitBin, fx, "prod")
    defer: daemon.stop()
    let repoPath = fx.workspaceRoot / "prod"
    cloneOverTcp(gitBin, daemon.url, repoPath)
    seedMetadata(fx, "dev")
    let base = headSha(gitBin, repoPath)

    # Warm switch: nothing to do, and its prefetch leaves a receipt behind.
    let warm = invokeSwitch(fx, @["--mainline"])
    checkpoint("warm switch output: " & warm.output)
    require warm.code == 0
    check entryByName(readReport(fx), "prod")["outcome"].getStr() ==
      "already_on_branch"
    require receiptsMatching(fx, "switch-prefetch-*.receipt").len == 1

    let advanced = advanceOrigin(gitBin, fx.seeds[0].seedPath, "dev", "moved")
    require advanced != base
    # The checkout has not seen the advance: only a fetch can show it.
    require gitRev(gitBin, repoPath, "refs/remotes/origin/dev") == base

    let res = invokeSwitch(fx, @["--mainline"])
    checkpoint("second switch output: " & res.output)
    check res.code == 0
    check entryByName(readReport(fx), "prod")["outcome"].getStr() ==
      "fast_forwarded"
    check gitRev(gitBin, repoPath, "refs/remotes/origin/dev") == advanced
    check headSha(gitBin, repoPath) == advanced
    check currentBranch(gitBin, repoPath) == "dev"

  test "test_switch_fetch_and_track_refetches_an_advanced_tcp_upstream":
    let gitBin = findExe("git")
    require gitBin.len > 0
    let fx = setupFixture(gitBin, "tcp-fetch-track", @[
      (name: "prod", branch: "dev", useBranchField: true)])
    defer: removeDirEventually(fx.scratch)
    let seed = fx.seeds[0].seedPath
    # ``feat`` exists only on the remote.
    discard requireGit(q(gitBin) & " -C " & q(seed) & " switch -c feat")
    let featA = advanceOrigin(gitBin, seed, "feat", "feat-a")
    let daemon = startGitDaemon(gitBin, fx, "prod")
    defer: daemon.stop()
    let repoPath = fx.workspaceRoot / "prod"
    cloneOverTcp(gitBin, daemon.url, repoPath)
    seedMetadata(fx, "dev")

    # First run: ``--no-fetch`` leaves fetch-and-track as the only fetch.
    let first = invokeSwitch(fx, @["--no-fetch", "feat"])
    checkpoint("first switch output: " & first.output)
    require first.code == 0
    require currentBranch(gitBin, repoPath) == "feat"
    require headSha(gitBin, repoPath) == featA
    require receiptsMatching(fx, "checkout-fetch-*.receipt").len == 1

    # Back to ``dev`` and forget the local ``feat``, so the next run takes the
    # same fetch-and-track path with the same action id; then ``feat`` moves
    # on the remote.
    let back = invokeSwitch(fx, @["--no-fetch", "dev"])
    checkpoint("back to dev output: " & back.output)
    require back.code == 0
    require currentBranch(gitBin, repoPath) == "dev"
    discard requireGit(q(gitBin) & " -C " & q(repoPath) & " branch -D feat")
    let featB = advanceOrigin(gitBin, seed, "feat", "feat-b")
    require featB != featA
    require gitRev(gitBin, repoPath, "refs/remotes/origin/feat") == featA

    let res = invokeSwitch(fx, @["--no-fetch", "feat"])
    checkpoint("second switch output: " & res.output)
    check res.code == 0
    check currentBranch(gitBin, repoPath) == "feat"
    check gitRev(gitBin, repoPath, "refs/remotes/origin/feat") == featB
    check headSha(gitBin, repoPath) == featB
