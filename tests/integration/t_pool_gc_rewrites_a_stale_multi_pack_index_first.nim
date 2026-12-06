## A shared clone pool's maintenance gc rewrites a stale multi-pack-index
## before it runs, and does not run when the rewrite is impossible.
##
## Required behaviour (a stale multi-pack-index is rewritten, never
## trusted): before
## Reprobuild runs ``git gc`` or ``git repack`` in an object store, an index
## naming a pack that is not there is rebuilt from the packs present; when
## that rebuild fails, the gc does not run and the pass fails naming the
## store.
##
## Why: on 2026-11-24 a workspace clone's packs were removed under its
## multi-pack-index. A gc or repack on top of a stale index is how such a loss is compounded
## instead of reported. Before the fix, the pass below trusts the index:
## measured with git 2.54.0, its gc or its index rebuild fails on the
## missing pack and no evidence is kept, and in the second case the gc runs.
##
## Design: real ``git`` against a real pool made by the production
## ``refreshSharedBare`` and maintained by the production
## ``maintainSharedBare``; no mocks. The stale index is produced the only
## way it arises: a pack is deleted behind git's back. The deleted pack is
## a redundant copy of objects another pack also holds, so the pool's
## history stays complete and any failure is the index's, not a missing
## object's. The impossible rewrite is a regular file where the evidence
## directory must be created.

import std/[algorithm, os, osproc, strutils, tempfiles, unittest]

import shared_clones

proc q(value: string): string = quoteShell(value)

proc run(cwd: string; args: string): tuple[code: int; output: string] =
  let res = execCmdEx("GIT_NO_LAZY_FETCH=1 git -C " & q(cwd) & " " & args)
  (code: res.exitCode, output: res.output.strip())

proc must(cwd: string; args: string): string =
  let res = run(cwd, args)
  doAssert res.code == 0, "git " & args & " in " & cwd & ":\n" & res.output
  res.output

const GlobalConfig = """
[user]
  name = Pool Midx Tester
  email = tester@example.invalid
[init]
  defaultBranch = main
"""

proc packFiles(pool: string): seq[string] =
  for kind, path in walkDir(pool / "objects" / "pack"):
    if kind == pcFile: result.add(path.extractFilename)
  result.sort()

type Fixture = object
  root, up, pool, gitBin: string

proc setUp(root: string): Fixture =
  ## A pool whose multi-pack-index names a redundant pack that is then
  ## deleted.
  result.root = root
  result.gitBin = findExe("git")
  writeFile(root / "gitconfig", GlobalConfig)
  putEnv("GIT_CONFIG_GLOBAL", root / "gitconfig")
  putEnv("GIT_CONFIG_NOSYSTEM", "1")
  result.up = root / "up"
  createDir(result.up)
  discard must(result.up, "init -q")
  for i in 1 .. 3:
    writeFile(result.up / ("m" & $i), "upstream " & $i & "\n")
    discard must(result.up, "add -A")
    discard must(result.up, "commit -q -m m" & $i)
  let created = refreshSharedBare(result.gitBin, root / "cache",
    "file://" & result.up)
  doAssert created.ok, created.diagnostic
  result.pool = created.sharedBarePath
  # A second, redundant pack of the newest commit's objects.
  let packDir = result.pool / "objects" / "pack"
  let redundant = execCmdEx("git -C " & q(result.pool) &
    " pack-objects -q --revs " & q(packDir / "pack"), input = "HEAD\n^HEAD~1\n")
  doAssert redundant.exitCode == 0, redundant.output
  let hash = redundant.output.strip()
  discard must(result.pool, "multi-pack-index write")
  discard must(result.pool, "multi-pack-index verify")
  for ext in ["pack", "idx", "rev"]:
    let path = packDir / ("pack-" & hash & "." & ext)
    doAssert path.startsWith(root & DirSep)
    if fileExists(path): removeFile(path)
  doAssert run(result.pool, "multi-pack-index verify").code != 0,
    "premise: the index names the deleted pack"
  doAssert run(result.pool, "-c core.multiPackIndex=false fsck --connectivity-only").code == 0,
    "premise: the pool's history is complete without the deleted pack"

proc tearDown() =
  delEnv("GIT_CONFIG_GLOBAL")
  delEnv("GIT_CONFIG_NOSYSTEM")

suite "shared clone pool: a stale multi-pack-index is rewritten before gc":

  test "maintenance_gc_rewrites_a_stale_multi_pack_index_first":
    let root = createTempDir("repro-pool-midx-gc-", "")
    defer:
      tearDown()
      removeDir(root)
    let f = setUp(root)
    let head = must(f.pool, "rev-parse refs/heads/main")
    let m = maintainSharedBare(f.gitBin, f.pool, @["ws"],
      defaultMaintenanceBudget(), force = true)
    checkpoint("maintenance: " & m.diagnostic)
    check m.ok
    check m.ran
    # The stale index was kept as evidence before anything was rewritten.
    var evidence: seq[string]
    if dirExists(f.pool / "repro-repairs"):
      for kind, path in walkDir(f.pool / "repro-repairs"):
        if fileExists(path / "multi-pack-index"): evidence.add(path)
    check evidence.len == 1
    check run(f.pool, "multi-pack-index verify").code == 0
    check must(f.pool, "rev-parse refs/heads/main") == head
    check run(f.pool, "fsck --connectivity-only").code == 0

  test "maintenance_gc_does_not_run_when_the_rewrite_is_impossible":
    let root = createTempDir("repro-pool-midx-refuse-", "")
    defer:
      tearDown()
      removeDir(root)
    let f = setUp(root)
    # The evidence directory cannot be created, so the stale index cannot be
    # set aside: the gc must not run on top of it.
    writeFile(f.pool / "repro-repairs", "not a directory\n")
    let packsBefore = packFiles(f.pool)
    let m = maintainSharedBare(f.gitBin, f.pool, @["ws"],
      defaultMaintenanceBudget(), force = true)
    checkpoint("maintenance: " & m.diagnostic)
    check not m.ok
    check not m.ran
    check m.diagnostic.contains(f.pool)
    check m.diagnostic.contains("multi-pack-index")
    # Nothing was repacked: the pack directory is exactly as it was.
    check packFiles(f.pool) == packsBefore
