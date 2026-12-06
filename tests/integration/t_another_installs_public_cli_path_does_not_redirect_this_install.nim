## Another install's ``REPRO_PUBLIC_CLI_PATH`` does not redirect this one.
##
## ``REPRO_PUBLIC_CLI_PATH`` names the path that re-enters an install's
## engine. The portable Linux launcher exports it (``:=``, naming
## ``<prefix>/bin/reprobuild``), the trampoline and a pin hand-over set it for
## the prefix they select, and the graph helper sets it to the engine beside
## it. Because it is EXPORTED, it reaches everything those processes start,
## including a DIFFERENT reprobuild install that a project's dev-shell hook or
## a user command runs. The defect: that other install took the variable as
## the name of its own engine. Its thin client exec'd the foreign engine, its
## engine self-spawned it, and ``repro hooks ensure`` baked it into the hook
## bodies as ``REPRO_INSTALLING_BUILD``. Observed with a release archive's
## ``repro exec`` starting a Nix-installed ``repro hooks ensure``: the bodies
## named the archive's engine, the checkout's real hooks (written by the Nix
## build) no longer matched them, and the dev shell refused to start.
##
## The contract tested here: a reprobuild image honours the variable only when
## it names an image of ITS OWN install, and removes a foreign value from its
## environment so its own children do not inherit it.
##
## Arms:
##
##   (A) The ENGINE of this install, started with the variable naming another
##       install's engine, bakes ITS OWN image into the hook bodies.
##   (B) The THIN CLIENT of this install, started the same way, never runs
##       the other install's engine, and the bodies name this install's
##       engine.
##   (C) What this install starts does not inherit the foreign value: the
##       ``git`` children of ``hooks ensure``, through the engine and through
##       the thin client, see no value naming the other install.
##   (D) CONTROL, the other direction: a value naming an image of this same
##       install (a second engine image in its ``bin``, as a trampoline or a
##       launcher names one) is still honoured, by both the engine and the
##       thin client. Without this arm a fix that simply ignored the variable
##       would pass (A)-(C) and break every launcher.
##   (E) The predicate itself, in process, on the layouts that matter: the
##       portable launcher's (running image is ``<prefix>/lib/<loader>``),
##       the trampoline's ``libexec/reprobuild``, a symlinked prefix, a
##       symlinked image outside the prefix, and ``/usr`` vs ``/usr/local``.
##
## The portable launcher's own half (it replaces another install's inherited
## value instead of keeping it) is tested with the real launcher text in
## ``t_the_release_launcher_does_not_make_the_engine_self_spawn_the_loader``.
##
## WHAT IS REAL. This install is a copy of the real build (``repro``,
## ``reprobuild``, ``reprobuild-helper``, siblings as installed), the hooks
## are written by it into a real git repository by real ``git`` children.
## Arm (C) puts a ``git`` first on PATH that records the variable and then
## execs the real ``git``: it changes nothing the engine sees and is the only
## way to read what a child inherited.
##
## WHAT IS A STUB, AND WHY. The OTHER install's engine is a shell script that
## logs that it ran and exits 97. A second real install cannot be told apart
## from this one by its behaviour (both are the same build), and the arms ask
## only WHICH image was named and run; a stub answers that directly, and any
## accidental run of it is recorded rather than silently succeeding.
##
## Hermetic: one ``createTempDir``, no network. Skip rule: ``git`` missing.

from repro_core/process_streams import drainStream
import std/[os, osproc, strtabs, strutils, tempfiles, unittest]
import repro_core/process_env

import repro_core/cli_images
import repro_core/source_root
import repro_test_support
import repro_test_support/reasoned_skip

const
  PublicCliVar = "REPRO_PUBLIC_CLI_PATH"
  ForeignExit = 97

proc q(value: string): string = quoteShellPosix(value)

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

proc builtImage(name: string): string =
  requireBinary(repoRoot() / "build" / "bin" / addFileExt(name, ExeExt),
    "reprobuild.apps.repro")

type Install = object
  bin, repro, engine: string

proc layOutThisInstall(root: string): Install =
  ## A copy of the real build, laid out as installed.
  result.bin = root / "bin"
  createDir(result.bin)
  result.repro = result.bin / addFileExt("repro", ExeExt)
  result.engine = result.bin / reprobuildEngineExeName()
  copyFileWithPermissions(builtImage("repro"), result.repro)
  copyFileWithPermissions(builtImage("reprobuild"), result.engine)
  copyFileWithPermissions(builtImage("reprobuild-helper"),
    result.bin / reprobuildHelperExeName())

proc writeForeignEngine(path, log: string) =
  ## The other install's engine: records that it ran, then fails.
  createDir(parentDir(path))
  writeFile(path,
    "#!/bin/sh\n" &
    "printf '%s\\n' \"$*\" >> " & q(log) & "\n" &
    "echo 'the other install engine ran' >&2\n" &
    "exit " & $ForeignExit & "\n")
  inclFilePermissions(path, {fpUserExec, fpGroupExec, fpOthersExec})

proc run(args: openArray[string]; publicCli: string;
         pathHead = ""): tuple[code: int; output: string] =
  var env = inheritedEnvTable()
  for key in ["REPROBUILD_REPRO", PublicCliVar, "REPRO_FULL_CLI",
      "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE"]:
    env.del(key)
  # Nothing in this test may reach a resident daemon: the routed build is
  # not exercised, and a daemon started from a copy would outlive the test.
  env["REPRO_DAEMON"] = "off"
  if publicCli.len > 0:
    env[PublicCliVar] = publicCli
  if pathHead.len > 0:
    env["PATH"] = pathHead & $PathSep & getEnv("PATH")
  let process = startProcess(args[0], args = args[1 .. ^1],
    env = env, options = {poStdErrToStdOut})
  defer: process.close()
  let output = drainStream(process.outputStream)
  (code: process.waitForExit(), output: output)

proc readOrEmpty(path: string): string =
  if fileExists(path): readFile(path) else: ""

proc freshRepo(gitBin, scratch, name: string): string =
  result = scratch / name
  let r = run([gitBin, "init", "-q", result], "")
  doAssert r.code == 0, r.output

proc installingBuildOf(repo: string): string =
  ## The ``REPRO_INSTALLING_BUILD=`` line of the managed post-commit body, or
  ## "" when no body was written (an arm whose run failed must fail its
  ## checks, not abort the case before the control arm runs).
  let body = readOrEmpty(repo / ".git" / "hooks" / "post-commit.repro-managed")
  for line in body.splitLines():
    if line.startsWith("REPRO_INSTALLING_BUILD="):
      return line
  ""

suite "another install's REPRO_PUBLIC_CLI_PATH does not redirect this install":

  test "(A)(B)(D) hooks ensure bakes this install's engine, never the other's":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; the case writes hooks into a real repository")
    elif not defined(posix):
      skip("the other install's engine is a POSIX shell stub")
    else:
      let scratch = createTempDir("repro-foreign-public-cli-", "")
      defer: removeDir(scratch)
      let this = layOutThisInstall(scratch / "this install")
      let foreignLog = scratch / "foreign-engine.log"
      let foreign = scratch / "other install" / "bin" / reprobuildEngineExeName()
      writeForeignEngine(foreign, foreignLog)

      # ---- (A) the engine --------------------------------------------------
      let repoA = freshRepo(gitBin, scratch, "repo-a")
      let a = run([this.engine, "hooks", "ensure", "--vcs", repoA], foreign)
      checkpoint("(A) engine with the other install's value:\n" & a.output)
      check a.code == 0
      check installingBuildOf(repoA) == "REPRO_INSTALLING_BUILD=" & q(this.engine)
      check readOrEmpty(foreignLog) == ""

      # ---- (B) the thin client --------------------------------------------
      let repoB = freshRepo(gitBin, scratch, "repo-b")
      let b = run([this.repro, "hooks", "ensure", "--vcs", repoB], foreign)
      checkpoint("(B) thin client with the other install's value:\n" & b.output)
      check b.code == 0
      check installingBuildOf(repoB) == "REPRO_INSTALLING_BUILD=" & q(this.engine)
      check readOrEmpty(foreignLog) == ""

      # ---- (D) control: this install's own value is honoured --------------
      let alternate = this.bin / "reprobuild-alternate"
      copyFileWithPermissions(this.engine, alternate)
      let repoD1 = freshRepo(gitBin, scratch, "repo-d1")
      let d1 = run([this.engine, "hooks", "ensure", "--vcs", repoD1], alternate)
      checkpoint("(D) engine with this install's value:\n" & d1.output)
      check d1.code == 0
      check installingBuildOf(repoD1) == "REPRO_INSTALLING_BUILD=" & q(alternate)
      let repoD2 = freshRepo(gitBin, scratch, "repo-d2")
      let d2 = run([this.repro, "hooks", "ensure", "--vcs", repoD2], alternate)
      checkpoint("(D) thin client with this install's value:\n" & d2.output)
      check d2.code == 0
      check installingBuildOf(repoD2) == "REPRO_INSTALLING_BUILD=" & q(alternate)

  test "(C) what this install starts does not inherit the other install's value":
    # ``hooks ensure`` runs ``git`` many times; a ``git`` first on PATH that
    # records the variable and then execs the real one observes exactly what
    # this install's children inherit.
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; the case observes the engine's git children")
    elif not defined(posix):
      skip("the git shim is a POSIX shell script")
    else:
      let scratch = createTempDir("repro-foreign-public-cli-child-", "")
      defer: removeDir(scratch)
      let this = layOutThisInstall(scratch / "this install")
      let foreignLog = scratch / "foreign-engine.log"
      let foreign = scratch / "other install" / "bin" / reprobuildEngineExeName()
      writeForeignEngine(foreign, foreignLog)
      let shimDir = scratch / "git-shim"
      createDir(shimDir)
      let childLog = scratch / "git-children.log"
      writeFile(shimDir / "git",
        "#!/bin/sh\n" &
        "printf 'git child sees [%s]\\n' \"${" & PublicCliVar & "-}\" >> " &
          q(childLog) & "\n" &
        "exec " & q(gitBin) & " \"$@\"\n")
      inclFilePermissions(shimDir / "git", {fpUserExec, fpGroupExec, fpOthersExec})
      for image in [this.engine, this.repro]:
        let repo = freshRepo(gitBin, scratch, "repo-c-" & extractFilename(image))
        writeFile(childLog, "")
        let r = run([image, "hooks", "ensure", "--vcs", repo], foreign,
          pathHead = shimDir)
        checkpoint(extractFilename(image) & ":\n" & r.output & "\nchildren:\n" &
          readOrEmpty(childLog))
        check r.code == 0
        # The shim really ran, or the arm observed nothing.
        check "git child sees [" in readOrEmpty(childLog)
        check foreign notin readOrEmpty(childLog)
      check readOrEmpty(foreignLog) == ""

  test "(E) the install predicate and the scoping, in process":
    let scratch = createTempDir("repro-install-predicate-", "")
    defer: removeDir(scratch)
    let prefix = scratch / "prefix"
    for dir in ["bin", "lib", "libexec" / "reprobuild"]:
      createDir(prefix / dir)
    # The portable launcher: the running image is the bundled loader.
    check namesImageOfSameInstall(prefix / "bin" / "reprobuild",
      prefix / "lib" / "ld-linux-x86-64.so.2")
    # Siblings, either way round.
    check namesImageOfSameInstall(prefix / "bin" / "reprobuild",
      prefix / "bin" / "repro")
    check namesImageOfSameInstall(prefix / "bin" / "repro",
      prefix / "bin" / ".reprobuild-wrapped")
    # The trampoline's bootstrap engine, off PATH, either way round.
    check namesImageOfSameInstall(prefix / "libexec" / "reprobuild" /
      "reprobuild", prefix / "bin" / "repro")
    check namesImageOfSameInstall(prefix / "bin" / "reprobuild",
      prefix / "libexec" / "reprobuild" / "reprobuild")
    # A symlinked spelling of the same prefix is the same install.
    when defined(posix):
      let alias = scratch / "alias"
      createSymlink(prefix, alias)
      check namesImageOfSameInstall(alias / "bin" / "reprobuild",
        prefix / "lib" / "ld-linux-x86-64.so.2")
    # A symlink elsewhere that resolves to an image of this install names
    # this install (``~/.local/bin/reprobuild`` -> ``<prefix>/bin/...``), and
    # a symlink to another install's image does not.
    when defined(posix):
      writeFile(prefix / "bin" / "reprobuild", "")
      let linkDir = scratch / "links"
      createDir(linkDir)
      createSymlink(prefix / "bin" / "reprobuild", linkDir / "reprobuild")
      check namesImageOfSameInstall(linkDir / "reprobuild",
        prefix / "bin" / "repro")
      createDir(scratch / "other" / "bin")
      writeFile(scratch / "other" / "bin" / "reprobuild", "")
      createSymlink(scratch / "other" / "bin" / "reprobuild",
        linkDir / "other-reprobuild")
      check not namesImageOfSameInstall(linkDir / "other-reprobuild",
        prefix / "bin" / "repro")
    # Different installs: another prefix, and a prefix nested below one.
    check not namesImageOfSameInstall(scratch / "other" / "bin" / "reprobuild",
      prefix / "bin" / "repro")
    check not namesImageOfSameInstall("/usr/local/bin/reprobuild",
      "/usr/bin/repro")
    check not namesImageOfSameInstall("", prefix / "bin" / "repro")

    # The scoping removes a foreign value and keeps this install's own.
    let saved = getEnv(PublicCliVar)
    let hadSaved = existsEnv(PublicCliVar)
    defer:
      if hadSaved: putEnv(PublicCliVar, saved) else: delEnv(PublicCliVar)
    let foreign = scratch / "other" / "bin" / "reprobuild"
    putEnv(PublicCliVar, foreign)
    check scopePublicCliPathToInstallOf([prefix / "bin" / "repro"]) == foreign
    check not existsEnv(PublicCliVar)
    let own = prefix / "bin" / "reprobuild"
    putEnv(PublicCliVar, own)
    check scopePublicCliPathToInstallOf(
      [prefix / "lib" / "ld-linux-x86-64.so.2"]) == ""
    check getEnv(PublicCliVar) == own
