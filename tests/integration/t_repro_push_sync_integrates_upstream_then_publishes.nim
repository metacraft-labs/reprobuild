## RA-25 — `repro push --sync` reconciles upstream movement BEFORE publishing
## the closure (CLI/push.md §"--sync flavor"), and STOPS with a remedy on a
## conflict that needs human judgment (publishing nothing misleading).
##
## Part 1 — integrate-then-publish (--rebase). A closure member (``lib``) has
## a LOCAL unpublished commit AND its upstream advanced (a teammate pushed a
## non-conflicting commit to a different file). Plain ``repro push`` would
## refuse this divergence; ``repro push --sync --rebase`` fetches, REBASES the
## local commit onto the teammate's commit (integrating the upstream movement
## FIRST), then publishes the closure on top. Assertions:
##   - the push succeeds (exit 0);
##   - the teammate's upstream commit is now in lib's LOCAL history
##     (integrated);
##   - lib's local commit is now PUBLISHED (the bare advanced past the
##     teammate commit), i.e. published AFTER the integration.
## Falsifiable: skip the sync step (plain ``repro push``) and lib refuses
## (non-zero, divergent) — the upstream is never integrated. A control at the
## end runs plain ``repro push`` on the same divergence and asserts it refuses.
##
## Part 2 — conflict stops with a remedy. The teammate's upstream commit and
## the local commit edit the SAME line. ``repro push --sync --rebase`` cannot
## auto-integrate: it STOPS (non-zero) with a remedy NAMING the repo, and
## publishes nothing (the manifest bare is untouched).
##
## Part 3 — the push preflight accepts hooks the SAME build wrote from ANOTHER
## path. The managed pre-push body bakes in the path of the binary that ran
## ``hooks ensure`` (its escape hatch), and ``repro push``'s hook-preflight
## recovers that path from the body to re-render it byte-exactly. If the
## generator's quoting of that line and the reader's anchors disagree, every
## hook written from a second path (build tree vs. installed profile, a moved
## store path) is reported "old or partially upgraded" and the push stops at
## ``hook-preflight`` -- the refusal 7376fc7fa removed, back again. The case
## installs the hooks with a relocated copy of the build directory and pushes
## with the original, then asserts the push was NOT stopped at hook-preflight.
## It asserts nothing past that stage: on Windows this suite's source push
## fails for an unrelated, pre-existing reason (Part 1 records it).
##
## Part 4 — the other direction of Part 3: the reader accepts EVERY generation
## of the author line a released build wrote (double-quoted before
## ``02304993``, single-quoted since), and that widening must reject but never
## accept. The case rewrites only the author line of an installed pre-push
## body into the older, double-quoted generation, naming the same build, and
## asserts the push IS stopped at ``hook-preflight``: the author is now
## readable, so only the byte-exact re-render stands between that body and
## acceptance. The reader's own coverage of each generation is
## ``t_managed_hook_author_is_read_from_every_generation.nim``.
##
## Hermetic: only local ``git init`` / ``git init --bare`` repos; no network.
## Skip rule: ``git`` missing on PATH.

import std/[json, os, osproc, strutils, tempfiles, unittest]
import repro_test_support/reasoned_skip

import repro_test_support
import repro_test_support/recipe_dependencies
import repro_workspace_manifests

proc q(value: string): string = quoteShell(value)

proc runCmd(command: string; cwd = ""): tuple[code: int; output: string] =
  let res = execCmdEx(command, workingDir = cwd)
  (code: res.exitCode, output: res.output)

proc requireGit(command: string; cwd = ""): string =
  let res = runCmd(command, cwd)
  if res.code != 0:
    checkpoint("command failed: " & command & "\nexit=" & $res.code &
      "\n" & res.output)
    quit 1
  res.output

proc repoRoot(): string =
  result = currentSourcePath().parentDir.parentDir.parentDir

proc reproBinary(): string =
  requireBinary(repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt),
    "reprobuild.apps.repro")

proc seedGitOrigin(gitBin, originPath, workPath, seedFile: string;
                   branch = "main"): string =
  discard requireGit(q(gitBin) & " init --bare -b " & branch & " " &
    q(originPath))
  discard requireGit(q(gitBin) & " init -b " & branch & " " & q(workPath))
  discard requireGit(q(gitBin) & " -C " & q(workPath) &
    " config user.email tester@example.invalid")
  discard requireGit(q(gitBin) & " -C " & q(workPath) &
    " config user.name \"RA25 Tester\"")
  writeFile(workPath / seedFile, "base\n")
  discard requireGit(q(gitBin) & " -C " & q(workPath) & " add " & seedFile)
  discard requireGit(q(gitBin) & " -C " & q(workPath) & " commit -m fixture")
  discard requireGit(q(gitBin) & " -C " & q(workPath) &
    " remote add origin " & q(originPath))
  discard requireGit(q(gitBin) & " -C " & q(workPath) & " push origin " & branch)
  result = requireGit(q(gitBin) & " -C " & q(workPath) &
    " rev-parse HEAD").strip()

proc cloneInto(gitBin, originPath, targetPath: string) =
  discard requireGit(q(gitBin) & " clone " &
    q(fileUrl(originPath)) & " " & q(targetPath))
  discard requireGit(q(gitBin) & " -C " & q(targetPath) &
    " config user.email tester@example.invalid")
  discard requireGit(q(gitBin) & " -C " & q(targetPath) &
    " config user.name \"RA25 Tester\"")

proc commitFile(gitBin, repoPath, file, content, message: string): string =
  writeFile(repoPath / file, content)
  discard requireGit(q(gitBin) & " -C " & q(repoPath) & " add " & file)
  discard requireGit(q(gitBin) & " -C " & q(repoPath) & " commit -m " & q(message))
  result = requireGit(q(gitBin) & " -C " & q(repoPath) &
    " rev-parse HEAD").strip()

proc teammatePush(gitBin, origin, scratch, slug, file, content: string): string =
  ## Simulate a teammate: clone the bare, commit, push — so ``origin`` now has
  ## a commit the workspace clone has not yet seen.
  let mate = scratch / ("mate-" & slug)
  cloneInto(gitBin, origin, mate)
  result = commitFile(gitBin, mate, file, content, "teammate commit")
  discard requireGit(q(gitBin) & " -C " & q(mate) & " push origin main")

proc projectToml(appUrl, libUrl: string): string =
  result =
    "schema = \"reprobuild.workspace.project.v1\"\n\n" &
    "[project]\n" &
    "name = \"app\"\n" &
    "\n" &
    "[[remote]]\nname = \"app-origin\"\nfetch = \"" & appUrl & "\"\n\n" &
    "[[remote]]\nname = \"lib-origin\"\nfetch = \"" & libUrl & "\"\n\n" &
    "includes = [\n" &
    "  \"repos/app.toml\",\n" &
    "  \"repos/lib.toml\",\n" &
    "]\n"

const appFragment = """
schema = "reprobuild.workspace.repo.v2"

[repo]
name = "app"
path = "app"
remote = "app-origin"
mainline = "main"
"""

const libFragment = """
schema = "reprobuild.workspace.repo.v2"

[repo]
name = "lib"
path = "lib"
remote = "lib-origin"
mainline = "main"
"""

type
  Fixture = object
    scratch: string
    reproBin: string
    workspaceRoot: string
    manifestBare: string
    appOrigin: string
    libOrigin: string

proc seedManifestGitLayer(gitBin, manifestsRoot, bare: string; branch = "main") =
  discard requireGit(q(gitBin) & " init --bare -b " & branch & " " & q(bare))
  discard requireGit(q(gitBin) & " init -b " & branch & " " & q(manifestsRoot))
  discard requireGit(q(gitBin) & " -C " & q(manifestsRoot) &
    " config user.email tester@example.invalid")
  discard requireGit(q(gitBin) & " -C " & q(manifestsRoot) &
    " config user.name \"RA25 Tester\"")
  discard requireGit(q(gitBin) & " -C " & q(manifestsRoot) & " add projects repos")
  discard requireGit(q(gitBin) & " -C " & q(manifestsRoot) &
    " commit -m \"seed manifest\"")
  discard requireGit(q(gitBin) & " -C " & q(manifestsRoot) &
    " remote add origin " & q(bare))
  discard requireGit(q(gitBin) & " -C " & q(manifestsRoot) &
    " push -u origin " & branch)

proc setupFixture(gitBin, slug: string): Fixture =
  result.scratch = createTempDir("repro-ra25-sync-" & slug & "-", "")
  result.reproBin = reproBinary()
  # HERMETICITY: the managed hooks this fixture installs are SELF-REPAIRING —
  # a `git commit` here fires `post-commit`, which re-runs `hooks ensure` and
  # rewrites every hook to the canonical content of whichever `repro` it
  # resolves. That resolution prefers ``REPROBUILD_REPRO`` and falls back to
  # PATH, so without this the ambient (installed, possibly older) `repro`
  # silently rewrites the fixture's hooks mid-test. The push under test then
  # meets hooks written by a DIFFERENT binary and stops at `hook-preflight`
  # with "installed Reprobuild pre-push hooks are old or partially upgraded",
  # long before it reaches the sync behaviour these cases are about.
  #
  # Exported for the whole process, not just the push invocation: the rewrite
  # is triggered by the fixture's own plain `git` calls, which `invokePush`'s
  # per-command environment never covers.
  putEnv("REPROBUILD_REPRO", result.reproBin)
  result.appOrigin = result.scratch / "origin-app.git"
  discard seedGitOrigin(gitBin, result.appOrigin,
    result.scratch / "seed-app", "README.md")
  result.libOrigin = result.scratch / "origin-lib.git"
  discard seedGitOrigin(gitBin, result.libOrigin,
    result.scratch / "seed-lib", "shared.txt")

  let workspaceRoot = result.scratch / "workspace"
  createDir(workspaceRoot)
  let manifestsRoot = workspaceRoot / ".repro" / "manifests"
  createDir(manifestsRoot / "projects")
  createDir(manifestsRoot / "repos")
  writeFile(manifestsRoot / "projects" / "app.toml",
    projectToml(fileUrl(result.appOrigin), fileUrl(result.libOrigin)))
  writeFile(manifestsRoot / "repos" / "app.toml", appFragment)
  writeFile(manifestsRoot / "repos" / "lib.toml", libFragment)
  result.manifestBare = result.scratch / "manifest.git"
  seedManifestGitLayer(gitBin, manifestsRoot, result.manifestBare)

  cloneInto(gitBin, result.appOrigin, workspaceRoot / "app")
  cloneInto(gitBin, result.libOrigin, workspaceRoot / "lib")
  # app depends on lib where reprobuild reads it: app's repro.nim, and the
  # committed lock derived from it (owner decision 2026-11-05; this used to be
  # a fragment `depends`). Published, so the fixture starts clean.
  discard declareDependenciesInRecipes(gitBin, result.reproBin, workspaceRoot,
    [("lib", newSeq[string]()), ("app", @["lib"])])
  result.workspaceRoot = workspaceRoot
  writeWorkspaceBranch(workspaceRoot, project = "app", branch = "main")
  # Central lock publication is OPT-IN (MO-14). Absent
  # `[manifest] publish_locks = true` the gate writes and passes but must NOT
  # push records, so the `lockPublished` assertion below would be asking for
  # something this workspace disabled.
  writeFile(workspaceRoot / "repro-workspace.toml",
    "schema = \"reprobuild.workspace.settings.v1\"\n\n" &
    "[records]\n" &
    "url = \"" & fileUrl(result.manifestBare) & "\"\n" &
    "publish_locks = true\n")
  for path in [workspaceRoot, manifestsRoot]:
    let installed = runShell(shellCommand(@[result.reproBin, "hooks", "ensure",
      "--vcs", "--workspace-root=" & path]))
    if installed.code != 0:
      stderr.writeLine("hook installation failed for " & path & ":\n" &
        installed.output)
      quit 1

proc invokePush(fx: Fixture; extra: openArray[string]): CmdResult =
  var argv = @[fx.reproBin, "push", "--write-report"]
  for e in extra: argv.add(e)
  argv.add("--no-certify")
  argv.add("--workspace-root=" & fx.workspaceRoot)
  argv.add("--current-repo=" & (fx.workspaceRoot / "app"))
  argv.add("--json")
  runShell(shellCommand(argv,
    @[(name: "REPROBUILD_REPRO", value: fx.reproBin)]))

proc readReport(fx: Fixture): JsonNode =
  let p = fx.workspaceRoot / ".repro" / "build" / "reports" / "push-report.json"
  check fileExists(p)
  parseFile(p)

proc libContainsInLocalHistory(gitBin, repoPath, sha: string): bool =
  ## True iff ``sha`` is reachable from the local HEAD (the teammate commit
  ## was integrated).
  let r = runCmd(q(gitBin) & " -C " & q(repoPath) &
    " merge-base --is-ancestor " & sha & " HEAD")
  r.code == 0

proc bareHead(gitBin, bare: string): string =
  requireGit(q(gitBin) & " -C " & q(bare) & " rev-parse refs/heads/main").strip()

suite "RA-25 — repro push --sync integrates upstream then publishes":

  test "t_repro_push_sync_integrates_upstream_then_publishes":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("no `git` on PATH: this suite drives real git repositories end to end, so there is nothing to exercise without it")
    else:
      # ---- Part 1: --sync --rebase integrates upstream, then publishes ----
      let fx = setupFixture(gitBin, "ok")
      defer: removeDir(fx.scratch)

      # Teammate advances lib's upstream on a DIFFERENT file (no conflict).
      let mateSha = teammatePush(gitBin, fx.libOrigin, fx.scratch, "ok",
        "teammate.txt", "from teammate\n")

      # Our local lib commit (unpublished) edits yet another file.
      discard commitFile(gitBin, fx.workspaceRoot / "lib", "local.txt",
        "local work\n", "lib local work")
      # The teammate commit is NOT yet in our local history (we haven't synced).
      check not libContainsInLocalHistory(gitBin, fx.workspaceRoot / "lib",
        mateSha)
      # `app` needs an outgoing commit too. An already-published member's push
      # is a no-op, so its pre-push hook never fires and no
      # `locks/<p>/app/<sha>` record is written — and the final verification
      # correctly refuses a closure whose records do not exist.
      #
      # `post-commit` files a DRAFT for this commit pinning lib's pre-rebase
      # revision. That is fine now: publication stages only what the operation
      # anchors (Invariant 13), so lib's push no longer sweeps the draft into
      # published history, and RA-31 lets app's own gate supersede its own
      # untracked draft with the post-rebase coordinates.
      discard commitFile(gitBin, fx.workspaceRoot / "app", "app-local.txt",
        "app work\n", "app local work")

      let res = invokePush(fx, ["--sync", "--rebase"])
      checkpoint("sync push output: " & res.output)
      check res.code == 0
      let report = readReport(fx)
      check report["exitCode"].getInt() == 0

      # The sync step integrated upstream movement (rebase or fast-forward)
      # for lib BEFORE publishing.
      var libIntegrated = false
      for sr in report["syncResults"]:
        if sr["name"].getStr() == "lib":
          libIntegrated = sr["integrated"].getBool()
      check libIntegrated

      # The teammate's upstream commit is now in lib's LOCAL history.
      # Falsifiable: a no-op sync leaves it absent.
      check libContainsInLocalHistory(gitBin, fx.workspaceRoot / "lib", mateSha)

      # lib's local commit is PUBLISHED on top of the teammate commit: the
      # bare's main now contains both local.txt and teammate.txt, and the
      # teammate commit is an ancestor of the published tip.
      let libBareTip = bareHead(gitBin, fx.libOrigin)
      let mateAncestor = runCmd(q(gitBin) & " -C " &
        q(fx.workspaceRoot / "lib") & " merge-base --is-ancestor " &
        mateSha & " " & libBareTip)
      check mateAncestor.code == 0
      let ls = runCmd(q(gitBin) & " -C " & q(fx.libOrigin) &
        " ls-tree -r --name-only refs/heads/main")
      check ls.code == 0
      check ls.output.contains("local.txt")
      check ls.output.contains("teammate.txt")
      check report["lockPublished"].getBool()

      # app's committed lock pinned lib's PRE-rebase commit, which the rebase
      # replaced; the push re-pinned it at the rebased HEAD and committed that
      # in app (Unified-Locking-And-Hooks.md §14.9), so the lock app published
      # names the commit lib published. Falsifiable: without the re-pin, app's
      # own gate refuses the stale pin (`committed_lock_sibling_pin_stale`)
      # and the push exits non-zero above.
      var appRepinned = false
      for sr in report["syncResults"]:
        if sr["name"].getStr() == "app" and sr["action"].getStr() == "re-pin":
          appRepinned = sr["integrated"].getBool()
      check appRepinned
      let appLock = runCmd(q(gitBin) & " -C " & q(fx.appOrigin) &
        " show refs/heads/main:repro.lock")
      check appLock.code == 0
      check ("revision = \"" & libBareTip & "\"") in appLock.output

      # ---- Control: plain push (no --sync) REFUSES the divergence ---------
      # Same divergence, fresh fixture: without --sync the divergent member
      # is not reconciled and the push refuses (proving the sync step is
      # load-bearing).
      let fxc = setupFixture(gitBin, "ctrl")
      defer: removeDir(fxc.scratch)
      let mateShaC = teammatePush(gitBin, fxc.libOrigin, fxc.scratch, "ctrl",
        "teammate.txt", "from teammate\n")
      discard commitFile(gitBin, fxc.workspaceRoot / "lib", "local.txt",
        "local work\n", "lib local work")
      # Fetch so the local clone SEES the divergence (origin/main ahead).
      discard requireGit(q(gitBin) & " -C " & q(fxc.workspaceRoot / "lib") &
        " fetch origin")
      let plain = invokePush(fxc, [])
      checkpoint("plain push output: " & plain.output)
      check plain.code != 0
      # The teammate commit was NOT integrated by the refused plain push.
      check not libContainsInLocalHistory(gitBin, fxc.workspaceRoot / "lib",
        mateShaC)

  test "t_repro_push_sync_conflict_stops_with_remedy":
    # A conflicting upstream commit cannot be auto-integrated: push --sync
    # STOPS (non-zero) with a remedy naming the repo, publishing nothing.
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("no `git` on PATH: this suite drives real git repositories end to end, so there is nothing to exercise without it")
    else:
      let fx = setupFixture(gitBin, "conflict")
      defer: removeDir(fx.scratch)
      let manifestBefore = bareHead(gitBin, fx.manifestBare)

      # Teammate edits shared.txt; our local commit edits the SAME file's
      # same content differently → rebase conflict.
      let mateSha = teammatePush(gitBin, fx.libOrigin, fx.scratch, "conflict",
        "shared.txt", "teammate version\n")
      discard commitFile(gitBin, fx.workspaceRoot / "lib", "shared.txt",
        "local version\n", "lib local conflicting work")

      let res = invokePush(fx, ["--sync", "--rebase"])
      checkpoint("conflict push output: " & res.output)
      # STOPS with a non-zero exit.
      check res.code != 0
      let report = readReport(fx)
      check report["exitCode"].getInt() != 0

      # A sync result for lib is STOPPED with a remedy naming the repo.
      var libStopped = false
      var remedyNamesLib = false
      for sr in report["syncResults"]:
        if sr["name"].getStr() == "lib" and sr["stopped"].getBool():
          libStopped = true
          remedyNamesLib = sr["remediation"].getStr().contains("lib") or
            sr["diagnostic"].getStr().contains("lib")
      check libStopped
      check remedyNamesLib

      # Published NOTHING misleading: the manifest bare did not advance, and
      # lib's local commit never reached its bare.
      check bareHead(gitBin, fx.manifestBare) == manifestBefore
      discard mateSha

  test "t_repro_push_accepts_hooks_the_same_build_wrote_from_another_path":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("no `git` on PATH: this suite drives real git repositories end to end, so there is nothing to exercise without it")
    else:
      let fx = setupFixture(gitBin, "author")
      defer: removeDir(fx.scratch)
      # An outgoing commit, made BEFORE the re-anchor below: its post-commit
      # hook re-runs `hooks ensure` with REPROBUILD_REPRO and would otherwise
      # put the original path straight back.
      discard commitFile(gitBin, fx.workspaceRoot / "app", "app-local.txt",
        "app work\n", "app local work")

      # The same build, at a second path: the whole bin directory, so the thin
      # client finds its engine (and the engine its DLLs) beside it.
      #
      # ``copyDirWithPermissions``, not ``copyDir``: on POSIX ``copyDir`` drops
      # every mode bit, so the relocated ``repro`` could not be executed and
      # the case died with "Permission denied" before it reached the push it
      # exists to test. Windows has no execute bit, which is why the plain copy
      # passed there.
      let relocatedDir = fx.scratch / "relocated-bin"
      copyDirWithPermissions(fx.reproBin.parentDir, relocatedDir)
      let relocatedRepro = relocatedDir / fx.reproBin.extractFilename
      # `--re-anchor`: a plain `hooks ensure` keeps a managed body's installing
      # build while that build still exists and is not of an earlier release,
      # so it would leave the hooks with the original build; re-anchoring is
      # the explicit way to move them to this one.
      for path in [fx.workspaceRoot, fx.workspaceRoot / ".repro" / "manifests"]:
        let reanchored = runShell(shellCommand(@[relocatedRepro, "hooks",
          "ensure", "--vcs", "--re-anchor", "--workspace-root=" & path],
          @[(name: "REPROBUILD_REPRO", value: relocatedRepro)]))
        checkpoint("re-anchor at " & path & ": " & reanchored.output)
        check reanchored.code == 0
      # Precondition, or the case proves nothing: the hook now advertises the
      # RELOCATED build, so the pushing binary's own rendering differs from it.
      let managed = fx.workspaceRoot / "app" / ".git" / "hooks" /
        "pre-push.repro-managed"
      check relocatedDir in readFile(managed)
      check fx.reproBin.parentDir notin readFile(managed)

      let res = invokePush(fx, [])
      checkpoint("push with hooks from another path: " & res.output)
      check "old or partially upgraded" notin res.output
      let report = readReport(fx)
      check report["stoppedStage"].getStr() != "hook-preflight"

  test "t_repro_push_refuses_an_old_generation_hook_whose_author_it_can_read":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("no `git` on PATH: this suite drives real git repositories end to end, so there is nothing to exercise without it")
    else:
      let fx = setupFixture(gitBin, "oldgen")
      defer: removeDir(fx.scratch)
      # Outgoing commit first, for the reason Part 3 gives: its post-commit
      # hook re-runs `hooks ensure` and would undo the rewrite below.
      discard commitFile(gitBin, fx.workspaceRoot / "app", "app-local.txt",
        "app work\n", "app local work")

      # Rewrite ONLY the author line of app's pre-push body into the
      # double-quoted generation (99a3f3fe3 .. 02304993^), naming the SAME
      # build that wrote it. The reader now recovers that author, so the only
      # thing standing between this body and acceptance is the byte-exact
      # re-render — which renders the single-quoted line and must disagree.
      let managed = fx.workspaceRoot / "app" / ".git" / "hooks" /
        "pre-push.repro-managed"
      var lines = readFile(managed).split('\n')
      var rewritten = 0
      for i in 0 ..< lines.len:
        let at = lines[i].find("REPROBUILD_REPRO=")
        let tail = lines[i].rfind(" git push")
        if at >= 0 and tail > at and lines[i].strip().startsWith("echo '"):
          let author = lines[i][at + "REPROBUILD_REPRO=".len ..< tail]
          # A bare path, or the extraction above would carry quoting the old
          # generation never wrote.
          check '\'' notin author
          lines[i] = "      echo \"repro hooks:        REPROBUILD_REPRO=" &
            author & " git push\" >&2"
          inc rewritten
      check rewritten == 1
      writeFile(managed, lines.join("\n"))

      let res = invokePush(fx, [])
      checkpoint("push with an old-generation pre-push body: " & res.output)
      check "old or partially upgraded" in res.output
      let report = readReport(fx)
      check report["stoppedStage"].getStr() == "hook-preflight"
