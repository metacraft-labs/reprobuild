## An action with per-computation outputs leaves a shareable record that
## carries its outputs.
##
## Per-computation outputs (`BuildAction.computationStagingDir`): the action
## writes into a staging directory, and the engine moves that directory to
## one named by the local record once the record is written. The record's
## shareable projection names and reads the declared STAGING paths, because
## the computation directory's name is local to this host. When the engine
## moved the outputs before that projection ran, the projection found none
## of them, and the shareable record carried no outputs: nothing a second
## checkout or another host could be served (Edge-Derived-Identities.md §7.2
## step 2, rider of 2026-12-08, item 7). The engine now writes the local
## record without the move, writes the shareable record, and moves the
## directory after.
##
## The case: one shell action whose output lies under a staging directory
## inside the shared action-cache root (as the engine's recipe compiles
## place theirs), with that root a logical root. Its shareable record must
## be portable and carry the output, and the output must end up in the
## computation directory, not left in staging.
##
## Negative control: the same action writing into the checkout, without
## per-computation outputs, carries its output too, so the first case fails
## only for the staging move, not because this action is never shareable.
##
## No mocks: a real shell action run by the engine (its evidence is its
## depfile, as in `t_declared_output_not_produced_fails_the_action`), real
## files, the real portable record under a fresh action-cache root.

import repro_test_support/binary_cache_route
import std/[os, strutils, tempfiles, unittest]
import repro_test_support/reasoned_skip

import repro_build_engine
import repro_core
from repro_local_store import ffpHybrid, LogicalRoot, lrkTracked,
  ComputationStagingDirName

const NoShell = "no `sh` on PATH; the action under test is a shell script"

proc stagedAction(sh, root, shared: string; staged: bool): BuildAction =
  ## A shell action that reads `in.txt` and writes one output: under a
  ## staging directory in `shared` when `staged`, in the checkout otherwise.
  let output =
    if staged: shared / "identity" / ComputationStagingDirName / "out.txt"
    else: root / "out" / "out.txt"
  createDir(output.parentDir)
  let script = "printf '%s: in.txt\\n' stamp > staged.d; echo built > " &
    quoteShell(output)
  result = action("t-staged", [sh, "-c", script],
    cwd = root,
    inputs = ["in.txt"],
    outputs = [output],
    depfile = "staged.d",
    cacheable = true,
    weakFingerprint = weakFingerprintFromText(
      "per-computation-outputs-are-shared." & $staged),
    actionCachePolicy = ffpHybrid,
    governingLockIdentity = lockIdentityOutsideSolvedGraph())
  if staged:
    result.computationStagingDir = output.parentDir

proc buildOnce(sh: string; staged: bool): ActionResult =
  let root = createTempDir("repro-staged-", "")
  writeFile(root / "in.txt", "input\n")
  let shared = root / "shared"
  var config = defaultBuildEngineConfig(shared)
  config.bypassRunQuota = true
  config.maxParallelism = 1
  config.actionCacheRoot = shared
  # The action-cache root is a logical root, as the engine wires it for its
  # recipe compiles, so the staged output has a host-independent name.
  config.portableRoots = @[
    LogicalRoot(label: "project", path: root, kind: lrkTracked),
    LogicalRoot(label: "action-cache", path: shared, kind: lrkTracked),
    LogicalRoot(label: "shell", path: parentDir(sh), kind: lrkTracked)]
  let run = runBuild(graph([stagedAction(sh, root, shared, staged)]), config)
  for r in run.results:
    if r.id == "t-staged":
      checkpoint(r.id & ": " & $r.status & " portable=" & $r.portable &
        " outputs=" & $r.portableOutputs.len & " " & r.portableReason &
        " dir=" & r.computationOutputDir)
      result = r
  if staged:
    # The move still happens: the output is in the computation directory.
    check result.computationOutputDir.len > 0
    check fileExists(result.computationOutputDir / "out.txt")
    check not fileExists(shared / "identity" / ComputationStagingDirName /
      "out.txt")

suite "per-computation outputs leave a shareable record":

  test "a staged action's shareable record carries its output":
    let sh = findExe("sh")
    if sh.len == 0:
      skip(NoShell)
    else:
      let r = buildOnce(sh, staged = true)
      require r.status == asSucceeded
      check r.portable
      check r.portableOutputs.len == 1

  test "negative control: an unstaged action's record carries its output":
    let sh = findExe("sh")
    if sh.len == 0:
      skip(NoShell)
    else:
      let r = buildOnce(sh, staged = false)
      require r.status == asSucceeded
      check r.portable
      check r.portableOutputs.len == 1
