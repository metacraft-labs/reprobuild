## Workspace VCS — clone-action cache behavior (M2).
##
## A successful clone writes a small canonical receipt recording
## (remote-url, requested revision, resolved post-clone HEAD, git-version,
## identity-digest), and the receipt is the action's only declared output.
## The clone's EFFECT is the working tree, which the action cache does not
## hold. So a clone must NOT be served from the action cache by default: a
## cache hit restores the receipt and leaves a deleted checkout missing,
## which is how ``repro workspace init`` came to report a deleted checkout
## as ``cloned`` without recreating it.
##
## The cases pin: the default clone re-runs ``git clone`` for a missing
## checkout even with the first run's cache present; an explicit
## ``cacheable = true`` still yields a receipt-only cache hit (the reason the
## default is off); and the fingerprint still separates revisions and URLs.
##
## The only documented skip is "no ambient git on PATH"; every other
## fixture is constructed hermetically from a local bare ``origin``
## repo, so the test never touches github.com.

import std/[os, osproc, strutils, tempfiles, unittest]

import repro_test_support
import git_actions
import git_tool
import repro_build_engine

proc whichGit(): string = findExe("git")

proc q(value: string): string = quoteShell(value)

proc run(command: string; cwd = ""): tuple[code: int; output: string] =
  let res = execCmdEx(command, workingDir = cwd)
  (code: res.exitCode, output: res.output)

proc requireSuccess(command: string; cwd = ""): string =
  let res = run(command, cwd)
  if res.code != 0:
    checkpoint("command failed: " & command & "\nexit=" & $res.code &
      "\n" & res.output)
    quit 1
  res.output

proc seedBareOrigin(gitBin, originPath, workPath: string) =
  ## Build a local bare ``origin`` repo with one commit on ``main``.
  ## Per-repo ``user.email`` / ``user.name`` so the commit succeeds
  ## without a global gitconfig (which on the nix-managed dev box is a
  ## read-only ``~/.config/git/config`` symlink into the Nix store).
  discard requireSuccess(q(gitBin) & " init --bare -b main " & q(originPath))
  discard requireSuccess(q(gitBin) & " init -b main " & q(workPath))
  discard requireSuccess(q(gitBin) & " -C " & q(workPath) &
    " config user.email tester@example.invalid")
  discard requireSuccess(q(gitBin) & " -C " & q(workPath) &
    " config user.name \"M2 Tester\"")
  writeFile(workPath / "README.md", "M2 fixture\n")
  discard requireSuccess(q(gitBin) & " -C " & q(workPath) & " add README.md")
  discard requireSuccess(q(gitBin) & " -C " & q(workPath) &
    " commit -m fixture")
  discard requireSuccess(q(gitBin) & " -C " & q(workPath) &
    " remote add origin " & q(originPath))
  discard requireSuccess(q(gitBin) & " -C " & q(workPath) & " push origin main")

suite "Workspace VCS — clone-action cache (M2)":

  test "test_m2_clone_default_reclones_a_deleted_checkout":
    let ambient = whichGit()
    require ambient.len > 0
    let scratch = createTempDir("repro-m2-clone-reclone-", "")
    defer: removeDir(scratch)

    let originPath = scratch / "origin.git"
    seedBareOrigin(ambient, originPath, scratch / "seed")
    let identity = ensureGitToolResolvable(tpmPathOnly, ambient.parentDir)

    let root = scratch / "root"
    createDir(root)
    let cloneTargetRel = "clone"
    let receiptRel = "clone-receipt"

    proc cloneAction(): BuildAction =
      result = gitCloneAction("m2-clone", identity,
        remoteUrl = fileUrl(originPath),
        repoPath = cloneTargetRel,
        receiptPath = receiptRel,
        revision = "main")
      result.cwd = root

    # One engine cache for both runs: the second run sees everything the
    # first one could have stored.
    var config = defaultBuildEngineConfig(scratch / "shared-cache")
    config.suppressTrace = true

    let firstRes = runBuild(graph([cloneAction()]), config)
    check firstRes.results.len == 1
    if firstRes.results.len == 1:
      checkpoint("first clone stderr: " & firstRes.results[0].stderr)
      check firstRes.results[0].status == asSucceeded
      check firstRes.results[0].cacheDecision == cdNotCacheable
    check dirExists(root / cloneTargetRel / ".git")
    check fileExists(root / receiptRel)
    let firstReceipt = readFile(root / receiptRel)
    check firstReceipt.startsWith(CloneReceiptHeader)
    check firstReceipt.contains("operation\tclone")
    check firstReceipt.contains("head-sha\t")

    removeDir(root / cloneTargetRel)
    check not dirExists(root / cloneTargetRel)

    let secondRes = runBuild(graph([cloneAction()]), config)
    check secondRes.results.len == 1
    if secondRes.results.len == 1:
      let outcome = secondRes.results[0]
      checkpoint("second clone status=" & $outcome.status &
        " reason=" & outcome.reason & " stderr=" & outcome.stderr)
      # ``git clone`` really ran again: not a cache hit, and the working
      # tree is back at the same resolved revision.
      check outcome.status == asSucceeded
      check outcome.cacheDecision == cdNotCacheable
    check dirExists(root / cloneTargetRel / ".git")
    check fileExists(root / cloneTargetRel / "README.md")
    check readFile(root / receiptRel) == firstReceipt

  test "test_m2_clone_opted_into_caching_restores_only_the_receipt":
    let ambient = whichGit()
    require ambient.len > 0
    let scratch = createTempDir("repro-m2-clone-cache-", "")
    defer: removeDir(scratch)

    let originPath = scratch / "origin.git"
    seedBareOrigin(ambient, originPath, scratch / "seed")
    let identity = ensureGitToolResolvable(tpmPathOnly, ambient.parentDir)

    let firstRoot = scratch / "first"
    let secondRoot = scratch / "second"
    createDir(firstRoot)
    createDir(secondRoot)
    let cloneTargetRel = "clone"
    let receiptRel = "clone-receipt"

    proc cloneAction(cwd: string): BuildAction =
      result = gitCloneAction("m2-clone", identity,
        remoteUrl = fileUrl(originPath),
        repoPath = cloneTargetRel,
        receiptPath = receiptRel,
        revision = "main",
        cacheable = true)
      result.cwd = cwd

    # The fingerprint excludes the target root, so two temp roots share it.
    check cloneAction(firstRoot).weakFingerprint.bytes ==
      cloneAction(secondRoot).weakFingerprint.bytes

    var config = defaultBuildEngineConfig(scratch / "shared-cache")
    config.suppressTrace = true

    let firstRes = runBuild(graph([cloneAction(firstRoot)]), config)
    check firstRes.results.len == 1
    if firstRes.results.len == 1:
      checkpoint("first clone stderr: " & firstRes.results[0].stderr)
      check firstRes.results[0].status == asSucceeded
      check firstRes.results[0].cacheDecision == cdMiss
    check dirExists(firstRoot / cloneTargetRel / ".git")
    let firstReceipt = readFile(firstRoot / receiptRel)

    let secondRes = runBuild(graph([cloneAction(secondRoot)]), config)
    check secondRes.results.len == 1
    if secondRes.results.len == 1:
      let outcome = secondRes.results[0]
      checkpoint("second clone status=" & $outcome.status &
        " reason=" & outcome.reason & " stderr=" & outcome.stderr)
      check outcome.cacheDecision == cdHit
      check outcome.status in {asCacheHit, asUpToDate}
    check fileExists(secondRoot / receiptRel)
    check readFile(secondRoot / receiptRel) == firstReceipt
    # The hit restores the receipt and NOT the working tree. This is why a
    # clone is non-cacheable unless a caller asks otherwise.
    check not dirExists(secondRoot / cloneTargetRel / ".git")

  test "test_m2_clone_fingerprint_differs_for_different_revisions":
    let ambient = whichGit()
    if ambient.len == 0:
      skip()
    else:
      let scratch = createTempDir("repro-m2-clone-fp-", "")
      defer: removeDir(scratch)
      let identity = ensureGitToolResolvable(tpmPathOnly, ambient.parentDir)

      let mainAction = gitCloneAction("a", identity,
        remoteUrl = "file:///nonexistent.git",
        repoPath = "x",
        receiptPath = "r",
        revision = "main")
      let featureAction = gitCloneAction("a", identity,
        remoteUrl = "file:///nonexistent.git",
        repoPath = "x",
        receiptPath = "r",
        revision = "feature")
      # Different revisions → different weak fingerprints. This is the
      # contract that protects M9+ from cross-branch cache poisoning.
      check mainAction.weakFingerprint.bytes !=
        featureAction.weakFingerprint.bytes

      let differentUrl = gitCloneAction("a", identity,
        remoteUrl = "file:///other.git",
        repoPath = "x",
        receiptPath = "r",
        revision = "main")
      check mainAction.weakFingerprint.bytes !=
        differentUrl.weakFingerprint.bytes
