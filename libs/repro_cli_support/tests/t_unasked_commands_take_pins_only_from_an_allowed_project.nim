## A command nobody typed takes no pins from a project the user has not
## allowed.
##
## Shell start-up files, hooks and prompts run `repro shell hook`,
## `repro dev-env export`, `repro dev-env deactivate`, `repro prompt` and
## `repro completion` wherever the user goes. The project's pins are applied
## before any command is dispatched, and applying one provisions what the lock
## names, so for these commands the user's `repro allow` comes first.
##
## Each case runs the real `applyProjectPinsAtEntry` in a project whose lock
## pins a Nim archive, and looks whether that archive was put into the store:
##
## * no such command provisions it before the project is allowed, from inside
##   the project, from a directory below it, or when it is named from outside;
## * once the project is allowed, each of them applies the pin as before;
## * `allow` and `deny` never provision it, whatever was allowed before;
## * nothing a source archive holds is run, and nothing is fetched;
## * a project whose recipe changed after it was allowed is not allowed;
## * an allowed project does not lend its trust to a lock below or above it;
## * a command the user types (`build`) is not held back.
##
## When the project pins another reprobuild, the project decided on is the one
## the pinned reprobuild works on, also when that release would look for the
## project around the working directory:
##
## * `dev-env export` is handed over from inside the project, and its relative
##   paths keep their meaning; a project that cannot be entered is an error;
## * the other commands stay with this engine, unless the pinned release is
##   known to be newer than the last one that looked around;
## * a command the user types is handed over as it is.
##
## A dev-env lock or a develop-overrides file that is no readable regular file
## ends each of these commands with an error, within a time limit.
##
## NO MOCKS. The archive is a real `.tar.gz` made here and named by a
## `file://` URL; its `bin/nim` is not a compiler and nothing runs it. The
## store and the record of allowed projects lie in a temporary directory. The
## binary cache is off, so nothing can come from anywhere else. The one
## stand-in is the pinned reprobuild: a shell script at the place in the store
## the lock names, which reports the directory, the arguments and the nearest
## lock it was started with. A real older release cannot report them. A
## hand-over replaces the process, so these cases run this program again as a
## child, which only applies the pins (`child`).

import repro_test_support/binary_cache_route
import repro_test_support/reasoned_skip
import std/[os, osproc, strtabs, strutils, tables, tempfiles,
            unittest]
when defined(posix):
  from std/posix import mkfifo, Mode

import repro_core/ambient_execution
import repro_core/process_streams
import repro_dev_env_engine/[cache_key, directory_trust]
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
    echo "stayed in ", getCurrentDir()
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

proc writePinnedProject(project: string; archive: LockedArchive) =
  var sol = UnifiedSolution(variants: initTable[string, string](),
    packages: initTable[string, string](), optimal: true)
  sol.packages["nim"] = PinnedVersion
  var ld = lockedDepsFromSolved(solutionToLock(sol, currentPlatformId(), ""))
  ld.packages[0].source = "store"
  ld.deps = lockedDepsFromPackages(ld.packages, currentPlatformId())
  ld.deps[0].archive = archive
  createDir(project)
  writeFile(project / "repro.lock", serializeLockedDependencies(ld))
  writeFile(project / "repro.nim", "# a project\n")

template inScene(scene, archive, body: untyped) =
  ## Runs `body` with a project, a store and a configuration directory of its
  ## own, and restores the working directory and the environment.
  let
    # The working directory is reported with symlinks resolved.
    root = expandFilename(createTempDir("repro-unasked-pins-", ""))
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

proc provisioned(root: string): bool =
  ## Whether anything of the archive reached the store.
  for path in walkDirRec(root / "store", {pcFile}):
    if path.extractFilename in [addFileExt("nim", ExeExt), "system.nim"] or
        path.endsWith(".tar.gz") or path.endsWith(".tar.xz"):
      return true

type ChildRun = object
  timedOut: bool
  code: int
  output: string

proc child(args: openArray[string]; cwd: string;
           env: openArray[(string, string)] = []): ChildRun =
  ## `applyProjectPinsAtEntry(args)` in a process of its own, started in
  ## `cwd`; stdout and stderr together. Stopped after a minute.
  var table = newStringTable()
  for name, value in envPairs():
    table[name] = value
  for (name, value) in env:
    table[name] = value
  table[ChildArgs] = args.join(ArgSeparator)
  let process = uncontrolledStartProcess(getAppFilename(), workingDir = cwd,
    env = table, options = {poStdErrToStdOut})
  defer: process.close()
  for _ in 1 .. 600:
    result.code = process.peekExitCode()
    if result.code != -1:
      result.output = drainStream(process.outputStream)
      return
    sleep(100)
  result.timedOut = true
  process.kill()
  discard process.waitForExit()

proc pinReprobuild(root, project, version: string) =
  ## Lets the lock of `project` pin reprobuild `version`, and puts the
  ## stand-in for it into the store.
  var sol = UnifiedSolution(variants: initTable[string, string](),
    packages: initTable[string, string](), optimal: true)
  sol.packages[SelfPackageName] = version
  var ld = lockedDepsFromSolved(solutionToLock(sol, currentPlatformId(), ""))
  ld.packages[0].source = "store"
  ld.deps = lockedDepsFromPackages(ld.packages, currentPlatformId())
  createDir(project)
  writeFile(project / "repro.lock", serializeLockedDependencies(ld))
  let prefix = selfPrefixAbsolutePath(root / "store",
    selfPinForProject(project))
  createDir(prefix / "bin")
  for name in ["repro", "reprobuild"]:
    let path = prefix / "bin" / name
    writeFile(path, """#!/bin/sh
d=$(pwd -P); echo "pinned reprobuild in $d"
while [ "$d" != / ] && [ ! -e "$d/repro.lock" ]; do d=$(dirname "$d"); done
echo "lock of $d"; echo "store $REPRO_STORE_ROOT"
for a in "$@"; do echo "argument $a"; done
""")
    setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

proc unaskedCommands(project: string): seq[seq[string]] =
  @[@["shell", "hook", "bash"],
    @["dev-env", "deactivate", project / "absent.json", "--shell=bash"],
    @["dev-env", "export", "bash"],
    @["dev-env", "export", "bash", "--project-root", project],
    @["dev-env", "export", "bash", "--project-root=" & project],
    @["prompt"], @["prompt", "init", "bash"], @["completion", "bash"]]

suite "pins and commands nobody typed":
  test "none is applied before the project is allowed":
    for dirName in ["project", "below"]:
      inScene(scene, archive):
        setCurrentDir(if dirName == "below": scene.below else: scene.project)
        for args in unaskedCommands(scene.project):
          checkpoint dirName & ": " & args.join(" ")
          let outcome = applyProjectPinsAtEntry(args)
          check not outcome.handled
          check not provisioned(scene.root)
          check getEnv("REPRO_NIM_COMPILER") == ""

  test "`allow` and `deny` never take the project's pins":
    for allowed in [false, true]:
      inScene(scene, archive):
        if allowed:
          writeAllowRecord(scene.project)
        setCurrentDir(scene.project)
        for args in [@["allow"], @["deny"], @["allow", scene.project]]:
          checkpoint args.join(" ")
          check not applyProjectPinsAtEntry(args).handled
          check not provisioned(scene.root)

  test "a source archive is neither fetched nor built":
    when defined(windows):
      skip("a source archive is built with a POSIX shell script")
    else:
      inScene(scene, archive):
        let tree = scene.root / "src" / ("nim-" & PinnedVersion)
        writeFile(tree / "build.sh", "#!/bin/sh\ntouch " &
          quoteShell(scene.root / "ran") & "\nexit 1\n")
        setFilePermissions(tree / "build.sh",
          {fpUserRead, fpUserWrite, fpUserExec})
        let packed = scene.root / "source.tar.xz"
        let res = uncontrolledExecCmdEx(quoteShellCommand([hostTar(), "-cJf",
          packed, "-C", scene.root / "src", "nim-" & PinnedVersion]))
        require res.exitCode == 0
        writePinnedProject(scene.project, LockedArchive(url: "file://" &
          packed, sha256: fileSha256Hex(packed), archiveType: "tar.xz",
          build: LockedArchiveSource))
        setCurrentDir(scene.project)
        for args in unaskedCommands(scene.project) & @[@["allow"], @["deny"]]:
          checkpoint args.join(" ")
          check not applyProjectPinsAtEntry(args).handled
          check not fileExists(scene.root / "ran")
          check not provisioned(scene.root)

  test "none is applied for a project that is only named":
    inScene(scene, archive):
      setCurrentDir(scene.outside)
      check not applyProjectPinsAtEntry(@["dev-env", "export", "fish",
        "--project-root", scene.project]).handled
      check not provisioned(scene.root)
      # Allowed, the same command takes the named project's pin.
      writeAllowRecord(scene.project)
      check not applyProjectPinsAtEntry(@["dev-env", "export", "fish",
        "--project-root", scene.project]).handled
      check provisioned(scene.root)

  test "the lock of a project that is not allowed is not judged":
    inScene(scene, archive):
      let lock = scene.project / "repro.lock"
      writeFile(lock, readFile(lock).replace(PinnedVersion, "2.2.14"))
      setCurrentDir(scene.project)
      for args in unaskedCommands(scene.project):
        checkpoint args.join(" ")
        check not applyProjectPinsAtEntry(args).handled

  test "every one applies the pin of an allowed project":
    for i in 0 ..< unaskedCommands("").len:
      inScene(scene, archive):
        let args = unaskedCommands(scene.project)[i]
        checkpoint args.join(" ")
        writeAllowRecord(scene.project)
        setCurrentDir(scene.project)
        let outcome = applyProjectPinsAtEntry(args)
        check not outcome.handled
        check provisioned(scene.root)
        check getEnv("REPRO_NIM_COMPILER").startsWith(scene.root / "store")

  test "the project that is named decides, not the working directory":
    inScene(scene, archive):
      # The working directory's project is allowed, the named one is not.
      let other = scene.root / "other"
      createDir(other)
      writeFile(other / "repro.nim", "# another project\n")
      writeAllowRecord(other)
      setCurrentDir(other)
      check not applyProjectPinsAtEntry(@["dev-env", "export", "bash",
        "--project-root", scene.project]).handled
      check not provisioned(scene.root)
      # And the other way round.
      writeAllowRecord(scene.project)
      setCurrentDir(scene.outside)
      check not applyProjectPinsAtEntry(@["dev-env", "export", "bash",
        "--project-root", scene.project]).handled
      check provisioned(scene.root)

  test "a changed recipe is not allowed any more":
    inScene(scene, archive):
      writeAllowRecord(scene.project)
      writeFile(scene.project / "repro.nim", "# a changed project\n")
      setCurrentDir(scene.project)
      for args in unaskedCommands(scene.project):
        checkpoint args.join(" ")
        check not applyProjectPinsAtEntry(args).handled
        check not provisioned(scene.root)

  test "an allowed project does not vouch for a lock below it":
    inScene(scene, archive):
      let outer = scene.root / "outer"
      let inner = outer / "vendored"
      createDir(outer)
      writeFile(outer / "repro.nim", "# the allowed project\n")
      writeAllowRecord(outer)
      writePinnedProject(inner, archive)
      removeFile(inner / "repro.nim")
      setCurrentDir(inner)
      for args in unaskedCommands(outer):
        checkpoint args.join(" ")
        check not applyProjectPinsAtEntry(args).handled
        check not provisioned(scene.root)

  test "a lock above an allowed project counts once its directory is allowed":
    inScene(scene, archive):
      let inner = scene.project / "part"
      createDir(inner)
      writeFile(inner / "repro.nim", "# a project without a lock\n")
      writeAllowRecord(inner)
      setCurrentDir(inner)
      check not applyProjectPinsAtEntry(@["dev-env", "export", "bash"]).handled
      check not provisioned(scene.root)
      writeAllowRecord(scene.project)
      check not applyProjectPinsAtEntry(@["dev-env", "export", "bash"]).handled
      check provisioned(scene.root)

  test "a command the user types applies the pin as before":
    inScene(scene, archive):
      setCurrentDir(scene.project)
      check not applyProjectPinsAtEntry(@["build"]).handled
      check provisioned(scene.root)


const
  OldReleases = ["0.2.37", "0.2.39-rc1", "nightly"]
    ## Pinned versions not known to be newer than the last release that
    ## looks for the project around the working directory. That release
    ## itself has this engine's number and so is never handed over to here.
  NewRelease = "999.0.0"

suite "the project decided on and the pinned reprobuild":
  test "which releases are known to decide by the project":
    for version in ["0.2.39", "0.3.0", "1.0.0", "0.10.0"]:
      checkpoint version
      check releaseDecidesByProject(version)
    for version in ["0.2.38", "0.2.37", "0.1.99", "", "0.2", "0.2.39.1",
        "0.2.39-rc1", "v0.2.39", "+0.2.39", " 0.2.39", "0.2.", "0..39",
        "0.2.99999999999", "nightly"]:
      checkpoint version.escape
      check not releaseDecidesByProject(version)

  test "`dev-env export` is handed over from inside the project":
    when defined(windows):
      skip("the stand-in for the pinned reprobuild is a shell script")
    else:
      for version in @OldReleases & @[NewRelease]:
        inScene(scene, archive):
          pinReprobuild(scene.root, scene.project, version)
          # The directory the command starts in has a lock of its own.
          writePinnedProject(scene.below, archive)
          removeFile(scene.below / "repro.nim")
          writeAllowRecord(scene.project)
          let here = scene.below
          for (args, handed) in {
              @["dev-env", "export", "bash"]:
                @["dev-env", "export", "bash"],
              @["dev-env", "export", "bash", "--project-root", scene.project]:
                @["dev-env", "export", "bash", "--project-root",
                  scene.project],
              @["dev-env", "export", "--project-root", "../..", "fish",
                  "--pre-activation-env", "env.txt"]:
                @["dev-env", "export", "--project-root", scene.project,
                  "fish", "--pre-activation-env", here / "env.txt"],
              @["dev-env", "export", "zsh", "--project-root=../..",
                  "--develop-overrides=o/x"]:
                @["dev-env", "export", "zsh",
                  "--project-root=" & scene.project,
                  "--develop-overrides=" & here / "o" / "x"]}:
            let run = child(args, here)
            checkpoint version & ": " & args.join(" ") & "\n" & run.output
            check run.code == 0
            check "pinned reprobuild in " & scene.project & "\n" in run.output
            check "lock of " & scene.project & "\n" in run.output
            var got: seq[string]
            for line in run.output.splitLines:
              if line.startsWith("argument "):
                got.add(line["argument ".len .. ^1])
            check got == handed
            check not provisioned(scene.root)

  test "a store named by a relative path stays the same store":
    when defined(windows):
      skip("the stand-in for the pinned reprobuild is a shell script")
    else:
      inScene(scene, archive):
        pinReprobuild(scene.root, scene.project, "0.2.37")
        writeAllowRecord(scene.project)
        let run = child(["dev-env", "export", "bash"], scene.below,
          {"REPRO_STORE_ROOT": "../../../store"})
        checkpoint run.output
        check run.code == 0
        check "store " & scene.below / "../../../store" & "\n" in
          run.output or "store " & scene.root / "store" & "\n" in run.output

  test "a command that reads no recipe stays unless the release is newer":
    when defined(windows):
      skip("the stand-in for the pinned reprobuild is a shell script")
    else:
      for version in @OldReleases & @[NewRelease]:
        inScene(scene, archive):
          pinReprobuild(scene.root, scene.project, version)
          writePinnedProject(scene.below, archive)
          removeFile(scene.below / "repro.nim")
          writeAllowRecord(scene.project)
          for args in unaskedCommands(scene.project):
            if args.len > 1 and args[1] == "export":
              continue
            let run = child(args, scene.below)
            checkpoint version & ": " & args.join(" ") & "\n" & run.output
            check run.code == 0
            check ("pinned reprobuild in" in run.output) ==
              (version == NewRelease)
            check ("stayed in " & scene.below in run.output) ==
              (version != NewRelease)
            check not provisioned(scene.root)

  test "a lock above the project needs its own `repro allow`":
    when defined(windows):
      skip("the stand-in for the pinned reprobuild is a shell script")
    else:
      inScene(scene, archive):
        pinReprobuild(scene.root, scene.project, "0.2.37")
        let inner = scene.project / "part"
        writePinnedProject(inner / "deep", archive)
        removeFile(inner / "deep" / "repro.nim")
        writeFile(inner / "repro.nim", "# a project without a lock\n")
        writeAllowRecord(inner)
        let refused = child(["dev-env", "export", "bash"], inner / "deep")
        checkpoint refused.output
        check "stayed in" in refused.output
        check scene.project & " is not allowed" in refused.output
        writeAllowRecord(scene.project)
        let run = child(["dev-env", "export", "bash"], inner / "deep")
        checkpoint run.output
        check "pinned reprobuild in " & inner & "\n" in run.output
        check "lock of " & scene.project & "\n" in run.output
        check not provisioned(scene.root)

  test "the lock of a project behind a symlink is the one beside it":
    when defined(windows):
      skip("creating a symlink needs a privilege on Windows")
    else:
      inScene(scene, archive):
        # Above the link there is no lock, above the directory there is.
        let inner = scene.project / "part"
        createDir(inner)
        writeFile(inner / "repro.nim", "# a project without a lock\n")
        let link = scene.outside / "link"
        createSymlink(inner, link)
        writeAllowRecord(link)
        let run = child(["dev-env", "export", "bash", "--project-root", link],
          scene.outside)
        checkpoint run.output
        check "stayed in" in run.output
        check scene.project & " is not allowed" in run.output
        check not provisioned(scene.root)

  test "a project that cannot be entered is an error":
    when defined(windows):
      skip("the stand-in for the pinned reprobuild is a shell script")
    else:
      inScene(scene, archive):
        pinReprobuild(scene.root, scene.project, "0.2.37")
        let run = child(["dev-env", "export", "bash", "--project-root",
          scene.project / "absent"], scene.outside,
          {"REPRO_DEV_ENV_AUTO_ALLOW": "1"})
        checkpoint run.output
        check run.code == 70
        check "cannot enter " & scene.project / "absent" in run.output
        check "pinned reprobuild in" notin run.output

  test "a command the user types is handed over as it is":
    when defined(windows):
      skip("the stand-in for the pinned reprobuild is a shell script")
    else:
      inScene(scene, archive):
        pinReprobuild(scene.root, scene.project, "0.2.37")
        let run = child(["build", "../x"], scene.below)
        checkpoint run.output
        check run.code == 0
        check "pinned reprobuild in " & scene.below & "\n" in run.output
        check "argument build\nargument ../x\n" in run.output

suite "files that are no readable regular files":
  test "the command ends with an error and does not wait":
    when defined(windows):
      skip("Windows has no named pipes or unreadable modes in a directory")
    else:
      for kind in ["pipe", "unreadable", "directory"]:
        for which in ["lock", "overrides"]:
          inScene(scene, archive):
            writeAllowRecord(scene.project)
            let path =
              if which == "lock": scene.project / ".repro" / "dev-env.lock"
              else: developOverridesMetadataPath(scene.project)
            createDir(path.parentDir)
            case kind
            of "pipe": require mkfifo(cstring(path), Mode(0o600)) == 0
            of "directory": createDir(path)
            else:
              writeFile(path, "")
              setFilePermissions(path, {})
            for args in unaskedCommands(scene.project):
              let run = child(args, scene.project)
              checkpoint kind & " " & which & ": " & args.join(" ") & "\n" &
                run.output
              check not run.timedOut
              check run.code == 70
              check path in run.output
              check not provisioned(scene.root)
            # Nor can such a project be allowed.
            expect IOError:
              writeAllowRecord(scene.project)

  test "a pipe in the place of a recipe file is not waited for":
    when defined(windows):
      skip("Windows has no named pipes in a directory")
    else:
      for name in ["repro.nim", "config.nims"]:
        inScene(scene, archive):
          writeAllowRecord(scene.project)
          removeFile(scene.project / name)
          require mkfifo(cstring(scene.project / name), Mode(0o600)) == 0
          let run = child(["dev-env", "export", "bash", "--project-root",
            scene.project], scene.project)
          checkpoint name & "\n" & run.output
          check not run.timedOut
