## Fetch and clone messages name a credential-bearing url without its
## credential.
##
## A remote url can carry `user:token@` (`https://user:secret@host/repo`):
## a lock or manifest records it, or a user clones a private repository
## without a credential helper. The workspace-VCS actions and the shared
## clone caches quote that url in their failures and refusals, and those
## messages reach the terminal, logs and reports. Each case below drives a
## real message path with such a url and asserts the message still names the
## host and path, as `https://***@host.invalid/…`, and never `secret`.
##
## The clones are real: a git `url.<base>.insteadOf` rule in a throwaway
## global config (`GIT_CONFIG_GLOBAL`, which the actions keep, like the
## user's own configuration) points the credential-bearing url at a local
## fixture, so no network is involved and git really answers.
##
## git can also echo a url's authority without its scheme
## (`unable to look up user:token@host`), which no scan of running text can
## tell from prose; the action knows its remote url, and removes that url's
## credential wherever its message quotes it.
##
## Falsifiable: drop `redactUrlCredentials` from `git_actions`' `failed` and
## the first two action cases show `secret`; drop the remote-url pass from
## `executeWorkspaceVcsAction` and the echo case does; drop `redactUrl` from
## `argvValueShown` and the refusal case does; from the manifest-cache
## refusal and its case does.

import std/[os, osproc, strutils, tempfiles, unittest]

import repro_build_engine
import git_actions
import git_tool
import shared_clones

const
  Git = "git -c user.name=t -c user.email=t@example.invalid " &
    "-c commit.gpgsign=false -c init.defaultBranch=main"
  CredentialUrl = "https://user:secret@host.invalid/repo"
  ShownUrl = "https://***@host.invalid/repo"
  EchoedUrl = "git://user:secret-token@host.invalid/repo"

proc must(cmd: string; cwd = ""): string =
  let r = execCmdEx(cmd,
    workingDir = (if cwd.len > 0: cwd else: getCurrentDir()))
  if r.exitCode != 0:
    raise newException(OSError, cmd & " failed:\n" & r.output)
  r.output.strip()

proc fixtureOrigin(root: string): tuple[origin, head: string] =
  ## A bare origin with one commit on `main`.
  let work = root / "work"
  createDir(work)
  discard must(Git & " init -q", work)
  writeFile(work / "f.txt", "x\n")
  discard must(Git & " add f.txt && " & Git & " commit -q -m c", work)
  result.origin = root / "origin.git"
  discard must(Git & " clone -q --bare " & quoteShell(work) & " " &
    quoteShell(result.origin))
  result.head = must("git rev-parse HEAD", work)

proc runCloneSaying(root: string; action: BuildAction): string =
  ## Everything the engine reports about ``action``: each outcome's reason
  ## and stderr, or the message it raises when the graph makes no progress.
  var config = defaultBuildEngineConfig(root / "engine-cache")
  config.suppressTrace = true
  try:
    let res = runBuild(graph([action]), config)
    for outcome in res.results:
      check outcome.status == asFailed
      result.add(outcome.reason & ": " & outcome.stderr & "\n")
  except CatchableError as err:
    result.add(err.msg)

suite "fetch and clone messages redact url credentials":

  test "a clone of a missing branch names the url without its credential":
    when defined(windows):
      skip()
    else:
      let gitBin = findExe("git")
      require gitBin.len > 0
      let root = createTempDir("repro-url-cred-clone-", "")
      defer: removeDir(root)
      let (origin, _) = fixtureOrigin(root)
      writeFile(root / "gitconfig", "[url \"file://" & origin &
        "\"]\n\tinsteadOf = " & CredentialUrl & "\n")
      putEnv("GIT_CONFIG_GLOBAL", root / "gitconfig")
      defer: delEnv("GIT_CONFIG_GLOBAL")
      let identity = ensureGitToolResolvable(tpmPathOnly, gitBin.parentDir)
      var clone = gitCloneAction("credential-clone", identity,
        remoteUrl = CredentialUrl, repoPath = "checkout",
        receiptPath = "clone-receipt", revision = "no-such-branch")
      clone.cwd = root
      let said = runCloneSaying(root, clone)
      checkpoint(said)
      check "clone-branch-missing" in said
      check ShownUrl in said
      check "secret" notin said

  test "a pinned revision the remote does not serve names the url without its credential":
    when defined(windows):
      skip()
    else:
      let gitBin = findExe("git")
      require gitBin.len > 0
      let root = createTempDir("repro-url-cred-fetch-", "")
      defer: removeDir(root)
      let (origin, _) = fixtureOrigin(root)
      writeFile(root / "gitconfig", "[url \"file://" & origin &
        "\"]\n\tinsteadOf = " & CredentialUrl & "\n")
      putEnv("GIT_CONFIG_GLOBAL", root / "gitconfig")
      defer: delEnv("GIT_CONFIG_GLOBAL")
      let identity = ensureGitToolResolvable(tpmPathOnly, gitBin.parentDir)
      var clone = gitCloneAction("credential-pin", identity,
        remoteUrl = CredentialUrl, repoPath = "checkout",
        receiptPath = "clone-receipt", revision = repeat('0', 40))
      clone.cwd = root
      let said = runCloneSaying(root, clone)
      checkpoint(said)
      check "clone-revision-fetch-failed" in said
      check ShownUrl in said
      check "secret" notin said

  test "git's own echo of the url without its scheme drops the credential":
    when defined(windows):
      skip()
    else:
      let gitBin = findExe("git")
      require gitBin.len > 0
      let root = createTempDir("repro-url-cred-echo-", "")
      defer: removeDir(root)
      # Nothing serves `host.invalid`: git fails to look it up and quotes the
      # url's authority, credential and all, with no scheme before it.
      let identity = ensureGitToolResolvable(tpmPathOnly, gitBin.parentDir)
      var clone = gitCloneAction("credential-echo", identity,
        remoteUrl = EchoedUrl, repoPath = "checkout",
        receiptPath = "clone-receipt")
      clone.cwd = root
      let said = runCloneSaying(root, clone)
      checkpoint(said)
      check "***@host.invalid" in said
      check "secret" notin said

  test "a refused option-shaped url is quoted without its credential":
    let gitBin = findExe("git")
    require gitBin.len > 0
    let root = createTempDir("repro-url-cred-refusal-", "")
    defer: removeDir(root)
    let refused = refreshSharedBare(gitBin, root / "clones",
      "-" & CredentialUrl)
    checkpoint(refused.diagnostic)
    check not refused.ok
    check "begins with '-'" in refused.diagnostic
    check ShownUrl in refused.diagnostic
    check "secret" notin refused.diagnostic

  test "an unverifiable manifest cache entry is refused without the url's credential":
    let gitBin = findExe("git")
    require gitBin.len > 0
    let root = createTempDir("repro-url-cred-manifest-", "")
    defer: removeDir(root)
    let cacheRoot = root / "manifests"
    let entry = manifestCachePath(cacheRoot, CredentialUrl)
    check "secret" notin entry
    createDir(entry)
    # A repository with no `origin`: nothing proves which url it holds.
    discard must(Git & " init -q", entry)
    let refused = ensureManifestCache(gitBin, cacheRoot, CredentialUrl)
    checkpoint(refused.diagnostic)
    check not refused.ok
    check "NO `origin` remote" in refused.diagnostic
    check ShownUrl in refused.diagnostic
    check "secret" notin refused.diagnostic
