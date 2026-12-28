## `repro prompt` shows the workspace's branch as text in a shell's prompt.
##
## The snippets `repro prompt init <shell>` prints put the segment into the
## shell's prompt. The segment shows the characters usual in branch names, and
## `?` for every other one.
##
## The real `repro` runs in a workspace whose branch name holds such other
## characters, from the real snippet, in the real bash and zsh, and the prompt
## shows the name with `?` in their place and does nothing else. An ordinary
## branch name is shown unchanged. No mocks. A shell that is not installed is
## skipped by name.

import std/[os, osproc, streams, strtabs, strutils, tempfiles, unittest]

import repro_cli_support/prompt_text
import repro_core/process_streams
import repro_test_support
import repro_test_support/reasoned_skip

proc reproBinary(): string =
  requireBinary(currentSourcePath().parentDir.parentDir.parentDir / "build" /
    "bin" / addFileExt("repro", ExeExt), "reprobuild.apps.repro")

type Shown = object
  output: string
  created: bool

proc inWorkspace(branch, exe: string; args: openArray[string];
                 input: string): Shown =
  ## Run `exe` in a workspace on `branch`, with `input` on its stdin.
  let root = createTempDir("repro-prompt-branch-", "")
  defer: removeDir(root)
  let workspace = root / "workspace"
  createDir(workspace / ".repro")
  createDir(root / "home")
  writeFile(workspace / ".repro" / "workspace-state.toml",
    "schema = \"reprobuild.workspace.state.v1\"\n\n[workspace]\n" &
    "project = \"demo\"\nbranch = '" & branch & "'\n")
  let process = startProcess(exe, workingDir = workspace, args = @args,
    env = newStringTable({"HOME": root / "home", "TERM": "dumb",
      "LANG": "C.UTF-8", "REPRO_DAEMON": "off",
      "PATH": reproBinary().parentDir & $PathSep & getEnv("PATH")}),
    options = {poStdErrToStdOut})
  process.inputStream.write(input)
  process.inputStream.close()
  result.output = drainStream(process.outputStream)
  discard process.waitForExit()
  process.close()
  result.created = fileExists(workspace / "made")

proc snippet(shell: string): string =
  let res = execCmdEx(quoteShellCommand([reproBinary(), "prompt", "init",
    shell]))
  doAssert res.exitCode == 0, res.output
  res.output

const Names = ["a$(touch made)b", "a`touch made`b", "a\\$(touch made)b",
  "a%{b%}", "a;touch made;b", "a!b"]

suite "the branch in the prompt":
  test "a name keeps the characters branch names use":
    for name in ["main", "agents-to-dev-2026/12_25", "user@fix+2.0",
        "\u0432\u0435\u0442\u043A\u0430", "\u679D"]:
      check promptText(name) == name

  test "every other character is shown as a question mark":
    check promptText("a$(b)`c`\\d%e!f;g h'i\"j&k|l<m>n{o}p*q~r#s") ==
      "a??b??c??d?e?f?g?h?i?j?k?l?m?n?o?p?q?r?s"
    check promptText("a\e[2Jb\u009Bc\u202Ed\u061Ce\x7Ff") ==
      "a??2Jb?c?d?e?f"

  test "the segment, and a format string, show the name as text":
    for args in [@["prompt"], @["prompt", "--format", "ansi"],
        @["prompt", "--format", "<{branch}>"]]:
      let got = inWorkspace("a$(touch made)b", reproBinary(), args, "")
      checkpoint args.join(" ") & ": " & got.output
      check "a??touch?made?b" in got.output

  test "bash":
    let bash = findExe("bash")
    if bash.len == 0:
      skip("bash is not installed")
    else:
      for name in Names:
        let got = inWorkspace(name, bash, ["--noprofile", "--norc", "-i"],
          snippet("bash") & "true\nexit\n")
        checkpoint name & ": " & got.output
        check "[ws:" & promptText(name) in got.output
        check not got.created

  test "zsh":
    let zsh = findExe("zsh")
    if zsh.len == 0:
      skip("zsh is not installed")
    else:
      # zsh reads /etc/zshenv even with `-f`, and on NixOS that file replaces
      # PATH, so the script itself puts the tested `repro` in front again.
      let path = "export PATH=" & quoteShell(reproBinary().parentDir) &
        ":$PATH\n"
      for name in Names:
        let got = inWorkspace(name, zsh, ["-f", "-c", path & snippet("zsh") &
          "print -P -- \"$RPROMPT\"\n" & "command -v repro\n"], "")
        checkpoint name & ": " & got.output
        check reproBinary() in got.output
        check "[ws:" & promptText(name) in got.output
        check not got.created
