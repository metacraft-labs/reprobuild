## **A managed `pre-push` hook that finds no `repro` says so, and names where
## it looked.**
##
## The generated `pre-push.repro-managed` body resolves its interpreter in
## three steps (`find_repro_cmd`): `$REPROBUILD_REPRO` when it is set, the
## build that installed the body while it is still executable, then the first
## `repro` on `PATH`. When none of them yields a `repro`, nothing has been
## probed, so no protocol can have mismatched. The body used to fall through
## to its last line all the same:
##
##     repro hooks: hook protocol mismatch; run `repro hooks ensure --vcs <repo>` and retry
##
## a diagnosis of a probe that never ran, and a remedy naming the very command
## the hook had just failed to find. A push from a shell without `repro` on
## `PATH` printed it, and the operator was sent to a command that cannot run
## there.
##
## ## What is asserted
##
## The body this build writes is run by the real `sh` from a real Git
## checkout, with a `PATH` from which every directory holding a `repro` has
## been removed and with the dispatcher's protocol variable set as the
## dispatcher sets it, so the missing `repro` is the only thing wrong:
##
##   1. nothing resolves (`REPROBUILD_REPRO` unset, the installing build gone,
##      no `repro` on `PATH`): the push is refused; the message says no
##      `repro` was found, names each place it looked, and offers the dev
##      shell and `REPROBUILD_REPRO` as the way out. It says nothing about a
##      protocol and does not tell the operator to run `repro hooks ensure`;
##   2. `REPROBUILD_REPRO` set to a path that is not executable: the message
##      names that variable and its value, as ONE word of the hook's shell
##      (the path has a space), and does not claim to have searched `PATH`,
##      which a set `REPROBUILD_REPRO` never falls through to;
##   3. the build that generated the body is still executable: the message
##      offers `REPROBUILD_REPRO=<that build> git push`, and that command
##      split by `sh` names the build as one word;
##   4. controls: with `REPROBUILD_REPRO` naming a `repro` that answers the
##      handshake, the same body in the same environment dispatches and
##      exits 0; run without the dispatcher's protocol, it still prints the
##      protocol-mismatch remedy, which belongs to that arm.
##
## ## Mutations
##
##   * restore the old fall-through line ⇒ RED on (1), (2) and (3);
##   * name only `PATH` in the message ⇒ RED on (1) and (2);
##   * print the `REPROBUILD_REPRO` value bare ⇒ RED on (2);
##   * drop the protocol check from the resolved arm ⇒ RED on (4).
##
## Test-double policy: one STUB `repro` for (3) and (4). It answers the
## contract probe and `hooks dispatch` with status 0 and nothing else; only
## its presence or absence is under test, never what it says. The hook body,
## `git` and `sh` are real.
##
## Hermetic: one ``createTempDir``, no network, no `repro` build needed.

import std/[os, osproc, strtabs, strutils, tempfiles, unittest]

import repro_cli_support
import repro_cli_support/push_hook_protocol
import repro_core/remedy_words

proc pathWithoutRepro(): string =
  ## This process's `PATH` minus every directory that holds a `repro`, so the
  ## hook's `command -v repro` finds none while `git`, `sh` and the text
  ## tools the body uses are still found.
  var kept: seq[string]
  for dir in getEnv("PATH").split(PathSep):
    if dir.len == 0:
      continue
    if fileExists(dir / addFileExt("repro", ExeExt)):
      continue
    kept.add(dir)
  kept.join($PathSep)

proc hookEnv(overrides: openArray[(string, string)];
             dropped: openArray[string] = []): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  for name, value in envPairs():
    result[name] = value
  for name in ["REPROBUILD_REPRO", HookCapabilityEnv,
               HookDispatcherProtocolEnv]:
    if result.hasKey(name):
      result.del(name)
  for name in dropped:
    if result.hasKey(name):
      result.del(name)
  result["PATH"] = pathWithoutRepro()
  for (name, value) in overrides:
    result[name] = value

proc runBody(sh, body, repo: string; env: StringTableRef):
    tuple[output: string; exitCode: int] =
  ## Runs ``body`` as `git push` would after the dispatcher: `<remote> <url>`
  ## as arguments, one ref line on stdin.
  let script = repo / ".." / "pre-push.repro-managed"
  writeFile(script, body)
  inclFilePermissions(script, {fpUserExec})
  execCmdEx(quoteShell(sh) & " " & quoteShell(script) & " origin " &
    quoteShell(repo / ".." / "origin.git"),
    options = {poStdErrToStdOut}, env = env, workingDir = repo,
    input = "refs/heads/main " & "1".repeat(40) & " refs/heads/main " &
      "0".repeat(40) & "\n")

proc shellWords(sh, command: string): seq[string] =
  ## The words `sh` makes of ``command``: what a paste passes to a program.
  let res = execCmdEx(quoteShell(sh) & " -c " & quoteShell(
    "set -- " & command & "; for w; do printf '%s\\n' \"$w\"; done"))
  checkpoint("sh words of [" & command & "] (exit " & $res.exitCode & "):\n" &
    res.output)
  if res.exitCode != 0:
    return @["<sh could not parse the command>"]
  res.output.strip(leading = false, chars = {'\n', '\r'}).splitLines()

proc writeStub(path: string) =
  ## A `repro` that confirms the contract probe and dispatches nothing.
  writeFile(path, "#!/bin/sh\nexit 0\n")
  inclFilePermissions(path, {fpUserExec, fpGroupExec, fpOthersExec})

proc checkNoReproMessage(output: string) =
  ## What every "no `repro` was found" refusal holds, whichever step failed.
  check "hook protocol mismatch" notin output
  check "hooks ensure" notin output
  check "no repro was found" in output
  check "dev shell" in output
  check "REPROBUILD_REPRO=" in output

suite "managed pre-push names a missing repro":

  test "t_managed_pre_push_names_missing_repro":
    let sh = findExe("sh")
    let git = findExe("git")
    if sh.len == 0 or git.len == 0:
      skip()
    else:
      let scratch = createTempDir("pre-push-no-repro-", "")
      defer: removeDir(scratch)
      let repo = scratch / "repo"
      createDir(repo)
      let init = execCmdEx(quoteShell(git) & " init -q " & quoteShell(repo))
      check init.exitCode == 0
      let root = execCmdEx(quoteShell(git) & " -C " & quoteShell(repo) &
        " rev-parse --show-toplevel").output.strip()
      let goneBuild = scratch / "gone" / "repro"
      let protocol = [(HookDispatcherProtocolEnv, "2")]

      # ---- (1) nothing resolves ------------------------------------------
      # The body as `ensure` writes it when the installing build is the
      # author, after that build was deleted (a collected store path).
      let installedBody = managedHookBodyWrittenBy("pre-push", goneBuild)
        .replace(ManagedHookInstallingBuildAssignment & "''\n",
          ManagedHookInstallingBuildAssignment & quoteShell(goneBuild) & "\n")
      check (ManagedHookInstallingBuildAssignment & quoteShell(goneBuild)) in
        installedBody
      let nothing = runBody(sh, installedBody, repo, hookEnv(protocol))
      checkpoint("(1) nothing resolves:\n" & nothing.output)
      check nothing.exitCode != 0
      checkNoReproMessage(nothing.output)
      check "REPROBUILD_REPRO is not set" in nothing.output
      check ("the build that installed this hook, " &
        remedyPathWord(goneBuild) & ", is not executable") in nothing.output
      check "no repro on PATH" in nothing.output

      # ---- (2) REPROBUILD_REPRO names something that is not a repro --------
      let notThere = scratch / "no such" / "repro"
      let configured = runBody(sh, installedBody, repo,
        hookEnv(@protocol & @[("REPROBUILD_REPRO", notThere)]))
      checkpoint("(2) REPROBUILD_REPRO not executable:\n" & configured.output)
      check configured.exitCode != 0
      checkNoReproMessage(configured.output)
      let setAt = configured.output.find("REPROBUILD_REPRO is set to `")
      check setAt >= 0
      if setAt >= 0:
        let rest = configured.output[setAt +
          "REPROBUILD_REPRO is set to `".len .. ^1]
        let word = rest[0 ..< max(rest.find('`'), 0)]
        check shellWords(sh, word) == @[notThere]
      check "no repro on PATH" notin configured.output

      # ---- (3) the generating build is still there --------------------------
      let toolDir = scratch / "tool dir"
      createDir(toolDir)
      let author = toolDir / "repro"
      writeStub(author)
      let freshBody = managedHookBodyWrittenBy("pre-push", author)
      let escape = runBody(sh, freshBody, repo, hookEnv(protocol))
      checkpoint("(3) the author is executable:\n" & escape.output)
      check escape.exitCode != 0
      checkNoReproMessage(escape.output)
      var hatch = ""
      for line in escape.output.splitLines():
        let at = line.find("REPROBUILD_REPRO=")
        if at >= 0 and line.strip().endsWith(" git push"):
          hatch = line[at .. ^1].strip()
      check hatch.len > 0
      check shellWords(sh, hatch) ==
        @["REPROBUILD_REPRO=" & author, "git", "push"]

      # ---- (4) controls -----------------------------------------------------
      let resolved = runBody(sh, freshBody, repo,
        hookEnv(@protocol & @[("REPROBUILD_REPRO", author)]))
      checkpoint("(4) REPROBUILD_REPRO resolves:\n" & resolved.output)
      check resolved.exitCode == 0
      check "no repro was found" notin resolved.output
      let direct = runBody(sh, freshBody, repo,
        hookEnv([("REPROBUILD_REPRO", author)]))
      checkpoint("(4) resolved, no dispatcher protocol:\n" & direct.output)
      check direct.exitCode != 0
      check "hook protocol mismatch" in direct.output
      check ("hooks ensure --vcs " & remedyPathWord(root)) in direct.output
