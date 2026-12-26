## The attribution of a build's RunQuota runs, read from git
## (``repro_runquota/attribution`` holds the type and the rules).
##
## HERE AND NOT IN ``repro_runquota``: git runs through Reprobuild's PATH-only
## git profile (``git_tool.resolveGitTool`` / ``queryGit``: an absolute
## executable, a structured argv, no shell), and ``git_tool`` sits above the
## build engine, which sits above ``repro_runquota``. The build command reads
## the attribution once, before the build, and hands it down
## (``setRunQuotaAttribution``).
##
## THE LOCAL ROOT IS CACHED PER REPOSITORY. A checkout with no ``origin`` is
## identified by its root commit (``localRemote``), and finding the roots
## reachable from HEAD walks the whole history -- seconds on a large one, on
## every ``repro build``. ``localRootOf`` keeps, per repository (keyed by
## its git COMMON directory, so every worktree of a clone shares one entry),
## the HEAD it last answered for and the smallest root reachable from it.
## The answer for a new HEAD is then exact and cheap:
##
## - the same HEAD: the cached root;
## - a descendant of the cached HEAD (``merge-base --is-ancestor``): every
##   root reachable from the old HEAD is reachable from the new one, so the
##   new smallest root is the smaller of the cached one and the roots of
##   ``HEAD ^old`` -- a walk of the new commits only;
## - anything else (a branch switch, a rewritten history, no or a corrupt
##   entry): the full walk, and the entry is replaced.
##
## The entry is a cache, never a source of truth: it holds only two commit
## hashes, each checked as hex before it reaches git's argv, and a failure to
## read or write it falls back to the full walk.

import std/[options, os, strutils]

import git_tool
import repro_hash
import repro_runquota/attribution
import repro_tool_profiles
import runquota_core/identity_ids
import runquota_protocol

proc gitLines(git: GitToolIdentity; dir: string;
              args: openArray[string]): Option[seq[string]] =
  ## ``git -C dir args`` through the resolved PATH-only git profile
  ## (``repro_workspace_vcs/git_tool.queryGit``: an absolute executable, a
  ## structured argv, no shell, the checkout's hook variables scrubbed), and
  ## its stdout lines; none when git fails. A directory outside a repository
  ## is an ordinary case here, not a diagnostic.
  try:
    var argv = @["-C", dir]
    for arg in args: argv.add(arg)
    let answer = queryGit(git, argv)
    if answer.code != 0:
      return none(seq[string])
    var lines: seq[string] = @[]
    for line in answer.output.splitLines():
      let text = line.strip()
      if text.len > 0:
        lines.add(text)
    some(lines)
  except CatchableError:
    none(seq[string])

proc defaultLocalRootCacheDir*(): string =
  getCacheDir("reprobuild") / "attribution" / "local-roots"

proc smallestRoot(lines: Option[seq[string]]): string =
  ## The smallest commit hash among ``lines``; "" when there is none.
  if lines.isNone:
    return ""
  for line in lines.get:
    if isCommitHex(line) and (result.len == 0 or line < result):
      result = line

proc localRootOf*(git: GitToolIdentity; root, head: string;
                  cacheDir: string): string =
  ## The smallest root commit reachable from ``head`` in the repository at
  ## ``root``, through the per-repository cache described above; "" when
  ## git finds none.
  let common = gitLines(git, root,
    ["rev-parse", "--path-format=absolute", "--git-common-dir"])
  var entryPath = ""
  if cacheDir.len > 0 and common.isSome and common.get.len == 1:
    let key = casDigest(common.get[0].toOpenArrayByte(0, common.get[0].high),
      hdCasContent)
    entryPath = cacheDir / toHex(key.bytes)
  var cachedHead, cachedRoot = ""
  if entryPath.len > 0:
    try:
      let fields = readFile(entryPath).splitWhitespace()
      if fields.len == 2 and isCommitHex(fields[0]) and isCommitHex(fields[1]):
        cachedHead = fields[0]
        cachedRoot = fields[1]
    except CatchableError:
      discard
  if cachedHead.len > 0 and cachedHead == head:
    return cachedRoot
  if cachedHead.len > 0 and gitLines(git, root,
      ["merge-base", "--is-ancestor", cachedHead, head]).isSome:
    let added = smallestRoot(gitLines(git, root,
      ["rev-list", "--max-parents=0", head, "^" & cachedHead]))
    result = if added.len > 0 and added < cachedRoot: added else: cachedRoot
  else:
    result = smallestRoot(gitLines(git, root,
      ["rev-list", "--max-parents=0", head]))
  if entryPath.len > 0 and result.len > 0:
    try:
      createDir(cacheDir)
      let staging = entryPath & ".tmp-" & $getCurrentProcessId()
      writeFile(staging, head & "\n" & result & "\n")
      moveFile(staging, entryPath)
    except CatchableError:
      discard

proc gitAttribution*(dir: string;
                     localRootCache = defaultLocalRootCacheDir()):
                     ReproRunAttribution =
  ## The attribution of a build that runs in ``dir``. Empty outside a
  ## repository, and when git cannot be resolved as a PATH-only tool
  ## (``resolveGitTool``): no git is no attribution, never a failed build.
  ## ``localRootCache`` holds the per-repository root-commit cache ("" turns
  ## it off).
  var git: GitToolIdentity
  try:
    git = resolveGitTool(tpmPathOnly, getEnv("PATH"))
  except CatchableError:
    return
  let top = gitLines(git, dir, ["rev-parse", "--show-toplevel"])
  if top.isNone or top.get.len != 1:
    return
  let root = top.get[0]
  result.inRepository = true
  let head = gitLines(git, root, ["rev-parse", "--verify", "--quiet", "HEAD"])
  if head.isSome and head.get.len == 1 and isCommitHex(head.get[0]):
    result.stated.gitCommit = head.get[0]
  let branch = gitLines(git, root, ["symbolic-ref", "--quiet", "--short", "HEAD"])
  if branch.isSome and branch.get.len == 1:
    result.stated.gitBranch = branch.get[0]
  # THE REPOSITORY: origin's canonical remote, else the root commit.
  let origin = gitLines(git, root, ["remote", "get-url", "origin"])
  if origin.isSome and origin.get.len == 1:
    let canonical = canonicalRemote(origin.get[0])
    if canonical.isSome:
      result.canonicalRemote = canonical.get
  if result.canonicalRemote.len == 0:
    let shallow = gitLines(git, root, ["rev-parse", "--is-shallow-repository"])
    if shallow.isSome and shallow.get == @["false"] and
        result.stated.gitCommit.len > 0:
      let localRoot = localRootOf(git, root, result.stated.gitCommit,
        localRootCache)
      if localRoot.len > 0:
        result.canonicalRemote = localRemote([localRoot])
  result.stated.workspaceId = repositoryId(result.canonicalRemote)
  # Whatever git said, never state what the daemon would refuse.
  if attributionProblem(result.stated).len > 0:
    result.stated = RunAttribution(workspaceId: result.stated.workspaceId,
      gitCommit: result.stated.gitCommit)
    if attributionProblem(result.stated).len > 0:
      result.stated = RunAttribution()
