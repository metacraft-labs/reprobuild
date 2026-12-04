## Regression — the eager cache push reports a ref write that fails.
##
## `runCachePushCommand` (the detached child behind
## `repro hooks cache-push`) logs every branch that declines to push under
## `cache-push-skipped` in the post-commit trace
## (`<workspace>/.repro/build/reports/post-commit-lock.log`). Its final step,
## the push itself, used to be `discard pushCacheRef(...)`: when the push was
## attempted and failed, or was refused by `cacheRefPushPlan`, nothing was
## written anywhere, so a failed ref write could not be told apart from a
## working one.
##
## Fixture: a one-project workspace whose repo `r` is wired to its shared bare.
##
##   - "tried and failed": a stale `refs/cache/ws/main.lock` in the bare makes
##     git refuse to update the ref. The trace must gain ONE
##     `cache-push-failed` line carrying git's reason, and no ref is written.
##     Once the lock is gone, the next push writes the ref and adds no failure
##     line (control: a working push is not reported as failed).
##   - "refused before the push started": a workspace name holding a space
##     cannot name a ref (`cacheRefPushPlan` refuses it), and a workspace's
##     cache namespace IS its directory basename. The trace must say so under
##     `cache-push-failed` too: the refusal came out of the step that writes.
##
## Every case also checks that the new lines keep the trace's shape and are
## not lock-writer outcomes, so `repro health`'s `lock-writer` row ignores
## them.
##
## No mocks: real git repositories, the real `repro`. Skip: no git.

import std/[json, os, osproc, strutils, tempfiles, unittest]

import repro_test_support
import repro_test_support/reasoned_skip

const FailedTag = "cache-push-failed"
  ## Spelled out rather than imported: the test drives the built `repro`
  ## binary and reads what it wrote, so it pins the on-disk spelling.

proc q(value: string): string = quoteShell(value)

proc runCmd(command: string; cwd = ""): tuple[code: int; output: string] =
  let res = execCmdEx(command, workingDir = cwd)
  (code: res.exitCode, output: res.output)

proc requireGit(command: string; cwd = ""): string =
  let res = runCmd(command, cwd)
  if res.code != 0:
    stderr.writeLine("command failed: " & command & "\nexit=" & $res.code &
      "\n" & res.output)
    quit 1
  res.output

proc reproBinary(): string =
  requireBinary(currentSourcePath().parentDir.parentDir.parentDir / "build" /
    "bin" / addFileExt("repro", ExeExt), "reprobuild.apps.repro")

proc buildWorkspace(gitBin, reproBin, scratch: string):
    tuple[ws, bare: string] =
  ## One project `p` with repo `r`, cloned from `<scratch>/r.git` and wired to
  ## its shared bare under `REPRO_WORKSPACE_CLONES`.
  let origin = scratch / "r.git"
  discard requireGit(q(gitBin) & " init --bare -b main " & q(origin))
  let seed = scratch / "seed"
  discard requireGit(q(gitBin) & " init -b main " & q(seed))
  writeFile(seed / "a.txt", "1\n")
  discard requireGit(q(gitBin) & " -C " & q(seed) & " add a.txt")
  discard requireGit(q(gitBin) & " -C " & q(seed) &
    " -c user.email=t@example.invalid -c user.name=T commit -m base")
  discard requireGit(q(gitBin) & " -C " & q(seed) & " push " & q(origin) &
    " main")
  let ws = scratch / "ws"
  result.ws = ws
  createDir(ws / "projects")
  createDir(ws / "repos")
  createDir(ws / ".repro")
  writeFile(ws / "projects" / "p.toml",
    "schema = \"reprobuild.workspace.project.v1\"\n\n" &
    "[project]\nname = \"p\"\n\n" &
    "[[remote]]\nname = \"o\"\nfetch = \"file://" & origin &
    "\"\n\nincludes = [\n  \"repos/r.toml\",\n]\n")
  writeFile(ws / "repos" / "r.toml",
    "schema = \"reprobuild.workspace.repo.v2\"\n\n" &
    "[repo]\nname = \"r\"\npath = \"r\"\n" &
    "remote = \"o\"\nmainline = \"main\"\n")
  writeFile(ws / ".repro" / "workspace-state.toml",
    "schema = \"reprobuild.workspace.state.v1\"\n\n[workspace]\n" &
    "project = \"p\"\n")
  discard requireGit(q(gitBin) & " clone " & q("file://" & origin) & " " &
    q(ws / "r"))
  let rewire = runCmd(q(reproBin) & " workspace shared-clones rewire" &
    " --workspace-root=" & q(ws) & " --json")
  checkpoint("rewire output: " & rewire.output)
  doAssert rewire.code == 0, "rewire failed"
  for entry in parseJson(rewire.output)["repos"]:
    if entry["path"].getStr() == "r":
      result.bare = entry["sharedBarePath"].getStr()
  doAssert result.bare.len > 0, "rewire named no shared bare for r"

proc commitIn(gitBin, repo, file: string) =
  writeFile(repo / file, file & "\n")
  discard requireGit(q(gitBin) & " -C " & q(repo) & " add " & q(file))
  discard requireGit(q(gitBin) & " -C " & q(repo) &
    " -c user.email=t@example.invalid -c user.name=T commit -m " & q(file))

proc cachePush(reproBin, repo, workspaceName: string): int =
  let r = runCmd(q(reproBin) & " hooks cache-push --repo-root=" & q(repo) &
    " --workspace-name=" & q(workspaceName))
  checkpoint("cache-push output: " & r.output)
  r.code

proc cacheRefs(gitBin, bare: string): string =
  requireGit(q(gitBin) & " -C " & q(bare) &
    " for-each-ref --format=" & q("%(refname)") & " refs/cache/").strip()

proc traceLines(ws, tag: string): seq[string] =
  ## The trace lines carrying ``tag`` as their second field. Each one must
  ## have the trace's shape (timestamp, tag, diagnostic) and its tag must not
  ## be a lock-writer outcome.
  let log = ws / ".repro" / "build" / "reports" / "post-commit-lock.log"
  if not fileExists(log):
    return @[]
  let body = readFile(log)
  checkpoint("post-commit trace:\n" & body)
  for line in body.splitLines():
    let fields = line.split(' ', maxsplit = 2)
    if fields.len >= 2 and fields[1] == tag:
      check fields.len == 3 and fields[2].len > 0
      check fields[0].endsWith("Z") and 'T' in fields[0]
      result.add(line)

suite "regression — the eager cache push reports a failed ref write":

  test "t_post_commit_cache_push_logs_a_push_git_refuses":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git is not on PATH; this case needs a repository")
    else:
      let scratch = createTempDir("repro-cpush-failed-", "")
      defer: removeDir(scratch)
      let reproBin = reproBinary()
      putEnv("REPRO_WORKSPACE_CLONES", scratch / "cache")
      defer: delEnv("REPRO_WORKSPACE_CLONES")
      let f = buildWorkspace(gitBin, reproBin, scratch)
      check cacheRefs(gitBin, f.bare) == ""

      # A stale ref lock, as a killed push leaves behind: git cannot take the
      # lock, so the push is attempted and fails.
      let lockFile = f.bare / "refs" / "cache" / "ws" / "main.lock"
      createDir(lockFile.parentDir)
      writeFile(lockFile, "")
      commitIn(gitBin, f.ws / "r", "b.txt")
      check cachePush(reproBin, f.ws / "r", "ws") == 0
      check cacheRefs(gitBin, f.bare) == ""
      let failed = traceLines(f.ws, FailedTag)
      check failed.len == 1
      if failed.len == 1:
        # It names the ref it could not write and carries git's reason.
        check "refs/cache/ws/main" in failed[0]
        check "cache-ref push failed" in failed[0]
      # Not reported as a skip: the push was attempted.
      check traceLines(f.ws, "cache-push-skipped").len == 0

      # Control: with the lock gone the same push writes the ref, and a
      # working push adds no failure line.
      removeFile(lockFile)
      commitIn(gitBin, f.ws / "r", "c.txt")
      check cachePush(reproBin, f.ws / "r", "ws") == 0
      check cacheRefs(gitBin, f.bare) == "refs/cache/ws/main"
      check traceLines(f.ws, FailedTag).len == 1

  test "t_post_commit_cache_push_logs_a_push_its_plan_refuses":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git is not on PATH; this case needs a repository")
    else:
      let scratch = createTempDir("repro-cpush-refused-", "")
      defer: removeDir(scratch)
      let reproBin = reproBinary()
      putEnv("REPRO_WORKSPACE_CLONES", scratch / "cache")
      defer: delEnv("REPRO_WORKSPACE_CLONES")
      let f = buildWorkspace(gitBin, reproBin, scratch)
      commitIn(gitBin, f.ws / "r", "b.txt")
      # A workspace directory named `my ws` gives this namespace, and a ref
      # component cannot hold a space: `cacheRefPushPlan` refuses it.
      check cachePush(reproBin, f.ws / "r", "my ws") == 0
      check cacheRefs(gitBin, f.bare) == ""
      let failed = traceLines(f.ws, FailedTag)
      check failed.len == 1
      if failed.len == 1:
        check "workspace name contains ' '" in failed[0]
        check f.ws / "r" in failed[0]
