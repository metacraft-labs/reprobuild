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

proc writeProjection(fx: Fixture; declare: bool) =
  ## The projection a build writes, stamped against the checked-out recipe.
  let path = fx.repo / ".repro" / "build" / "repro" / "project-interface.rbsz"
  createDir(path.parentDir)
  var iface = ProjectInterface()
  if declare:
    iface.vcsHookAdmissions = @[VcsHookAdmissionDef(stage: "pre-commit",
      minSlots: 1, preferredSlots: 2, expectMemMiB: 64)]
  writeInterfaceArtifact(path, artifactFor(iface))
  writeInterfaceArtifactProvenance(path, fx.repo / "repro.nim")

proc writeLocalHook(fx: Fixture; body: string) =
  ## The chained hook ensure preserves as `pre-commit.repro-local`.
  createDir(fx.hooks)
  let path = fx.hooks / "pre-commit"
  writeFile(path, "#!/bin/sh\n" & body)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

proc ensureHooks(fx: Fixture) =
  let res = runShell(shellCommand(@[reproBinaryPath(repoRootDir()), "hooks",
    "ensure", "--vcs", "--workspace-root", fx.workspace, fx.workspace]))
  checkpoint("ensure: " & res.output)
  check res.code == 0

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

proc hookLeases(snapshotPath: string): tuple[hook, nested: JsonNode] =
  let text = readFile(snapshotPath)
  let start = text.find('{')
  doAssert start >= 0, "no leases JSON in: " & text
  let snapshot = parseJson(text[start .. ^1])
  for lease in snapshot["leases"]:
    if lease{"command_stats_id"}.getStr() == "hook/hookrepo/pre-commit":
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
    check leases.hook != nil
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
    check leases.hook != nil
    check leases.nested != nil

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
