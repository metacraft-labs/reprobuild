## The PowerShell the dev environment renders quotes every value with each
## character PowerShell reads as a single quote doubled -- the ASCII ``'``
## and the typographic U+2018, U+2019, U+201A and U+201B -- and the warning
## for an untrusted directory shows the control characters of the
## directory's name as ``\xNN``. A value with anything outside printable
## ASCII is a concatenation of such literals and ``[char]0xHHHH``
## (``powerShellAsciiString``); ``readPowerShellString`` reads both forms,
## and ``t_dev_env_pwsh_code_page_independence`` pins that form itself.
##
## PowerShell ends a single-quoted string at any of its five single quotes
## (about_Quoting_Rules,
## https://learn.microsoft.com/powershell/module/microsoft.powershell.core/about/about_quoting_rules).
## A helper that doubled only the ASCII one let a value such as
## ``x<U+2019>; Write-Output RAN_AS_CODE; <U+2019>`` end its literal at the
## first U+2019 and run the rest as code. Each helper the dev environment
## renders PowerShell with is pinned through the exported renderer that
## calls it:
##
##   - ``powerShellSingleQuoted`` (``repro_core/powershell_quote``), which
##     the others call, and ``powershellSingleQuotedLiteral``
##     (``repro_core/powershell_zip``);
##   - ``formatExportPlan(plan, skPwsh)`` (``pwshQuote``: the activation
##     ``repro dev-env export pwsh`` prints);
##   - ``renderPwshHook`` (``pwshSingleQuote``: the ``repro`` path in the
##     installed hook);
##   - ``formatDeactivatePwsh`` (``pwshQuoteValue``: the rollback);
##   - ``renderPowerShell`` (``repro_dev_env_activation.powerShellQuote``);
##   - ``formatDirectoryNotAllowed(skPwsh, path)`` (the warning and the
##     ``__REPRO_WARNED`` marker).
##
## The native-shell unload (``renderPowerShellUnload`` in
## ``repro_dev_env_activation``) quotes with ``powerShellQuote`` as
## ``renderPowerShell`` does; ``t_dev_env_pwsh_code_page_independence``
## renders and runs it.
##
## Two kinds of case. ``readPowerShellLiteral`` reads a literal the way
## PowerShell's tokenizer does, so the ``literal_*`` and ``warning_*`` cases
## run on every host. The ``run_*`` cases run the rendered script in the
## real shell, in a scratch directory with no profile or rc file, and
## compare what it read back. Without that shell on ``PATH`` they are
## skipped, naming it, except in a gate run on Linux
## (``REPROBUILD_GATE_RUN=1``), whose dev shell carries bash, zsh, fish and
## pwsh (``flake.nix``), where they fail.
##
## MOCKS: none. The values and the manifest are synthetic; every renderer
## is the real one.

import std/[os, strtabs, strutils, tempfiles, unittest]
from std/unicode import Rune, toUTF8

# The shells come from PATH: the scripts are what the user's own shell
# evaluates, so running them there is the point.
from repro_core/ambient_execution import uncontrolledFindExe
import repro_core/process_env
import repro_core/powershell_quote
import repro_core/powershell_zip
import repro_provider_runtime
import repro_dev_env_activation
import repro_cli_support/dev_env_shell_export
import repro_cli_support/dev_env_shell_hook_templates
import repro_cli_support/dev_env_rollback_manifest
import repro_test_support
import repro_test_support/reasoned_skip

const
  Marks = ["\u2018", "\u2019", "\u201A", "\u201B"]
    ## The typographic single quotes PowerShell reads as ``'``.
  QuoteMarks = @["'"] & @Marks
    ## Every character PowerShell reads as a single quote, written out
    ## here rather than taken from ``PowerShellSingleQuoteMarks``, so the
    ## model below does not share the list it checks.
  Esc = "\x1b"

proc breakout(mark: string): string =
  ## A value that, quoted with only the ASCII ``'`` doubled, ends its
  ## literal at ``mark`` and runs ``Write-Output RAN_AS_CODE``; the trailing
  ## ``mark`` then opens and closes an empty string, so the script parses.
  "x" & mark & "; Write-Output RAN_AS_CODE; " & mark

proc sampleValues(): seq[string] =
  ## One breakout value per typographic quote, then all five quotes next to
  ## one another and to the ASCII one, at both ends of the value.
  for mark in Marks:
    result.add(breakout(mark))
  result.add(Marks.join("") & "'it's'" & Marks.join("'") & "'")

proc hexOf(value: string): string =
  for c in value:
    result.add(toHex(ord(c), 2).toLowerAscii)

# ---------------------------------------------------------------------
# PowerShell's single-quoted literal, read as its tokenizer reads it
# ---------------------------------------------------------------------

proc quoteMarkAt(s: string; i: int): string =
  ## The character PowerShell reads as a single quote at byte ``i`` of
  ## ``s``, or "" when there is none.
  for mark in QuoteMarks:
    if s.continuesWith(mark, i):
      return mark
  ""

proc readPowerShellLiteral(s: string; start: int):
    tuple[value: string; next: int] =
  ## The single-quoted literal that opens at byte ``start`` of ``s``: a
  ## quote character followed by another stands for the second, and one on
  ## its own closes the literal. ``next`` is the byte after the closing
  ## quote, -1 when no literal opens at ``start`` or it never closes.
  let open = quoteMarkAt(s, start)
  if open.len == 0:
    return ("", -1)
  var i = start + open.len
  var value = ""
  while i < s.len:
    let mark = quoteMarkAt(s, i)
    if mark.len == 0:
      value.add(s[i])
      inc i
    else:
      let second = quoteMarkAt(s, i + mark.len)
      if second.len == 0:
        return (value, i + mark.len)
      value.add(second)
      i += mark.len + second.len
  ("", -1)

proc utf16ToUtf8(units: openArray[int]): tuple[ok: bool; value: string] =
  ## UTF-16 code units as UTF-8; ``ok`` is false at a lone surrogate.
  var i = 0
  var value = ""
  while i < units.len:
    var code = units[i]
    if code in 0xD800..0xDBFF and i + 1 < units.len and
        units[i + 1] in 0xDC00..0xDFFF:
      code = 0x10000 + ((code - 0xD800) shl 10) + (units[i + 1] - 0xDC00)
      inc i
    elif code in 0xD800..0xDFFF:
      return (false, "")
    value.add(Rune(code).toUTF8)
    inc i
  (true, value)

proc readPowerShellString(s: string; start: int):
    tuple[value: string; next: int] =
  ## The string expression that opens at byte ``start`` of ``s``: a
  ## single-quoted literal (``readPowerShellLiteral``), or ``(`` and terms
  ## joined by `` + `` and ``)``, each term a single-quoted literal of
  ## printable ASCII or ``[char]0xHHHH``, as PowerShell joins them. ``next``
  ## is -1 when neither form opens at ``start``.
  if start >= s.len or s[start] != '(':
    return readPowerShellLiteral(s, start)
  var units: seq[int] = @[]
  var i = start + 1
  while true:
    if s.continuesWith("[char]0x", i):
      let hex = s.substr(i + 8, i + 11)
      if hex.len != 4 or not hex.allCharsInSet(HexDigits):
        return ("", -1)
      units.add(parseHexInt(hex))
      i += 12
    else:
      let lit = readPowerShellLiteral(s, i)
      if lit.next < 0:
        return ("", -1)
      for c in lit.value:
        if c notin {' '..'~'}:
          return ("", -1)
        units.add(ord(c))
      i = lit.next
    if s.continuesWith(" + ", i):
      i += 3
    elif s.continuesWith(")", i):
      let text = utf16ToUtf8(units)
      if not text.ok:
        return ("", -1)
      return (text.value, i + 1)
    else:
      return ("", -1)

proc literalAfter(script, prefix: string):
    tuple[found: bool; value, rest: string] =
  ## The literal right after the first ``prefix`` in ``script``, and the
  ## rest of the line it closes on.
  let at = script.find(prefix)
  if at < 0:
    checkpoint("no " & repr(prefix) & " in:\n" & script)
    return
  let lit = readPowerShellString(script, at + prefix.len)
  if lit.next < 0:
    checkpoint("no closed literal after " & repr(prefix) & " in:\n" & script)
    return
  var lineEnd = script.find('\n', lit.next)
  if lineEnd < 0:
    lineEnd = script.len
  (true, lit.value, script[lit.next ..< lineEnd])

# ---------------------------------------------------------------------
# Real shells
# ---------------------------------------------------------------------

template withShell(name: string; body: untyped) =
  if uncontrolledFindExe(name).len == 0:
    if defined(linux) and getEnv("REPROBUILD_GATE_RUN") == "1":
      checkpoint(name & " is not on PATH in a gate run")
      check false
    else:
      skip(name & " is not on PATH; the rendered script is run with it")
  else:
    body

proc scratchEnv(scratch: string): StringTableRef =
  result = inheritedEnvTable()
  result["HOME"] = scratch
  result["XDG_CONFIG_HOME"] = scratch / ".config"
  result["XDG_DATA_HOME"] = scratch / ".local" / "share"
  result["XDG_CACHE_HOME"] = scratch / ".cache"
  result["POWERSHELL_TELEMETRY_OPTOUT"] = "1"
  result["POWERSHELL_UPDATECHECK"] = "Off"
  result.del("LD_PRELOAD")

proc runScript(shell, script, scratch: string): CmdSplitResult =
  ## ``script`` written to a file in ``scratch`` and run by ``shell``
  ## without its profile or rc files.
  let file = scratch / (if shell == "pwsh": "script.ps1" else: "script.sh")
  writeFile(file, script)
  let args =
    case shell
    of "pwsh": @["-NoLogo", "-NoProfile", "-NonInteractive", "-File", file]
    of "bash": @["--noprofile", "--norc", file]
    of "zsh": @["-f", file]
    of "fish": @["--no-config", file]
    else: @[file]
  result = runProgramSplit(uncontrolledFindExe(shell), args, scratch,
    scratchEnv(scratch), timeoutMs = 120_000)
  checkpoint(shell & " -> exit " & $result.code & "\nscript:\n" & script &
    "\nstdout:\n" & result.stdout & "\nstderr:\n" & result.stderr)

const ShowVariable = """
function Show-Variable([string]$Name) {
  $v = [Environment]::GetEnvironmentVariable($Name)
  if ($null -eq $v) { [Console]::Out.WriteLine($Name + ' unset'); return }
  $hex = ([Text.Encoding]::UTF8.GetBytes($v) | ForEach-Object { $_.ToString('x2') }) -join ''
  [Console]::Out.WriteLine($Name + ' ' + $hex)
}
"""
  ## Prints a variable's value as the hex of its UTF-8 bytes, so the
  ## comparison does not depend on the console's encoding.

proc shown(name, value: string): string =
  ## The line ``Show-Variable`` prints for ``name`` holding ``value``.
  name & " " & hexOf(value)

const
  PosixWarningPath = "/p/a" & Esc & "[2Jb\x07c\\x1b[1Jd"
    ## ESC and BEL, and the text ``\x1b[1J``, which zsh's ``echo`` would
    ## turn into ESC itself. Nothing in it is special inside the double
    ## quotes the bash, zsh and fish scripts use.
  PosixWarningShown = "repro: dev-env directory " &
    "/p/a\\x1b[2Jb\\x07c\\x1b[1Jd is not allowed/trusted."

template withPosixShell(name: string; body: untyped) =
  when defined(windows):
    skip("the POSIX shells' scripts are not run on Windows")
  else:
    withShell(name):
      body

proc runPosixWarning(shell: string; kind: ShellKind): CmdSplitResult =
  ## The warning script for ``PosixWarningPath`` run by ``shell``.
  let scratch = createTempDir("repro-warning-" & shell, "")
  defer: removeDir(scratch)
  runScript(shell, formatDirectoryNotAllowed(kind, PosixWarningPath), scratch)

proc onlyLineBreaksBelowSpace(text: string): bool =
  for c in text:
    if c != '\n' and ord(c) < 0x20:
      return false
  true

suite "dev-env PowerShell literals and the untrusted-directory warning":

  test "literal_the_shared_helper_doubles_each_quote_and_reads_back":
    check PowerShellSingleQuoteMarks.len == QuoteMarks.len
    for mark in QuoteMarks:
      check mark in PowerShellSingleQuoteMarks
      check powerShellSingleQuoted(mark) == "'" & mark & mark & "'"
    for value in sampleValues() & @["", "plain", "$(Get-Date) `n \"x\""]:
      let quoted = powerShellSingleQuoted(value)
      check readPowerShellLiteral(quoted, 0) == (value, quoted.len)
      check powershellSingleQuotedLiteral(value) == quoted

  test "literal_export_pwsh_values_read_back":
    let values = sampleValues()
    var plan: ExportPlan = @[]
    for i, v in values:
      plan.add(ExportOp(kind: opSet, name: "V" & $i, value: v))
    plan.add(ExportOp(kind: opPrependPath, pathName: "PRE",
      segment: values[0], separator: values[1]))
    plan.add(ExportOp(kind: opAppendPath, pathName: "APP",
      segment: values[2], separator: values[3]))
    plan.appendReproAppliedMarker(values[4])
    let script = formatExportPlan(plan, skPwsh)
    for i, v in values:
      check literalAfter(script, "$env:V" & $i & " = ") == (true, v, "")
    check literalAfter(script, "  $env:PRE = ") ==
      (true, values[0], " + " & powerShellAsciiString(values[1]) &
        " + $env:PRE")
    check literalAfter(script, "$env:APP + ") ==
      (true, values[3], " + " & powerShellAsciiString(values[2]))
    check literalAfter(script, "$env:__REPRO_APPLIED = ") ==
      (true, values[4], "")

  test "literal_hook_pwsh_repro_path_reads_back":
    for v in sampleValues():
      let hook = renderPwshHook("/opt/" & v & "/repro")
      check literalAfter(hook, "    & ") ==
        (true, "/opt/" & v & "/repro", " @ReproArgs 2>$null | Out-String")

  test "literal_deactivate_pwsh_previous_values_read_back":
    let values = sampleValues()
    var manifest = RollbackManifest(activationShell: skPwsh)
    for i, v in values:
      manifest.vars.add(RollbackVar(name: "V" & $i, op: rokSet, value: "new",
        previous: v, wasSet: true))
    let script = formatDeactivatePwsh(manifest)
    for i, v in values:
      check literalAfter(script, "$env:V" & $i & " = ") == (true, v, "")

  test "literal_activation_pwsh_values_read_back":
    let values = sampleValues()
    var ops: seq[DevEnvShellOp] = @[]
    for i, v in values:
      ops.add(DevEnvShellOp(kind: deskSetEnv, name: "V" & $i, value: v))
    ops.add(DevEnvShellOp(kind: deskSetWorkingDirectory, name: "PWD",
      value: values[1]))
    let script = renderPowerShell(ops)
    for i, v in values:
      check literalAfter(script, "$env:V" & $i & " = ") == (true, v, "")
    check literalAfter(script, "Set-Location -LiteralPath ") ==
      (true, values[1], "")

  test "literal_warning_pwsh_message_and_marker_read_back":
    for v in sampleValues():
      let path = "/work/" & v & " \"$(Write-Output RAN_AS_CODE)\" " & Esc & "[2J"
      let script = formatDirectoryNotAllowed(skPwsh, path)
      check literalAfter(script, "[Console]::Error.WriteLine(") ==
        (true, directoryNotAllowedMessage(path), ")")
      check literalAfter(script, "$env:__REPRO_WARNED = ") == (true, path, "")

  test "warning_control_characters_are_shown_as_hex":
    check showControlCharacters("a" & Esc & "[2Jb\r\n\t\x00\x7f") ==
      "a\\x1b[2Jb\\x0d\\x0a\\x09\\x00\\x7f"
    # The ends of each range: 0x1f and 0x7f are shown, 0x20 and 0x7e kept.
    check showControlCharacters("\x1f \x7e\x7f") == "\\x1f ~\\x7f"
    # C1 controls are two UTF-8 bytes; other non-ASCII text is kept,
    # including characters whose UTF-8 form holds the bytes 0x80-0x9f.
    check showControlCharacters("c\xC2\x9Bd\xC2\x85e") ==
      "c\\xc2\\x9bd\\xc2\\x85e"
    check showControlCharacters("\xC2\x80\xC2\x9F\xC2\xA0") ==
      "\\xc2\\x80\\xc2\\x9f\xC2\xA0"
    check showControlCharacters("\u00e9\u2019\u0100 C:\\x\\y") ==
      "\u00e9\u2019\u0100 C:\\x\\y"
    # Every byte outside well-formed UTF-8 is shown: a terminal that is not
    # in UTF-8 mode reads a lone 0x80-0x9f byte as a C1 control (0x9b is
    # CSI), and an ESC does not pass inside a broken sequence.
    check showControlCharacters("a\x9B2Jb\x80") == "a\\x9b2Jb\\x80"
    check showControlCharacters("tail\xC2") == "tail\\xc2"
    check showControlCharacters("\xE2\x80" & Esc & "[2J") ==
      "\\xe2\\x80\\x1b[2J"
    # Overlong forms, a surrogate and a code point above U+10FFFF are not
    # well-formed; the longest well-formed sequences are kept.
    check showControlCharacters(
      "\xC0\x9B \xC1\x9B \xE0\x80\x9B \xF0\x80\x80\x9B") ==
      "\\xc0\\x9b \\xc1\\x9b \\xe0\\x80\\x9b \\xf0\\x80\\x80\\x9b"
    check showControlCharacters("\xED\xA0\x80 \xF4\x90\x80\x80") ==
      "\\xed\\xa0\\x80 \\xf4\\x90\\x80\\x80"
    check showControlCharacters("\xF0\x9F\x98\x80 \xF4\x8F\xBF\xBF \xED\x9F\xBF") ==
      "\xF0\x9F\x98\x80 \xF4\x8F\xBF\xBF \xED\x9F\xBF"
    let message = directoryNotAllowedMessage("/p/a" & Esc & "[2Jb")
    check message ==
      "repro: dev-env directory /p/a\\x1b[2Jb is not allowed/trusted.\n" &
      "Run 'repro allow' to trust it and activate the environment."

  test "warning_every_shell_script_shows_the_message_without_control_chars":
    let path = "/p/a" & Esc & "[2Jb\x07c\r"
    for shell in ShellKind:
      let script = formatDirectoryNotAllowed(shell, path)
      let markerAt = script.find("__REPRO_WARNED")
      check markerAt > 0
      let warning = script[0 ..< max(markerAt, 0)]
      checkpoint($shell & ":\n" & warning)
      # Nushell reads the NUON, where the message's backslashes are doubled.
      let shownPath =
        if shell == skNushell: "/p/a\\\\x1b[2Jb\\\\x07c\\\\x0d"
        else: "/p/a\\x1b[2Jb\\x07c\\x0d"
      check shownPath in warning
      for c in warning:
        check c == '\n' or ord(c) >= 0x20

  test "run_pwsh_export_values_read_back_and_nothing_runs":
    withShell("pwsh"):
      let scratch = createTempDir("repro-pwsh-export", "")
      defer: removeDir(scratch)
      let values = sampleValues()
      var plan: ExportPlan = @[]
      for i, v in values:
        plan.add(ExportOp(kind: opSet, name: "V" & $i, value: v))
      plan.add(ExportOp(kind: opPrependPath, pathName: "PRE",
        segment: values[0], separator: values[1]))
      plan.add(ExportOp(kind: opAppendPath, pathName: "APP",
        segment: values[2], separator: values[3]))
      var script = ShowVariable & "$env:PRE = 'p'\n$env:APP = 'a'\n" &
        formatExportPlan(plan, skPwsh)
      for i in 0 ..< values.len:
        script.add("Show-Variable V" & $i & "\n")
      script.add("Show-Variable PRE\nShow-Variable APP\n")
      let run = runScript("pwsh", script, scratch)
      check run.code == 0
      check "RAN_AS_CODE" notin run.stdout
      for i, v in values:
        check shown("V" & $i, v) in run.stdout.splitLines
      check shown("PRE", values[0] & values[1] & "p") in run.stdout.splitLines
      check shown("APP", "a" & values[3] & values[2]) in run.stdout.splitLines

  test "run_pwsh_hook_repro_path_is_one_string_expression":
    withShell("pwsh"):
      let scratch = createTempDir("repro-pwsh-hook", "")
      defer: removeDir(scratch)
      let bins = block:
        var r: seq[string] = @[]
        for v in sampleValues():
          r.add("/opt/" & v & "/repro")
        r
      # The target of each ``&`` is read from the parsed hook without running
      # anything: single-quoted literals, ``[char]`` of a number, ``+`` and
      # parentheses, and nothing else.
      var script = "function Read-StringExpression($e) {\n" &
        "  if ($e -is [System.Management.Automation.Language.StringConstantExpressionAst] -and " &
        "$e.StringConstantType -eq 'SingleQuoted') { return $e.Value }\n" &
        "  if ($e -is [System.Management.Automation.Language.ParenExpressionAst] -and " &
        "$e.Pipeline.PipelineElements.Count -eq 1) { " &
        "return Read-StringExpression $e.Pipeline.PipelineElements[0].Expression }\n" &
        "  if ($e -is [System.Management.Automation.Language.BinaryExpressionAst] -and " &
        "$e.Operator -eq 'Plus') { return [string](Read-StringExpression $e.Left) + " &
        "[string](Read-StringExpression $e.Right) }\n" &
        "  if ($e -is [System.Management.Automation.Language.ConvertExpressionAst] -and " &
        "$e.Type.TypeName.FullName -eq 'char' -and " &
        "$e.Child -is [System.Management.Automation.Language.ConstantExpressionAst]) { " &
        "return [string][char][int]$e.Child.Value }\n" &
        "  throw ('not a string expression: ' + $e.Extent.Text)\n" &
        "}\n"
      for i, bin in bins:
        writeFile(scratch / ("hook" & $i & ".ps1"), renderPwshHook(bin))
        script.add("$tokens = $null; $errors = $null\n" &
          "$ast = [System.Management.Automation.Language.Parser]::ParseFile(" &
          powerShellSingleQuoted(scratch / ("hook" & $i & ".ps1")) &
          ", [ref]$tokens, [ref]$errors)\n" &
          "[Console]::Out.WriteLine('hook" & $i & " errors ' + $errors.Count)\n" &
          "foreach ($c in $ast.FindAll({ param($n) " &
          "$n -is [System.Management.Automation.Language.CommandAst] " &
          "-and $n.InvocationOperator -eq 'Ampersand' }, $true)) {\n" &
          "  $v = Read-StringExpression $c.CommandElements[0]\n" &
          "  [Console]::Out.WriteLine('hook" & $i & " target ' + " &
          "(([Text.Encoding]::UTF8.GetBytes($v) | " &
          "ForEach-Object { $_.ToString('x2') }) -join ''))\n" &
          "}\n")
      let run = runScript("pwsh", script, scratch)
      check run.code == 0
      let lines = run.stdout.splitLines
      for i, bin in bins:
        check ("hook" & $i & " errors 0") in lines
        var targets: seq[string] = @[]
        for line in lines:
          if line.startsWith("hook" & $i & " target "):
            targets.add(line)
        check targets == @["hook" & $i & " target " & hexOf(bin)]

  test "run_pwsh_deactivate_restores_values_and_nothing_runs":
    withShell("pwsh"):
      let scratch = createTempDir("repro-pwsh-deactivate", "")
      defer: removeDir(scratch)
      let values = sampleValues()
      var manifest = RollbackManifest(activationShell: skPwsh)
      for i, v in values:
        manifest.vars.add(RollbackVar(name: "V" & $i, op: rokSet,
          value: "new", previous: v, wasSet: true))
      var script = ShowVariable & formatDeactivatePwsh(manifest)
      for i in 0 ..< values.len:
        script.add("Show-Variable V" & $i & "\n")
      let run = runScript("pwsh", script, scratch)
      check run.code == 0
      check "RAN_AS_CODE" notin run.stdout
      for i, v in values:
        check shown("V" & $i, v) in run.stdout.splitLines

  test "run_pwsh_activation_values_and_directory_read_back":
    withShell("pwsh"):
      let scratch = createTempDir("repro-pwsh-activation", "")
      defer: removeDir(scratch)
      let values = sampleValues()
      let workDir = scratch / ("work" & Marks.join("") & "'")
      createDir(workDir)
      var ops: seq[DevEnvShellOp] = @[]
      for i, v in values:
        ops.add(DevEnvShellOp(kind: deskSetEnv, name: "V" & $i, value: v))
      ops.add(DevEnvShellOp(kind: deskSetWorkingDirectory, name: "PWD",
        value: workDir))
      var script = ShowVariable & renderPowerShell(ops)
      for i in 0 ..< values.len:
        script.add("Show-Variable V" & $i & "\n")
      script.add("$env:HERE = (Get-Location).ProviderPath\nShow-Variable HERE\n")
      let run = runScript("pwsh", script, scratch)
      check run.code == 0
      check "RAN_AS_CODE" notin run.stdout
      for i, v in values:
        check shown("V" & $i, v) in run.stdout.splitLines
      check shown("HERE", workDir) in run.stdout.splitLines

  test "run_pwsh_warning_prints_the_path_shown_and_sets_the_marker":
    withShell("pwsh"):
      let scratch = createTempDir("repro-pwsh-warning", "")
      defer: removeDir(scratch)
      for v in sampleValues():
        let path = "/work/" & v & " \"$(Write-Output RAN_AS_CODE)\" $HOME " &
          Esc & "[2J"
        # UTF-8 standard error whatever the host's locale, so the path's
        # typographic quotes reach the comparison as they are.
        let script = "[Console]::OutputEncoding = " &
          "[System.Text.UTF8Encoding]::new($false)\n" & ShowVariable &
          formatDirectoryNotAllowed(skPwsh, path) &
          "Show-Variable __REPRO_WARNED\n"
        let run = runScript("pwsh", script, scratch)
        check run.code == 0
        check "RAN_AS_CODE" notin run.stdout
        check Esc notin run.stderr
        check ("repro: dev-env directory " &
          path.replace(Esc, "\\x1b") & " is not allowed/trusted.") in
          run.stderr.splitLines
        check shown("__REPRO_WARNED", path) in run.stdout.splitLines

  # One case per shell: ``skip`` replaces a case's status, so a shell missing
  # later in a shared case would hide an earlier one's failure.
  test "run_bash_prints_the_warning_with_control_chars_shown":
    withPosixShell("bash"):
      let run = runPosixWarning("bash", skBash)
      check run.code == 0
      check PosixWarningShown in run.stderr.splitLines
      check onlyLineBreaksBelowSpace(run.stderr)

  test "run_zsh_prints_the_warning_with_control_chars_shown":
    withPosixShell("zsh"):
      let run = runPosixWarning("zsh", skZsh)
      check run.code == 0
      check PosixWarningShown in run.stderr.splitLines
      check onlyLineBreaksBelowSpace(run.stderr)

  test "run_fish_prints_the_warning_with_control_chars_shown":
    withPosixShell("fish"):
      let run = runPosixWarning("fish", skFish)
      check run.code == 0
      check PosixWarningShown in run.stderr.splitLines
      check onlyLineBreaksBelowSpace(run.stderr)
