## A declared-heavy chained hook is admitted like a build.
##
## THE GAP. A commit's chained hook (`pre-commit.repro-local`, the
## repository's own pre-commit or prek hooks) can be the heaviest thing a
## session runs, and admission did not see it. Wrapping the commit in an
## outer lease deadlocks against the leases the hook takes itself.
##
## THE CONTRACT. A recipe declares a heavy stage
## (`vcsHookAdmission "pre-commit", width = 1..2, expectMem = "64MiB"`);
## `repro hooks ensure --vcs` reads it from the repository's interface
## projection when that projection is fresh, and bakes the figures into the
## stage's dispatcher; the dispatcher runs the chained hook under ONE
## `runquota run` lease keyed `hook/<repository>/<stage>`, whose nested
## RunQuota clients take sub-leases of it. With no daemon the hook still
## runs; with RUNQUOTA_STRICT and no lease it does not start. A repository
## that declares nothing gets the dispatcher it had before, byte for byte.
##
## WHAT IS NOT REAL HERE, AND WHY. The interface projection is written with
## the library calls a build uses (`writeInterfaceArtifact`,
## `writeInterfaceArtifactProvenance`) instead of by compiling a recipe: the
## projection's producer and its provenance stamp are covered by their own
## tests, and the contract under test starts at a projection that exists.
## The `repro.nim` beside it is therefore never compiled; it is the file the
## stamp is taken over, so editing it makes the projection stale. Everything
## else is real: `repro`, `git`, the generated dispatcher, `runquota` and a
## private `runquotad`.

import std/[json, os, osproc, strutils, tempfiles, unittest]

import repro_test_support
import repro_project_dsl
import repro_interface_artifacts
import repro_workspace_manifests
import rqe_m15_width_fixture

proc q(value: string): string = quoteShell(value)

proc repoRootDir(): string =
  currentSourcePath().parentDir.parentDir.parentDir

proc must(command: string; cwd = "") =
  let res = execCmdEx(command, workingDir = cwd)
  if res.exitCode != 0:
    checkpoint("command failed: " & command & "\n" & res.output)
    raise newException(OSError, "command failed: " & command)

type Fixture = object
  scratch, workspace, repo, hooks: string

proc makeFixture(prefix: string): Fixture =
  ## A one-repository workspace `hookrepo` with one commit and a recipe file.
  result.scratch = createTempDir(prefix, "")
  result.workspace = result.scratch / "workspace"
  result.repo = result.workspace / "hookrepo"
  result.hooks = result.repo / ".git" / "hooks"
  let origin = result.scratch / "origin.git"
  must("git init -q --bare -b main " & q(origin))
  must("git init -q -b main " & q(result.repo))
  must("git -C " & q(result.repo) & " config user.email t@example.invalid")
  must("git -C " & q(result.repo) & " config user.name M29")
  must("git -C " & q(result.repo) & " remote add origin " & q(origin))
  writeFile(result.repo / "repro.nim",
    "import repro_project_dsl\n\npackage hookrepo:\n" &
    "  vcsHookAdmission \"pre-commit\", width = 1..2, expectMem = \"64MiB\"\n")
  writeFile(result.repo / "README.md", "m29\n")
  must("git -C " & q(result.repo) & " add -A")
  must("git -C " & q(result.repo) & " commit -q -m fixture")
  must("git -C " & q(result.repo) & " push -q -u origin main")
  createDir(result.workspace / "projects")
  createDir(result.workspace / "repos")
  writeFile(result.workspace / "projects" / "hookrepo.toml",
    "schema = \"reprobuild.workspace.project.v1\"\n\n" &
    "[project]\nname = \"hookrepo\"\n\n" &
    "[[remote]]\nname = \"hookrepo-origin\"\nfetch = \"file://" & origin &
    "\"\n\nincludes = [\n  \"repos/hookrepo.toml\",\n]\n")
  writeFile(result.workspace / "repos" / "hookrepo.toml",
    "schema = \"reprobuild.workspace.repo.v2\"\n\n" &
    "[repo]\nname = \"hookrepo\"\npath = \"hookrepo\"\n" &
    "remote = \"hookrepo-origin\"\nmainline = \"main\"\n")
  writeWorkspaceBranch(result.workspace, project = "hookrepo", branch = "main")

proc makeSingleRepo(prefix, folder: string): Fixture =
  ## A repository in a folder of the given name, outside every workspace:
  ## the target `repro hooks ensure --vcs <path>` takes. `workspace` is empty.
  result.scratch = createTempDir(prefix, "")
  result.repo = result.scratch / folder
  result.hooks = result.repo / ".git" / "hooks"
  must("git init -q -b main " & q(result.repo))
  must("git -C " & q(result.repo) & " config user.email t@example.invalid")
  must("git -C " & q(result.repo) & " config user.name M29")
  writeFile(result.repo / "repro.nim",
    "import repro_project_dsl\n\npackage hookrepo:\n" &
    "  vcsHookAdmission \"pre-commit\", width = 1..2, expectMem = \"64MiB\"\n")
  writeFile(result.repo / "README.md", "m29\n")
  must("git -C " & q(result.repo) & " add -A")
  must("git -C " & q(result.repo) & " commit -q -m fixture")

proc projectionPath(fx: Fixture): string =
  fx.repo / ".repro" / "build" / "repro" / "project-interface.rbsz"

proc writeProjection(fx: Fixture; declare: bool; lane = "") =
  ## The projection a build writes, stamped against the checked-out recipe.
  let path = fx.projectionPath
  createDir(path.parentDir)
  var iface = ProjectInterface()
  if declare:
    iface.vcsHookAdmissions = @[VcsHookAdmissionDef(stage: "pre-commit",
      minSlots: 1, preferredSlots: 2, expectMemMiB: 64, lane: lane)]
  writeInterfaceArtifact(path, artifactFor(iface))
  writeInterfaceArtifactProvenance(path, fx.repo / "repro.nim")

proc writeLocalHook(fx: Fixture; body: string) =
  ## The chained hook ensure preserves as `pre-commit.repro-local`.
  createDir(fx.hooks)
  let path = fx.hooks / "pre-commit"
  writeFile(path, "#!/bin/sh\n" & body)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

proc runEnsure(fx: Fixture): tuple[code: int; output: string] =
  var args = @[reproBinaryPath(repoRootDir()), "hooks", "ensure", "--vcs"]
  if fx.workspace.len > 0:
    args.add(@["--workspace-root", fx.workspace, fx.workspace])
  else:
    args.add(fx.repo)
  let res = runShell(shellCommand(args))
  checkpoint("ensure: " & res.output)
  (res.code, res.output)

proc ensureHooks(fx: Fixture) =
  check fx.runEnsure().code == 0

proc commit(fx: Fixture; env = ""): tuple[code: int; output: string] =
  writeFile(fx.repo / "README.md", readFile(fx.repo / "README.md") & "x\n")
  discard execCmdEx("git -C " & q(fx.repo) & " add README.md")
  let res = execCmdEx(env & " git -C " & q(fx.repo) & " commit -m change 2>&1")
  (res.exitCode, res.output)

proc leaseSnapshotHook(fx: Fixture): string =
  ## A chained hook that records its parent lease and, through a nested
  ## `runquota acquire`, the daemon's leases while both are held.
  let outPath = fx.scratch / "leases.json"
  writeLocalHook(fx,
    "printf '%s' \"${RUNQUOTA_PARENT_LEASE:-}\" > " & q(fx.scratch / "parent") & "\n" &
    "runquota acquire --cpu 100 --mem 16MiB -- sh -c 'runquota leases --json' > " &
    q(outPath) & "\n" &
    "touch " & q(fx.scratch / "ran") & "\n")
  outPath

proc hookLeases(snapshotPath: string; key = "hook/hookrepo/pre-commit"):
    tuple[hook, nested: JsonNode] =
  let text = readFile(snapshotPath)
  let start = text.find('{')
  doAssert start >= 0, "no leases JSON in: " & text
  let snapshot = parseJson(text[start .. ^1])
  for lease in snapshot["leases"]:
    if lease{"command_stats_id"}.getStr() == key:
      result.hook = lease
  for lease in snapshot["leases"]:
    if result.hook != nil and lease{"parent_lease_id"}.kind == JInt and
        lease["parent_lease_id"].getInt() == result.hook["id"].getInt():
      result.nested = lease

proc pathWithout(tool: string; scratch: string): string =
  ## PATH with `tool` hidden: each directory that holds it is replaced by a
  ## shadow directory of symlinks to everything else in it, so the hook
  ## still finds sh, git and coreutils.
  var dirs: seq[string] = @[]
  let parts = getEnv("PATH").split(':')
  for i, dir in parts:
    if dir.len == 0: continue
    if fileExists(dir / tool):
      let shadow = scratch / ("path-" & $i)
      createDir(shadow)
      for kind, entry in walkDir(dir):
        if entry.extractFilename != tool and
            not fileExists(shadow / entry.extractFilename):
          createSymlink(entry, shadow / entry.extractFilename)
      dirs.add(shadow)
    else:
      dirs.add(dir)
  dirs.join(":")

proc markerFiles(fx: Fixture): seq[string] =
  ## Every file named `marker` in the fixture. A name that became a command
  ## writes it relative to the directory the hook runs in.
  for path in walkDirRec(fx.scratch, relative = true):
    if path.extractFilename == "marker":
      result.add(path)

proc commitBothWays(fx: Fixture) =
  ## Commit with `runquota` on PATH and without it (the dispatcher's two
  ## branches). Each time the chained hook runs and no `marker` appears.
  let absent = "RUNQUOTA_ENDPOINT_SCOPE=private RUNQUOTA_SOCKET=" &
    q(fx.scratch / "no-daemon.sock")
  for env in [absent, "PATH=" & q(pathWithout("runquota", fx.scratch))]:
    removeFile(fx.scratch / "ran")
    let res = fx.commit(env)
    checkpoint(res.output)
    check res.code == 0
    check fileExists(fx.scratch / "ran")
    check fx.markerFiles() == newSeq[string]()

const AdmissionMark = "# reprobuild hook admission: "

suite "a declared-heavy chained hook is admitted like a build":

  test "test_rqe_m29_declared_hook_step_takes_one_lease":
    require findExe("runquota").len > 0
    let fx = makeFixture("rqe-m29-lease-")
    defer: removeDir(fx.scratch)
    let snapshot = leaseSnapshotHook(fx)
    fx.writeProjection(declare = true)
    fx.ensureHooks()
    check "# reprobuild hook admission: " in readFile(fx.hooks / "pre-commit")
    var daemon = startPrivateDaemon(repoRootDir(), 4000)
    defer: daemon.stop()
    let res = fx.commit()
    checkpoint(res.output)
    check res.code == 0
    let leases = hookLeases(snapshot)
    # One lease for the chained hook, under the stage's stats key.
    check not leases.hook.isNil
    check leases.hook{"label"}.getStr() == "run pre-commit.repro-local"

  test "test_rqe_m29_nested_acquire_is_a_sub_lease":
    require findExe("runquota").len > 0
    let fx = makeFixture("rqe-m29-nested-")
    defer: removeDir(fx.scratch)
    let snapshot = leaseSnapshotHook(fx)
    fx.writeProjection(declare = true)
    fx.ensureHooks()
    var daemon = startPrivateDaemon(repoRootDir(), 4000)
    defer: daemon.stop()
    let res = fx.commit()
    checkpoint(res.output)
    check res.code == 0
    # The hook saw a parent lease, and the acquire it started was a
    # sub-lease of the hook's lease, not a second host lease.
    check readFile(fx.scratch / "parent").len > 0
    let leases = hookLeases(snapshot)
    check not leases.hook.isNil
    check not leases.nested.isNil

  test "test_rqe_m29_no_daemon_runs_the_step_and_strict_does_not":
    require findExe("runquota").len > 0
    let fx = makeFixture("rqe-m29-nodaemon-")
    defer: removeDir(fx.scratch)
    writeLocalHook(fx, "touch " & q(fx.scratch / "ran") & "\n")
    fx.writeProjection(declare = true)
    fx.ensureHooks()
    # No daemon: an endpoint that does not exist is the "absent" case.
    let absent = "RUNQUOTA_ENDPOINT_SCOPE=private RUNQUOTA_SOCKET=" &
      q(fx.scratch / "no-daemon.sock")
    let unleased = fx.commit(absent)
    checkpoint(unleased.output)
    check unleased.code == 0
    check fileExists(fx.scratch / "ran")
    removeFile(fx.scratch / "ran")
    # RUNQUOTA_STRICT and no lease: the chained hook is not started.
    let strict = fx.commit(absent & " RUNQUOTA_STRICT=1")
    checkpoint(strict.output)
    check strict.code != 0
    check not fileExists(fx.scratch / "ran")
    # No runquota on PATH: the step runs and the hook says so.
    let noRq = fx.commit("PATH=" & q(pathWithout("runquota", fx.scratch)))
    checkpoint(noRq.output)
    check noRq.code == 0
    check fileExists(fx.scratch / "ran")
    check "declared admission (hook/hookrepo/pre-commit) was not applied" in
      noRq.output

  test "test_rqe_m29_undeclared_repository_gets_an_identical_dispatcher":
    let declaring = makeFixture("rqe-m29-decl-")
    defer: removeDir(declaring.scratch)
    let plain = makeFixture("rqe-m29-plain-")
    defer: removeDir(plain.scratch)
    writeLocalHook(plain, "exit 0\n")
    plain.writeProjection(declare = false)
    plain.ensureHooks()
    writeLocalHook(declaring, "exit 0\n")
    declaring.ensureHooks()   # no projection at all: nothing to bake
    let a = readFile(plain.hooks / "pre-commit")
    let b = readFile(declaring.hooks / "pre-commit")
    check "# reprobuild hook admission: " notin a
    check a == b
    # A stale projection (the recipe edited after the lift) is never used.
    declaring.writeProjection(declare = true)
    writeFile(declaring.repo / "repro.nim", readFile(declaring.repo / "repro.nim") &
      "# edited after the lift\n")
    declaring.ensureHooks()
    check readFile(declaring.hooks / "pre-commit") == a

  test "test_rqe_m29_names_outside_the_set_give_no_admission":
    # The folder names the stats key. One with a character other than a
    # letter, a digit, '.', '_', '-' or a space gives the stage no
    # admission: ensure says so in one line and exits 0, and the chained
    # hook runs without a lease.
    require findExe("runquota").len > 0
    for folder in ["a\ntouch marker #", "a$(touch marker)b",
        "a\"$(touch marker)\"b", "a`touch marker`b", "a\"; touch marker; \"b",
        "a'b", "a;b", "a=b"]:
      checkpoint("folder " & folder.escape)
      let fx = makeSingleRepo("rqe-m29-folder-", folder)
      defer: removeDir(fx.scratch)
      writeLocalHook(fx, "touch " & q(fx.scratch / "ran") & "\n")
      fx.writeProjection(declare = true)
      let ensured = fx.runEnsure()
      check ensured.code == 0
      var warnings: seq[string]
      for line in ensured.output.splitLines():
        if "gets no RunQuota admission" in line: warnings.add(line)
      check warnings.len == 1
      if warnings.len == 1:
        check folder.escape in warnings[0]
      check AdmissionMark notin readFile(fx.hooks / "pre-commit")
      fx.commitBothWays()

  test "test_rqe_m29_a_folder_with_spaces_keeps_its_admission":
    require findExe("runquota").len > 0
    for folder in ["hook repo", " two  spaces ", "Repo-2_a.b"]:
      checkpoint("folder " & folder.escape)
      let fx = makeSingleRepo("rqe-m29-space-", folder)
      defer: removeDir(fx.scratch)
      let snapshot = leaseSnapshotHook(fx)
      fx.writeProjection(declare = true, lane = "gates")
      let ensured = fx.runEnsure()
      check ensured.code == 0
      check "gets no RunQuota admission" notin ensured.output
      let text = readFile(fx.hooks / "pre-commit")
      let key = "hook/" & folder & "/pre-commit"
      check (AdmissionMark & "width=1:2 expect-mem=64MiB stats-key=" & key &
        " lane=gates\n") in text
      # Without a projection the figures come from the line itself, and
      # give the same text.
      removeFile(fx.projectionPath)
      fx.ensureHooks()
      check readFile(fx.hooks / "pre-commit") == text
      # The daemon takes the key as it is.
      block:
        var daemon = startPrivateDaemon(repoRootDir(), 4000)
        defer: daemon.stop()
        let res = fx.commit()
        checkpoint(res.output)
        check res.code == 0
        check not hookLeases(snapshot, key).hook.isNil

  test "test_rqe_m29_a_lane_outside_the_set_fails_ensure":
    # In a workspace and in a single repository: ensure names the interface
    # file and exits non-zero. The hooks it leaves carry no admission.
    require findExe("runquota").len > 0
    for lane in ["a\ntouch marker #", "$(touch marker)", "a b"]:
      for inWorkspace in [true, false]:
        checkpoint("lane " & lane.escape & ", workspace " & $inWorkspace)
        let fx =
          if inWorkspace: makeFixture("rqe-m29-lane-")
          else: makeSingleRepo("rqe-m29-lane-", "hookrepo")
        defer: removeDir(fx.scratch)
        writeLocalHook(fx, "touch " & q(fx.scratch / "ran") & "\n")
        fx.writeProjection(declare = true, lane = lane)
        let ensured = fx.runEnsure()
        check ensured.code != 0
        check fx.projectionPath in ensured.output
        check AdmissionMark notin readFile(fx.hooks / "pre-commit")
        fx.commitBothWays()
    # The file's path is escaped too: a line break in it stays in the line.
    block:
      let fx = makeSingleRepo("rqe-m29-lane-path-", "a\nb")
      defer: removeDir(fx.scratch)
      fx.writeProjection(declare = true, lane = "a b")
      let ensured = fx.runEnsure()
      check ensured.code != 0
      check (fx.projectionPath.escape & ": the hook admission lane ") in
        ensured.output

  test "test_rqe_m29_an_unreadable_projection_is_not_a_failure":
    let fx = makeFixture("rqe-m29-unreadable-")
    defer: removeDir(fx.scratch)
    writeLocalHook(fx, "exit 0\n")
    fx.writeProjection(declare = true, lane = "gates")
    fx.ensureHooks()
    let text = readFile(fx.hooks / "pre-commit")
    writeFile(fx.projectionPath, "not an interface artifact")
    fx.ensureHooks()
    check readFile(fx.hooks / "pre-commit") == text
    # Nor is one lifted from another recipe text, whatever lane it declares.
    fx.writeProjection(declare = true, lane = "a b")
    writeFile(fx.repo / "repro.nim", readFile(fx.repo / "repro.nim") &
      "# edited after the lift\n")
    fx.ensureHooks()
    check readFile(fx.hooks / "pre-commit") == text

  test "test_rqe_m29_ensure_drops_a_carried_line_outside_the_set":
    require findExe("runquota").len > 0
    for (good, bad) in [
        (" lane=gates\n", " lane=gates\ntouch marker #\n"),
        (" lane=gates\n", " lane=$(touch${IFS}marker)\n"),
        ("hook/hookrepo/pre-commit", "hook/$(touch${IFS}marker)/pre-commit"),
        ("hook/hookrepo/pre-commit", "hook/a\"$(touch${IFS}marker)\"/pre-commit")]:
      checkpoint("carried " & bad.escape)
      let fx = makeSingleRepo("rqe-m29-carried-", "hookrepo")
      defer: removeDir(fx.scratch)
      writeLocalHook(fx, "touch " & q(fx.scratch / "ran") & "\n")
      fx.writeProjection(declare = true, lane = "gates")
      fx.ensureHooks()
      let dispatcher = fx.hooks / "pre-commit"
      let text = readFile(dispatcher)
      check good in text
      writeFile(dispatcher, text.replace(good, bad))
      removeFile(fx.projectionPath)
      fx.ensureHooks()
      check "marker" notin readFile(dispatcher)
      fx.commitBothWays()

  test "test_rqe_m29_ordinary_names_give_the_dispatcher_they_gave":
    let fx = makeFixture("rqe-m29-ordinary-")
    defer: removeDir(fx.scratch)
    writeLocalHook(fx, "exit 0\n")
    fx.writeProjection(declare = true, lane = "gates")
    fx.ensureHooks()
    let text = readFile(fx.hooks / "pre-commit")
    check ("\n" & AdmissionMark & "width=1:2 expect-mem=64MiB " &
      "stats-key=hook/hookrepo/pre-commit lane=gates\n" &
      "REPRO_HOOK_RQ=$(command -v runquota 2>/dev/null || true)\n") in text
    check ("exec \"$REPRO_HOOK_RQ\" run --width 1:2 --expect-mem 64MiB " &
      "--stats-key hook/hookrepo/pre-commit --lane gates -- " &
      "\"$LOCAL_HOOK\" \"$@\") || LOCAL_HOOK_RC=$?\n") in text
    check ("the declared admission (hook/hookrepo/pre-commit) was not " &
      "applied: no runquota on PATH; running the chained hook without a " &
      "lease\" >&2\n") in text
