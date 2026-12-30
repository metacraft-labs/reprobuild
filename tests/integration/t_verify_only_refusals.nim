## Verify-only pre-push refusals (Unified-Locking-And-Hooks.md §18.2, §18.6).
##
## * ``t_verify_only_is_an_option_before_the_separator``: after ``--``, given
##   twice, or empty, it refuses and publishes nothing; a
##   ``repro.prePush.verifyOnly`` git config value selects nothing.
## * ``t_verify_only_checks_its_path``: a relative path, an existing file, a
##   path through a symbolic link and a non-normal path are refused before
##   any stage runs, and nothing is written there.
## * ``t_verify_only_skips_no_check``: a push the ordinary check refuses is
##   refused by verify-only too, and no handoff is left.
## * ``t_verify_only_is_never_selected_by_a_skip_variable``: ``REPRO_SKIP_*``
##   variables neither select verify-only nor change its result.
## * ``t_verify_only_runs_only_its_own_build``: ``REPRO_FULL_CLI`` and
##   ``REPRO_PUBLIC_CLI_PATH`` naming another build, and a workspace pin of
##   another reprobuild version, are never executed by a verify-only run. For
##   each, the ordinary pre-push with the same setting runs the other build
##   (positive control). ``REPROBUILD_REPRO`` is not part of this claim: only
##   the managed hook bodies (shell) run the build it names; no Nim stage of
##   a dispatch does, so no ordinary run here could show it honoured.
## * ``t_verify_only_refuses_an_old_contract`` (the probe half): this build
##   answers ``hooks protocol --require=2 --hook-contract=<pre-push token>
##   --require-verify-only`` with 0, and a wrong token with non-zero.
##
## Mutants: the exact-word check in verifyOnlyPreflight dropped, and the
## client's reader stopping at the first ``--`` again: the
## separator-taken-as-a-value case then hands off, or runs the other build.
##
## Mutants: accept ``--verify-only`` after ``--`` (the hook's words after
## ``--`` are then ``--verify-only=<path> <url>``, the shape git gives a
## hook, and the run goes on as an ordinary pre-push); drop each path check;
## skip the cleanliness stage or the publication stage in verify-only; let a
## ``REPRO_SKIP_*`` variable select verify-only; verify-only keeps
## ``REPRO_FULL_CLI``; verify-only keeps ``REPRO_PUBLIC_CLI_PATH``;
## verify-only honours the project-pinned version; answer
## ``--require-verify-only`` from an old build.

import std/[os, posix, strutils, tables, unittest]
import repro_test_support/recipe_dependencies
import verify_only_harness
from repro_core/cli_images import reprobuildEngineExeName,
  reprobuildHelperExeName
from repro_lock import UnifiedSolution, solutionToLock, lockedDepsFromSolved,
  lockedDepsFromPackages, serializeLockedDependencies, currentPlatformId
from repro_selfhost import selfExecutableName
from repro_selfhost/install import installSelfImage

const CleanBuildEnv = "env -u REPRO_FULL_CLI -u REPRO_PUBLIC_CLI_PATH " &
  "-u REPROBUILD_REPRO -u REPRO_SELFHOST_RESOLVED"
  ## No build selector the caller happens to have: each case sets only the
  ## one it is about.

proc stubBuild(path, marker: string) =
  ## Another build: it appends to ``marker`` and answers as a verify-only run
  ## that passed would, so only the marker tells that it ran.
  createDir(path.parentDir)
  writeFile(path, "#!/bin/sh\necho ran >> " & q(marker) &
    "\necho 'repro check: OK (verify-only: records handed off to x)'\n" &
    "exit 0\n")
  discard posix.chmod(path.cstring, 0o755.Mode)

type PrivateInstall = object
  repro: string   ## a copy of this build's thin client
  other: string   ## another build, in the same ``bin``

proc privateInstall(fx: VerifyFixture; slug, marker: string): PrivateInstall =
  ## This build's thin client copied into a private ``bin``, its engine
  ## beside it (a link to this build's), and another build (``stubBuild``)
  ## in the same ``bin``. ``resolveFullCli`` keeps a ``REPRO_PUBLIC_CLI_PATH``
  ## only when it names an image of the client's own install
  ## (``namesImageOfSameInstall``), so the other build must sit there for the
  ## ordinary run to honour that variable at all.
  let bin = fx.scratch / ("install-" & slug) / "bin"
  createDir(bin)
  result.repro = bin / extractFilename(fx.repro)
  copyFileWithPermissions(fx.repro, result.repro)
  createSymlink(fx.repro.parentDir / reprobuildEngineExeName(),
    bin / reprobuildEngineExeName())
  result.other = bin / "other-reprobuild"
  stubBuild(result.other, marker)

proc pinLock(version, platform: string): string =
  ## A committed lock pinning reprobuild ``version`` from the store, as
  ## ``repro lock refresh`` writes it: the real writer and its MO-11 lift.
  var sol = UnifiedSolution(variants: initTable[string, string](),
    packages: initTable[string, string](), optimal: true)
  sol.packages["reprobuild"] = version
  var ld = lockedDepsFromSolved(solutionToLock(sol, platform, ""))
  for i in 0 ..< ld.packages.len:
    if ld.packages[i].name == "reprobuild":
      ld.packages[i].source = "store"
  ld.deps = lockedDepsFromPackages(ld.packages, platform)
  serializeLockedDependencies(ld)

const PinnedLabel = "0.0.7-verify-only-pin"
  ## A version this build is not.

template refusedCleanly(fx: VerifyFixture;
                        res: tuple[code: int; output: string];
                        path: string; storeBefore: int) =
  ## A template, not a proc: a ``check`` that fails inside a proc prints
  ## "Check failed" but leaves the case [OK].
  block:
    let before = storeBefore   # first: an argument that counts must count
    let r = res                # before the run, not after it
    let p = path
    checkpoint(r.output)
    check r.code != 0
    check not exists(p)
    check fx.storeCommitCount() == before
    check "repro check: OK" notin r.output

suite "verify-only refusals":
  test "t_verify_only_is_an_option_before_the_separator":
    let fx = setupVerifyFixture("separator")
    let tip = fx.commitIn(fx.app, "a.txt", "a\n")
    let refs = fx.writeRefs(refsLine(tip, fx.base))
    let store = fx.storeCommitCount()
    block afterSeparator:
      # The hook's words after `--` are exactly two, as git gives a pre-push
      # hook: `--verify-only=<path>` where the remote name goes, then the
      # URL. With a third word the run would refuse on the count alone.
      let path = fx.handoffPath("after.json")
      let res = run(q(fx.repro) & " hooks dispatch pre-push --protocol=2 " &
        "--repo-root " & q(fx.app) & " --refs-file " & q(refs) & " -- " &
        q("--verify-only=" & path) & " " & q(fileUrl(fx.appOrigin)), fx.app)
      checkpoint(res.output)
      check "--verify-only after `--` is refused" in res.output
      check res.code == 1
      fx.refusedCleanly(res, path, store)
      # Control: the same two-word call with an ordinary remote name in that
      # place runs the ordinary pre-push, without that refusal. (Its own
      # fixture: it publishes, and the cases below count this store.)
      let fc = setupVerifyFixture("separator-control")
      let tc = fc.commitIn(fc.app, "a.txt", "a\n")
      let rc = fc.writeRefs(refsLine(tc, fc.base))
      let ctl = run(q(fc.repro) & " hooks dispatch pre-push --protocol=2 " &
        "--repo-root " & q(fc.app) & " --refs-file " & q(rc) & " -- " &
        q("origin") & " " & q(fileUrl(fc.appOrigin)), fc.app)
      checkpoint("control: " & ctl.output)
      check "--verify-only after `--` is refused" notin ctl.output
      check ctl.code == 0
    block otherSpellings:
      # Only the word `--verify-only=<path>` selects verify-only: the
      # build-override readers look for that exact prefix. Today the parser
      # (exact flag matching, no `--name:value`) refuses these itself; the
      # exact-word check in verifyOnlyPreflight keeps them refused if its
      # matching is ever widened. (The case below, the separator taken as
      # a value, is the one that reaches that check today.)
      for spelling in ["--verify-only:", "--verify_only=", "--VERIFY-ONLY="]:
        let path = fx.handoffPath("spelling.json")
        let res = run(q(fx.repro) & " hooks dispatch pre-push --protocol=2 " &
          spelling & q(path) & " --repo-root " & q(fx.app) &
          " --refs-file " & q(refs) & " -- origin " &
          q(fileUrl(fx.appOrigin)), fx.app)
        checkpoint(spelling & ": " & res.output)
        fx.refusedCleanly(res, path, store)
    block separatorTakenAsAValue:
      # The parser gives `--phase` the next word even when it is `--`, so
      # here `--verify-only=<path>` comes after the first `--` yet is read as
      # an option. Refused: the word that selects verify-only must come
      # before the first `--`. And whichever build another one names is
      # never run: the build-override readers read every word.
      # Not REPROBUILD_REPRO: only hook bodies run it, so no control can fail.
      let marker = fx.scratch / "other-build-ran-separator"
      let inst = fx.privateInstall("separator", marker)
      for name in ["", "REPRO_FULL_CLI", "REPRO_PUBLIC_CLI_PATH"]:
        let path = fx.handoffPath("separator-value.json")
        let env = CleanBuildEnv &
          (if name.len > 0: " " & name & "=" & q(inst.other) else: "")
        let res = run(env & " " & q(inst.repro) &
          " hooks dispatch pre-push --protocol=2 --phase -- --verify-only=" &
          q(path) & " --repo-root " & q(fx.app) & " --refs-file " & q(refs) &
          " -- origin " & q(fileUrl(fx.appOrigin)), fx.app)
        checkpoint(name & ": " & res.output)
        check not fileExists(marker)
        fx.refusedCleanly(res, path, store)
      # Positive control: the same variable on a command line without the
      # `--verify-only=` word runs the other build (which publishes nothing,
      # so the store count below still holds).
      for name in ["REPRO_FULL_CLI", "REPRO_PUBLIC_CLI_PATH"]:
        if fileExists(marker): removeFile(marker)
        let ctl = run(CleanBuildEnv & " " & name & "=" & q(inst.other) & " " &
          q(inst.repro) & " hooks dispatch pre-push --protocol=2 " &
          "--repo-root " & q(fx.app) & " --refs-file " & q(refs) &
          " -- origin " & q(fileUrl(fx.appOrigin)), fx.app)
        checkpoint("control " & name & ": " & ctl.output)
        check fileExists(marker)
        check ctl.code == 0
      if fileExists(marker): removeFile(marker)
      check fx.storeCommitCount() == store
    block twice:
      let path = fx.handoffPath("twice.json")
      fx.refusedCleanly(fx.dispatch(DispatchCall(refsFile: refs,
        verifyOnly: @[path, path])), path, store)
    block spaceForm:
      # Only ``--verify-only=<path>`` is accepted.
      let path = fx.handoffPath("space.json")
      let res = fx.dispatch(DispatchCall(refsFile: refs, verifyOnly: @[path],
        spaceForm: true))
      checkpoint(res.output)
      check "separate-word form is refused" in res.output
      fx.refusedCleanly(res, path, store)
    block empty:
      let res = fx.dispatch(DispatchCall(refsFile: refs, verifyOnly: @[""]))
      checkpoint(res.output)
      check res.code != 0
      check fx.storeCommitCount() == store
    block gitConfigSelectsNothing:
      # A local config value is candidate-controlled; it is never read. The
      # ordinary pre-push runs (and publishes) as if it were absent.
      let path = fx.handoffPath("config.json")
      discard fx.g(fx.app, "config repro.prePush.verifyOnly " & q(path))
      let res = fx.dispatch(DispatchCall(refsFile: refs))
      checkpoint(res.output)
      check res.code == 0
      check not exists(path)
      check fx.storeCommitCount() == store + 1
    block otherScopesSelectNothing:
      # Command-line config, an environment variable: neither selects it.
      let fx2 = setupVerifyFixture("separator-scopes")
      let tip2 = fx2.commitIn(fx2.app, "a.txt", "a\n")
      let path = fx2.handoffPath("scopes.json")
      let store2 = fx2.storeCommitCount()
      let env = "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=repro.prePush.verifyOnly " &
        "GIT_CONFIG_VALUE_0=" & q(path) & " REPRO_VERIFY_ONLY=" & q(path) &
        " REPRO_PRE_PUSH_VERIFY_ONLY=" & q(path)
      let res = fx2.dispatch(DispatchCall(
        refsFile: fx2.writeRefs(refsLine(tip2, fx2.base)), env: env))
      checkpoint(res.output)
      check res.code == 0
      check not exists(path)
      check fx2.storeCommitCount() == store2 + 1
    block unknownOption:
      let path = fx.handoffPath("unknown.json")
      let res = run(q(fx.repro) & " hooks dispatch pre-push --protocol=2 " &
        "--verify-only=" & q(path) & " --verify-only-mode=lax --repo-root " &
        q(fx.app) & " --refs-file " & q(refs) & " -- origin " &
        q(fileUrl(fx.appOrigin)), fx.app)
      checkpoint(res.output)
      check res.code != 0
      check not exists(path)

  test "t_verify_only_checks_its_path":
    let fx = setupVerifyFixture("path-checks")
    let tip = fx.commitIn(fx.app, "a.txt", "a\n")
    let refs = fx.writeRefs(refsLine(tip, fx.base))
    let store = fx.storeCommitCount()
    block relative:
      let res = fx.verifyOnly("handoff.json", refs)
      checkpoint(res.output)
      check res.code != 0
      # The preflight's own refusal, before any stage (the writer's later
      # refusal reads "handoff path is not absolute", without "the").
      check "the handoff path is not absolute" in res.output
      check not exists(fx.app / "handoff.json")
    block existing:
      let path = fx.handoffPath("existing.json")
      writeFile(path, "someone else's\n")
      let res = fx.verifyOnly(path, refs)
      checkpoint(res.output)
      check res.code != 0
      check "the handoff path already exists" in res.output
      check readFile(path) == "someone else's\n"
    block throughALink:
      let real = fx.scratch / "elsewhere"
      createDir(real)
      let link = fx.exchange / "linked-attempt"
      createSymlink(real, link)
      let res = fx.verifyOnly(link / "handoff.json", refs)
      checkpoint(res.output)
      check res.code != 0
      check "symbolic link" in res.output
      check not exists(real / "handoff.json")
    block notNormal:
      let attempt = fx.handoffPath("x.json").parentDir
      # Spelled out: `/` (joinPath) would resolve the `..` before the check.
      let res = fx.verifyOnly(attempt & "/../handoff.json", refs)
      checkpoint(res.output)
      check res.code != 0
      check "the handoff path is not normal" in res.output
      check not exists(fx.exchange / "handoff.json")
    check fx.storeCommitCount() == store
    block control:
      # Anti-vacuity: a good path in the same fixture passes, so each refusal
      # above is the path check's.
      let path = fx.handoffPath("good.json")
      let res = fx.verifyOnly(path, refs)
      checkpoint(res.output)
      check res.code == 0
      check exists(path)

  test "t_verify_only_skips_no_check":
    let fx = setupVerifyFixture("skips-no-check")
    let tip = fx.commitIn(fx.app, "a.txt", "a\n")
    # Uncommitted change to a tracked file: the ordinary gate refuses.
    writeFile(fx.app / "a.txt", "dirty\n")
    let refs = fx.writeRefs(refsLine(tip, fx.base))
    let store = fx.storeCommitCount()
    let ordinary = fx.dispatch(DispatchCall(refsFile: refs))
    checkpoint(ordinary.output)
    check ordinary.code != 0
    let path = fx.handoffPath()
    fx.refusedCleanly(fx.verifyOnly(path, refs), path, store)
    # More stages: for each, verify-only refuses exactly when the ordinary
    # pre-push does (the ordinary run goes second, since it may publish).
    for scenario in ["unpublished-sibling", "untracked-in-app"]:
      let s = setupVerifyFixture("skips-no-check-" & scenario)
      if scenario == "unpublished-sibling":
        # The gate judges the pushed repo's dependency closure only, so app's
        # recipe and committed lock name lib-b, at its published HEAD.
        writeDependencyRecipe(s.libB, @[], library = true)
        discard s.g(s.libB, "add -A")
        discard s.g(s.libB, "commit -q -m recipe")
        discard s.g(s.libB, "push -q --no-verify origin HEAD:main")
        writeDependencyRecipe(s.app, @["lib-b"], library = false)
        let refreshed = refreshCommittedLock(s.repro, s.app)
        checkpoint(refreshed.output)
        doAssert refreshed.code == 0, "the fixture's lock refresh failed"
        discard s.g(s.app, "add -A")
        discard s.g(s.app, "commit -q -m uses-lib-b")
      let t = s.commitIn(s.app, "a.txt", "a\n")
      case scenario
      of "unpublished-sibling":
        discard s.commitIn(s.libB, "b.txt", "local only\n")
      of "untracked-in-app":
        writeFile(s.app / "stray.txt", "untracked\n")
      else: discard
      let r = s.writeRefs(refsLine(t, s.base))
      let p = s.handoffPath()
      let v = s.verifyOnly(p, r)
      let o = s.dispatch(DispatchCall(refsFile: r))
      checkpoint(scenario & " verify-only: " & v.output)
      checkpoint(scenario & " ordinary: " & o.output)
      # Each run refuses, at this scenario's own stage: a refusal for any
      # other reason would not show that verify-only ran the stage.
      let stage =
        case scenario
        of "unpublished-sibling": "lib-b: unpublished"
        else: ": dirty"
      check v.code != 0
      check o.code != 0
      check stage in v.output
      check stage in o.output
      check not exists(p)

  test "t_verify_only_is_never_selected_by_a_skip_variable":
    let fx = setupVerifyFixture("skip-variable")
    let tip = fx.commitIn(fx.app, "a.txt", "a\n")
    let refs = fx.writeRefs(refsLine(tip, fx.base))
    let skips = "REPRO_SKIP_LOCK_REFRESH=1 REPRO_SKIP_VERIFY_ONLY=1 " &
      "REPRO_SKIP_PRE_PUSH=1 REPRO_SKIP_CHECKS=1"
    # Not selected: the ordinary pre-push still publishes.
    let store = fx.storeCommitCount()
    let ordinary = fx.dispatch(DispatchCall(refsFile: refs, env: skips))
    checkpoint(ordinary.output)
    check ordinary.code == 0
    check "verify-only" notin ordinary.output
    check fx.storeCommitCount() == store + 1
    # Not changed: verify-only on a dirty tree still refuses.
    let fx2 = setupVerifyFixture("skip-variable-dirty")
    let tip2 = fx2.commitIn(fx2.app, "a.txt", "a\n")
    writeFile(fx2.app / "a.txt", "dirty\n")
    let path = fx2.handoffPath()
    fx2.refusedCleanly(fx2.verifyOnly(path,
      fx2.writeRefs(refsLine(tip2, fx2.base)), env = skips), path,
      fx2.storeCommitCount())

  test "t_verify_only_runs_only_its_own_build":
    # Not REPROBUILD_REPRO: only hook bodies run it, so no control can fail.
    let fx = setupVerifyFixture("own-build")
    let tip = fx.commitIn(fx.app, "a.txt", "a\n")
    # Each variable on its own, so that honouring any single one fails.
    for name in ["REPRO_FULL_CLI", "REPRO_PUBLIC_CLI_PATH"]:
      checkpoint(name)
      let marker = fx.scratch / ("other-build-ran-" & name)
      let inst = fx.privateInstall("own-build-" & name, marker)
      var viaInstall = fx
      viaInstall.repro = inst.repro
      let env = CleanBuildEnv & " " & name & "=" & q(inst.other)
      let path = viaInstall.handoffPath()
      let res = viaInstall.verifyOnly(path,
        viaInstall.writeRefs(refsLine(tip, fx.base)), env = env)
      checkpoint(res.output)
      check not exists(marker)
      check res.code == 0
      check exists(path)
      if exists(path):
        check readHandoff(path).records.len == 1
      # Positive control: the ordinary pre-push, with the same variable and
      # the same client, runs the other build (and so publishes nothing).
      let store = fx.storeCommitCount()
      let ordinary = viaInstall.dispatch(DispatchCall(
        refsFile: viaInstall.writeRefs(refsLine(tip, fx.base)), env: env))
      checkpoint("ordinary: " & ordinary.output)
      check exists(marker)
      check ordinary.code == 0
      check fx.storeCommitCount() == store

    block projectPin:
      # A workspace pin of another reprobuild version, resident in a private
      # store, whose images are each another build. The workspace root holds
      # the lock, so the project enclosing the checkout pins it.
      let px = setupVerifyFixture("own-build-pin")
      let ptip = px.commitIn(px.app, "a.txt", "a\n")
      let marker = px.scratch / "pinned-build-ran"
      let image = px.scratch / "pinned-image"
      for name in [selfExecutableName(), reprobuildEngineExeName(),
                   reprobuildHelperExeName()]:
        stubBuild(image / "bin" / name, marker)
      let storeRoot = px.scratch / "store"
      createDir(storeRoot)
      let platform = currentPlatformId()
      discard installSelfImage(storeRoot, PinnedLabel, platform, image)
      writeFile(px.ws / "repro.lock", pinLock(PinnedLabel, platform))
      let env = CleanBuildEnv & " REPRO_STORE_ROOT=" & q(storeRoot)
      let path = px.handoffPath()
      let res = px.verifyOnly(path, px.writeRefs(refsLine(ptip, px.base)),
        env = env)
      checkpoint("pinned, verify-only: " & res.output)
      check not exists(marker)
      check res.code == 0
      check exists(path)
      if exists(path):
        check readHandoff(path).records.len == 1
      # Positive control: the ordinary pre-push in the same workspace hands
      # over to the pinned build.
      let ordinary = px.dispatch(DispatchCall(
        refsFile: px.writeRefs(refsLine(ptip, px.base)), env: env))
      checkpoint("pinned, ordinary: " & ordinary.output)
      check exists(marker)
      check ordinary.code == 0

  test "t_verify_only_refuses_an_old_contract":
    let fx = setupVerifyFixture("contract")
    let ensured = run(q(fx.repro) & " hooks ensure --vcs " & q(fx.app))
    checkpoint(ensured.output)
    check ensured.code == 0
    var token = ""
    for f in walkDir(fx.app / ".git" / "hooks"):
      if f.kind != pcFile: continue
      let body = readFile(f.path)
      let at = body.find("reprobuild.managed-hook.v1.pre-push.")
      if at >= 0:
        token = body[at ..< at + "reprobuild.managed-hook.v1.pre-push.".len + 16]
        break
    checkpoint("token=" & token)
    check token.len == "reprobuild.managed-hook.v1.pre-push.".len + 16
    let ok = run(q(fx.repro) & " hooks protocol --require=2 --hook-contract=" &
      token & " --require-verify-only")
    checkpoint(ok.output)
    check ok.code == 0
    let wrong = run(q(fx.repro) & " hooks protocol --require=2 " &
      "--hook-contract=reprobuild.managed-hook.v1.pre-push.0000000000000000 " &
      "--require-verify-only")
    checkpoint(wrong.output)
    check wrong.code != 0
