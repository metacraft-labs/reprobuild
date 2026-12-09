## The pre-push gate fails CLOSED in a mini-workspace that has a settings file
## and no resolved manifest checkout.
##
## The codetracer landing train builds in mini-workspaces nested under the
## root workspace: a never-committed `repro-workspace.toml` and every sibling
## of the lock cloned beside it, with no `.repro/` state and no manifests. The
## settings file makes the mini-workspace the workspace root, which is what
## makes builds there use its own checkouts. For the pre-push gate the same
## root was "a workspace with no resolved manifest checkout", and the gate
## printed "not a workspace; nothing to enforce ... pre-push gate is a no-op"
## and exited 0. Five commits reached codetracer `agents` that way (7a4c7598)
## with none of the publication checks run (2026-12-09).
##
## Cases, all against the built `repro`, real git repositories and local bare
## origins (no network):
##
##   1. CONTROL: a member of a full workspace (state file + manifests). The
##      gate enforces: it announces its mode and does not print the
##      non-workspace verdict. A change that disabled enforcement everywhere
##      would fail here, so case 2 cannot pass vacuously.
##   2. The nested mini-workspace, laid out as the train lays it out (inside
##      the full workspace, settings file only, the member cloned beside it).
##      The gate refuses with exit 2, naming the mini-workspace root and "no
##      resolved manifest checkout". Then a REAL `git push` through a pre-push
##      hook that runs the gate is refused and the origin does not move.
##   3. A plain repository in no workspace keeps the RA-10 no-op (exit 0), and
##      its wording now says the gate did not run.
##
## Falsifiability: restoring the old branch (no-op whenever the root is not
## initialized) makes case 2 exit 0 and the push land.

import repro_test_support/binary_cache_route
import std/[os, osproc, strutils, unittest]
import repro_test_support/reasoned_skip

const SourceRoot = currentSourcePath().parentDir.parentDir.parentDir
const ReproBinary = SourceRoot / "build" / "bin" / addFileExt("repro", ExeExt)

proc q(value: string): string = quoteShell(value)

proc run(command: string): tuple[code: int; output: string] =
  let res = execCmdEx(command, options = {poStdErrToStdOut, poUsePath})
  (res.exitCode, res.output)

proc git(gitBin, repo, rest: string): tuple[code: int; output: string] =
  if repo.len == 0: run(q(gitBin) & " " & rest)
  else: run(q(gitBin) & " -C " & q(repo) & " " & rest)

proc requireGit(gitBin, repo, rest: string) =
  let res = git(gitBin, repo, rest)
  if res.code != 0:
    raise newException(IOError, "git failed: " & rest & "\nexit=" &
      $res.code & "\n" & res.output)

proc configureIdentity(gitBin, repo: string) =
  requireGit(gitBin, repo, "config user.email gate@example.invalid")
  requireGit(gitBin, repo, "config user.name \"Gate Fixture\"")
  requireGit(gitBin, repo, "config commit.gpgsign false")

proc seedRepo(gitBin, path, origin: string) =
  ## A real repository with one commit, published to a local bare origin.
  requireGit(gitBin, "", "init --bare -b main " & q(origin))
  createDir(path)
  requireGit(gitBin, "", "init -b main " & q(path))
  configureIdentity(gitBin, path)
  writeFile(path / "README.md", "mini-workspace gate fixture\n")
  requireGit(gitBin, path, "add README.md")
  requireGit(gitBin, path, "commit -m seed")
  requireGit(gitBin, path, "remote add origin " & q(origin))
  requireGit(gitBin, path, "push -u origin main")

proc checkPrePush(currentRepo: string): tuple[code: int; output: string] =
  ## The managed hook's call shape: `--current-repo` only, so the gate's own
  ## root resolution decides.
  run(q(ReproBinary) & " check --mode=pre-push --current-repo=" & q(currentRepo))

const NoopMarker = "not a workspace"

suite "the pre-push gate fails closed in a settings-only mini-workspace":
  test "t_pre_push_gate_fails_closed_in_a_settings_only_mini_workspace":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; this case needs real repositories and a real push")
    elif not fileExists(ReproBinary):
      skip("build/bin/repro is missing; run `just build` first")
    else:
      let scratch = getTempDir() / "repro-mini-ws-gate-" & $getCurrentProcessId()
      removeDir(scratch)
      createDir(scratch)
      defer: removeDir(scratch)
      let savedConfig = getEnv("REPRO_WORKSPACE_CONFIG")
      delEnv("REPRO_WORKSPACE_CONFIG")
      defer:
        if savedConfig.len > 0: putEnv("REPRO_WORKSPACE_CONFIG", savedConfig)

      let origins = scratch / "origins"
      createDir(origins)

      # ---- a full workspace: state file + resolved manifests ----------------
      let workspace = scratch / "workspace"
      createDir(workspace / ".repro")
      writeFile(workspace / ".repro" / "workspace-state.toml", """
schema = "reprobuild.workspace.state.v1"

[workspace]
project = "demo"
""")
      createDir(workspace / "projects")
      writeFile(workspace / "projects" / "demo.toml", """
schema = "reprobuild.workspace.project.v1"

member_repos = [
  "member",
]

[project]
name = "demo"
""")
      createDir(workspace / "repos")
      writeFile(workspace / "repos" / "member.toml", """
schema = "reprobuild.workspace.repo.v2"

[repo]
name = "member"
path = "member"
url_prefix = "example"
mainline = "main"
""")
      createDir(workspace / "url-prefixes")
      writeFile(workspace / "url-prefixes" / "example.toml",
        "schema = \"reprobuild.workspace.url-prefix.v1\"\n\n" &
        "[url-prefix]\n" &
        "name = \"example\"\n" &
        "url = \"" & origins & "\"\n")
      let member = workspace / "member"
      seedRepo(gitBin, member, origins / "member")

      # (1) CONTROL: the full workspace enforces.
      let enforced = checkPrePush(member)
      checkpoint("full workspace -> " & $enforced.code & "\n" & enforced.output)
      check NoopMarker notin enforced.output
      check "push REFUSED" notin enforced.output
      check "mode=pre-push" in enforced.output

      # ---- (2) the nested mini-workspace, as the landing train lays it out --
      let mini = workspace / "ws-mini"
      createDir(mini)
      writeFile(mini / "repro-workspace.toml", """
schema = "reprobuild.workspace.settings.v1"
[workspace]
mainline = "dev"
""")
      let miniMember = mini / "member"
      requireGit(gitBin, "", "clone -q " & q(origins / "member") & " " &
        q(miniMember))
      configureIdentity(gitBin, miniMember)
      require not dirExists(mini / ".repro")

      let refused = checkPrePush(miniMember)
      checkpoint("mini-workspace -> " & $refused.code & "\n" & refused.output)
      check refused.code == 2
      check ("push REFUSED: " & mini & " is a workspace root (" &
        mini / "repro-workspace.toml" & ")") in refused.output
      check "no resolved manifest checkout" in refused.output
      check "nothing to enforce" notin refused.output
      check "no-op" notin refused.output

      # A real push through a hook that runs the gate does not land.
      let hook = miniMember / ".git" / "hooks" / "pre-push"
      writeFile(hook, "#!/bin/sh\nexec " & q(ReproBinary) &
        " check --mode=pre-push --current-repo=\"$(git rev-parse " &
        "--show-toplevel)\"\n")
      setFilePermissions(hook, {fpUserRead, fpUserWrite, fpUserExec})
      let before = git(gitBin, origins / "member", "rev-parse main").output.strip()
      writeFile(miniMember / "change.txt", "ungated change\n")
      requireGit(gitBin, miniMember, "add change.txt")
      requireGit(gitBin, miniMember, "commit -q -m ungated")
      let pushed = git(gitBin, miniMember, "push origin HEAD:main")
      checkpoint("mini-workspace push -> " & $pushed.code & "\n" & pushed.output)
      check pushed.code != 0
      check "push REFUSED" in pushed.output
      check git(gitBin, origins / "member", "rev-parse main").output.strip() ==
        before

      # ---- (3) a repository in no workspace keeps the RA-10 no-op ----------
      let plain = scratch / "plain"
      seedRepo(gitBin, plain, origins / "plain")
      let plainRun = checkPrePush(plain)
      checkpoint("plain repo -> " & $plainRun.code & "\n" & plainRun.output)
      check plainRun.code == 0
      check NoopMarker in plainRun.output
      check "the pre-push gate did not run" in plainRun.output
