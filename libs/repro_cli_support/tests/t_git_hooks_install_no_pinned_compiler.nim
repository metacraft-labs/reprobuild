## A git hook uses a pinned compiler that is installed and installs none.
##
## The project's pins are applied before any command is dispatched. For
## `repro hooks protocol`, `repro hooks dispatch` and `repro hooks cache-push`,
## the commands the managed hooks run, a pinned compiler counts only when the
## store holds it.
##
## Each case runs the real `applyProjectPinsAtEntry` in a project whose lock
## pins a Nim archive:
##
## * no hook command changes the store, whether the project is allowed or not,
##   for a binary archive and for a source archive;
## * `pre-commit` and `pre-push` refuse, the others end with 0 and do nothing,
##   and the contract probe is answered by this image;
## * once the compiler is in the store, every hook command uses it;
## * a hook is handed over to an older pinned reprobuild only when that one
##   finds the compiler too;
## * a project without a compiler pin, and the hooks commands a user types
##   (`repro hooks ensure`), are not held back.
##
## The last case is git itself, with the hooks `repro hooks ensure --vcs`
## installs and the built `repro`. It ends by running the command the message
## names, exactly as printed, which installs the compiler.
##
## NO MOCKS of the code under test. The archive is a real one made here and
## named by a `file://` URL; its `bin/nim` is not a compiler and nothing runs
## it. The pinned reprobuild of one case is a shell script that says it ran.
## The store and the record of allowed projects lie in a temporary directory.
## The binary cache is off, so nothing can come from anywhere else.

import repro_test_support
import repro_test_support/binary_cache_route
import repro_test_support/owned_processes
import repro_test_support/reasoned_skip
import std/[os, osproc, strtabs, strutils, tables, tempfiles, times, unittest]

import repro_core/[ambient_execution, remedy_words, source_root]
import repro_dev_env_engine/directory_trust
import repro_lock
import repro_selfhost
import repro_tool_profiles
import repro_cli_support/project_pins

const PinnedVersion = "2.2.12"
  ## A label for the archive below, at or above the recipe compiler's floor.

const
  ChildArgs = "REPRO_TEST_APPLY_PINS_TO"
    ## Set for a child: the command line it applies the pins for.
  ArgSeparator = "\x1F"

if existsEnv(ChildArgs):
  let outcome = applyProjectPinsAtEntry(getEnv(ChildArgs).split(ArgSeparator))
  if not outcome.handled:
    echo "stayed in this engine"
  quit outcome.exitCode

type Scene = object
  root, project, below, outside: string

proc hostTar(): string =
  when defined(windows):
    getEnv("SystemRoot", r"C:\Windows") / "System32" / "tar.exe"
  else:
    uncontrolledFindExe("tar")

proc makeArchive(root: string): LockedArchive =
  let name = "nim-" & PinnedVersion
  let exe = root / "src" / name / "bin" / addFileExt("nim", ExeExt)
  createDir(exe.parentDir)
  createDir(root / "src" / name / "lib")
  writeFile(exe, "not a compiler\n")
  when defined(posix):
    setFilePermissions(exe, {fpUserRead, fpUserWrite, fpUserExec})
  writeFile(root / "src" / name / "lib" / "system.nim", "# synthetic\n")
  let path = root / (name & ".tar.gz")
  let res = uncontrolledExecCmdEx(quoteShellCommand([hostTar(), "-czf", path,
    "-C", root / "src", name]))
  doAssert res.exitCode == 0, res.output
  LockedArchive(url: "file://" & path.replace('\\', '/'),
    sha256: fileSha256Hex(path), archiveType: "tar.gz",
    build: LockedArchiveBinary)

proc makeSourceArchive(root: string): LockedArchive =
  let name = "nim-" & PinnedVersion
  createDir(root / "source" / name)
  writeFile(root / "source" / name / "build.sh", "exit 1\n")
  let path = root / "source.tar.xz"
  let res = uncontrolledExecCmdEx(quoteShellCommand([hostTar(), "-cJf", path,
    "-C", root / "source", name]))
  doAssert res.exitCode == 0, res.output
  LockedArchive(url: "file://" & path.replace('\\', '/'),
    sha256: fileSha256Hex(path), archiveType: "tar.xz",
    build: LockedArchiveSource)

proc writePinnedProject(project: string; archive: LockedArchive;
                        reprobuild = ""; platform = currentPlatformId();
                        compiler = true) =
  ## A project whose lock pins `archive` as its compiler, if it pins one, and
  ## that version of reprobuild, unless it is empty.
  var sol = UnifiedSolution(variants: initTable[string, string](),
    packages: initTable[string, string](), optimal: true)
  if compiler:
    sol.packages["nim"] = PinnedVersion
  if reprobuild.len > 0:
    sol.packages[SelfPackageName] = reprobuild
  var ld = lockedDepsFromSolved(solutionToLock(sol, platform, ""))
  for package in ld.packages.mitems:
    package.source = "store"
  ld.deps = lockedDepsFromPackages(ld.packages, platform)
  var pinned = 0
  for dep in ld.deps.mitems:
    if dep.name == "nim":
      dep.archive = archive
      inc pinned
  doAssert pinned == ord(compiler)
  createDir(project)
  writeFile(project / "repro.lock", serializeLockedDependencies(ld))
  writeFile(project / "repro.nim", "# a project\n")

template inScene(scene, archive, body: untyped) =
  ## Runs `body` with a project, a store and a configuration directory of its
  ## own, and restores the working directory and the environment.
  let
    # The working directory is reported with symlinks resolved.
    root = expandFilename(createTempDir("repro-hook-pins-", ""))
    scene = Scene(root: root, project: root / "project",
      below: root / "project" / "deep" / "er", outside: root / "outside")
    archive = makeArchive(root)
    before = getCurrentDir()
  var saved: seq[(string, bool, string)] = @[]
  for name in ["REPRO_STORE_ROOT", "XDG_CONFIG_HOME", "APPDATA",
      "REPRO_NIM_COMPILER", "REPRO_DEV_ENV_AUTO_ALLOW"]:
    saved.add((name, existsEnv(name), getEnv(name)))
  putEnv("REPRO_STORE_ROOT", root / "store")
  putEnv("XDG_CONFIG_HOME", root / "config")
  putEnv("APPDATA", root / "config")
  delEnv("REPRO_NIM_COMPILER")
  delEnv("REPRO_DEV_ENV_AUTO_ALLOW")
  createDir(root / "store")
  createDir(scene.below)
  createDir(scene.outside)
  writePinnedProject(scene.project, archive)
  try:
    body
  finally:
    setCurrentDir(before)
    for (name, had, value) in saved:
      if had: putEnv(name, value) else: delEnv(name)
    try: removeDir(root)
    except OSError: discard  # Windows: this process still maps store files.

proc storeFiles(root: string): int =
  ## How many files the store holds.
  for path in walkDirRec(root / "store", {pcFile, pcLinkToFile}):
    inc result

proc child(args: openArray[string]; cwd: string): tuple[output: string;
    exitCode: int] =
  ## `applyProjectPinsAtEntry(args)` in a process of its own, because a
  ## hand-over replaces the process.
  let env = newStringTable()
  for name, value in envPairs():
    env[name] = value
  env[ChildArgs] = args.join(ArgSeparator)
  result = uncontrolledExecCmdEx(quoteShellCommand([getAppFilename()]),
    env = env, workingDir = cwd)

const Handed = "the pinned reprobuild ran"

proc installStandIn(scene: Scene) =
  ## Puts a script that says `Handed` where the store holds the reprobuild the
  ## lock pins.
  let bin = selfPrefixAbsolutePath(scene.root / "store",
    selfPinForProject(scene.project)) / "bin"
  createDir(bin)
  for name in ["repro", "reprobuild"]:
    writeFile(bin / name, "#!/bin/sh\necho " & quoteShell(Handed) & "\n")
    setFilePermissions(bin / name, {fpUserRead, fpUserWrite, fpUserExec})

const
  Probe = @["hooks", "protocol", "--require=2", "--hook-contract=x"]
  BestEffort = [@["hooks", "dispatch", "post-checkout", "--repo-root", ".",
      "--", "a", "b", "1"],
    @["hooks", "dispatch", "post-merge", "--repo-root", ".", "--", "0"],
    @["hooks", "dispatch", "post-commit", "--repo-root", ".", "--"],
    @["hooks", "cache-push", "--repo-root", ".", "--workspace-name", "w"]]
  Refusing = [@["hooks", "dispatch", "pre-commit", "--repo-root", ".",
      "--phase=refresh", "--dispatcher-displaced=0", "--"],
    @["hooks", "dispatch", "pre-commit", "--repo-root", ".",
      "--phase=certificate-gate", "--dispatcher-displaced=0", "--"],
    @["hooks", "dispatch", "pre-push", "--protocol=2", "--repo-root", ".",
      "--refs-file", "refs", "--", "origin", "url"]]

suite "pins and git hooks":
  test "no hook installs a pinned compiler, allowed project or not":
    for allowed in [false, true]:
      inScene(scene, archive):
        if allowed:
          writeAllowRecord(scene.project)
        setCurrentDir(scene.project)
        checkpoint "allowed: " & $allowed
        check not applyProjectPinsAtEntry(Probe).handled
        for args in BestEffort:
          checkpoint args.join(" ")
          let outcome = applyProjectPinsAtEntry(args)
          check outcome.handled and outcome.exitCode == 0
        for args in Refusing:
          checkpoint args.join(" ")
          let outcome = applyProjectPinsAtEntry(args)
          check outcome.handled and outcome.exitCode != 0
        check storeFiles(scene.root) == 0
        check getEnv("REPRO_NIM_COMPILER") == ""

  test "a compiler that is installed is used by every hook":
    for args in @[Probe] & @BestEffort & @Refusing:
      inScene(scene, archive):
        checkpoint args.join(" ")
        setCurrentDir(scene.project)
        # What a typed command leaves behind.
        check not applyProjectPinsAtEntry(@["build"]).handled
        check storeFiles(scene.root) > 0
        delEnv("REPRO_NIM_COMPILER")
        check not applyProjectPinsAtEntry(args).handled
        check getEnv("REPRO_NIM_COMPILER").startsWith(scene.root / "store")

  test "a hook leaves a source archive alone":
    inScene(scene, archive):
      var source = makeSourceArchive(scene.root)
      writePinnedProject(scene.project, source)
      writeAllowRecord(scene.project)
      setCurrentDir(scene.project)
      for args in @[Probe] & @BestEffort & @Refusing:
        checkpoint args.join(" ")
        discard applyProjectPinsAtEntry(args)
        check storeFiles(scene.root) == 0
      # A typed command does take the archive; the digest stops it here.
      source.sha256 = repeat('0', 64)
      writePinnedProject(scene.project, source)
      let typed = child(["store", "list"], scene.project)
      checkpoint typed.output
      check typed.exitCode != 0
      check "sha256 mismatch" in typed.output

  test "an older pinned reprobuild gets a hook only with its compiler":
    when defined(windows):
      skip("the stand-in for the pinned reprobuild is a shell script")
    else:
      inScene(scene, archive):
        let store = scene.root / "store"
        writePinnedProject(scene.project, archive, "0.2.37")
        installStandIn(scene)
        let before = storeFiles(scene.root)
        # The command a refusal names: this engine, not `repro` on PATH.
        let remedy = "run `" & remedyPathWord(publicCliImagePath()) &
          " store list`"
        template held(args: seq[string]; refuses: bool) =
          let run = child(args, scene.project)
          checkpoint args.join(" ") & "\n" & run.output
          check Handed notin run.output
          check (run.exitCode != 0) == refuses
          check not refuses or remedy in run.output
        for args in Refusing: held(args, true)
        for args in BestEffort: held(args, false)
        held(Probe, false)
        check storeFiles(scene.root) == before
        # A typed command installs it for this engine and is handed over; the
        # stand-in installs nothing where that release looks.
        let typed = child(["store", "list"], scene.project)
        checkpoint typed.output
        check Handed in typed.output
        check storeFiles(scene.root) > before
        for args in Refusing: held(args, true)
        held(Probe, false)
        # What the release itself would have left behind.
        let nim = providerNimPin()
        let old = pinnedExecutableIn(nim, store / prefixRelativePathFor(nim,
          PinnedVersion, storeAddressFor(nim, PinnedVersion,
            currentPlatformId())))
        createDir(old.parentDir)
        writeFile(old, "not a compiler\n")
        for args in @[Probe] & @BestEffort & @Refusing:
          let run = child(args, scene.project)
          checkpoint args.join(" ") & "\n" & run.output
          check Handed in run.output

  test "a pinned reprobuild that takes the compiler it is handed gets a hook":
    when defined(windows):
      skip("the stand-in for the pinned reprobuild is a shell script")
    else:
      inScene(scene, archive):
        writePinnedProject(scene.project, archive, "0.2.6")
        installStandIn(scene)
        check Handed notin child(Refusing[0], scene.project).output
        check Handed in child(["store", "list"], scene.project).output
        for args in @[Probe] & @BestEffort & @Refusing:
          let run = child(args, scene.project)
          checkpoint args.join(" ") & "\n" & run.output
          check Handed in run.output

  test "a lock for another platform is refused with the reason":
    inScene(scene, archive):
      let other =
        if currentPlatformId() == "amd64-linux": "arm64-macosx"
        else: "amd64-linux"
      writePinnedProject(scene.project, archive, platform = other)
      setCurrentDir(scene.project)
      check applyProjectPinsAtEntry(Refusing[0]).handled
      let typed = child(["store", "list"], scene.project)
      checkpoint typed.output
      check typed.exitCode != 0
      check "Re-lock on this platform" in typed.output
      check storeFiles(scene.root) == 0

  test "a project without a compiler pin is not held back":
    when defined(windows):
      skip("the stand-in for the pinned reprobuild is a shell script")
    else:
      inScene(scene, archive):
        writePinnedProject(scene.project, archive, "0.2.37", compiler = false)
        installStandIn(scene)
        for args in @[Probe] & @BestEffort & @Refusing:
          let run = child(args, scene.project)
          checkpoint args.join(" ") & "\n" & run.output
          check Handed in run.output

  test "a hooks command the user types applies the pin as before":
    inScene(scene, archive):
      setCurrentDir(scene.project)
      check not applyProjectPinsAtEntry(@["hooks", "ensure", "--vcs"]).handled
      check storeFiles(scene.root) > 0

  test "git with installed hooks leaves the store unchanged":
    when defined(windows):
      skip("this case is written for a POSIX shell")
    else:
      let repro = requireBinary(currentSourcePath().parentDir.parentDir
        .parentDir.parentDir / "build" / "bin" / "repro",
        "reprobuild.apps.repro")
      let git = uncontrolledFindExe("git")
      doAssert git.len > 0, "git is not on PATH"
      let root = expandFilename(createTempDir("repro-git-hook-pins-", ""))
      defer: removeDir(root)
      const Message = "a git hook does not install it"
      let
        repo = root / "repo"
        remote = root / "remote.git"
        logs = root / "cache"
        sessions = root / "sessions"
        recorded = installSetsidRecorder(root / "recorder", sessions,
          uncontrolledFindExe("setsid"))
        settings = {"PATH": root / "recorder" & PathSep & getEnv("PATH"),
          "HOME": root / "home", "XDG_CONFIG_HOME": root / "config",
          "XDG_CACHE_HOME": logs, "XDG_DATA_HOME": root / "data",
          "XDG_STATE_HOME": root / "state", "REPRO_STORE_ROOT": root / "store",
          "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
          "REPRO_NIM_COMPILER": "", "REPROBUILD_REPRO": repro}
      # A commit that goes through detaches `repro hooks cache-push`, which
      # writes below `root` after `git commit` has returned. It has to end
      # before `root` is removed.
      defer: discard stopRecordedSessions(sessions, graceMs = 30_000)
      for dir in ["home", "config", "cache", "data", "state", "store"]:
        createDir(root / dir)
      proc run(args: varargs[string]): CmdResult =
        result = runShell(shellCommand(args, settings), cwd = repo)
        checkpoint args.join(" ") & " -> " & $result.code & "\n" &
          result.output
      proc requireOk(args: varargs[string]) =
        let done = run(args)
        doAssert done.code == 0, done.output
      proc said(output: string): bool =
        ## The message, on the terminal or in the hook's own log.
        if Message in output:
          return true
        for path in walkDirRec(logs):
          if Message in readFile(path):
            return true

      createDir(repo)
      writeFile(repo / "repro.nim", "# a project\n")
      requireOk(git, "init", "-q", "-b", "main", repo)
      requireOk(git, "init", "-q", "--bare", remote)
      requireOk(git, "config", "user.name", "Test")
      requireOk(git, "config", "user.email", "test@example.invalid")
      requireOk(git, "config", "commit.gpgsign", "false")
      requireOk(git, "remote", "add", "origin", remote)
      requireOk(git, "add", "repro.nim")
      requireOk(git, "commit", "-q", "-m", "a project")
      requireOk(git, "switch", "-q", "-c", "other")
      writePinnedProject(repo, makeArchive(root))
      requireOk(git, "add", "repro.lock")
      requireOk(git, "commit", "-q", "-m", "pins a compiler")
      requireOk(git, "switch", "-q", "main")
      requireOk(repro, "hooks", "ensure", "--vcs", repo)
      check fileExists(repo / ".git" / "hooks" / "post-checkout")
      let before = storeFiles(root)

      let switched = run(git, "checkout", "-q", "other")
      check switched.code == 0
      check fileExists(repo / "repro.lock")
      check said(switched.output)
      check storeFiles(root) == before

      writeFile(repo / "more", "more\n")
      requireOk(git, "add", "more")
      let head = run(git, "rev-parse", "HEAD").output
      let committed = run(git, "commit", "-m", "more")
      check committed.code != 0
      check Message in committed.output
      check run(git, "rev-parse", "HEAD").output == head

      let pushed = run(git, "push", "origin", "other")
      check pushed.code != 0
      check Message in pushed.output
      check run(git, "ls-remote", remote).output.strip() == ""
      check storeFiles(root) == before

      # The command the message names, exactly as printed. The hook then no
      # longer refuses for this reason; it goes on to read the recipe.
      let start = pushed.output.find("run `", max(0,
        pushed.output.find(Message)))
      check start >= 0
      if start >= 0:
        let at = start + len("run `")
        let named = pushed.output[at ..< pushed.output.find('`', at)]
        requireOk("/bin/sh", "-c", named)
        check storeFiles(root) > before
        let more = run(git, "commit", "-m", "more")
        check more.code == 0
        check Message notin more.output
        # The recorder notes the session just after it has started, possibly
        # after the commit has returned: wait for the note.
        if recorded and more.code == 0:
          let noteBy = epochTime() + 30.0
          while recordedSessions(sessions).len == 0 and epochTime() < noteBy:
            sleep(20)
          check recordedSessions(sessions).len > 0
