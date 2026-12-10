## A prompt inside an already-active project picks up an edit to a key
## input.
##
## Property: while the shell stays inside an activated project, each
## prompt runs the activation key check, so an edit to the project file
## or to a watched path takes effect on the next prompt — the user does
## not have to leave the project and re-enter it.
##
## Scenario, end to end through the real shell hook and the real
## ``build/bin/repro`` (normal, non-frozen activation):
##
##   1. Render ``repro shell hook bash --repro-bin build/bin/repro`` and
##      source it into ``bash``.
##   2. ``cd`` into a fixture project whose dev-env sets ``FOO=1``; run
##      one prompt (``__repro_shell_hook``).
##   3. Without leaving the project, edit a key input:
##        * case 1: the project file (``FOO`` "1" -> "2");
##        * case 2: a watched path (create ``flake.lock``), which changes
##          the activation key but no exported value.
##   4. Run one more prompt and read the environment.
##
## Assertions: case 1 — ``FOO`` is ``2`` after the prompt; case 2 — the
## applied activation key (``__REPRO_APPLIED``) changed after the prompt.
##
## Control (per case): in the same shell, right after the edit, run the
## command the prompt would run — ``repro dev-env export bash
## --project-root "$PWD"`` with the shell's own markers — and evaluate its
## output in a subshell. It reports the edit (``FOO=2`` / a new key), so
## the key check itself notices the edit and a red result can only come
## from the prompt not reaching it.
##
## Edits are followed by a pause longer than the activation's 2 s
## settle window, so the result does not depend on the "unsettled" key.
##
## Mocks: none. Real fixture project, real provider compile, real hook,
## real ``build/bin/repro``. The hook is rendered with ``--repro-bin
## build/bin/repro`` instead of the counting shim because the assertions
## read the environment, not a spawn count.

import std/[os, strutils, unittest]

import repro_test_support
import dev_env_export_helper

proc fixtureProvider(foo: string): string =
  "import std/strutils\n" &
  "import repro_project_dsl\n\n" &
  "package fixture:\n" &
  "  devEnv:\n" &
  "    activity \"default\"\n" &
  "    setEnv \"FOO\", \"" & foo & "\"\n" &
  "    setEnv \"AUX_VALUE\", readDevEnvFile(\"dev-env-value.txt\").strip()\n"

type EditKind = enum ekProjectFile, ekWatchedPath

type Scenario = object
  output: string
  fooBefore, fooAfter, fooDirect: string
  appliedBefore, appliedAfter, appliedDirect: string
  rootAfter: string

proc valueAfter(text, key: string): string =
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

proc runScenario(prefix: string; edit: EditKind): Scenario =
  let c = prepareCase(prefix)
  defer:
    try: removeDir(c.tempRoot)
    except CatchableError: discard
  writeFile(c.projectRoot / "reprobuild.nim", fixtureProvider("1"))
  let rcPath = c.tempRoot / "hook.bash"
  writeFile(rcPath, "set +e\n" & renderHook(c))
  let editCmd =
    case edit
    of ekProjectFile:
      "sed -i 's/setEnv \"FOO\", \"1\"/setEnv \"FOO\", \"2\"/' reprobuild.nim\n" &
      "grep -q '\"FOO\", \"2\"' reprobuild.nim || echo 'EDIT_FAILED=1'\n"
    of ekWatchedPath:
      "printf '{\"nodes\":{},\"version\":7}\\n' > flake.lock\n"
  let body =
    "set +e\n" &
    ". '" & rcPath & "'\n" &
    "snap() { printf '%s_FOO=%s\\n%s_APPLIED=%s\\n%s_ROOT=%s\\n' " &
      "\"$1\" \"${FOO:-}\" \"$1\" \"${__REPRO_APPLIED:-}\" " &
      "\"$1\" \"${__REPRO_PROJECT_ROOT:-}\"; }\n" &
    "sleep 2.2\n" &
    "cd '" & c.projectRoot & "'\n" &
    "__repro_shell_hook 2>>'" & c.tempRoot / "prompts.err" & "'\n" &
    "snap BEFORE\n" &
    editCmd &
    "sleep 2.2\n" &
    # Control: what the prompt's own key check would say about the edit.
    "__direct=$('" & c.reproBin & "' dev-env export bash --project-root " &
      "\"$PWD\" 2>>'" & c.tempRoot / "direct.err" & "')\n" &
    "( eval \"$__direct\"; snap DIRECT )\n" &
    # The adversarial step: one more prompt, still inside the project.
    "__repro_shell_hook 2>>'" & c.tempRoot / "prompts.err" & "'\n" &
    "snap AFTER\n"
  let bodyPath = c.tempRoot / "body.sh"
  writeFile(bodyPath, body)
  let bash = findExe("bash")
  doAssert bash.len > 0, "bash not on PATH"
  let res = runShellSplit(shellCommand(@[bash, "--norc", "--noprofile",
    bodyPath], c.envFor().envEntries), c.tempRoot)
  doAssert res.code == 0, "bash scenario failed (" & $res.code & "):\n" &
    res.stdout & "\n--- stderr ---\n" & res.stderr
  doAssert "EDIT_FAILED" notin res.stdout, "fixture edit did not apply"
  result.output = res.stdout
  result.fooBefore = valueAfter(res.stdout, "BEFORE_FOO")
  result.fooDirect = valueAfter(res.stdout, "DIRECT_FOO")
  result.fooAfter = valueAfter(res.stdout, "AFTER_FOO")
  result.appliedBefore = valueAfter(res.stdout, "BEFORE_APPLIED")
  result.appliedDirect = valueAfter(res.stdout, "DIRECT_APPLIED")
  result.appliedAfter = valueAfter(res.stdout, "AFTER_APPLIED")
  result.rootAfter = valueAfter(res.stdout, "AFTER_ROOT")
  if result.appliedBefore.len == 0:
    echo "prompt stderr:\n", readFile(c.tempRoot / "prompts.err")

suite "e2e_shell_hook_prompt_inside_active_project":
  when defined(linux) or defined(macosx):
    test "a prompt inside the active project picks up a project-file edit":
      let s = runScenario("repro-hook-prompt-edit-project", ekProjectFile)
      # Setup: the first prompt activated the project with FOO=1.
      require s.appliedBefore.len > 0
      require s.fooBefore == "1"
      # Control: the key check sees the edit when it is asked.
      require s.fooDirect == "2"
      echo "FOO before edit: ", s.fooBefore, "; export run directly after edit: ",
        s.fooDirect, "; after the next prompt: ", s.fooAfter
      # The property: the next prompt picks up the edit.
      check s.fooAfter == "2"

    test "a prompt inside the active project picks up a watched-path edit":
      let s = runScenario("repro-hook-prompt-edit-watched", ekWatchedPath)
      require s.appliedBefore.len > 0
      require s.fooBefore == "1"
      # Control: creating the watched flake.lock changes the activation key.
      require s.appliedDirect.len > 0
      require s.appliedDirect != s.appliedBefore
      echo "applied key before edit: ", s.appliedBefore,
        "; export run directly after edit: ", s.appliedDirect,
        "; after the next prompt: ", s.appliedAfter
      # The property: the next prompt re-checks and applies the new key.
      check s.appliedAfter == s.appliedDirect
