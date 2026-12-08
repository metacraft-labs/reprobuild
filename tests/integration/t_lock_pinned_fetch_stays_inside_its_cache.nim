## A lock-pinned producer is materialized at
## `<store root>/sources/<dependency name>/<revision>`
## (``fetchLockPinnedProducer``; the `--locked` build's
## ``materializeLockedRevision``), and that directory is removed and
## recreated: an interrupted fetch is started over clean, and a failed one
## leaves nothing behind. Both values come from a committed lock, which a
## teammate's commit or a pull request chooses, and Nim's `/` folds `..`. A
## revision of `../../../../x` therefore named a directory outside the cache,
## and the "start clean" `removeDir` deleted it; a name of `../../../x` with a
## real revision made the fetch delete, re-create and check out into
## `<outside>/x/<revision>`.
##
## Each case puts a sentinel directory (holding one file) where the crafted
## value points, outside the cache, and asserts: the call is refused with
## `REFUSED`, the sentinel and its file survive, and nothing was created
## outside the store (no new entry in the scratch root, no
## `.materialize.lock` file beside a sentinel). Values covered: `..` in the
## revision and in the name, a `/` in the name, an absolute revision, a NUL
## and a newline in the name, a name beginning with `-` or `.`, an empty
## name, and a revision that is not a commit id. Before the fix the `..`
## revision and the `..` name deleted their sentinels (and the name case
## checked the producer out into it), and no value was refused.
##
## A second case puts a symbolic link below the store root: the producer's
## directory (`sources/<name>`), or `sources` itself, links to a directory
## outside the store that holds a stale `<revision>` directory. Before the containment check resolved links, the
## "start clean" `removeDir` deleted that outside directory; now the fetch is
## refused and the outside directory survives.
##
## Each case points `REPRO_STORE_ROOT` at a store under its own scratch
## root, so nothing reaches the user's store.
##
## No mock: real git repositories and the production fetch and
## materialization.

import std/[algorithm, os, osproc, strutils, tempfiles, unittest]

import repro_lock
import repro_cli_support
import repro_test_support/reasoned_skip

proc git(args: openArray[string]): string =
  var cmd = "git"
  for a in args: cmd.add " " & quoteShell(a)
  let r = execCmdEx(cmd)
  doAssert r.exitCode == 0, cmd & ": " & r.output
  r.output.strip()

proc makeOrigin(root: string): tuple[path, head: string] =
  let origin = root / "origin"
  discard git(["init", "-q", origin])
  writeFile(origin / "lib.nim", "proc answer*(): int = 42\n")
  discard git(["-C", origin, "add", "lib.nim"])
  discard git(["-C", origin, "-c", "user.name=t",
    "-c", "user.email=t@example.invalid", "commit", "-q", "-m", "x"])
  (origin, git(["-C", origin, "rev-parse", "HEAD"]))

proc plantSentinel(dir: string) =
  createDir(dir)
  writeFile(dir / "keep.txt", "keep\n")

proc sentinelIntact(dir: string): bool =
  fileExists(dir / "keep.txt") and readFile(dir / "keep.txt") == "keep\n"

proc withStore(store: string; body: proc ()) =
  ## Run ``body`` with ``REPRO_STORE_ROOT`` naming ``store``.
  let saved = getEnv("REPRO_STORE_ROOT")
  putEnv("REPRO_STORE_ROOT", store)
  try: body()
  finally:
    if saved.len > 0: putEnv("REPRO_STORE_ROOT", saved)
    else: delEnv("REPRO_STORE_ROOT")

proc entries(dir: string): seq[string] =
  for kind, path in walkDir(dir): result.add(path)
  result.sort()

suite "a lock-pinned producer checkout stays inside its cache":

  test "crafted lock names and revisions are refused and touch nothing outside":
    when defined(windows):
      skip("POSIX paths: the crafted values use '/' and a NUL")
    else:
      let root = createTempDir("lock-pinned-traversal-", "")
      defer: removeDir(root)
      let (origin, head) = makeOrigin(root)
      let ws = root / "ws"
      createDir(ws)
      let store = root / "store"
      createDir(store)
      # The cache is <store>/sources, two levels below root, so three `..`
      # from <cache>/<name> reach root.
      let cases = @[
        ("lib", "../../../sentinel-rev", root / "sentinel-rev"),
        ("../../sentinel-name", head, root / "sentinel-name" / head),
        ("lib", root / "sentinel-abs", root / "sentinel-abs"),
        ("a/b", head, ""),
        ("lib\0x", head, ""),
        ("lib\nx", head, ""),
        ("-lib", head, ""),
        (".lib", head, ""),
        ("", head, ""),
        ("lib", "main", "")]
      for (name, revision, sentinel) in cases:
        if sentinel.len > 0: plantSentinel(sentinel)
      let before = entries(root)
      withStore(store) do ():
        for (name, revision, sentinel) in cases:
          let dep = LockedDep(name: name, coordinates: Coordinates(kind: ckVcs,
            url: origin, revision: revision))
          for viaLocked in [false, true]:
            var said = ""
            try:
              if viaLocked:
                discard materializeLockedRevision(dep, ws, origin)
              else:
                discard fetchLockPinnedProducer(dep, ws)
              said = "<returned without refusing>"
            except CatchableError as e:
              said = e.msg
            checkpoint((if viaLocked: "materializeLockedRevision" else:
              "fetchLockPinnedProducer") & " name=" & name.escape &
              " revision=" & revision.escape & ": " & said)
            check "REFUSED" in said
            if sentinel.len > 0:
              check sentinelIntact(sentinel)
              check not fileExists(sentinel & ".materialize.lock")
            check entries(root) == before

  test "a symlink below the store root does not steer the delete outside":
    when defined(windows):
      skip("POSIX symlinks")
    else:
      let root = createTempDir("lock-pinned-symlink-", "")
      defer: removeDir(root)
      let (origin, head) = makeOrigin(root)
      let ws = root / "ws"
      createDir(ws)
      # Layout A: <storeA>/sources/lib -> <root>/outside-a
      # Layout B: <storeB>/sources -> <root>/outside-b
      let storeA = root / "store-a"
      createDir(storeA / "sources")
      createSymlink(root / "outside-a", storeA / "sources" / "lib")
      plantSentinel(root / "outside-a" / head)
      let storeB = root / "store-b"
      createDir(storeB)
      createSymlink(root / "outside-b", storeB / "sources")
      plantSentinel(root / "outside-b" / "lib" / head)
      let dep = LockedDep(name: "lib", coordinates: Coordinates(kind: ckVcs,
        url: origin, revision: head))
      for (store, sentinel) in [(storeA, root / "outside-a" / head),
          (storeB, root / "outside-b" / "lib" / head)]:
        withStore(store) do ():
          for viaLocked in [false, true]:
            var said = ""
            try:
              if viaLocked:
                discard materializeLockedRevision(dep, ws, origin)
              else:
                discard fetchLockPinnedProducer(dep, ws)
              said = "<returned without refusing>"
            except CatchableError as e:
              said = e.msg
            checkpoint((if viaLocked: "materializeLockedRevision" else:
              "fetchLockPinnedProducer") & " store=" & store & ": " & said)
            check "REFUSED" in said
            check "symbolic link" in said
            check sentinelIntact(sentinel)
            check not dirExists(sentinel / ".git")
            check not fileExists(sentinel & ".materialize.lock")
