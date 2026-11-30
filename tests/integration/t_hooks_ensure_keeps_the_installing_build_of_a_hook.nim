## Plain ``repro hooks ensure --vcs``, and the self-heal a hook runs, keep the
## installing build a managed body names while that build is still executable.
## Only ``--re-anchor`` moves it. So two builds that generate the same body
## (the same contract token) cannot take a repository's hooks back and forth
## between them.
##
## The rule under test: a managed hook resolves ``$REPROBUILD_REPRO``, then
## the build that installed it (baked as ``REPRO_INSTALLING_BUILD=``), then
## ``PATH``; and moving that anchor is an explicit act (``--re-anchor``), never
## a side effect of re-asserting hooks. The user guide's "workspace locking"
## page states it.
##
## Why it matters. The contract token is derived from the body with its site
## (the baked installing-build path among it) rendered empty, so the token
## stays the same across every release whose body text did not change:
## repro 0.2.31, 0.2.35 and 0.2.38 all demand
## ``reprobuild.managed-hook.v1.pre-push.5d87aed3e3b9c464``. Before the fix an
## ``ensure`` from any of them counted the other's path as drift and baked its
## own, and so did the self-heal a ``post-commit`` ran under
## ``REPROBUILD_REPRO``. Whichever build last ran a dev-shell entry or fired a
## hook then decided which build ran the next push's gate, and the two builds
## did not agree about the recipes that gate compiles.
##
## Arms, with two installs A and B of one build (one contract):
##
##   (1) A installs; the bodies name A.
##   (2) B runs plain ``ensure``: exit 0, the bodies still name A, and the
##       outcome ``kept-installing-build`` is reported with the re-anchor
##       command.
##   (3) A re-anchors, then a commit fires ``post-commit`` with
##       ``REPROBUILD_REPRO=B``, so the self-heal runs in B: the bodies still
##       name A and nothing reports a repair.
##   (4) B runs ``ensure --re-anchor``: the bodies name B.
##   (5) A runs plain ``ensure``: the bodies still name B. No ping-pong in
##       either direction.
##   (6) B is deleted; A runs plain ``ensure``: a body whose installing build
##       is gone is refreshed to A (``refreshed-drifted``), so the bodies keep
##       pointing at a build that exists.
##   (7) A kept body that names a Nix build's hidden image (as bodies written
##       before 2026-11-22 do) is re-rendered naming that build's wrapper.
##   (8) A body whose installing build still exists but no longer services
##       the contract (an in-tree build rebuilt in place) is refreshed to the
##       running build, so the keep rule never strands a hook that refuses on
##       every fire.
##
## No mocks in (1)-(6): both installs are copies of the real build (``repro``
## and its engine, siblings as installed). Two stubs in (7)-(8), each
## justified where it is written: makeWrapper's script, and a "build" that
## answers the handshake with exit 3 (a real build that generates a different
## body cannot be produced from this tree). Copies rather than two different releases,
## because what the arms test is the decision for two builds with one
## contract, and two releases cannot be produced hermetically. Git and the
## hooks are real.
##
## Hermetic: one ``createTempDir``, local bare repositories only, no network.
## Skip rule: ``git`` missing on PATH.

from repro_core/process_streams import drainStream
import std/[os, osproc, sequtils, streams, strtabs, strutils, tempfiles, unittest]
import repro_core/process_env

import repro_core/cli_images
import repro_test_support
import repro_test_support/process_fixtures
import repro_test_support/reasoned_skip

proc q(value: string): string = quoteShellPosix(value)

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

proc reproBinary(): string =
  requireBinary(repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt),
    "reprobuild.apps.repro")

proc engineBinary(): string =
  requireBinary(repoRoot() / "build" / "bin" / reprobuildEngineExeName(),
    "reprobuild.apps.repro")

proc pathWithoutAnyRepro(): string =
  ## The inherited PATH minus every directory that supplies a ``repro`` or
  ## ``reprobuild``, each replaced by a fixture-local shadow of its other
  ## entries (a Nix profile's ``bin`` also supplies ``git`` and ``sh``). So no
  ## ambient build can answer for either install.
  var kept: seq[string]
  var shadowIndex = 0
  for dir in getEnv("PATH").split(PathSep):
    if dir.len == 0 or not dirExists(dir):
      continue
    if not (fileExists(dir / addFileExt("repro", ExeExt)) or
        fileExists(dir / addFileExt("reprobuild", ExeExt))):
      kept.add(dir)
      continue
    let shadow = getTempDir() / ("repro-keep-anchor-shadow-" &
      $getCurrentProcessId() & "-" & $shadowIndex)
    inc shadowIndex
    if not dirExists(shadow):
      releaseDirAtProcessExit(shadow)
      createDir(shadow)
      for kind, entry in walkDir(dir):
        let name = extractFilename(entry)
        if name.startsWith("repro") or name.startsWith(".repro"):
          continue
        try:
          createSymlink(entry, shadow / name)
        except OSError:
          discard
    kept.add(shadow)
  kept.join($PathSep)

proc run(args: openArray[string]; reproOverride = ""): CmdResult =
  var env = inheritedEnvTable()
  for key in ["REPROBUILD_REPRO", "REPRO_PUBLIC_CLI_PATH", "REPRO_FULL_CLI",
      "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE"]:
    env.del(key)
  if reproOverride.len > 0:
    env["REPROBUILD_REPRO"] = reproOverride
  env["PATH"] = pathWithoutAnyRepro()
  let process = startProcess(args[0], args = args[1 .. ^1], env = env,
    options = {poStdErrToStdOut, poUsePath})
  defer: process.close()
  let output = drainStream(process.outputStream)
  (code: process.waitForExit(), output: output)

proc requireOk(args: openArray[string]): string =
  let res = run(args)
  if res.code != 0:
    checkpoint("command failed: " & args.join(" ") & "\nexit=" & $res.code &
      "\n" & res.output)
    quit 1
  res.output

suite "hooks ensure keeps the installing build of a hook":

  test "plain ensure and the self-heal keep it, --re-anchor moves it, a gone build is replaced":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; the case fires real git hooks")
    else:
      let scratch = createTempDir("repro-keep-installing-build-", "")
      defer: removeDir(scratch)

      proc install(name: string): tuple[root, repro, engine: string] =
        result.root = scratch / name
        let dir = result.root / "bin"
        createDir(dir)
        result.repro = dir / addFileExt("repro", ExeExt)
        result.engine = dir / reprobuildEngineExeName()
        copyFileWithPermissions(reproBinary(), result.repro)
        copyFileWithPermissions(engineBinary(), result.engine)

      let a = install("build A")
      let b = install("build B")

      let origin = scratch / "origin.git"
      discard requireOk([gitBin, "init", "--bare", "-b", "main", origin])
      let repo = scratch / "repo"
      discard requireOk([gitBin, "clone", fileUrl(origin), repo])
      discard requireOk([gitBin, "-C", repo, "config", "user.email",
        "tester@example.invalid"])
      discard requireOk([gitBin, "-C", repo, "config", "user.name", "Tester"])

      let hooksDir = repo / ".git" / "hooks"
      const hooks = ["pre-commit", "pre-push", "post-commit", "post-merge",
        "post-checkout"]

      proc anchoredTo(engine: string): bool =
        ## Every managed body names ``engine`` as its installing build.
        result = true
        for hook in hooks:
          let body = readFile(hooksDir / (hook & ".repro-managed"))
          if ("REPRO_INSTALLING_BUILD=" & q(engine)) notin body.splitLines():
            checkpoint(hook & " does not name " & engine & ":\n" &
              body.splitLines().filterIt(it.startsWith(
                "REPRO_INSTALLING_BUILD=")).join("\n"))
            result = false

      proc contracts(): seq[string] =
        for hook in hooks:
          let body = readFile(hooksDir / (hook & ".repro-managed"))
          let at = body.find("--hook-contract=")
          result.add(body[at ..< body.find(' ', at)])

      # ---- (1) ------------------------------------------------------------
      let first = run([a.repro, "hooks", "ensure", "--vcs", repo])
      checkpoint("(1) A installs:\n" & first.output)
      check first.code == 0
      check anchoredTo(a.engine)
      let contractsOfA = contracts()

      # ---- (2) ------------------------------------------------------------
      let plainB = run([b.repro, "hooks", "ensure", "--vcs", repo])
      checkpoint("(2) B runs plain ensure:\n" & plainB.output)
      check plainB.code == 0
      check anchoredTo(a.engine)
      # Same build, so the same contract: the case this file is about.
      check contracts() == contractsOfA
      check "kept-installing-build" in plainB.output
      check ("--re-anchor") in plainB.output
      check a.engine in plainB.output

      # ---- (3) ------------------------------------------------------------
      # Anchored to A explicitly first, so this arm stands on its own: it
      # proves the self-heal's rule whatever (2) left behind.
      let backToA = run([a.repro, "hooks", "ensure", "--vcs", "--re-anchor",
        repo])
      checkpoint("(3) A re-anchors:\n" & backToA.output)
      check backToA.code == 0
      check anchoredTo(a.engine)
      let healedUnderB = run([gitBin, "-C", repo, "commit", "--allow-empty",
        "-m", "self-heal runs in B"], reproOverride = b.repro)
      checkpoint("(3) commit with REPROBUILD_REPRO=B:\n" & healedUnderB.output)
      check healedUnderB.code == 0
      check "could not be evaluated" notin healedUnderB.output
      check "repaired" notin healedUnderB.output
      check anchoredTo(a.engine)

      # ---- (4) ------------------------------------------------------------
      let reAnchored = run([b.repro, "hooks", "ensure", "--vcs", "--re-anchor",
        repo])
      checkpoint("(4) B re-anchors:\n" & reAnchored.output)
      check reAnchored.code == 0
      check anchoredTo(b.engine)

      # ---- (5) ------------------------------------------------------------
      let plainA = run([a.repro, "hooks", "ensure", "--vcs", repo])
      checkpoint("(5) A runs plain ensure:\n" & plainA.output)
      check plainA.code == 0
      check anchoredTo(b.engine)
      check "kept-installing-build" in plainA.output

      # ---- (6) ------------------------------------------------------------
      removeDir(b.root)
      let afterGone = run([a.repro, "hooks", "ensure", "--vcs", repo])
      checkpoint("(6) A runs plain ensure after B is deleted:\n" &
        afterGone.output)
      check afterGone.code == 0
      check anchoredTo(a.engine)
      check "kept-installing-build" notin afterGone.output

  test "a kept Nix build is named through its wrapper, not its hidden image":
    # (7) A body written before the 2026-11-22 amendment names a Nix build's
    # makeWrapper HIDDEN image (``bin/.reprobuild-wrapped``); repro 0.2.31's
    # bodies do. Keeping that path verbatim would keep a gate that runs
    # without the wrapper's variables. The build kept is the same one, named
    # through the wrapper that ``exec``s it.
    #
    # The pre-amendment body is produced by rewriting the one
    # ``REPRO_INSTALLING_BUILD=`` line of a body this build wrote: the site is
    # rendered empty when the contract is derived, so the token is unchanged,
    # which is exactly the state such a body is in. The wrapper is a STUB of
    # makeWrapper's script (building the Nix package in a test is not
    # hermetic); it keeps the one property under test, the
    # ``exec -a "$0" "<hidden image>" "$@"`` line.
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; the case installs real git hooks")
    elif not defined(posix):
      skip("makeWrapper layouts are POSIX shell scripts")
    else:
      let scratch = createTempDir("repro-keep-wrapped-build-", "")
      defer: removeDir(scratch)

      let wrappedDir = scratch / "wrapped build" / "bin"
      createDir(wrappedDir)
      let wrappedRepro = wrappedDir / "repro"
      let hidden = wrappedDir / ".reprobuild-wrapped"
      let wrapper = wrappedDir / "reprobuild"
      copyFileWithPermissions(reproBinary(), wrappedRepro)
      copyFileWithPermissions(engineBinary(), hidden)
      writeFile(wrapper,
        "#!/usr/bin/env bash\n" &
        "exec -a \"$0\" \"" & hidden & "\"  \"$@\"\n")
      inclFilePermissions(wrapper, {fpUserExec, fpGroupExec, fpOthersExec})

      let otherDir = scratch / "other build" / "bin"
      createDir(otherDir)
      let otherRepro = otherDir / addFileExt("repro", ExeExt)
      copyFileWithPermissions(reproBinary(), otherRepro)
      copyFileWithPermissions(engineBinary(),
        otherDir / reprobuildEngineExeName())

      let repo = scratch / "repo"
      discard requireOk([gitBin, "init", "-q", repo])
      let installed = run([wrappedRepro, "hooks", "ensure", "--vcs", repo])
      checkpoint("(7) install through the wrapped layout:\n" & installed.output)
      check installed.code == 0
      let managed = repo / ".git" / "hooks" / "pre-push.repro-managed"
      let current = readFile(managed)
      let wrapperLine = "REPRO_INSTALLING_BUILD=" & q(wrapper)
      check wrapperLine in current.splitLines()
      writeFile(managed, current.replace(wrapperLine,
        "REPRO_INSTALLING_BUILD=" & q(hidden)))

      let plain = run([otherRepro, "hooks", "ensure", "--vcs", repo])
      checkpoint("(7) the other build runs plain ensure:\n" & plain.output)
      check plain.code == 0
      let after = readFile(managed)
      check wrapperLine in after.splitLines()
      check ("REPRO_INSTALLING_BUILD=" & q(hidden)) notin after.splitLines()
      check "kept-installing-build" in plain.output

      # (8) The kept build stops servicing the contract. The stub answers
      # every invocation, the handshake included, with exit 3: the answer of
      # a build that generates a different body, which is what an in-tree
      # ``build/bin`` image rebuilt from a newer tree gives. Building such a
      # tree here is not hermetic, and exit 3 is the whole of what the keep
      # rule reads from it.
      let rebuiltDir = scratch / "rebuilt build" / "bin"
      createDir(rebuiltDir)
      let rebuilt = rebuiltDir / "reprobuild"
      writeFile(rebuilt, "#!/bin/sh\nexit 3\n")
      inclFilePermissions(rebuilt, {fpUserExec, fpGroupExec, fpOthersExec})
      let rebuiltLine = "REPRO_INSTALLING_BUILD=" & q(rebuilt)
      writeFile(managed, after.replace(wrapperLine, rebuiltLine))
      let replaced = run([otherRepro, "hooks", "ensure", "--vcs", repo])
      checkpoint("(8) plain ensure over a build that no longer services " &
        "the contract:\n" & replaced.output)
      check replaced.code == 0
      let healed = readFile(managed)
      check rebuiltLine notin healed.splitLines()
      check ("REPRO_INSTALLING_BUILD=" &
        q(otherDir / reprobuildEngineExeName())) in healed.splitLines()
      # The other four hooks still name the wrapped build, which services the
      # contract, so they alone are still reported as kept.
      check ("kept-installing-build: pre-commit, post-commit, post-merge, " &
        "post-checkout stay anchored to") in replaced.output
