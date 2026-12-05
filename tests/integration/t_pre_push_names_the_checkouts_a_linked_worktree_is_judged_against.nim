## The pre-push gate, run from a linked worktree that sits in a separately
## initialized workspace, says WHICH checkouts each of its statements concerns
## (Unified-Locking-And-Hooks.md §13.5, "Which checkout each statement
## names").
##
## WHY. A linked worktree's committed lock places its siblings from the main
## worktree's position (Workspace-Manifests.md, schema-v3 placement), while
## the coherence advisory enumerates the workspace around the worktree. Both
## spoke in relative names (`../lib-b`, `lib-b`), so one invocation reported
## the worktree workspace's `lib-b` as checked out at the pin and then refused
## because "`lib-b` (../lib-b)" was at another revision: that one was the main
## workspace's checkout. The reader could not tell, and the refresh the gate
## named would have re-pinned the lock onto the checkout that was not built.
##
## Placement itself is unchanged and not under test here: the gate still
## compares against the main worktree's position. What is asserted is that
## the output names it.
##
## Fixture: `committed_lock_siblings_fixture.nim` (the "main" workspace,
## app → lib-b → lib-c). The lock is refreshed there and published. A second,
## separately initialized workspace `linked/` then gets `git worktree add`
## worktrees of all four repos AT the pins; after that the main workspace's
## lib-b moves one published commit ahead. The gate runs from `linked/app`
## with `--workspace-root=linked`, as the managed hook does there.
##
## Asserted:
##   1. the refusal still happens (placement is unchanged): exit 2,
##      `committed_lock_sibling_pin_stale`;
##   2. its evidence names the absolute main-workspace lib-b it read, the
##      main worktree's position, and the linked worktree being pushed;
##   3. it names the linked workspace's lib-b, at the pin, as NOT compared;
##   4. its remedy warns that `repro lock refresh` reads the same main
##      checkouts;
##   5. the coherence advisory names, absolutely, the workspace its rows are
##      relative to;
##   6. `repro ws status` in the linked workspace reports its four worktrees
##      as present at their own HEADs, not "missing" (a `.git` pointer file
##      is a checkout).
##
## Falsifiability (observed): on the unfixed engine (2–6) fail; the evidence
## is `lib-b (../lib-b): repro.lock pins <pin>, checkout is at <next> (ahead)`,
## and `ws status` lists all four linked worktrees as missing.
##
## NO MOCKS: real repositories, real linked worktrees, the built `repro`.

import std/[json, os, strutils, unittest]
import repro_test_support/reasoned_skip
import repro_workspace_manifests
import ./committed_lock_siblings_fixture

proc gateFrom(fx: SiblingFixture; ws, app: string):
    tuple[code: int; output: string; report: JsonNode] =
  let refs = fx.scratch / "refs-linked.txt"
  writeFile(refs, "refs/heads/main " & fx.headOf(app) & " refs/heads/main " &
    "0000000000000000000000000000000000000000\n")
  let r = runCmd(q(fx.repro) & " check --mode=pre-push --write-report" &
    " --workspace-root=" & q(ws) & " --current-repo=" & q(app) &
    " --pushed-refs=" & q(refs))
  let reportPath = ws / ".repro" / "build" / "reports" / "check-report.json"
  let report =
    if fileExists(reportPath): parseFile(reportPath) else: newJObject()
  (code: r.code, output: r.output, report: report)

proc failureNamed(report: JsonNode; property: string): JsonNode =
  let failures = report{"failures"}
  if failures == nil or failures.kind != JArray: return nil
  for f in failures:
    if f{"property"}.getStr() == property:
      return f
  nil

suite "pre-push from a linked worktree names the checkouts it judges":

  test "t_pre_push_names_the_checkouts_a_linked_worktree_is_judged_against":
    if findExe("git").len == 0:
      skip("git is not on PATH; every fixture here is a real git repository")
    else:
      var fx = setupSiblingFixture("linked-frame")
      defer: removeDir(fx.scratch)
      fx.refreshAndPublishLock()
      let pin = fx.headOf(fx.ws / "lib-b")

      # A separately initialized workspace of linked worktrees, at the pins.
      let linked = fx.scratch / "linked"
      createDir(linked)
      copyDir(fx.ws / "projects", linked / "projects")
      copyDir(fx.ws / "repos", linked / "repos")
      for name in ["app", "lib-b", "lib-c", "lib-d"]:
        discard fx.git(fx.ws / name, "worktree add -q --detach " &
          q(linked / name) & " HEAD")
      writeWorkspaceBranch(linked, project = "app", branch = "main")
      let linkedApp = linked / "app"
      let linkedLibB = linked / "lib-b"
      # It really is the linked shape: `.git` is a pointer file.
      check fileExists(linkedApp / ".git")
      check fx.headOf(linkedLibB) == pin

      # The MAIN workspace's lib-b moves on; the linked one stays at the pin.
      let next = fx.advance("lib-b")
      check fx.headOf(linkedLibB) == pin

      let g = fx.gateFrom(linked, linkedApp)
      checkpoint(g.output)

      # 1. placement is unchanged: the main checkout is compared, and refused.
      check g.code == 2
      let f = failureNamed(g.report, "committed_lock_sibling_pin_stale")
      check not f.isNil
      if not f.isNil:
        let ev = f{"evidence"}.getStr()
        let remedy = f{"remediation"}.getStr()
        checkpoint("evidence: " & ev)
        checkpoint("remediation: " & remedy)
        check pin in ev
        check next in ev
        # 2. the checkout read, and both frames, absolutely.
        check ("= " & fx.ws / "lib-b" & ")") in ev
        check ("main worktree's position " & fx.app) in ev
        check ("linked worktree being pushed, " & linkedApp) in ev
        # 3. the same name beside the worktree, at the pin, not compared.
        check ("NOT compared: " & linkedLibB) in ev
        check ("at " & pin & ")") in ev
        # 4. the refresh reads the same main checkouts.
        check "repro lock refresh" in remedy
        check ("reads the same checkouts (" & fx.ws / "lib-b" & ")") in remedy
        check ("placed from the main worktree's position " & fx.app) in remedy

      # 5. the coherence advisory names, absolutely, the workspace its
      #    relative rows belong to. The main workspace has a row to print (its
      #    lib-b is ahead of app's claim).
      let mainStatus = runCmd(q(fx.repro) & " ws status --workspace-root=" &
        q(fx.ws))
      checkpoint(mainStatus.output)
      check "lock coherence: " in mainStatus.output
      check ("  lib-b: checked out " & next) in mainStatus.output
      check ("checkouts of workspace " & fx.ws &
        " (each path below is relative to it)") in mainStatus.output

      # 6. `ws status` in the linked workspace sees its worktrees: present,
      #    clean, at their own HEADs, never "missing".
      let linkedStatus = runCmd(q(fx.repro) &
        " ws status --json --workspace-root=" & q(linked))
      checkpoint(linkedStatus.output)
      check linkedStatus.code == 0
      let jsonStart = linkedStatus.output.find('{')
      check jsonStart >= 0
      if jsonStart >= 0:
        let doc = parseJson(linkedStatus.output[jsonStart .. ^1])
        var seen = 0
        for row in doc{"repos"}:
          checkpoint($row)
          check row{"checkoutState"}.getStr() != "missing"
          if row{"name"}.getStr() == "lib-b":
            check row{"headSha"}.getStr() == pin
          inc seen
        check seen == 4
        check doc{"summary"}{"missing"}.getInt() == 0
