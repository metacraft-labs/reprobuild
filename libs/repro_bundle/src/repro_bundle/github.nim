## Publishing a workspace bundle to, and reading it from, a GitHub repository
## as plain files on orphan branches (Workspace-Bundles.md §6.1).
##
## The layout is a function of the bundle alone, so `create` can bake every
## file's branch into `restore.sh` before anything is published: a half
## directory `<rel>` becomes the branches `<bundle>/<rel>/bNN`, where branch
## `bNN` holds the files at indexes `[NN*20, NN*20+20)` of the half's sorted
## file list. The branch `latest` holds `<bundle>/<system>/latest.json` and
## `restore.sh`, and is pushed last.
##
## Three environment variables point the transport elsewhere, for tests:
## `REPRO_BUNDLE_GITHUB_REMOTE` (default `https://github.com`), the base the
## repository's git URL is formed from; `REPRO_BUNDLE_GITHUB_RAW` (default
## `https://raw.githubusercontent.com`); `REPRO_BUNDLE_GITHUB_API` (default
## `https://api.github.com`). The two download bases must be `https://` (or
## `file://`, which the tests use): nothing in a bundle is signed, so a plain
## `http://` transport would let anyone on the path choose its content. The
## same holds for the remote when a restore resolves `latest` to a commit
## (`lsRemoteHead`): over `http://` or `git://` anyone on the path could
## answer with an older commit and roll the restore back to an older bundle.
## Publishing may push to any remote git accepts (an `ssh://` one, say); it
## is the publisher's own credentials and choice, and holding it to https://
## would gain little: a plain-http push can be rewritten on the path anyway.
##
## A private repository is read with a bearer token (Workspace-Bundles.md
## §7.1): every file through the contents API and `latest` through
## `GET /repos/<repo>/commits/latest`, so the token goes to the API host
## alone, never to raw.githubusercontent.com or the git remote, and never
## across a redirect (`transfer.download`).

import std/[algorithm, os, strtabs, strutils, tempfiles]
import repro_local_store/store_bundle
import ./[exec, transfer]

export transfer.CurlProtocols

const
  GithubBatch* = 20
    ## Files per branch: 20 parts of 64 MiB keep each push well under
    ## GitHub's 2 GB push limit.
  GithubMaxFileBytes* = 100'i64 * 1024 * 1024
    ## GitHub refuses a file of 100 MiB or more.
  LatestBranch* = "latest"

proc githubRemoteBase*(): string =
  getEnv("REPRO_BUNDLE_GITHUB_REMOTE", "https://github.com").strip(
    chars = {'/'}, leading = false)

proc downloadBase(variable, default: string): string =
  ## `variable`'s value or `default`, refused unless it is https:// or
  ## file://.
  result = getEnv(variable, default).strip(chars = {'/'}, leading = false)
  let lower = result.toLowerAscii()
  if not (lower.startsWith("https://") or lower.startsWith("file://")):
    bundleFail("refusing " & variable & "=" & result & ": the GitHub " &
      "transport is fetched over https:// (or file:// in tests)")

proc githubRawBase*(): string =
  downloadBase("REPRO_BUNDLE_GITHUB_RAW", "https://raw.githubusercontent.com")

proc githubApiBase*(): string =
  downloadBase("REPRO_BUNDLE_GITHUB_API", "https://api.github.com")

proc githubRemote*(repo: string): string =
  githubRemoteBase() & "/" & repo

proc halfFiles*(manifestName: string; parts: seq[BundlePart];
                extra: seq[string] = @[]): seq[string] =
  ## Every file of a half directory, sorted: what publish pushes and what the
  ## branch index is computed over.
  for p in parts: result.add(p.file)
  for e in extra: result.add(e)
  result.add(manifestName)
  result.sort()

proc githubBranch*(bundle, halfRel: string; batch: int): string =
  bundle & "/" & halfRel & "/b" & align($batch, 2, '0')

proc githubRefOf*(bundle, halfRel: string; files: seq[string];
                  file: string): string =
  ## The branch that holds `file` of the half `halfRel`.
  let i = files.find(file)
  if i < 0:
    bundleFail("file " & file & " is not part of half " & halfRel)
  githubBranch(bundle, halfRel, i div GithubBatch)

type GithubSource* = object
  repo*: string     ## owner/name
  gitRef*: string   ## commit (or branch) `latest` is read at
  bundle*: string

proc isGithubSource*(s: string): bool = s.startsWith("github:")

const GitFetchProtocols* = ["-c", "protocol.allow=never",
  "-c", "protocol.https.allow=always", "-c", "protocol.file.allow=always"]
  ## The git counterpart of `CurlProtocols` for the remote a restore reads:
  ## only https:// and file://, which also bounds the protocols git's curl
  ## may follow a redirect to (git-config(1), `protocol.allow`). A
  ## per-protocol key (`protocol.http.allow`) in any config layer would
  ## outrank `protocol.allow`, so `gitFetchEnv` also sets
  ## `GIT_ALLOW_PROTOCOL`, which outranks every config layer (git(1)).

proc gitFetchEnv*(): StringTableRef =
  ## This process's environment, with `GIT_ALLOW_PROTOCOL=https:file`
  ## replacing any inherited value.
  result = newStringTable(modeCaseSensitive)
  for k, v in envPairs(): result[k] = v
  result["GIT_ALLOW_PROTOCOL"] = "https:file"

proc fetchRemote*(repo: string): string =
  ## The remote a restore resolves `latest` against, refused unless
  ## `REPRO_BUNDLE_GITHUB_REMOTE` is https:// or file://.
  let base = githubRemoteBase()
  let lower = base.toLowerAscii()
  if not (lower.startsWith("https://") or lower.startsWith("file://")):
    bundleFail("refusing REPRO_BUNDLE_GITHUB_REMOTE=" & base & ": a " &
      "restore resolves `" & LatestBranch & "` over https:// (or file:// " &
      "in tests)")
  base & "/" & repo

proc lsRemoteHead*(repo, branch: string): string =
  ## The commit `branch` points at, or "" when it does not exist. Read over
  ## https:// (or file://) only, since the commit picks the bundle.
  let r = runTool(requireExe("git"), @GitFetchProtocols & @["ls-remote",
    fetchRemote(repo), "refs/heads/" & branch], env = gitFetchEnv())
  if r.code != 0:
    bundleFail("cannot reach " & githubRemote(repo) & ": " & r.errors.strip())
  for line in r.output.splitLines():
    let fields = line.split('\t')
    if fields.len == 2: return fields[0]
  ""

proc refPath(gitRef: string): string =
  ## A ref as the contents API's `ref` query value: its slashes escaped.
  gitRef.replace("/", "%2F")

proc apiLatestCommit(repo, branch, token: string): string =
  ## The commit `branch` points at, asked of the API with the token
  ## (`commits/<branch>`, `Accept: application/vnd.github.sha`).
  let scratch = createTempDir("repro-bundle-ref-", "")
  defer: removeDir(scratch)
  download(@[(githubApiBase() & "/repos/" & repo & "/commits/" & branch,
    scratch / "sha")], 1, token, @["Accept: application/vnd.github.sha"],
    "github:" & repo)
  result = readFile(scratch / "sha").strip()
  if result.len notin [40, 64] or
      not result.allCharsInSet({'0' .. '9', 'a' .. 'f'}):
    bundleFail("the API of github:" & repo & " named no commit for `" &
      branch & "`")

proc parseGithubSource*(s: string; token = ""): GithubSource =
  ## `github:OWNER/REPO[@REF]/BUNDLE`. Without `@REF`, `latest` is pinned to
  ## its current commit: raw.githubusercontent.com caches branch URLs. With
  ## a token, the commit is asked of the API, the one host the token goes to.
  var rest = s["github:".len .. ^1].strip(chars = {'/'})
  let parts = rest.split('/')
  if parts.len < 3:
    bundleFail("expected github:OWNER/REPO[@REF]/BUNDLE, got " & s)
  var repoName = parts[1]
  let at = repoName.find('@')
  if at >= 0:
    result.gitRef = repoName[at + 1 .. ^1]
    repoName = repoName[0 ..< at]
  result.repo = parts[0] & "/" & repoName
  result.bundle = parts[2 .. ^1].join("/")
  if result.gitRef.len == 0 and token.len > 0:
    result.gitRef = apiLatestCommit(result.repo, LatestBranch, token)
  if result.gitRef.len == 0:
    result.gitRef = lsRemoteHead(result.repo, LatestBranch)
    if result.gitRef.len == 0:
      bundleFail("no `" & LatestBranch & "` branch in " & githubRemote(result.repo) &
        ": nothing has been published there")

proc githubDownload*(repo: string;
                     jobs: seq[tuple[path, gitRef, dest: string]];
                     parallel: int; token = "") =
  ## Each file from raw.githubusercontent.com (which serves a public
  ## repository to anyone, including a setup script), falling back to the
  ## contents API (a private repository attached to a running session).
  ## With a token, every file from the contents API, with the token, and
  ## nothing from raw.githubusercontent.com (§7.1).
  if jobs.len == 0: return
  if token.len > 0:
    var urls: seq[tuple[url, dest: string]]
    for (path, gitRef, dest) in jobs:
      urls.add((githubApiBase() & "/repos/" & repo & "/contents/" & path &
        "?ref=" & refPath(gitRef), dest))
    download(urls, parallel, token, @["Accept: application/vnd.github.raw"],
      "github:" & repo)
    return
  var list = ""
  for (path, gitRef, dest) in jobs:
    list.add(dest & "\0" & path & "\0" & gitRef & "\0")
  # --globoff: a path or ref reaches curl as itself, never as a `{a,b}` or
  # `[1-9]` pattern.
  let curl = "curl -fsSL --globoff --retry 3 " & shellJoin(CurlProtocols)
  let script = "get() { " & curl & " -o \"$1\" " &
    quoteShell(githubRawBase() & "/" & repo) & "/\"$3/$2\" 2>/dev/null || " &
    curl & " -H 'Accept: application/vnd.github.raw' -o \"$1\" " &
    quoteShell(githubApiBase() & "/repos/" & repo & "/contents") &
    "/\"$2?ref=${3//\\//%2F}\"; }; export -f get; xargs -0 -n3 -P " & $max(1, parallel) &
    " bash -c 'get \"$0\" \"$1\" \"$2\"'"
  discard mustRunShell(script, "downloading from " & repo, stdinData = list)

type GithubPublishReport* = object
  pushed*: seq[string]
  skipped*: seq[string]

proc gitIdentity(): seq[string] =
  @["-c", "user.name=" & getEnv("GIT_AUTHOR_NAME", "repro-bundle"),
    "-c", "user.email=" & getEnv("GIT_AUTHOR_EMAIL",
      "repro-bundle@users.noreply.github.com"),
    "-c", "core.compression=0", "-c", "pack.compression=0"]

proc pushDirAsBranch(repo, dir: string; files: seq[string]; branch: string) =
  ## One orphan branch holding `files` of `dir` at its root, built in a
  ## throwaway repository the files are hard-linked into.
  let git = requireExe("git")
  let work = createTempDir("repro-bundle-push-", "")
  defer: removeDir(work)
  discard mustRun(git, gitIdentity() & @["init", "-q", "-b", "pub", work])
  for f in files:
    try: createHardlink(dir / f, work / f)
    except OSError: copyFile(dir / f, work / f)
  discard mustRun(git, gitIdentity() & @["-C", work, "add", "-A"])
  discard mustRun(git, gitIdentity() & @["-C", work, "commit", "-q", "-m",
    branch])
  discard mustRun(git, gitIdentity() & @["-C", work, "push", "-q",
    githubRemote(repo), "HEAD:refs/heads/" & branch])

proc remoteHeads(repo: string): seq[string] =
  let r = runTool(requireExe("git"), ["ls-remote", "--heads",
    githubRemote(repo)])
  if r.code != 0:
    bundleFail("cannot reach " & githubRemote(repo) & ": " & r.errors.strip())
  for line in r.output.splitLines():
    let fields = line.split('\t')
    if fields.len == 2 and fields[1].startsWith("refs/heads/"):
      result.add(fields[1]["refs/heads/".len .. ^1])

proc publishGithub*(bundleDir, bundle, repo: string;
                    halves: seq[tuple[rel, manifest: string]];
                    latestFiles: seq[tuple[path, rel: string]]):
    GithubPublishReport =
  ## Every half not yet there, batch by batch; then `latest`.
  let heads = remoteHeads(repo)
  for (rel, manifest) in halves:
    let dir = bundleDir / rel
    var files: seq[string]
    for kind, f in walkDir(dir):
      let n = extractFilename(f)
      if kind == pcFile and not n.startsWith("."):
        if getFileSize(f) >= GithubMaxFileBytes:
          bundleFail(f & " is " & $(getFileSize(f) shr 20) & " MiB; GitHub " &
            "refuses files of 100 MiB or more (create with --part-size=64M)")
        files.add(n)
    files.sort()
    let batches = (files.len + GithubBatch - 1) div GithubBatch
    var missing = false
    for b in 0 ..< batches:
      let branch = githubBranch(bundle, rel, b)
      if branch in heads: continue
      missing = true
      pushDirAsBranch(repo, dir,
        files[b * GithubBatch ..< min(files.len, (b + 1) * GithubBatch)], branch)
    if missing: result.pushed.add(rel) else: result.skipped.add(rel)
  # `latest` last: a reader sees a bundle only once all of it is there.
  let git = requireExe("git")
  let work = createTempDir("repro-bundle-latest-", "")
  defer: removeDir(work)
  if LatestBranch in heads:
    discard mustRun(git, gitIdentity() & @["clone", "-q", "--depth", "1",
      "--branch", LatestBranch, githubRemote(repo), work])
  else:
    discard mustRun(git, gitIdentity() & @["init", "-q", "-b", LatestBranch,
      work])
  for (path, rel) in latestFiles:
    createDir((work / rel).parentDir)
    copyFile(path, work / rel)
  discard mustRun(git, gitIdentity() & @["-C", work, "add", "-A"])
  if runTool(git, ["-C", work, "diff", "--cached", "--quiet"]).code != 0:
    discard mustRun(git, gitIdentity() & @["-C", work, "commit", "-q", "-m",
      bundle & ": " & $result.pushed.len & " half(s) published"])
    discard mustRun(git, gitIdentity() & @["-C", work, "push", "-q",
      githubRemote(repo), "HEAD:refs/heads/" & LatestBranch])
