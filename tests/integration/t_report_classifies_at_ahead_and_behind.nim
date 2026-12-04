## NF-3 — **the report classifies at / ahead / behind, each named with its
## distance — and both consumers read THAT report.**
##
## Spec: Nix-Flake-Coexistence.md §5, the third deliverable:
##
##   > a **report** of override state — which inputs are substituted, and for
##   > each, whether the sibling is at, ahead of, or behind its pin — which is
##   > what the ambient shell-entry warning (§3.2) consumes
##
## All three states are constructed in ONE workspace, because that is where a
## classifier can get them confused: alpha is exactly AT its pin, beta is 2
## AHEAD, gamma is 3 BEHIND.
##
## ## What is asserted
##
##   1. every substituted input appears, with its relation and its distance,
##      in the machine-readable report (`--json`);
##   2. the same three classifications appear in the human rendering, each
##      naming its distance — the report and the message cannot disagree,
##      because there is one classifier;
##   3. an input with no pin of its own is VISIBLE WITH ITS REASON rather
##      than dropped, and is never called drift — "no drift" and "nothing here
##      could be checked" must not look alike. Two shapes:
##      a. a `follows`-routed input has no lock node of its own, so per
##         spec/Nix-Flake-Coexistence.md §5b it is not substituted at all: it
##         keeps its pin, is NOT a row, and the report's notices name it with
##         that reason;
##      b. a substituted input whose node pins no `rev` (a `path:` or
##         dirty-tree input, locked by content) is a row classified
##         `unpinned`, with its reason, and counted separately. "The pin
##         disagrees with the sibling" is not a proposition that can be false
##         about it, and refusing would name a command that cannot help;
##   4. an input whose node carries a `rev` and NO `narHash` / `lastModified` /
##      `revCount` verifies normally. NF-2's refresh now writes those three
##      from nix, but earlier versions DELETED them from every node whose
##      revision they moved, and such `rev`-only nodes are in committed history
##      and in checkouts today; a verifier that required them would call every
##      one of those locks broken;
##   5. the ARGUMENTS and the REPORT describe the same set. There is one
##      resolution of the override set, so the inputs `override-args` hands the
##      dev shell and the inputs this report classifies are the same inputs —
##      asserted by comparing the two, because "one resolution" is a claim
##      about behaviour and not about code layout;
##   6. the PRE-PUSH GATE, reading the same report, refuses on the ahead row
##      AND on the behind row and says nothing about the `at` row. This is the
##      "two consumers of ONE report" claim, asserted rather than asserted-by-
##      construction.
##
## ## Mutation
##
## The milestone names no mutation for this case; the ones it names for its
## siblings (`suppress when the distance is small`, `make behind an error`,
## `print a command that must be run elsewhere`) all pass through this
## classifier. The mutation recorded against it in the milestone's LANDED table
## is collapsing `behind` into `ahead`, after which the direction is wrong in
## every rendering and asserts (1), (2) and (6) all fail.
##
## Note what this case does NOT kill, and where that is covered instead:
## reporting a `follows`-routed input as drift changes `flakeStateDisagrees`,
## not the classification, so assert (3) — which reads the RELATION — stays
## green under it. The case that dies is
## `a_clean_workspace_pushes_without_a_diagnostic`, whose gate arm then refuses
## a push no command can fix.
##
## Test-double policy: NO mocks, doubles or fakes. See the headers of
## `nf2_flake_lock_fixture.nim` and `nf3_override_state_fixture.nim`.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[json, os, strutils, unittest]

import nf3_override_state_fixture

suite "NF-3: the report classifies at, ahead and behind":

  test "t_report_classifies_at_ahead_and_behind":
    const caseName = "t_report_classifies_at_ahead_and_behind"
    if not nf3Prerequisites(caseName):
      skip()
    else:
      let fx = setupNf2Fixture("classify")
      defer: removeDir(fx.scratch)
      isolateNf2Config(fx)
      defer: releaseNf2Config()
      removePreCommitDispatch(fx)

      let betaHead = advanceSibling(fx, "beta", 2)
      let gammaPinned = advanceSibling(fx, "gamma", 3)
      let gammaCheckout = rewindSibling(fx, "gamma", 3)
      check gammaCheckout == fx.seedSha[2]
      # alpha: untouched, so the lock's seed pin IS its HEAD.
      setFlakePins(fx, fx.seedSha[0], fx.seedSha[1], gammaPinned)

      # ---- (1) the machine-readable report ---------------------------------
      let js = flakeStatus(fx, "--json")
      check js.code == 0
      let doc = parseJson(js.stdout)
      checkpoint("report:\n" & pretty(doc, indent = 2))

      let atRow = statusRow(doc, "alpha-src")
      check not atRow.isNil
      check atRow["relation"].getStr() == "at"
      check atRow["repo"].getStr() == "alpha"
      check atRow["pinned"].getStr() == fx.seedSha[0]
      check atRow["sibling"].getStr() == fx.seedSha[0]
      check atRow["aheadBy"].getInt() == 0
      check atRow["behindBy"].getInt() == 0

      let aheadRow = statusRow(doc, "beta-src")
      check not aheadRow.isNil
      check aheadRow["relation"].getStr() == "ahead"
      check aheadRow["aheadBy"].getInt() == 2
      check aheadRow["behindBy"].getInt() == 0
      check aheadRow["pinned"].getStr() == fx.seedSha[1]
      check aheadRow["sibling"].getStr() == betaHead

      let behindRow = statusRow(doc, "gamma-src")
      check not behindRow.isNil
      check behindRow["relation"].getStr() == "behind"
      check behindRow["behindBy"].getInt() == 3
      check behindRow["aheadBy"].getInt() == 0
      check behindRow["pinned"].getStr() == gammaPinned
      check behindRow["sibling"].getStr() == gammaCheckout

      check doc["counts"]["at"].getInt() == 1
      check doc["counts"]["ahead"].getInt() == 1
      check doc["counts"]["behind"].getInt() == 1
      check doc["examined"].getBool()

      # ---- (5) the ARGUMENTS and the REPORT describe the same set ----------
      # One resolution: the bindings `override-args` prints are the bindings
      # this report classifies. Asserted both ways — every row has an override
      # and every override has a row — so neither a dropped row nor an extra
      # one can pass.
      let args = flakeArgs(fx, "--all")
      checkpoint("override-args stdout: " & args.stdout)
      check args.code == 0
      for name in ["alpha", "beta", "gamma"]:
        check not statusRow(doc, name & "-src").isNil
        check args.stdout.contains("--override-input " & name & "-src " &
          "git+file://" & siblingDir(fx, name))
      var overrideCount = 0
      for word in args.stdout.split(" "):
        if word == "--override-input": inc overrideCount
      check overrideCount == doc["rows"].len
      # …and `override-args` prints the SAME drift report beside them, which is
      # what makes `.envrc` one call rather than two.
      check args.stderr.contains("2 commit(s) AHEAD")
      check args.stderr.contains("3 commit(s) BEHIND")
      check args.stderr.contains("1 at pin, 1 ahead, 1 behind")

      # ---- (2) the human rendering, each with its distance ------------------
      let text = flakeStatus(fx)
      checkpoint("override-status stderr:\n" & text.stderr)
      check text.code == 0
      check text.stderr.contains("'beta'")
      check text.stderr.contains("2 commit(s) AHEAD")
      check text.stderr.contains("'gamma'")
      check text.stderr.contains("3 commit(s) BEHIND")
      check text.stderr.contains("1 at pin, 1 ahead, 1 behind")

      # ---- (4) a node with no derived fields verifies normally --------------
      # Earlier NF-2 refreshes dropped `narHash`, `lastModified` and `revCount`
      # from every node whose `rev` they moved, and those locks still exist.
      # Strip them from alpha's node — the AT row — and the classification
      # must be unchanged.
      var stripped: seq[string]
      for line in readFile(lockPath(fx)).splitLines():
        let t = line.strip()
        if t.startsWith("\"narHash\":") or t.startsWith("\"lastModified\":") or
            t.startsWith("\"revCount\":"):
          continue
        stripped.add(line)
      writeFile(lockPath(fx), stripped.join("\n"))
      check not readFile(lockPath(fx)).contains("narHash")
      let afterStrip = flakeStatus(fx, "--json")
      check afterStrip.code == 0
      let strippedDoc = parseJson(afterStrip.stdout)
      check statusRow(strippedDoc, "alpha-src")["relation"].getStr() == "at"
      check statusRow(strippedDoc, "beta-src")["relation"].getStr() == "ahead"
      check statusRow(strippedDoc, "gamma-src")["relation"].getStr() == "behind"

      # ---- (3a) a `follows`-routed input is named, not substituted --------
      # Route `beta-src` through a `follows` path — the shape nix writes when
      # one input is told to follow another — so it names no node of its own.
      let threeStateLock = readFile(lockPath(fx))
      var lock = parseJson(threeStateLock)
      lock["nodes"]["root"]["inputs"]["beta-src"] = %*["alpha-src"]
      writeFile(lockPath(fx), pretty(lock, indent = 2))
      let follows = flakeStatus(fx, "--json")
      checkpoint("follows report:\n" & follows.stdout)
      check follows.code == 0
      let followsDoc = parseJson(follows.stdout)
      check statusRow(followsDoc, "beta-src").isNil
      check followsDoc["counts"]["unpinned"].getInt() == 0
      let followsNotices = $followsDoc["notices"]
      check followsNotices.contains("NOT substituted: flake input 'beta-src'")
      check followsNotices.contains(
        "a follows path has no independent lock node")
      # The other two rows are unaffected by it.
      check statusRow(followsDoc, "alpha-src")["relation"].getStr() == "at"
      check statusRow(followsDoc, "gamma-src")["relation"].getStr() == "behind"

      # ---- (3b) a node that pins no `rev` is an `unpinned` row -------------
      # Same input, back on its own node, but locked by content rather than by
      # revision: it is substituted, and there is nothing to compare.
      lock = parseJson(threeStateLock)
      let betaNode = lock["nodes"]["root"]["inputs"]["beta-src"].getStr()
      lock["nodes"][betaNode]["locked"].delete("rev")
      writeFile(lockPath(fx), pretty(lock, indent = 2))
      let revless = flakeStatus(fx, "--json")
      checkpoint("rev-less report:\n" & revless.stdout)
      check revless.code == 0
      let revlessDoc = parseJson(revless.stdout)
      let revlessRow = statusRow(revlessDoc, "beta-src")
      check not revlessRow.isNil
      if not revlessRow.isNil:
        check revlessRow["relation"].getStr() == "unpinned"
        check revlessRow["detail"].getStr().contains("pins no `rev`")
      check revlessDoc["counts"]["unpinned"].getInt() == 1
      # Visible, and not counted as drift.
      let revlessText = flakeStatus(fx)
      check revlessText.code == 0
      check revlessText.stderr.contains("carries no pin to compare")

      # ---- (6) the gate reads the SAME report -------------------------------
      # Restore the lock to the three-state form, then publish everything so
      # the gate's earlier stages pass and this stage is what speaks.
      setFlakePins(fx, fx.seedSha[0], fx.seedSha[1], gammaPinned)
      publishAll(fx)
      commitLockAndPublish(fx, "three-state lock")
      let gate = gatePrePush(fx)
      checkpoint("gate output:\n" & gate.output)
      check hasGateFailure(gate.report, "flake_lock_stale")
      if hasGateFailure(gate.report, "flake_lock_stale"):
        let evidence =
          gateFailureOf(gate.report, "flake_lock_stale")["evidence"].getStr()
        checkpoint("evidence: " & evidence)
        # The two disagreeing rows, in both directions…
        check evidence.contains("input=beta-src")
        check evidence.contains("relation=ahead")
        check evidence.contains("ahead=2")
        check evidence.contains("input=gamma-src")
        check evidence.contains("relation=behind")
        check evidence.contains("behind=3")
        # …and nothing about the row that agrees.
        check not evidence.contains("input=alpha-src")
