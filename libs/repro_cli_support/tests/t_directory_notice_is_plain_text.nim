## The notice for a directory nobody has allowed treats its path as text.
##
## The shell hook evaluates what `repro dev-env export` prints, also for a
## directory that is not allowed yet, so a path must reach the shell as a
## literal whatever characters it holds.
##
## Each case evaluates the emitted text in the real shell, in an empty
## directory of its own, and checks three things: `__REPRO_WARNED` holds the
## path byte for byte, the notice shows the path, and nothing was created in
## that directory. A shell that is not installed is skipped by name.

import std/[os, osproc, sequtils, streams, strtabs, strutils, tempfiles,
  unittest]

import repro_cli_support/dev_env_shell_export
import repro_core/process_streams
import repro_test_support/reasoned_skip

const Names = [
  "plain",
  "with space",
  "dollar $HOME ${HOME} $env:PATH",
  "command $(echo x > made)",
  "backquote `echo x > made`",
  "double \" ; echo x > made ; \"",
  "single ' ; echo x > made ; '",
  "backslash \\' ; echo x > made ; \\",
  "typographic \u2018 ; echo x > made ; \u2019",
  "typographic \u201A ; echo x > made ; \u201B",
  "fish (echo x > made)",
  "percent %s %n {0}",
  "newline \n echo x > made \n",
  "semicolon ; echo x > made ;",
  "and && echo x > made & echo x > made | cat",
  "cyrillic \u0451 ; echo x > made ; \u0452",
]

proc shown(path: string): string =
  ## The path as the notice prints it: control characters become `?`.
  path.replace('\n', '?')

type Evaluated = object
  value, notice: string
  created: seq[string]

proc evaluate(exe: string; args: openArray[string]; script: string;
              locale = ""): Evaluated =
  ## Run `script`, which prints the variable to stdout, in an empty directory.
  let dir = createTempDir("repro-notice-", "")
  defer: removeDir(dir)
  let env = newStringTable({"HOME": dir, "PATH": getEnv("PATH"),
    "XDG_CONFIG_HOME": dir / "none", "TMPDIR": dir / "none"})
  if locale.len > 0:
    env["LC_ALL"] = locale
    env["LOCPATH"] = getEnv("LOCPATH")
  let process = startProcess(exe, workingDir = dir,
    args = @args & @[script], env = env, options = {})
  process.inputStream.close()
  result.value = drainStream(process.outputStream)
  result.notice = drainStream(process.errorStream)
  discard process.waitForExit()
  process.close()
  for kind, path in walkDir(dir, relative = true):
    # A shell may leave its own configuration directory behind.
    if path notin [".config", ".local", ".cache", "none"]:
      result.created.add(path)

proc doubleByteLocales(): seq[string] =
  ## The installed locales in which 0x5C can end a character.
  for (name, charmap) in {"ja_JP.sjis": "SHIFT_JIS", "zh_CN.gbk": "GBK",
      "zh_TW.big5": "BIG5"}:
    let res = execCmdEx("locale charmap", env = newStringTable({
      "PATH": getEnv("PATH"), "LC_ALL": name, "LOCPATH": getEnv("LOCPATH")}))
    if res.output.strip().endsWith(charmap):
      result.add(name)

template everyNameIsText(shell: ShellKind; exe: string;
                         arguments: openArray[string]; show: string) =
  let program = findExe(exe)
  if program.len == 0:
    skip(exe & " is not installed")
  else:
    for name in Names:
      let path = "/work/" & name
      checkpoint exe & ": " & path
      let got = evaluate(program, arguments,
        formatDirectoryNotAllowed(shell, path) & show)
      check got.value == path
      check path.shown in got.notice
      check "is not allowed/trusted" in got.notice
      check got.created == newSeq[string]()

suite "the notice for a directory that is not allowed":
  test "bash":
    everyNameIsText(skBash, "bash", ["--noprofile", "--norc", "-c"],
      "printf %s \"$__REPRO_WARNED\"")
    check formatDirectoryNotAllowed(skBash, "/a").startsWith("printf")

  test "zsh":
    everyNameIsText(skZsh, "zsh", ["-f", "-c"],
      "printf %s \"$__REPRO_WARNED\"")
    check formatDirectoryNotAllowed(skZsh, "/a").startsWith("printf")

  test "fish":
    everyNameIsText(skFish, "fish", ["--no-config", "-c"],
      "printf %s \"$__REPRO_WARNED\"")
    check formatDirectoryNotAllowed(skFish, "/a").startsWith("printf")

  test "fish in a locale whose characters can end in a backslash byte":
    let program = findExe("fish")
    let locales = doubleByteLocales()
    if program.len == 0:
      skip("fish is not installed")
    elif locales.len == 0:
      skip("no Shift_JIS, GBK or Big5 locale is installed")
    else:
      for locale in locales:
        # Before the quote: a UTF-8 character whose last byte starts a
        # character in all three encodings, then one of each encoding.
        for lead in ["\u30C3", "\x83\x5C", "\x81\x5C", "\xA5\x5C"]:
          let path = "/work/" & lead & "' ; echo x > made ; '"
          checkpoint locale & ": " & path.escape
          let got = evaluate(program, ["--no-config", "-c"],
            formatDirectoryNotAllowed(skFish, path) &
              "printf %s \"$__REPRO_WARNED\"", locale)
          check got.value == path
          check "is not allowed/trusted" in got.notice
          check got.created == newSeq[string]()

  test "PowerShell":
    everyNameIsText(skPwsh, "pwsh", ["-NoProfile", "-NonInteractive",
      "-Command"], "[Console]::Out.Write($env:__REPRO_WARNED)")
    check formatDirectoryNotAllowed(skPwsh, "/a").startsWith("[Console]")

  test "nushell":
    # The hook reads the text as data with `from nuon`; so does this.
    let file = genTempPath("repro-notice-", ".nuon")
    defer: removeFile(file)
    let program = findExe("nu")
    if program.len == 0:
      skip("nu is not installed")
    else:
      for name in Names:
        let path = "/work/" & name
        checkpoint "nu: " & path
        writeFile(file, formatDirectoryNotAllowed(skNushell, path))
        let got = evaluate(program, ["--no-config-file", "-c"],
          "let ops = (open --raw '" & file & "' | from nuon); " &
          "print -e $ops.0.message; print -n $ops.1.value")
        check got.value == path
        check path.shown in got.notice
        check got.created == newSeq[string]()

  test "fish and PowerShell get ASCII only":
    for shell in [skFish, skPwsh]:
      for name in Names:
        checkpoint $shell & ": " & name
        check formatDirectoryNotAllowed(shell, "/work/" & name).allIt(
          it < '\x80')

  test "fish gets no quote and no character of its own from the path":
    for name in Names:
      checkpoint name
      let word = formatDirectoryNotAllowed(skFish, "/work/" & name).
        splitLines()[1]
      check word.startsWith("set -gx __REPRO_WARNED /work/")
      check word["set -gx __REPRO_WARNED ".len .. ^1].allCharsInSet(
        {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '.', '/', '_', '-', '\\'})

  test "a control character in the path does not reach the terminal":
    # Fish and PowerShell get the text encoded; the cases above read what
    # they show.
    for shell in [skBash, skZsh, skNushell]:
      checkpoint $shell
      let text = formatDirectoryNotAllowed(shell, "/a\e[2Jb")
      check "directory /a?[2Jb is" in text
      check "directory /a?b?c is" in
        formatDirectoryNotAllowed(shell, "/a\u009Bb\u202Ec")
      check "directory /a?b is" in
        formatDirectoryNotAllowed(shell, "/a\u061Cb")
