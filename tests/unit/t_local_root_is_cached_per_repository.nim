## A checkout with no ``origin`` is attributed to its root commit, and the
## root is found from a per-repository cache, not by walking the whole
## history on every build (``run_attribution.localRootOf``).
##
## WHY. ``git rev-list --max-parents=0 HEAD`` walks every commit, once per
## ``repro build``; on a large remote-less history that is seconds per build.
##
## HOW THE CACHE IS SHOWN TO BE USED, NOT MERELY WRITTEN. After the first
## (full) answer, the test overwrites the cached root with
## ``000…0`` -- a valid hash smaller than any real root, which no walk of the
## repository can produce. An answer of ``local:000…0`` therefore proves the
## walk did not happen:
##   * the same HEAD answers from the entry;
##   * a new commit on top answers from the entry plus the new commits only
##     (still ``000…0``);
##   * a HEAD that does not descend from the cached one (a switch to an
##     unrelated branch) walks again and answers that branch's real root --
##     the entry is never trusted past what it covers.
## The incremental step finds roots the new commits add: with the cached
## root planted as ``fff…f`` (larger than any real hash), merging an
## unrelated history answers that history's real root.
##
## NO MOCKS: real git repositories in a temporary directory, the shipped
## ``gitAttribution``. Needs ``git`` on PATH.

import std/[os, osproc, strutils, unittest]
import repro_core/process_streams

import repro_cli_support/run_attribution

const
  Zero = "0000000000000000000000000000000000000000"
  Fs = "ffffffffffffffffffffffffffffffffffffffff"

proc git(dir: string; args: varargs[string]): string =
  var argv = @["-C", dir, "-c", "user.name=t", "-c", "user.email=t@example.invalid",
               "-c", "commit.gpgsign=false", "-c", "init.defaultBranch=main"]
  for a in args: argv.add a
  let p = startProcess(findExe("git"), args = argv,
                       options = {poStdErrToStdOut})
  let output = drainStream(p.outputStream)
  let code = p.waitForExit()
  p.close()
  doAssert code == 0, "git " & args.join(" ") & ": " & output
  output.strip()

proc commit(dir, name: string): string =
  writeFile(dir / name, name)
  discard git(dir, "add", name)
  discard git(dir, "commit", "-q", "-m", name)
  git(dir, "rev-parse", "HEAD")

proc onlyEntry(cacheDir: string): string =
  var entries: seq[string]
  for kind, path in walkDir(cacheDir):
    if kind == pcFile: entries.add path
  doAssert entries.len == 1, "cache entries: " & $entries
  entries[0]

suite "local root cache":

  test "t_local_root_is_answered_from_the_per_repository_cache":
    let base = getTempDir() / "t_local_root_" & $getCurrentProcessId()
    let repo = base / "repo"
    let cache = base / "cache"
    createDir(repo)
    defer: removeDir(base)
    discard git(repo, "init", "-q")
    let root = commit(repo, "a")
    discard commit(repo, "b")

    # First build: the full walk, and the entry is written.
    let first = gitAttribution(repo, cache)
    check first.inRepository
    check first.canonicalRemote == "local:" & root
    let entry = onlyEntry(cache)
    check readFile(entry).splitWhitespace() ==
      @[git(repo, "rev-parse", "HEAD"), root]

    # Same HEAD: the entry answers (the planted root proves no walk ran).
    writeFile(entry, git(repo, "rev-parse", "HEAD") & "\n" & Zero & "\n")
    check gitAttribution(repo, cache).canonicalRemote == "local:" & Zero

    # A descendant HEAD: entry plus the new commits only.
    discard commit(repo, "c")
    check gitAttribution(repo, cache).canonicalRemote == "local:" & Zero
    check readFile(entry).splitWhitespace()[0] == git(repo, "rev-parse", "HEAD")

    # A HEAD that does not descend from the entry's: the full walk again.
    discard git(repo, "checkout", "-q", "--orphan", "other")
    discard git(repo, "rm", "-rq", "--cached", ".")
    for f in ["a", "b", "c"]: removeFile(repo / f)
    let otherRoot = commit(repo, "o")
    check gitAttribution(repo, cache).canonicalRemote == "local:" & otherRoot

    # Back on main (not a descendant of `other`): the full walk, real root.
    discard git(repo, "checkout", "-q", "main")
    check gitAttribution(repo, cache).canonicalRemote == "local:" & root
    # A merge of the unrelated history adds `other`'s root, and only the new
    # commits are walked to find it: with main's cached root planted as
    # `fff…f` (larger than any real hash), the answer is the added root.
    writeFile(entry, git(repo, "rev-parse", "HEAD") & "\n" & Fs & "\n")
    discard git(repo, "merge", "-q", "--allow-unrelated-histories", "-m", "m",
      "other")
    check gitAttribution(repo, cache).canonicalRemote == "local:" & otherRoot

  test "t_a_worktree_shares_its_clones_entry_and_no_cache_still_answers":
    let base = getTempDir() / "t_local_root_wt_" & $getCurrentProcessId()
    let repo = base / "repo"
    let cache = base / "cache"
    createDir(repo)
    defer: removeDir(base)
    discard git(repo, "init", "-q")
    let root = commit(repo, "a")
    check gitAttribution(repo, cache).canonicalRemote == "local:" & root
    discard git(repo, "worktree", "add", "-q", base / "wt")
    check gitAttribution(base / "wt", cache).canonicalRemote == "local:" & root
    discard onlyEntry(cache) # one entry: keyed by the common directory
    # "" turns the cache off: the same answer, nothing written elsewhere.
    check gitAttribution(repo, "").canonicalRemote == "local:" & root
