## Deactivation keeps a shell edit to a variable the activation set.
##
## Property: when the user edits, inside an activated project, a
## variable that the activation also changed (here: appends an entry to
## ``PATH``), leaving the project must NOT silently roll that variable
## back to its pre-activation value. The two acceptable outcomes are a
## no-op plus a diagnostic, or a non-zero exit plus a diagnostic; either
## way the user's edit survives and stderr says why the variable was
## left alone.
##
## Scenario, end to end through the real shell hook and the real
## ``build/bin/repro``:
##
##   1. Render ``repro shell hook bash --repro-bin build/bin/repro`` and
##      source it into a ``bash`` process.
##   2. ``cd`` into a fixture project whose dev-env prepends
##      ``tools/bin`` to ``PATH``; run one prompt (``__repro_shell_hook``).
##   3. Append ``<temp>/user-bin`` to ``PATH`` in that shell, the way a
##      user would.
##   4. Run ``repro dev-env deactivate "$__REPRO_ACTIVE_MANIFEST"
##      --shell=bash`` directly (to keep its exit status and its two
##      streams), then ``cd`` out of the project and run one prompt, so
##      the hook performs the real deactivation.
##
## Assertions: after leaving, ``PATH`` still carries ``<temp>/user-bin``,
## and the deactivation wrote a diagnostic to stderr.
##
## Control (same scenario without step 3): leaving restores ``PATH``
## byte-for-byte and the deactivation is silent with exit 0, so a red
## result in the hostile case cannot come from the fixture or the hook
## setup.
##
## Mocks: none. The fixture project is a real ``reprobuild.nim``
## compiled by the real provider path; the hook, export and deactivate
## all run the shipped ``build/bin/repro``. The hook is rendered with
## ``--repro-bin build/bin/repro`` instead of the counting shim because
## this test does not count spawns.

import std/[os, strtabs, strutils, unittest]

import repro_test_support
import dev_env_export_helper

const fixtureProvider =
  "import repro_project_dsl\n\n" &
  "package fixture:\n" &
  "  devEnv:\n" &
  "    activity \"default\"\n" &
  "    setEnv \"FIXTURE_MODE\", \"dev\"\n" &
  "    prependPath \"PATH\", \"tools/bin\"\n"

type Scenario = object
  output: string
  prePath, activePath, editedPath, finalPath: string
  applied: string
  directExit: int
  directStdout, directStderr, hookStderr: string

proc valueAfter(text, key: string): string =
  ## Value of the single ``key=value`` line the bash body printed.
  let needle = "\n" & key & "="
  let s = ("\n" & text).find(needle)
  doAssert s >= 0, "missing " & key & " in bash output:\n" & text
  let rest = ("\n" & text)[s + needle.len .. ^1]
  let nl = rest.find('\n')
  if nl >= 0: rest[0 ..< nl] else: rest

proc renderHook(c: M74Case): string =
  let res = runShellSplit(shellCommand(@[c.reproBin, "shell", "hook", "bash",
    "--repro-bin", c.reproBin], c.envFor().envEntries), c.repoRoot)
  doAssert res.code == 0, "repro shell hook bash failed: " & res.stderr
  res.stdout

proc runScenario(prefix: string; editPath: bool): Scenario =
  let c = prepareCase(prefix)
  defer:
    try: removeDir(c.tempRoot)
    except CatchableError: discard
  writeFile(c.projectRoot / "reprobuild.nim", fixtureProvider)
  let outside = c.tempRoot / "outside"
  createDir(outside)
  let userBin = c.tempRoot / "user-bin"
  createDir(userBin)
  let rcPath = c.tempRoot / "hook.bash"
  writeFile(rcPath, "set +e\n" & renderHook(c))
  let streams = c.tempRoot / "streams"
  createDir(streams)
  let body =
    "set +e\n" &
    ". '" & rcPath & "'\n" &
    "printf 'PRE_PATH=%s\\n' \"$PATH\"\n" &
    "cd '" & c.projectRoot & "'\n" &
    "__repro_shell_hook 2>'" & streams / "activate.err" & "'\n" &
    "printf 'APPLIED=%s\\n' \"${__REPRO_APPLIED:-}\"\n" &
    "printf 'ACTIVE_PATH=%s\\n' \"$PATH\"\n" &
    (if editPath: "export PATH=\"$PATH:" & userBin & "\"\n" else: "") &
    "printf 'EDITED_PATH=%s\\n' \"$PATH\"\n" &
    "'" & c.reproBin & "' dev-env deactivate \"$__REPRO_ACTIVE_MANIFEST\" " &
      "--shell=bash >'" & streams / "direct.out" & "' 2>'" &
      streams / "direct.err" & "'\n" &
    "printf 'DIRECT_EXIT=%s\\n' \"$?\"\n" &
    "cd '" & outside & "'\n" &
    "__repro_shell_hook 2>'" & streams / "hook.err" & "'\n" &
    "printf 'FINAL_PATH=%s\\n' \"$PATH\"\n"
  let bodyPath = c.tempRoot / "body.sh"
  writeFile(bodyPath, body)
  let bash = findExe("bash")
  doAssert bash.len > 0, "bash not on PATH"
  let res = runShellSplit(shellCommand(@[bash, "--norc", "--noprofile",
    bodyPath], c.envFor().envEntries), c.tempRoot)
  doAssert res.code == 0, "bash scenario failed (" & $res.code & "):\n" &
    res.stdout & "\n--- stderr ---\n" & res.stderr
  result.output = res.stdout
  result.prePath = valueAfter(res.stdout, "PRE_PATH")
  result.applied = valueAfter(res.stdout, "APPLIED")
  result.activePath = valueAfter(res.stdout, "ACTIVE_PATH")
  result.editedPath = valueAfter(res.stdout, "EDITED_PATH")
  result.finalPath = valueAfter(res.stdout, "FINAL_PATH")
  result.directExit = parseInt(valueAfter(res.stdout, "DIRECT_EXIT"))
  result.directStdout = readFile(streams / "direct.out")
  result.directStderr = readFile(streams / "direct.err")
  result.hookStderr = readFile(streams / "hook.err")
  if result.applied.len == 0:
    echo "activation stderr:\n", readFile(streams / "activate.err")

proc pathEntries(p: string): seq[string] = p.split(':')

suite "e2e_dev_env_deactivate_keeps_a_shell_edit":
  when defined(linux) or defined(macosx):
    test "control: leaving an unedited project restores PATH silently":
      let s = runScenario("repro-deact-keep-edit-control", editPath = false)
      require s.applied.len > 0
      require s.activePath.endsWith(s.prePath)
      require s.activePath != s.prePath
      check s.finalPath == s.prePath
      check s.directExit == 0
      check s.directStderr.strip().len == 0
      check s.hookStderr.strip().len == 0

    test "leaving the project keeps a PATH entry the user appended inside it":
      let s = runScenario("repro-deact-keep-edit", editPath = true)
      # Setup: the activation really prepended to PATH, and the edit is
      # really in the shell before it leaves.
      require s.applied.len > 0
      require s.activePath != s.prePath
      let userBin = s.editedPath.pathEntries[^1]
      require userBin.endsWith("user-bin")
      require userBin notin s.prePath.pathEntries
      if userBin notin s.finalPath.pathEntries:
        echo "deactivate exit: ", s.directExit
        echo "deactivate stdout: ", s.directStdout.strip()
        echo "deactivate stderr: <", s.directStderr.strip(), ">"
        echo "hook stderr on cd out: <", s.hookStderr.strip(), ">"
        echo "PATH after leaving == pre-activation PATH: ",
          s.finalPath == s.prePath
      # The property: the user's edit is not rolled back ...
      check userBin in s.finalPath.pathEntries
      # ... and the deactivation says why it left PATH alone.
      check s.directStderr.strip().len > 0
      check s.hookStderr.strip().len > 0
