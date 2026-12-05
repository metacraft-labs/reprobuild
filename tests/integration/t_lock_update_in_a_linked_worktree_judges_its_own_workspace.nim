## HL-10 — the lock-update node of a certifying `repro test` run in a linked
## worktree judges the siblings of the workspace that worktree LIVES in, never
## the checkouts of the workspace behind its git common directory. The
## managed `pre-commit` hook and the pre-push gate share the frame.
##
## Fixture: ``lock_update_node_fixture.nim`` is workspace B. lib-b advances in
## B and app's lock is refreshed and published, so it pins that commit. Then
## a SECOND initialized workspace, A, is made beside it, carrying the same
## manifests:
##
##   * A/app is a linked worktree of B/app (`git worktree add`), so its git
##     common directory is B/app/.git;
##   * A/lib-b, A/lib-c and A/lib-d are A's own clones, and A/lib-b gets one
##     more published commit, so it is AHEAD of the pin.
##
## B/lib-b is then reset one commit back, so it is BEHIND the pin. The two
## workspaces disagree in opposite directions, so the outcome names the frame
## that was read:
##
##   * judged against B (the defect): the node refuses, "1 pinned sibling
##     revision(s) would move BACKWARD", and writes nothing;
##   * judged against A (expected): lib-b moves FORWARD to A's commit, and the
##     worktree's lock records it.
##
## ASSERTS
##   1. the fixture has the shape: A/app's `.git` is a FILE and its common
##      directory is B/app's `.git`, and both workspaces are initialized;
##   2. `repro test` in A/app does not refuse and re-pins lib-b to A/lib-b's
##      HEAD, never to B/lib-b's;
##   3. nothing of B is touched: B/app's lock and B/lib-b's HEAD are as they
##      were.
##
## NO MOCKS: real repositories, a real `git worktree add`, real manifests, the
## built `repro`, the real provider and engine. Skip rule: `git` or
## `ssh-keygen` missing.

import std/[os, strutils, unittest]
import repro_test_support/reasoned_skip
import repro_test_support
import repro_workspace_manifests
import ./lock_update_node_fixture

suite "HL-10 — the lock update in a linked worktree judges its own workspace":

  test "t_lock_update_in_a_linked_worktree_judges_its_own_workspace":
    if findExe("git").len == 0 or findExe("ssh-keygen").len == 0:
      skip("git or ssh-keygen not on PATH; this test signs certificates " &
        "in real repositories")
    else:
      var fx = setupLockUpdateFixture("hl10-linked-wt")
      defer: removeDir(fx.cf.sib.scratch)
      let sib = fx.cf.sib
      let wsB = sib.ws
      let libBinB = wsB / "lib-b"
      let pinned = sib.advance("lib-b")
      sib.refreshAndPublishLock()
      check pinned in fx.lockText()

      # ---- workspace A: same manifests, its own siblings -----------------
      let wsA = sib.scratch / "workspace-a"
      createDir(wsA)
      copyDir(wsB / "projects", wsA / "projects")
      copyDir(wsB / "repos", wsA / "repos")
      writeWorkspaceBranch(wsA, project = "app", branch = "main")
      for (name, origin) in sib.origins:
        if name == "app": continue
        let work = wsA / name
        discard requireCmd(q(sib.gitBin) & " clone -q " & q(fileUrl(origin)) &
          " " & q(work))
        discard sib.git(work, "config user.email tester@example.invalid")
        discard sib.git(work, "config user.name \"Lock Tester\"")
        discard sib.git(work, "config commit.gpgsign false")
      let appA = wsA / "app"
      discard sib.git(fx.app, "worktree add -q -b wt-a " & q(appA))
      let libBinA = wsA / "lib-b"
      check sib.headOf(libBinA) == pinned
      writeFile(libBinA / "change.txt", "advanced in workspace A\n")
      discard sib.git(libBinA, "add change.txt")
      discard sib.git(libBinA, "commit -q -m advance-in-a")
      discard sib.git(libBinA, "push -q origin main")
      let aheadInA = sib.headOf(libBinA)

      # ---- B's lib-b falls BEHIND the pin --------------------------------
      discard sib.git(libBinB, "reset -q --hard HEAD~1")
      let behindInB = sib.headOf(libBinB)
      check behindInB != pinned
      check behindInB != aheadInA
      let lockInBBefore = fx.lockText()

      # ---- 1. the shape ---------------------------------------------------
      check fileExists(appA / ".git")
      check not dirExists(appA / ".git")
      let common = sib.git(appA, "rev-parse --path-format=absolute " &
        "--git-common-dir").strip()
      check sameFile(common, fx.app / ".git")
      check isInitializedWorkspace(wsA)
      check isInitializedWorkspace(wsB)
      check readFile(appA / "repro.lock") == lockInBBefore

      # ---- 2. the run in A judges A's siblings ----------------------------
      let argv = @[sib.repro, "test", "--tool-provisioning=path"]
      let ran = runShell(shellCommand(argv, fx.reproEnv), appA)
      checkpoint("repro test in workspace A's linked worktree:\n" & ran.output)
      check ran.code == 0
      check "would move 1 pinned sibling" notin ran.output
      check "BACKWARD" notin ran.output
      check behindInB notin ran.output
      let lockInA = readFile(appA / "repro.lock")
      check aheadInA in depEntry(lockInA, "lib-b")
      check pinned notin depEntry(lockInA, "lib-b")
      check behindInB notin lockInA

      # ---- 3. B is untouched ----------------------------------------------
      check fx.lockText() == lockInBBefore
      check sib.headOf(libBinB) == behindInB
