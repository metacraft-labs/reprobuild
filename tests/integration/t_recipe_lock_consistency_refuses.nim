## HL-11 H1 / H2 — **the recipe and its locks must be consistent**, and an
## inconsistency is refused at commit and at push (Unified-Locking-And-Hooks.md
## §16.3).
##
## * **H1, the lock satisfies the recipe.** A `flake.lock` node whose input
##   `flake.nix` pins by revision is locked at that revision; a `repro.lock`
##   resolution lies inside its `uses:` range, and an exact `uses:` version
##   resolves to the `sourceRevision` its producer's `versions:` entry names.
## * **H2, the two locks agree.** A repository resolved by both a `repro.lock`
##   and a `flake.lock` of one repo is resolved at one revision. Identity is
##   the canonical repository URL, never a name.
##
## WHY. Before this, an inconsistent `flake.lock` was either not reported at
## all (an exact pin nothing overrides is no longer compared with its
## checkout, §16.5) or reported as a stale SIBLING (`flake_lock_stale`), which
## sends the operator to move a checkout that is not the problem. And nothing
## compared the two locks: committing reprobuild's own HL-11 M1, an installed
## hook re-pinned `nim-stackable-hooks` in `repro.lock` to a revision other
## than the one `flake.nix` pins as `nim-stackable-hooks-src`, and nothing
## noticed.
##
## Cases (each one also passes the consistent shape first — a positive
## control, so a refusal cannot come from something else in the fixture):
##
##   * `t_h1_flake_rev_pin_disagreeing_with_lock_refuses` — `flake.nix` pins
##     `beta-src` at R1 and `flake.lock` locks it at R2 (with `original.rev`
##     still R1: the shape a refresh that moved `locked.rev` alone left
##     behind). Refused at commit (nothing committed, nothing staged) and at
##     push, as H1, naming the `flake.nix` line, both revisions, the re-lock
##     command and the edit for an intended upgrade, and never "stale". The
##     consistent pin passes both.
##   * `t_h1_repro_lock_outside_uses_range_refuses` — a `repro.lock` package
##     outside the `uses:` range the recipe states is refused at commit and at
##     push, naming the recipe line, the range and the version. An entry under
##     a `when` arm the lock's platform does not satisfy is not held to it; one
##     under an arm the lock cannot decide (a `-d:` define) is NOT checked and
##     says so in the log, in the gate's notices and in the gate's verdict
##     line. An exact `uses:` version whose producer maps it to
##     another revision than the lock's is refused; one mapped through a tag
##     that resolves to the locked revision passes.
##   * `t_h1_repro_lock_breaking_a_per_platform_floor_refuses` — the
##     toolchain floor stated per platform (`when defined(macosx): "clang"`,
##     `else: "gcc >=12"`) is held against a Linux lock: gcc 11 there is
##     refused at commit and at push as H1, naming the `else:` arm's line.
##     The Linux lock inside the floor, and a macOS lock at gcc 11 (the arm
##     does not apply to it), commit and push.
##   * `t_h2_two_locks_disagreeing_on_one_repository_refuses` — `repro.lock`
##     resolves `beta`'s origin under the name `hooks-lib`, `flake.lock`
##     resolves it as `beta-src`. Agreeing, both pass. At different revisions,
##     the commit and the push are refused as H2, naming both files, both
##     names and both revisions. A `repro.lock` entry CALLED `beta-src` that
##     fetches another repository is not compared with the flake input of that
##     name, and repositories only one lock resolves are not compared.
##
## `repro lock update <dependency> --to <rev>` (HL-11 M4) is the one-step
## upgrade, and the messages name it in backticks with its `--repo-root`,
## like the other commands that run where they are printed
## (`nix flake update <input> --flake <dir>`, `nix flake lock <dir>`,
## `repro lock refresh`). Running it is covered by
## `t_lock_update_rewrites_exact_pin_in_both_recipes`.
## nix itself is not run here, for the reason `nf2_flake_lock_fixture.nim`
## gives; the re-lock command was checked by hand with nix 2.32.8 against a
## node with `original.rev = R1`, `locked.rev = R2` under a `flake.nix`
## pinning R1: `nix flake lock` left it unchanged, and `nix flake update
## <input>` re-locked it to R1.
##
## Falsifiability: against the tree before this change, the first case's
## inconsistent commit SUCCEEDS (exit 0) and its push passes, because the
## exactly pinned input is no longer compared with anything; the
## out-of-range and H2 cases' inconsistent commits succeed and their pushes
## report no failure at all. Against reprobuild `b1b23f4d5` (before conditional arms
## were decided against the lock), the per-platform floor's inconsistent
## commit SUCCEEDS and its push prints `repro check: OK` after a "not
## checked" notice for the floor.
##
## Test-double policy: NO mocks, doubles or fakes. Real bare origins, real
## clones, real `flake.lock` / `repro.lock` documents in their on-disk shapes,
## the real `./build/bin/repro`, a REAL `.git/hooks/pre-commit` fired by a real
## `git commit` (`installPreCommitDispatch`; see `nf2_flake_lock_fixture.nim`
## for why the hook file is written rather than installed), and the real
## `repro check --mode=pre-push`, invoked as the managed `pre-push` hook
## invokes it.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[json, os, strutils, unittest]

import hl11_two_lock_fixture
import repro_test_support/reasoned_skip

const
  H1 = "recipe_lock_constraint_violated"
  H2 = "cross_lock_revision_disagreement"

proc failureText(report: JsonNode; property: string): string =
  ## The remediation and evidence of the gate failure ``property``, or "".
  let f = gateFailureOf(report, property)
  if f.isNil: return ""
  f{"remediation"}.getStr() & "\n" & f{"evidence"}.getStr()

proc checkNoConsistencyFailure(gate: tuple[code: int; output: string;
    report: JsonNode]) =
  checkpoint("gate output:\n" & gate.output)
  check not hasGateFailure(gate.report, H1)
  check not hasGateFailure(gate.report, H2)
  check gate.code == 0

proc checkNoConsistencyFailureForAliasedLock(gate: tuple[code: int;
    output: string; report: JsonNode]) =
  ## ``checkNoConsistencyFailure`` for the H2 case, whose hand-written
  ## ``repro.lock`` names repositories under ALIASES (``hooks-lib`` for
  ## ``beta``, ``beta-src`` for ``delta``) to prove H2 compares repositories
  ## by identity, never by name. No ``repro.nim`` can derive such a lock: a
  ## ``uses:`` entry is named after the sibling's directory, and the lock
  ## records only what the recipe derives (owner decision 2026-11-05,
  ## Unified-Locking-And-Hooks.md §13.5 / §14.9). So the gate also refuses it
  ## as ``committed_lock_dependency_set_stale`` — correctly, and orthogonally
  ## to H1 / H2. That refusal, and nothing else, is accepted here.
  checkpoint("gate output:\n" & gate.output)
  check not hasGateFailure(gate.report, H1)
  check not hasGateFailure(gate.report, H2)
  check hasGateFailure(gate.report, "committed_lock_dependency_set_stale")
  var others: seq[string]
  if gate.report.kind == JObject and gate.report.hasKey("failures"):
    for f in gate.report["failures"]:
      let property = f{"property"}.getStr()
      if property != "committed_lock_dependency_set_stale":
        others.add(property)
  check others.len == 0
  check gate.code == 2

suite "HL-11 H1 / H2: the recipe and its locks are consistent":

  test "t_h1_flake_rev_pin_disagreeing_with_lock_refuses":
    if not nf3Prerequisites("t_h1_flake_rev_pin_disagreeing_with_lock_refuses"):
      skip("needs git on PATH and a built ./build/bin/repro (named above)")
    else:
      # `beta-src` is pinned BY REVISION in `flake.nix`, and its lock node
      # starts consistent: original.rev = locked.rev = the pin.
      let fx = setupNf2Fixture("h1-flake", revPinned = ["beta-src"])
      defer: removeDir(fx.scratch)
      isolateNf2Config(fx)
      defer: releaseNf2Config()
      publishAll(fx)
      let pinned = fx.seedSha[1]
      let flakeNix = readFile(fx.app / "flake.nix")
      check ("rev=" & pinned) in flakeNix
      let pinLine = lineNumberOf(flakeNix, "beta-src.url")
      check pinLine > 0

      # ---- positive control: an exact pin with a matching lock passes. ----
      let ok = tryCommitInApp(fx, "consistent exact pin")
      checkpoint(ok.output)
      check ok.code == 0
      publishRepo(fx, fx.app)
      checkNoConsistencyFailure(gatePrePush(fx))

      # ---- the lock moves `locked.rev` alone. ------------------------------
      let other = moveAndPublishSibling(fx, "beta", "revision 2")
      check other != pinned
      # Exactly one byte range changes: the `locked.rev` of `beta-src`. The
      # node keeps `original.rev` (and the recipe its `rev=`) at the pin.
      let consistent = nf2FlakeLockText(fx, fx.seedSha[0], pinned,
        fx.seedSha[2], revPinned = ["beta-src"])
      let lockedField = "\"rev\": \"" & pinned & "\",\n        \"revCount\""
      check consistent.count(lockedField) == 1
      let inconsistent = consistent.replace(lockedField,
        "\"rev\": \"" & other & "\",\n        \"revCount\"")
      # The arrangement, asserted: locked.rev is the new revision and
      # original.rev is still the recipe's pin.
      let doc = parseJson(inconsistent)
      check doc["nodes"]["beta-src"]["locked"]["rev"].getStr() == other
      check doc["nodes"]["beta-src"]["original"]["rev"].getStr() == pinned
      writeFile(lockPath(fx), inconsistent)
      let headBefore = headOf(fx, fx.app)
      let lockBefore = lockInCommit(fx)

      # ---- refused at commit, as H1. ---------------------------------------
      let c = tryCommitInApp(fx, "lock disagrees with the pin")
      checkpoint(c.output)
      checkpoint("pre-commit log:\n" & preCommitLog(fx))
      check c.code != 0
      check c.head == headBefore
      check lockInCommit(fx) == lockBefore
      check "H1 (the lock satisfies the recipe)" in c.output
      check (fx.app / "flake.nix" & ":" & $pinLine & " pins input 'beta-src'" &
        " at revision " & pinned) in c.output
      check ("locks it at " & other) in c.output
      # Remedy 1, runnable today: re-lock the input from flake.nix.
      check ("`nix flake update beta-src --flake " & fx.app & "`") in c.output
      # Remedy 2: the intended upgrade, as the runnable one-step command,
      # with the hand edit and its re-lock command beside it.
      check ("If " & other & " is the intended upgrade, run `repro lock " &
        "update beta-src --to " & other & " --repo-root=" & fx.app &
        "`: it changes rev=" & pinned & " to rev=" & other) in c.output
      check ("`nix flake lock " & fx.app & "`") in c.output
      check "not available yet" notin c.output
      check "stale" notin c.output.toLowerAscii()
      check "lock-consistency refused: rule=H1 system=flake input=beta-src" in
        preCommitLog(fx)
      # The refused commit's own file stays where the developer left it; the
      # stamp file and flake.lock are staged by the helper's `add -A`, so
      # unstage them before the bypass below decides what it commits.
      discard gitIn(fx, fx.app, "reset -q")

      # ---- refused at push, as H1, never as a stale sibling. --------------
      commitWithoutHook(fx, "bypass the hook")
      let gate = gatePrePush(fx)
      checkpoint("gate output:\n" & gate.output)
      check gate.code == 2
      check hasGateFailure(gate.report, H1)
      check not hasGateFailure(gate.report, "flake_lock_stale")
      check not hasGateFailure(gate.report, H2)
      let text = failureText(gate.report, H1)
      checkpoint(text)
      check (fx.app / "flake.nix" & ":" & $pinLine) in text
      check pinned in text and other in text
      check ("`nix flake update beta-src --flake " & fx.app & "`") in text
      check ("`repro lock update beta-src --to " & other & " --repo-root=" &
        fx.app & "`: it changes rev=" & pinned & " to rev=" & other) in text
      check "stale" notin text.toLowerAscii()

  test "t_h1_repro_lock_outside_uses_range_refuses":
    if not nf3Prerequisites("t_h1_repro_lock_outside_uses_range_refuses"):
      skip("needs git on PATH and a built ./build/bin/repro (named above)")
    else:
      # `delta` is the repo under test here: it carries no `flake.lock`, so the
      # only lock in play is its `repro.lock`.
      let base = setupNf2Fixture("h1-repro")
      defer: removeDir(base.scratch)
      isolateNf2Config(base)
      defer: releaseNf2Config()
      var fx = base
      fx.app = base.ws / "delta"
      publishAll(base)
      let recipePath = fx.app / "repro.nim"
      proc recipe(range: string; exact = ""): string =
        "import repro_project_dsl\n\n" &
        "package delta:\n" &
        "  uses:\n" &
        "    # the range under test\n" &
        "    \"libfoo " & range & "\"\n" &
        (if exact.len > 0: "    \"beta " & exact & "\"\n" else: "") &
        "    when defined(macosx):\n" &
        "      \"libfoo >=9\"\n" &
        "    when defined(reproNoSuchDefine):\n" &
        "      \"libfoo >=8\"\n"
      let deltaHead = headOf(fx, fx.app)
      writeFile(recipePath, recipe(">=1.0 <2"))
      writeFile(fx.app / "repro.lock", reproLockText(fx, "delta", deltaHead,
        [], packageEntry("libfoo", "1.4.0"), platform = "amd64-linux"))
      installPreCommitDispatch(fx)

      # ---- positive control: the resolution is inside the range. The
      # `when defined(macosx)` arm does not apply to this amd64-linux lock,
      # so its `libfoo >=9` is not held to it and not listed. A `-d:` define
      # is not a fact the lock records: `libfoo >=8` is NOT checked, and the
      # log says so. ------------------------------------------------------
      let ok = tryCommitInApp(fx, "consistent range")
      checkpoint(ok.output)
      checkpoint("pre-commit log:\n" & preCommitLog(fx))
      check ok.code == 0
      check ("lock-consistency not checked: " & recipePath & ":10: " &
        "'libfoo >=8' — under `when defined(reproNoSuchDefine)` (line 9), " &
        "a `when` whose conditions do not depend only on the lock's " &
        "platform (amd64-linux)") in preCommitLog(fx)
      check "'libfoo >=9'" notin preCommitLog(fx)
      publishRepo(fx, fx.app)
      let okGate = gatePrePushIn(base, fx.app)
      checkpoint("gate output:\n" & okGate.output)
      checkNoConsistencyFailure(okGate)
      # The push gate names the unchecked entry too: silence is not a pass.
      var notices: seq[string]
      if okGate.report.kind == JObject and okGate.report.hasKey("notices"):
        for n in okGate.report["notices"]: notices.add(n.getStr())
      checkpoint("gate notices:\n" & notices.join("\n"))
      check ("recipe/lock consistency not checked: " & recipePath & ":10: " &
        "'libfoo >=8' — under `when defined(reproNoSuchDefine)` (line 9)") in
        notices.join("\n")
      check "'libfoo >=9'" notin notices.join("\n")
      # ...and its verdict line does not read as though it had been checked.
      check okGate.code == 0
      check ("repro check: OK, except that 1 recipe constraint was not " &
        "checked against the lock") in okGate.output

      # ---- the recipe tightens its range; the lock is not re-solved. ------
      writeFile(recipePath, recipe(">=2.0 <3"))
      let rangeLine = lineNumberOf(readFile(recipePath), "\"libfoo >=2.0 <3\"")
      check rangeLine == 6
      let headBefore = headOf(fx, fx.app)
      let c = tryCommitInApp(fx, "tighten the range")
      checkpoint(c.output)
      check c.code != 0
      check c.head == headBefore
      check ("H1 (the lock satisfies the recipe): " & recipePath & ":" &
        $rangeLine & " requires 'libfoo >=2.0 <3' (uses:), but " &
        fx.app / "repro.lock" & " resolves package 'libfoo' at version " &
        "1.4.0, which that range does not admit") in c.output
      check ("From " & fx.app & " run: `repro lock refresh`") in c.output
      check ("widen the range at " & recipePath & ":" & $rangeLine &
        " so it admits 1.4.0") in c.output
      check "stale" notin c.output.toLowerAscii()
      discard gitIn(fx, fx.app, "reset -q")

      # ---- the same state, pushed past the hook, is refused as H1. --------
      commitWithoutHook(fx, "bypass the hook")
      let gate = gatePrePushIn(base, fx.app)
      checkpoint("gate output:\n" & gate.output)
      check gate.code == 2
      check hasGateFailure(gate.report, H1)
      let text = failureText(gate.report, H1)
      check (recipePath & ":" & $rangeLine & " requires 'libfoo >=2.0 <3'") in
        text
      check "resolves package 'libfoo' at version 1.4.0" in text
      check "rule=H1 system=repro package=libfoo" in text

      # ---- an exact version resolves to its producer's sourceRevision. ----
      # `beta` publishes a recipe whose `versions:` maps 1.0.0 to its seed
      # commit (a literal commit id) and 2.0.0 to a TAG on its second commit.
      let betaDir = base.ws / "beta"
      let betaSeed = base.seedSha[1]
      writeFile(betaDir / "repro.nim",
        "import repro_project_dsl\n\npackage beta:\n  versions:\n" &
        "    \"1.0.0\":\n      sourceRevision = \"" & betaSeed & "\"\n" &
        "    \"2.0.0\":\n      sourceRevision = \"refs/tags/v2.0.0\"\n")
      discard gitIn(base, betaDir, "add -A")
      discard gitIn(base, betaDir, "commit -q -m " & q("beta recipe"))
      let betaTwo = headOf(base, betaDir)
      discard gitIn(base, betaDir, "tag v2.0.0")
      publishRepo(base, betaDir)
      # The lock resolves `beta` at its newest commit, the tagged one.
      writeFile(fx.app / "repro.lock", reproLockText(fx, "delta",
        headOf(fx, fx.app),
        [lockDepEntry(fx, "beta", "../beta", "beta", betaTwo)],
        packageEntry("libfoo", "2.1.0")))
      writeFile(recipePath, recipe(">=2.0 <3", exact = "==1.0.0"))
      let exactLine = lineNumberOf(readFile(recipePath), "\"beta ==1.0.0\"")
      let headExact = headOf(fx, fx.app)
      let e = tryCommitInApp(fx, "beta 1.0.0 against a lock at 2.0.0")
      checkpoint(e.output)
      checkpoint("pre-commit log:\n" & preCommitLog(fx))
      check e.code != 0
      check e.head == headExact
      check ("H1 (the lock satisfies the recipe): " & recipePath & ":" &
        $exactLine & " requires 'beta ==1.0.0', which " & betaDir /
        "repro.nim" & ":5 maps to sourceRevision " & betaSeed & ", but " &
        fx.app / "repro.lock" & " resolves 'beta' at " & betaTwo) in e.output
      check ("change the 'beta' entry's revision and its git-sha1 integrity " &
        "from " & betaTwo & " to " & betaSeed) in e.output
      check ("If " & betaTwo & " is the intended upgrade, run `repro lock " &
        "update beta --to " & betaTwo & " --repo-root=" & fx.app & "`: it " &
        "changes the uses: entry at " & recipePath & ":" & $exactLine &
        " to the version whose sourceRevision is " & betaTwo) in e.output
      discard gitIn(fx, fx.app, "reset -q")
      # 2.0.0 maps to the tag, which resolves to the locked commit: passes.
      writeFile(recipePath, recipe(">=2.0 <3", exact = "==2.0.0"))
      let e2 = tryCommitInApp(fx, "beta 2.0.0 against a lock at 2.0.0")
      checkpoint(e2.output)
      checkpoint("pre-commit log:\n" & preCommitLog(fx))
      check e2.code == 0
      check "H1 (" notin e2.output

  test "t_h1_repro_lock_breaking_a_per_platform_floor_refuses":
    if not nf3Prerequisites(
        "t_h1_repro_lock_breaking_a_per_platform_floor_refuses"):
      skip("needs git on PATH and a built ./build/bin/repro (named above)")
    else:
      # The shape of reprobuild-pm issue 2026-11-15: a toolchain floor stated
      # per platform, `when defined(macosx): "clang"` / `else: "gcc >=12"`,
      # and a Linux lock that resolves gcc 11. Before the fix both hooks
      # listed the floor as "not checked" and passed.
      let base = setupNf2Fixture("h1-arm")
      defer: removeDir(base.scratch)
      isolateNf2Config(base)
      defer: releaseNf2Config()
      var fx = base
      fx.app = base.ws / "delta"
      publishAll(base)
      let recipePath = fx.app / "repro.nim"
      writeFile(recipePath, "import repro_project_dsl\n\n" &
        "package delta:\n" &
        "  uses:\n" &
        "    when defined(macosx):\n" &
        "      \"clang\"\n" &
        "    else:\n" &
        "      \"gcc >=12\"\n")
      let floorLine = lineNumberOf(readFile(recipePath), "\"gcc >=12\"")
      check floorLine == 8
      let deltaHead = headOf(fx, fx.app)
      proc lockAt(gcc, platform: string): string =
        reproLockText(fx, "delta", deltaHead, [],
          packageEntry("gcc", gcc) & ", " & packageEntry("clang", "15.0.0"),
          platform = platform)
      installPreCommitDispatch(fx)

      # ---- positive controls: the Linux lock inside the floor, and a macOS
      # lock the `else:` arm does not apply to, both commit and push. -------
      writeFile(fx.app / "repro.lock", lockAt("12.0.0", "amd64-linux"))
      let ok = tryCommitInApp(fx, "linux lock inside the floor")
      checkpoint(ok.output)
      check ok.code == 0
      check "H1 (" notin ok.output
      writeFile(fx.app / "repro.lock", lockAt("11.0.0", "arm64-macosx"))
      let mac = tryCommitInApp(fx, "macos lock, the floor does not apply")
      checkpoint(mac.output)
      checkpoint("pre-commit log:\n" & preCommitLog(fx))
      check mac.code == 0
      check "H1 (" notin mac.output
      check "'gcc >=12'" notin preCommitLog(fx)
      publishRepo(fx, fx.app)
      let macGate = gatePrePushIn(base, fx.app)
      checkNoConsistencyFailure(macGate)
      check "'gcc >=12'" notin macGate.output
      check "repro check: OK" in macGate.output
      check "not checked against the lock" notin macGate.output

      # ---- the Linux lock below the floor: the commit is refused as H1. ---
      writeFile(fx.app / "repro.lock", lockAt("11.0.0", "amd64-linux"))
      let headBefore = headOf(fx, fx.app)
      let c = tryCommitInApp(fx, "linux lock below the floor")
      checkpoint(c.output)
      check c.code != 0
      check c.head == headBefore
      check ("H1 (the lock satisfies the recipe): " & recipePath & ":" &
        $floorLine & " requires 'gcc >=12' (uses:), but " &
        fx.app / "repro.lock" & " resolves package 'gcc' at version " &
        "11.0.0, which that range does not admit") in c.output
      check "not checked" notin c.output
      discard gitIn(fx, fx.app, "reset -q")

      # ---- the same state, pushed past the hook, is refused as H1. --------
      commitWithoutHook(fx, "bypass the hook")
      let gate = gatePrePushIn(base, fx.app)
      checkpoint("gate output:\n" & gate.output)
      check gate.code == 2
      check hasGateFailure(gate.report, H1)
      let text = failureText(gate.report, H1)
      check (recipePath & ":" & $floorLine & " requires 'gcc >=12'") in text
      check "resolves package 'gcc' at version 11.0.0" in text
      check "repro check: OK" notin gate.output

  test "t_h2_two_locks_disagreeing_on_one_repository_refuses":
    if not nf3Prerequisites(
        "t_h2_two_locks_disagreeing_on_one_repository_refuses"):
      skip("needs git on PATH and a built ./build/bin/repro (named above)")
    else:
      # `flake.nix` pins `beta-src` BY REVISION, so neither commit-time refresh
      # moves it (§16.5) and the two locks stay exactly as each case writes
      # them. `app`'s `repro.lock` resolves `beta`'s origin under ANOTHER
      # name, `hooks-lib`, and `delta`'s origin under the name `beta-src`.
      let fx = setupNf2Fixture("h2", revPinned = ["beta-src"])
      defer: removeDir(fx.scratch)
      isolateNf2Config(fx)
      defer: releaseNf2Config()
      publishAll(fx)
      let betaSeed = fx.seedSha[1]
      let deltaSeed = fx.seedSha[3]
      let pinLine = lineNumberOf(readFile(fx.app / "flake.nix"),
        "beta-src.url")
      let epsilonSeed = fx.seedSha[4]
      proc appLock(hooksLibRev: string; epsilonRev = ""): string =
        var deps = @[lockDepEntry(fx, "hooks-lib", "../beta", "beta", hooksLibRev),
           # Same NAME as the flake input, a DIFFERENT repository: never
           # compared with `beta-src`, although its revision differs.
           lockDepEntry(fx, "beta-src", "../delta", "delta", deltaSeed)]
        # `epsilon` is placed by its own name (`../epsilon`), is no flake
        # input and is not pinned by revision, so the commit-time re-pin
        # observes it. Pinned behind its checkout, it gives the re-pin a real
        # change to make — the change a refused commit must NOT apply.
        if epsilonRev.len > 0:
          deps.add(lockDepEntry(fx, "epsilon", "../epsilon", "epsilon",
            epsilonRev))
        reproLockText(fx, "app", headOf(fx, fx.app), deps)

      # ---- positive control: both locks name the pinned revision. ---------
      writeFile(fx.app / "repro.lock", appLock(betaSeed))
      let ok = tryCommitInApp(fx, "both locks agree")
      checkpoint(ok.output)
      checkpoint("pre-commit log:\n" & preCommitLog(fx))
      check ok.code == 0
      check betaSeed != deltaSeed
      check "lock-consistency refused" notin preCommitLog(fx)
      # The commit-time re-pin ran and ADDED nothing: it re-observes the
      # entries a lock carries and no longer adds siblings a manifest declared
      # (`alpha`, `epsilon` used to be added here; §13.3 amended 2026-11-05).
      # Which entries a lock carries is `repro lock refresh`'s to change.
      let committedReproLock = run(q(fx.gitBin) & " -C " & q(fx.app) &
        " show HEAD:repro.lock").output
      check originUrl(fx, "alpha") notin committedReproLock
      check originUrl(fx, "epsilon") notin committedReproLock
      check originUrl(fx, "beta") in committedReproLock
      publishRepo(fx, fx.app)
      checkNoConsistencyFailureForAliasedLock(gatePrePush(fx))

      # ---- `repro.lock` moves to another revision of the same repository.
      let betaNext = moveAndPublishSibling(fx, "beta", "revision 2")
      check betaNext != betaSeed
      # `epsilon` moves too, and the lock still pins its old revision: the
      # re-pin the hook plans for this commit would advance it, so the file
      # and the index below prove the refusal applied none of that plan
      # (the control after the refusal shows the same plan IS applied once
      # the locks agree).
      let epsilonNext = moveAndPublishSibling(fx, "epsilon", "revision 2")
      check epsilonNext != epsilonSeed
      writeFile(fx.app / "repro.lock", appLock(betaNext, epsilonSeed))
      let reproLockWritten = readFile(fx.app / "repro.lock")
      let headBefore = headOf(fx, fx.app)
      let reproLockBefore = run(q(fx.gitBin) & " -C " & q(fx.app) &
        " show HEAD:repro.lock").output
      let c = tryCommitInApp(fx, "the two locks disagree")
      checkpoint(c.output)
      checkpoint("pre-commit log:\n" & preCommitLog(fx))
      check c.code != 0
      check c.head == headBefore
      check run(q(fx.gitBin) & " -C " & q(fx.app) &
        " show HEAD:repro.lock").output == reproLockBefore
      # The refused commit wrote and staged nothing: the re-pin it planned
      # (advancing `epsilon` to its new HEAD) was not applied, so the file and
      # the index hold exactly what the case wrote.
      check ("revision = \"" & epsilonSeed & "\"") in reproLockWritten
      check readFile(fx.app / "repro.lock") == reproLockWritten
      check stagedText(fx, "repro.lock") == reproLockWritten
      check epsilonNext notin readFile(fx.app / "repro.lock")
      check ("H2 (the two locks agree): repository ") in c.output
      check (" is resolved by " & fx.app / "repro.lock" & " as 'hooks-lib' " &
        "at " & betaNext & " and by " & fx.app / "flake.lock" &
        " as input 'beta-src' at " & betaSeed & " (pinned by " &
        fx.app / "flake.nix" & ":" & $pinLine & " at " & betaSeed & ")") in
        c.output
      # Both directions of the repair, and the upgrade command, named.
      check ("change the 'hooks-lib' entry's revision and its git-sha1 " &
        "integrity from " & betaNext & " to " & betaSeed) in c.output
      check ("To make both locks name " & betaSeed & " (the flake's " &
        "revision), run `repro lock update hooks-lib --to " & betaSeed &
        " --repo-root=" & fx.app & "`") in c.output
      check ("To make both locks name " & betaNext & " (the repro.lock " &
        "revision), run `repro lock update beta-src --to " & betaNext &
        " --repo-root=" & fx.app & "`: it changes rev=" & betaSeed &
        " to rev=" & betaNext) in c.output
      check ("`nix flake lock " & fx.app & "`") in c.output
      check "not available yet" notin c.output
      # Exactly ONE H2 violation: the same-named entry of another repository
      # was not compared.
      check c.output.count("H2 (the two locks agree)") == 1
      check ("as 'beta-src'") notin c.output
      check deltaSeed notin c.output
      check "stale" notin c.output.toLowerAscii()
      discard gitIn(fx, fx.app, "reset -q")

      # ---- control: with the locks agreeing, the same re-pin IS applied. --
      # This is what makes the "staged nothing" assertions above meaningful:
      # the hook really had an `epsilon` advance to write for that lock.
      writeFile(fx.app / "repro.lock", appLock(betaSeed, epsilonSeed))
      let agreed = tryCommitInApp(fx, "the locks agree again")
      checkpoint(agreed.output)
      checkpoint("pre-commit log:\n" & preCommitLog(fx))
      check agreed.code == 0
      check agreed.head != headBefore
      let repinned = run(q(fx.gitBin) & " -C " & q(fx.app) &
        " show HEAD:repro.lock").output
      check ("revision = \"" & epsilonNext & "\"") in repinned
      check ("revision = \"" & epsilonSeed & "\"") notin repinned
      check readFile(fx.app / "repro.lock") == repinned

      # The disagreeing state again, for the bypass case below.
      writeFile(fx.app / "repro.lock", appLock(betaNext))

      # ---- the same state, pushed past the hook, is refused as H2. --------
      commitWithoutHook(fx, "bypass the hook")
      let gate = gatePrePush(fx)
      checkpoint("gate output:\n" & gate.output)
      check gate.code == 2
      check hasGateFailure(gate.report, H2)
      check not hasGateFailure(gate.report, H1)
      check not hasGateFailure(gate.report, "flake_lock_stale")
      let text = failureText(gate.report, H2)
      checkpoint(text)
      check ("repro.lock=hooks-lib@" & betaNext & " flake.lock=beta-src@" &
        betaSeed) in text
      check deltaSeed notin text
