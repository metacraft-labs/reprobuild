## The native shell hook (`repro hooks ensure --shell <shell>`) activates a
## project only after `repro allow`, like `repro shell hook`.
##
## The helper that hook runs on a change of directory is started as the hook
## starts it, by the real engine, for a project whose recipe writes a file
## when it is compiled:
##
## * before `repro allow` the recipe is not compiled, and the shell gets the
##   notice, once: not again when the shell's marker names the project;
## * the text evaluates in a real bash, which then holds the marker;
## * after `repro allow` the recipe is compiled, and after a change of the
##   recipe it is not, until the project is allowed again.
##
## NO MOCKS: the built `repro`, a real compiler, a real bash. What a
## successful activation sets is the subject of `t_e2e_native_shell_hooks`.

import std/[os, osproc, strtabs, strutils, tempfiles, unittest]

import repro_core/process_env
import repro_core/process_streams
import repro_test_support

proc reproBinary(): string =
  requireBinary(getCurrentDir() / "build" / "bin" / addFileExt("repro",
    ExeExt), "reprobuild.apps.repro")

type Case = object
  root, project, compiled: string

proc newCase(): Case =
  result.root = expandFilename(createTempDir("repro-native-hook-asks-", ""))
  result.project = result.root / "a project"
  result.compiled = result.root / "compiled"
  for dir in [result.project, result.root / "home", result.root / "config",
      result.root / "cache", result.root / "data", result.root / "daemon"]:
    createDir(dir)

proc writeRecipe(c: Case; comment: string) =
  writeFile(c.project / "repro.nim", "# " & comment & "\n" &
    "import repro_project_dsl\n\n" &
    "static: writeFile(" & escape(c.compiled) & ", \"\")\n\n" &
    "package probe:\n  discard\n")

proc environment(c: Case; warned = ""): StringTableRef =
  result = newEnvTable()
  for key, value in inheritedEnvTable():
    if key.startsWith("__REPRO_") or key.startsWith("DIRENV_") or
        key.startsWith("REPRO_DEV_ENV_"):
      continue
    result[key] = value
  result["HOME"] = c.root / "home"
  result["USERPROFILE"] = c.root / "home"
  result["XDG_CONFIG_HOME"] = c.root / "config"
  result["APPDATA"] = c.root / "config"
  result["XDG_CACHE_HOME"] = c.root / "cache"
  result["XDG_DATA_HOME"] = c.root / "data"
  result["REPROBUILD_ACTION_CACHE_ROOT"] = c.root / "cache" / "actions"
  result["REPROBUILD_SOURCE_ROOT"] = getCurrentDir()
  result["REPRO_DAEMON"] = "off"
  result["REPRO_DAEMON_STATE_DIR"] = c.root / "daemon"
  if warned.len > 0:
    result["__REPRO_WARNED"] = warned

proc run(c: Case; args: openArray[string]; warned = "";
         options: set[ProcessOption] = {}):
    tuple[output: string; exitCode: int] =
  ## stdout only: it is what the hook evaluates. A command that compiles gets
  ## `poStdErrToStdOut`, so that a long log cannot fill the pipe nobody reads.
  let process = startProcess(reproBinary(), args = @args,
    workingDir = c.project, env = c.environment(warned), options = options)
  result.output = drainStream(process.outputStream)
  if poStdErrToStdOut notin options:
    discard drainStream(process.errorStream)
  result.exitCode = process.waitForExit()
  process.close()

proc activate(c: Case; shell: string; warned = "";
              options: set[ProcessOption] = {}):
    tuple[output: string; exitCode: int] =
  c.run(["__repro-native-shell-activate", c.project, "--shell", shell,
    "--previous-artifact", "", "--previous-project-root", ""], warned,
    options)

const Notice = "is not allowed/trusted"

suite "the native shell hook asks before it activates":
  test "a project that is not allowed is not compiled, in any shell":
    let c = newCase()
    defer: removeDir(c.root)
    c.writeRecipe("first")
    for shell in ["bash", "zsh", "fish"]:
      checkpoint shell
      let res = c.activate(shell)
      check res.exitCode == 0
      # Fish gets the notice with its spaces escaped.
      check (if shell == "fish": Notice.replace(" ", "\\X20") else: Notice) in
        res.output
      check not fileExists(c.compiled)
    let pwsh = c.activate("powershell")
    check pwsh.exitCode == 0
    check "__REPRO_WARNED" in pwsh.output
    check not fileExists(c.compiled)

  test "the notice comes once and evaluates in bash":
    let c = newCase()
    defer: removeDir(c.root)
    c.writeRecipe("first")
    let first = c.activate("bash")
    let bash = findExe("bash")
    require bash.len > 0
    let evaluated = execCmdEx(quoteShellCommand([bash, "--noprofile",
      "--norc", "-c", first.output & "printf %s \"$__REPRO_WARNED\""]),
      options = {poUsePath}, env = c.environment())
    check evaluated.exitCode == 0
    # `execCmdEx` ends every line it reads with a newline, also the last one.
    check evaluated.output == c.project & "\n"
    let again = c.activate("bash", warned = c.project)
    check again.exitCode == 0
    check Notice notin again.output
    check not fileExists(c.compiled)

  test "an allowed project is compiled, until its recipe changes":
    let c = newCase()
    defer: removeDir(c.root)
    c.writeRecipe("first")
    check c.run(["allow", c.project]).exitCode == 0
    # The marker of the notice before `repro allow` is still set, and goes.
    let allowed = c.activate("bash", warned = c.project,
      options = {poStdErrToStdOut})
    check Notice notin allowed.output
    check fileExists(c.compiled)
    if allowed.exitCode == 0:
      check "unset __REPRO_WARNED" in allowed.output
    removeFile(c.compiled)
    c.writeRecipe("second")
    let changed = c.activate("bash")
    check changed.exitCode == 0
    check Notice in changed.output
    check not fileExists(c.compiled)
