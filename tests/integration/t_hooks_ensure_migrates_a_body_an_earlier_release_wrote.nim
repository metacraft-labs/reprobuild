## ``repro hooks ensure`` migrates a managed body an earlier release wrote,
## without ``--re-anchor``, and still refuses every other foreign body.
##
## Re-anchoring is explicit; migrating a body an earlier release wrote is not
## (``docs/user-guide/workspace-locking.md``).
## Before the fix, plain ``ensure`` refused every body whose token this build
## does not generate, older or newer alike, so a consumer whose pin moved past
## a release that changed a hook body could migrate only by passing
## ``--re-anchor`` -- which no shell-entry caller may pass.
##
## The known set is the per-release records compiled into the build
## (``libs/repro_cli_support/src/repro_cli_support/managed_hook_release_contracts.txt``,
## written by the release step and rebuilt from each tag by
## ``scripts/release/managed_hook_release_records.sh check``). This test reads
## the same file to pick a token an earlier release generated, so it uses a
## REAL release's token, not one invented for the test.
##
## Arms:
##
##   (A) MIGRATION. The installed body demands an earlier release's token.
##       Plain ``ensure --vcs`` replaces it with this build's body, reports
##       ``migrated-older-body`` naming that release (JSON ``migratedFrom`` and
##       a stderr line), and exits 0.
##   (B) CONTROL. The same body with a well-formed token that no record holds
##       is left byte-for-byte, reported ``refused-foreign-contract``, and the
##       command exits non-zero. Without this arm (A) would pass for a build
##       that replaces every foreign body, which is the defect the 2026-11-16
##       refusal fixed.
##   (C) THE GUARD STILL APPLIES. With the old body back, the runner the new
##       body would resolve (``REPROBUILD_REPRO``) services the OLD token and
##       not this build's: the migration is refused and nothing is written.
##   (D) SHELL ENTRY. The single-repo form the dev shell's ``.envrc`` block
##       runs (``hooks ensure --vcs <repo>``, no flags) migrates too.
##
## The runner in (C) is a STUB, justified as in
## ``t_hooks_ensure_refuses_to_strand_a_hook_the_runner_can_service``: a
## second real build that services exactly the old token cannot be produced
## hermetically, and the stub answers the handshake by comparing tokens, which
## is all a real build does. Git, the hooks, the real binary and ``ensure``
## are real.
##
## Hermetic: one ``createTempDir``, local bares only, no network.
## Skip rule: ``git`` missing on PATH.

import std/[json, os, osproc, strutils, tempfiles, unittest]

import repro_test_support/reasoned_skip

import repro_cli_support/managed_hook_releases
import repro_test_support

proc q(value: string): string = quoteShell(value)
proc qsh(value: string): string = quoteShellPosix(value)

proc runCmd(command: string; cwd = ""): tuple[code: int; output: string] =
  let res = execCmdEx(command, workingDir = cwd,
    options = {poStdErrToStdOut, poUsePath})
  (code: res.exitCode, output: res.output)

proc requireGit(command: string; cwd = ""): string =
  let res = runCmd(command, cwd)
  if res.code != 0:
    checkpoint("command failed: " & command & "\nexit=" & $res.code &
      "\n" & res.output)
    quit 1
  res.output

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

proc reproBinary(): string =
  requireBinary(repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt),
    "reprobuild.apps.repro")

proc recordsPath(): string =
  repoRoot() / "libs" / "repro_cli_support" / "src" / "repro_cli_support" /
    "managed_hook_release_contracts.txt"

const projectToml = """
schema = "reprobuild.workspace.project.v1"

[project]
name = "lib-a"

[[remote]]
name = "lib-a-origin"
fetch = "LIB_A_URL"

includes = [
  "repos/lib-a.toml",
]
"""

const libAFragmentToml = """
schema = "reprobuild.workspace.repo.v2"

[repo]
name = "lib-a"
path = "lib-a"
remote = "lib-a-origin"
mainline = "main"
"""

const contractFlag = "--hook-contract="

proc seedOrigin(gitBin, originPath, seedPath: string) =
  discard requireGit(q(gitBin) & " init --bare -b main " & q(originPath))
  discard requireGit(q(gitBin) & " init -b main " & q(seedPath))
  discard requireGit(q(gitBin) & " -C " & q(seedPath) &
    " config user.email tester@example.invalid")
  discard requireGit(q(gitBin) & " -C " & q(seedPath) &
    " config user.name \"Migration Tester\"")
  writeFile(seedPath / "README.md", "migration fixture\n")
  discard requireGit(q(gitBin) & " -C " & q(seedPath) & " add README.md")
  discard requireGit(q(gitBin) & " -C " & q(seedPath) & " commit -m fixture")
  discard requireGit(q(gitBin) & " -C " & q(seedPath) & " remote add origin " &
    q(originPath))
  discard requireGit(q(gitBin) & " -C " & q(seedPath) & " push origin main")

proc writeTokenStub(path, servicedToken: string) =
  ## A ``repro`` that confirms exactly ONE contract token and answers 3 for
  ## any other, as a sibling build does.
  writeFile(path,
    "#!/usr/bin/env sh\n" &
    "if [ \"${1:-}\" = \"hooks\" ] && [ \"${2:-}\" = \"protocol\" ]; then\n" &
    "  for arg in \"$@\"; do\n" &
    "    case \"$arg\" in\n" &
    "      --hook-contract=" & qsh(servicedToken) & ") echo 2; exit 0 ;;\n" &
    "      --hook-contract=*)\n" &
    "        echo 'repro hooks: this build generates a different body' >&2\n" &
    "        exit 3\n" &
    "        ;;\n" &
    "    esac\n" &
    "  done\n" &
    "  echo 2\n" &
    "  exit 0\n" &
    "fi\n" &
    "if [ \"${1:-}\" = \"--version\" ]; then echo 'repro 0.2.0'; exit 0; fi\n" &
    "exit 0\n")
  inclFilePermissions(path, {fpUserExec, fpGroupExec, fpOthersExec})

proc installedToken(managed: string): string =
  let body = readFile(managed)
  let at = body.find(contractFlag)
  if at < 0:
    return ""
  let rest = body[(at + contractFlag.len) .. ^1]
  var i = 0
  while i < rest.len and (rest[i] in {'a' .. 'z', 'A' .. 'Z', '0' .. '9'} or
      rest[i] in {'.', '-', '_'}):
    inc i
  rest[0 ..< i]

proc entryOf(output, hookName: string): JsonNode =
  ## The ``--json`` report's entry for ``hookName``, or nil.
  let brace = output.find('{')
  if brace < 0:
    return nil
  var report: JsonNode
  try:
    report = parseJson(output[brace .. ^1])
  except CatchableError:
    return nil
  if "entries" notin report:
    return nil
  for entry in report["entries"]:
    if entry.hasKey("hook") and entry["hook"].getStr() == hookName:
      return entry
  nil

proc outcomeOf(output, hookName: string): string =
  let entry = entryOf(output, hookName)
  if entry.isNil: "" else: entry["outcome"].getStr()

type
  Fixture = object
    scratch: string
    workspaceRoot: string
    repoPath: string
    reproBin: string

proc setupFixture(gitBin: string): Fixture =
  result.scratch = createTempDir("repro-hook-migrate-", "")
  result.reproBin = reproBinary()
  let origin = result.scratch / "origin-lib-a.git"
  seedOrigin(gitBin, origin, result.scratch / "seed-lib-a")
  result.workspaceRoot = result.scratch / "workspace"
  createDir(result.workspaceRoot)
  createDir(result.workspaceRoot / ".repro")
  createDir(result.workspaceRoot / "projects")
  createDir(result.workspaceRoot / "repos")
  writeFile(result.workspaceRoot / "projects" / "lib-a.toml",
    projectToml.replace("LIB_A_URL", fileUrl(origin)))
  writeFile(result.workspaceRoot / "repos" / "lib-a.toml", libAFragmentToml)
  result.repoPath = result.workspaceRoot / "lib-a"
  discard requireGit(q(gitBin) & " clone " & q(fileUrl(origin)) & " " &
    q(result.repoPath))

proc ensureHooks(fx: Fixture; runner = ""): CmdResult =
  ## Plain ``ensure --vcs`` over the workspace: never ``--re-anchor``.
  var env: seq[tuple[name, value: string]]
  if runner.len > 0:
    env.add((name: "REPROBUILD_REPRO", value: runner))
  runShell(shellCommand(@[fx.reproBin, "hooks", "ensure", "--vcs", "--json",
    "--workspace-root=" & fx.workspaceRoot], env))

suite "hooks ensure migrates a body an earlier release wrote":

  test "t_hooks_ensure_migrates_a_body_an_earlier_release_wrote":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; this case needs a real repository for " &
        "`hooks ensure` to install a managed hook into")
    else:
      let fx = setupFixture(gitBin)
      defer: removeDir(fx.scratch)

      let initial = ensureHooks(fx)
      checkpoint("first ensure:\n" & initial.output)
      check initial.code == 0

      # An earlier release's token for some hook, different from the token
      # this build writes for it. Read from the records the build compiled in.
      let parsed = parseReleaseContractRecords(readFile(recordsPath()))
      check parsed.errors.len == 0
      check parsed.records.len > 0
      var hookName, oldToken, realToken = ""
      for r in parsed.records:
        let managedPath = fx.repoPath / ".git" / "hooks" /
          (r.hook & ".repro-managed")
        if not fileExists(managedPath):
          continue
        let mine = installedToken(managedPath)
        if mine.len > 0 and r.contract != mine:
          hookName = r.hook
          oldToken = r.contract
          realToken = mine
          break
      checkpoint("hook: " & hookName & "; earlier release's token: " &
        oldToken & "; this build's: " & realToken)
      require hookName.len > 0
      # The releases that generated it, by version, as the report must name.
      var first, last = ""
      for r in parsed.records:
        if r.contract == oldToken:
          if first.len == 0 or cmpRelease(r.release, first) < 0: first = r.release
          if last.len == 0 or cmpRelease(r.release, last) > 0: last = r.release
      check first.len > 0
      let managed = fx.repoPath / ".git" / "hooks" / (hookName & ".repro-managed")
      let canonical = readFile(managed)
      let olderBody = canonical.replace(realToken, oldToken)
      check olderBody != canonical

      # ---- (A) MIGRATION -------------------------------------------------
      writeFile(managed, olderBody)
      let migrated = ensureHooks(fx)
      checkpoint("(A) plain ensure over an earlier release's body:\n" &
        migrated.output)
      check migrated.code == 0
      check outcomeOf(migrated.output, hookName) == "migrated-older-body"
      let entry = entryOf(migrated.output, hookName)
      check not entry.isNil
      if not entry.isNil:
        check entry.hasKey("migratedFrom")
        check first in entry{"migratedFrom"}.getStr()
        check last in entry{"migratedFrom"}.getStr()
      check readFile(managed) == canonical
      check installedToken(managed) == realToken
      # Said on stderr too, with the release named.
      check (hookName & ": migrated-older-body") in migrated.output
      check ("reprobuild " & first) in migrated.output

      # ---- (B) CONTROL: a token in no record -----------------------------
      let unknownToken = "reprobuild.managed-hook.v1." & hookName &
        ".0123456789abcdef"
      for r in parsed.records:
        check r.contract != unknownToken
      let foreignBody = canonical.replace(realToken, unknownToken)
      writeFile(managed, foreignBody)
      let refused = ensureHooks(fx)
      checkpoint("(B) plain ensure over an unknown body:\n" & refused.output)
      check refused.code != 0
      check outcomeOf(refused.output, hookName) == "refused-foreign-contract"
      check readFile(managed) == foreignBody

      # ---- (C) THE WRITER-VERSUS-RUNNER GUARD STILL APPLIES --------------
      writeFile(managed, olderBody)
      let oldOnly = fx.scratch / "runner-services-old"
      writeTokenStub(oldOnly, oldToken)
      let guarded = ensureHooks(fx, oldOnly)
      checkpoint("(C) migration under writer/runner skew:\n" & guarded.output)
      check guarded.code != 0
      check oldOnly in guarded.output
      check readFile(managed) == olderBody

      # ---- (D) SHELL ENTRY: the single-repo form -------------------------
      let single = runShell(shellCommand(@[fx.reproBin, "hooks", "ensure",
        "--vcs", fx.repoPath]))
      checkpoint("(D) single-repo ensure:\n" & single.output)
      check single.code == 0
      check (hookName & ": migrated-older-body") in single.output
      check readFile(managed) == canonical
