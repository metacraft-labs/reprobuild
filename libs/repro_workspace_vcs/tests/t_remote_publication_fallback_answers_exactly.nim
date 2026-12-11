## t_remote_publication_fallback_answers_exactly -- when HEAD is on no
## remote-tracking ref, the publication probe asks the remote's branches, and
## its answer must be the exact one, however the question is batched.
##
## The fallback (``isPublishedQuery`` with ``localOnly = false``, behind the
## pre-push gate, `repro health`'s second pass, sync and evidence) once asked
## one ``merge-base --is-ancestor`` per advertised branch: exact, but one walk
## per branch, which ran for tens of minutes against a reference tree of 4,000
## branches. Asking about every tip at once must not change the answer. Each
## case below is a way a batched answer can differ from the per-tip one, and a
## wrong "not published" here becomes a pre-push refusal that tells the
## operator to push a commit the remote already has.
##
##   1. **Clock skew.** Commits between HEAD and the remote tip that contains it
##      are dated before HEAD. A ``rev-list HEAD ^<tip>...`` walk stops once
##      only excluded commits remain for a few steps (git's commit-date slop)
##      and prints HEAD; the probe must still answer "published". The fixture
##      first checks that the walk really is fooled by it, so the case cannot
##      pass vacuously.
##   2. **A tip pruned between the listing and the fetch.** The remote lists a
##      branch, then no longer has it. A fetch that asks for every absent tip
##      at once is refused WHOLE by the server; the tip that does contain HEAD
##      must still be fetched and HEAD answered "published".
##   3. **A peeled line** (``<ref>^{}``) in the listing names an id the server
##      will not serve by itself; it must not spoil the fetch of the others.
##   4. **No fetch succeeds.** The absent tips may hold HEAD, so the answer is
##      a probe error that says so, never a confident "not published".
##   5. **The ancestry question itself fails.** A probe error naming it, never
##      "not published".
##   6. **Two remotes advertise the same tip, and the first will not serve
##      it.** The tip is asked about once, but a fetch the first remote
##      refused must not stop the second from providing it: "published".
##
## Real git repositories throughout. One stand-in, justified: cases 2-5 run git
## through a wrapper script that passes every call to the real git and, for
## the one command each case is about, either adds a line to ``ls-remote``'s
## answer (a branch the remote does not have: the race of case 2 made
## deterministic, the peeled line of case 3) or makes ``fetch`` (case 4) or
## ``merge-base`` (case 5) fail as a server refusal or a failing git would
## (case 6: ``fetch`` from one of two remotes).
## No real remote produces those at a moment a test chooses.

import std/[os, osproc, strutils, tempfiles, unittest]

import git_actions
import git_tool

proc gitIn(dir: string; args: openArray[string];
           env: openArray[(string, string)] = []): string =
  var prefix = ""
  for (key, value) in env:
    prefix.add(key & "=" & quoteShell(value) & " ")
  let cmd = prefix & "git -C " & quoteShell(dir) &
    " -c user.email=t@t -c user.name=t " & args.join(" ")
  let (output, code) = execCmdEx(cmd)
  doAssert code == 0, "git failed: " & cmd & "\n" & output
  result = output.strip()

proc identityFor(binary: string): GitToolIdentity =
  GitToolIdentity(binaryPath: binary, version: "", platformOs: hostOS,
    platformCpu: hostCPU, installMethod: "path")

proc dated(seconds: int): seq[(string, string)] =
  let stamp = $seconds & " +0000"
  @[("GIT_COMMITTER_DATE", stamp), ("GIT_AUTHOR_DATE", stamp)]

type Fixture = object
  scratch, remote, sib: string
  head, containingTip, otherTip: string

proc setup(slug: string): Fixture =
  ## A remote whose `main` holds HEAD under eight commits dated BEFORE it
  ## (clock skew), and a branch `other` at HEAD's parent. The sibling is
  ## fetched at HEAD by SHA and detached, with no remote-tracking ref, so only
  ## the remote fallback can find HEAD; it has `other`'s commit (HEAD's
  ## parent) and lacks `main`'s tip.
  result.scratch = createTempDir("remote-fallback-" & slug & "-", "")
  result.remote = result.scratch / "remote.git"
  result.sib = result.scratch / "sib"
  let work = result.scratch / "work"
  discard gitIn(result.scratch, ["init", "--bare", "-q", "-b", "main",
    quoteShell(result.remote)])
  discard gitIn(result.scratch, ["init", "-q", "-b", "main", quoteShell(work)])
  const t0 = 1_700_000_000
  writeFile(work / "f.txt", "base\n")
  discard gitIn(work, ["add", "f.txt"])
  discard gitIn(work, ["commit", "-q", "-m", "base"], dated(t0))
  writeFile(work / "f.txt", "head\n")
  discard gitIn(work, ["commit", "-q", "-am", "head"], dated(t0 + 10_000))
  result.head = gitIn(work, ["rev-parse", "HEAD"])
  result.otherTip = gitIn(work, ["rev-parse", "HEAD^"])
  for i in 1 .. 8:
    writeFile(work / "f.txt", "skewed " & $i & "\n")
    discard gitIn(work, ["commit", "-q", "-am", "skewed-" & $i],
      dated(t0 + 100 + i))
  writeFile(work / "f.txt", "tip\n")
  discard gitIn(work, ["commit", "-q", "-am", "tip"], dated(t0 + 20_000))
  result.containingTip = gitIn(work, ["rev-parse", "HEAD"])
  discard gitIn(work, ["push", "-q", quoteShell(result.remote),
    "HEAD:refs/heads/main", result.otherTip & ":refs/heads/other"])
  discard gitIn(result.scratch, ["init", "-q", quoteShell(result.sib)])
  discard gitIn(result.sib, ["remote", "add", "origin",
    quoteShell(result.remote)])
  discard gitIn(result.sib, ["fetch", "-q", "--no-tags", "origin",
    result.head])
  discard gitIn(result.sib, ["checkout", "-q", "--detach", "FETCH_HEAD"])
  doAssert gitIn(result.sib, ["for-each-ref", "refs/remotes"]).len == 0

proc wrapper(fx: Fixture; body: string): string =
  ## A git that runs ``body`` (a POSIX shell fragment that may ``exit``)
  ## and otherwise hands the call to the real git.
  result = fx.scratch / "tools" / "git"
  createDir(result.parentDir)
  writeFile(result, "#!/bin/sh\nREAL_GIT=" & quoteShell(findExe("git")) &
    "\n" & body & "\nexec \"$REAL_GIT\" \"$@\"\n")
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

proc probe(fx: Fixture; git = "git"): GitQueryResult =
  queryGitState(isPublishedQuery(fx.sib, "origin"), identityFor(git))

const notOnTheRemote = "0123456789abcdef0123456789abcdef01234567"

suite "the remote publication fallback answers exactly":

  test "commits dated before HEAD between it and the containing tip":
    if findExe("git").len == 0:
      skip()
    else:
      let fx = setup("skew")
      defer: removeDir(fx.scratch)
      # The hazard is real in this fixture: once every tip is present, a walk
      # excluding them prints HEAD, while HEAD IS an ancestor of `main`.
      let peek = fx.scratch / "peek"
      discard gitIn(fx.scratch, ["clone", "-q", "--bare",
        quoteShell(fx.remote), quoteShell(peek)])
      check gitIn(peek, ["rev-list", "-n1", fx.head, "^" & fx.otherTip,
        "^" & fx.containingTip]) == fx.head
      check execCmdEx("git -C " & quoteShell(peek) &
        " merge-base --is-ancestor " & fx.head & " " &
        fx.containingTip).exitCode == 0
      let r = probe(fx)
      checkpoint($r.status & ": " & r.diagnostic)
      check r.status == gqsOk
      check r.isPublished

  test "a tip pruned between the listing and the fetch":
    if findExe("git").len == 0:
      skip()
    else:
      let fx = setup("pruned")
      defer: removeDir(fx.scratch)
      # The first listing names a branch the remote no longer has; later
      # listings do not.
      let once = fx.scratch / "listed-once"
      let git = fx.wrapper("""case "$*" in *" ls-remote "*)
  if [ ! -e """ & quoteShell(once) & """ ]; then
    : > """ & quoteShell(once) & """
    "$REAL_GIT" "$@" || exit $?
    printf '%s\trefs/heads/pruned\n' """ & notOnTheRemote & """
    exit 0
  fi ;;
esac""")
      let r = probe(fx, git)
      checkpoint($r.status & ": " & r.diagnostic)
      check fileExists(once)
      check r.status == gqsOk
      check r.isPublished

  test "a peeled line in the listing does not spoil the fetch":
    if findExe("git").len == 0:
      skip()
    else:
      let fx = setup("peeled")
      defer: removeDir(fx.scratch)
      let git = fx.wrapper("""case "$*" in *" ls-remote "*)
  "$REAL_GIT" "$@" || exit $?
  printf '%s\trefs/heads/tagged^{}\n' """ & notOnTheRemote & """
  exit 0 ;;
esac""")
      let r = probe(fx, git)
      checkpoint($r.status & ": " & r.diagnostic)
      check r.status == gqsOk
      check r.isPublished

  test "no fetch succeeds: the answer is unknown, not unpublished":
    if findExe("git").len == 0:
      skip()
    else:
      let fx = setup("nofetch")
      defer: removeDir(fx.scratch)
      let git = fx.wrapper("""case "$*" in *" fetch "*)
  echo "fatal: remote error: the server refused this fetch" >&2
  exit 128 ;;
esac""")
      let r = probe(fx, git)
      checkpoint($r.status & ": " & r.diagnostic)
      check r.status == gqsFailed
      check not r.isPublished
      check "could not be fetched" in r.diagnostic
      check "the server refused this fetch" in r.diagnostic

  test "a failing ancestry question is a probe error":
    if findExe("git").len == 0:
      skip()
    else:
      let fx = setup("mbfail")
      defer: removeDir(fx.scratch)
      let git = fx.wrapper("""case "$*" in *" merge-base "*)
  echo "fatal: simulated failure" >&2
  exit 128 ;;
esac""")
      let r = probe(fx, git)
      checkpoint($r.status & ": " & r.diagnostic)
      check r.status == gqsFailed
      check not r.isPublished
      check "merge-base" in r.diagnostic

  test "a tip two remotes advertise is fetched from the one that serves it":
    if findExe("git").len == 0:
      skip()
    else:
      let fx = setup("tworemotes")
      defer: removeDir(fx.scratch)
      # `aaa` is the same repository under another name, configured before
      # `origin`, so it is asked first; it refuses every fetch.
      discard gitIn(fx.sib, ["remote", "remove", "origin"])
      discard gitIn(fx.sib, ["remote", "add", "aaa", quoteShell(fx.remote)])
      discard gitIn(fx.sib, ["remote", "add", "origin",
        quoteShell(fx.remote)])
      require gitIn(fx.sib, ["remote"]).splitLines == @["aaa", "origin"]
      let git = fx.wrapper("""case "$*" in *" fetch "*" aaa"*)
  echo "fatal: remote error: aaa refused this fetch" >&2
  exit 128 ;;
esac""")
      let r = queryGitState(isPublishedQuery(fx.sib, ""), identityFor(git))
      checkpoint($r.status & ": " & r.diagnostic)
      check r.status == gqsOk
      check r.isPublished
