## A CONTAINER directory output is restored by creating the directory, never
## from the tree snapshot its record stores (Incremental-Invalidation.md
## §"Non-regular outputs", "Container directory outputs": the action's claim
## about a container is only that it exists; its other entries belong to
## other writers or to nobody).
##
## Found by the independent verification of campaign M17 chunk 2b. A record
## stores a directory output's payload as a snapshot of the whole tree at
## record time, and `materializeActionCacheOutputs` restored it by REPLACING
## the directory with that snapshot. For a container that is wrong both
## ways, and the owner's decision of 2026-11-03 (Step 3.3: a payload-backed
## record whose output is modified or missing is restored in place) made it
## reachable on every `repro build --peer-cache=...`:
##
##   * a `preserveTree` whose one copied entry was modified restored ALL its
##     outputs, the root included, and the root's snapshot replaced the
##     directory: every other writer's entry (CodeTracer copies `ui.js` into a
##     `preserveTree` root) and every user file in it was deleted;
##   * an `ensureDir` whose directory was removed was recreated full of the
##     files it happened to hold when the builtin last ran -- other actions'
##     stale objects, which a consumer that lists the directory then reads.
##
## The restore mode (`--restore-cached-outputs`) had both since it existed.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, tempfiles, unittest]

import repro_test_support/reasoned_skip

import repro_build_engine
import repro_hash
import repro_local_store

proc byId(res: BuildRunResult; id: string): ActionResult =
  for item in res.results:
    if item.id == id:
      return item
  raise newException(KeyError, id)

proc describe(item: ActionResult): string =
  item.id & " status=" & $item.status & " launched=" & $item.launched &
    " decision=" & $item.cacheDecision & " reason=" & item.reason

proc weak(name: string): ContentDigest =
  weakFingerprintFromText("t-container-restore." & name)

proc configFor(mode, cacheRoot: string): BuildEngineConfig =
  result = defaultBuildEngineConfig(cacheRoot)
  if mode == "restore mode":
    result.enableCachedOutputRestore()
  else:
    # What `repro build --peer-cache=...` runs: in place, payloads stored.
    result.rebuildMissingOutputsOnCacheHit = true
    result.deferLocalOutputBlobs = false
  result.bypassRunQuota = true

suite "a container directory output is not restored from its snapshot":
  for mode in ["in-place, payload-backed", "restore mode"]:
    test "preserveTree: restoring a modified entry keeps the root's other entries (" &
        mode & ")":
      let root = createTempDir("t-container-restore", "")
      defer: removeDir(root)
      let work = root / "w"
      createDir(work / "src" / "tree")
      writeFile(work / "src" / "tree" / "one.txt", "one\n")
      let preserve = builtinAction(bakPreserveTree, "pt", cwd = work,
        inputs = ["src/tree/one.txt"],
        outputs = ["out/pub", "out/pub/one.txt",
          ".repro/preserve-tree/pt.manifest"],
        text = "src/tree\nout/pub", entries = ["file\tone.txt"],
        cacheable = true, weakFingerprint = weak("pt"),
        actionCachePolicy = ffpChecksum,
        governingLockIdentity = lockIdentityOutsideSolvedGraph())
      # Another writer into the same root, as CodeTracer's `ui.js` copy.
      let writer = builtinAction(bakWriteText, "ui", cwd = work, deps = ["pt"],
        outputs = ["out/pub/ui.js"], text = "ui\n", cacheable = true,
        weakFingerprint = weak("ui"), actionCachePolicy = ffpChecksum,
        governingLockIdentity = lockIdentityOutsideSolvedGraph())
      let g = graph([preserve, writer])
      let config = configFor(mode, root / "cache")
      require runBuild(g, config).byId("ui").status == asSucceeded
      # A file nobody declared, as a user leaves one.
      writeFile(work / "out" / "pub" / "notes.txt", "mine\n")
      writeFile(work / "out" / "pub" / "one.txt", "tampered\n")
      let warm = runBuild(g, config)
      checkpoint describe(warm.byId("pt"))
      checkpoint describe(warm.byId("ui"))
      check readFile(work / "out" / "pub" / "one.txt") == "one\n"
      check not warm.byId("pt").launched
      check readFile(work / "out" / "pub" / "notes.txt") == "mine\n"
      check readFile(work / "out" / "pub" / "ui.js") == "ui\n"
      check not warm.byId("ui").launched
      # The modified entry is the one overwrite; the root is not one.
      check warm.byId("pt").outputOverwrites.len == 1

    test "ensureDir: a removed directory comes back empty, not with stale files (" &
        mode & ")":
      let root = createTempDir("t-container-restore", "")
      defer: removeDir(root)
      let work = root / "w"
      # The builtin runs over a directory an earlier build filled, so its
      # record's snapshot holds those files.
      createDir(work / "build" / "c")
      writeFile(work / "build" / "c" / "stale.o", "from an earlier build\n")
      let g = graph([builtinAction(bakEnsureDir, "dir", cwd = work,
        outputs = ["build/c"], cacheable = true, weakFingerprint = weak("dir"),
        actionCachePolicy = ffpChecksum,
        governingLockIdentity = lockIdentityOutsideSolvedGraph())])
      let config = configFor(mode, root / "cache")
      require runBuild(g, config).byId("dir").status == asSucceeded
      removeDir(work / "build" / "c")
      let warm = runBuild(g, config)
      checkpoint describe(warm.byId("dir"))
      check dirExists(work / "build" / "c")
      check not fileExists(work / "build" / "c" / "stale.o")

# A cacheable `fs.preserveTree` whose declared output is a symbolic link to a
# directory.
#
# The mirror of a source tree holding `dir-link -> real-dir` declares
# `dir-link` as one of its outputs, and the executor recreates it as a link.
# Recording that action's evidence used to raise an unhandled
# `CacheIntegrityError` out of the engine, so the whole build stopped with a
# stack trace instead of failing or recording that one action.
#
# The caching rules examine an output's links with `lstat` and never
# follow them, and they allow a symbolic link whose target lies inside the
# output. So the link is recorded AS A LINK: the build succeeds,
# the link is still a link afterwards, and a warm run is a hit that leaves
# it a link.

proc linkConfigFor(mode, cacheRoot: string): BuildEngineConfig =
  ## `configFor` plus the engine's default configuration ("default").
  if mode == "default":
    result = defaultBuildEngineConfig(cacheRoot)
    result.bypassRunQuota = true
  else:
    result = configFor(mode, cacheRoot)

proc linkMirrorGraph(work: string): BuildGraph =
  ## The shape `fs.preserveTree` lowers to for a source tree holding
  ## `real-dir/a.txt` and `dir-link -> real-dir`.
  graph([builtinAction(bakPreserveTree, "pt", cwd = work,
    inputs = ["src/tree/real-dir/a.txt", "src/tree/dir-link"],
    outputs = ["out/pub", "out/pub/real-dir/a.txt", "out/pub/dir-link",
      ".repro/preserve-tree/pt.manifest"],
    text = "src/tree\nout/pub",
    entries = ["file\treal-dir/a.txt", "symlink\tdir-link\treal-dir"],
    cacheable = true, weakFingerprint = weak("link-pt"),
    actionCachePolicy = ffpChecksum,
    governingLockIdentity = lockIdentityOutsideSolvedGraph())])

suite "a cacheable preserveTree whose output is a link to a directory":
  for mode in ["default", "in-place, payload-backed", "restore mode"]:
    test "records the link as a link and does not raise (" & mode & ")":
      when defined(windows):
        skip("the source tree's relative directory symlink needs a " &
          "privilege the suite does not assume on Windows")
      else:
        let root = createTempDir("t-preserve-link-to-dir", "")
        defer: removeDir(root)
        let work = root / "w"
        createDir(work / "src" / "tree" / "real-dir")
        writeFile(work / "src" / "tree" / "real-dir" / "a.txt", "a\n")
        createSymlink("real-dir", work / "src" / "tree" / "dir-link")
        let g = linkMirrorGraph(work)
        let config = linkConfigFor(mode, root / "cache")
        let link = work / "out" / "pub" / "dir-link"

        var cold: BuildRunResult
        var raised = ""
        try:
          cold = runBuild(g, config)
        except CatchableError as err:
          raised = $err.name & ": " & err.msg
        checkpoint "cold raised: " & raised
        check raised.len == 0
        require raised.len == 0
        checkpoint describe(cold.byId("pt"))
        check cold.byId("pt").status == asSucceeded
        check symlinkExists(link)
        check expandSymlink(link) == "real-dir"
        check readFile(link / "a.txt") == "a\n"

        let warm = runBuild(g, config)
        checkpoint describe(warm.byId("pt"))
        check warm.byId("pt").status in {asCacheHit, asUpToDate}
        check warm.byId("pt").cacheDecision == cdHit
        check not warm.byId("pt").launched
        check symlinkExists(link)
        check expandSymlink(link) == "real-dir"
        check readFile(work / "out" / "pub" / "real-dir" / "a.txt") == "a\n"

  test "a removed link is restored from the cache as a link (restore mode)":
    when defined(windows):
      skip("the source tree's relative directory symlink needs a " &
        "privilege the suite does not assume on Windows")
    else:
      let root = createTempDir("t-preserve-link-to-dir-restore", "")
      defer: removeDir(root)
      let work = root / "w"
      createDir(work / "src" / "tree" / "real-dir")
      writeFile(work / "src" / "tree" / "real-dir" / "a.txt", "a\n")
      createSymlink("real-dir", work / "src" / "tree" / "dir-link")
      let g = linkMirrorGraph(work)
      let config = linkConfigFor("restore mode", root / "cache")
      let link = work / "out" / "pub" / "dir-link"
      require runBuild(g, config).byId("pt").status == asSucceeded
      require symlinkExists(link)

      # A real directory where the link was: a restore that followed the
      # link, or snapshotted the tree behind it, would leave a directory.
      removeFile(link)
      createDir(link)
      writeFile(link / "stray.txt", "not the link\n")
      let replaced = runBuild(g, config)
      checkpoint describe(replaced.byId("pt"))
      check replaced.byId("pt").status in {asSucceeded, asCacheHit}
      check symlinkExists(link)
      check expandSymlink(link) == "real-dir"
      check not fileExists(work / "out" / "pub" / "real-dir" / "stray.txt")

      # Deleted outright: put back from the record, not by re-running.
      removeFile(link)
      let warm = runBuild(g, config)
      checkpoint describe(warm.byId("pt"))
      check warm.byId("pt").status == asCacheHit
      check warm.byId("pt").cacheDecision == cdHit
      check not warm.byId("pt").launched
      check symlinkExists(link)
      check expandSymlink(link) == "real-dir"
      check readFile(link / "a.txt") == "a\n"
