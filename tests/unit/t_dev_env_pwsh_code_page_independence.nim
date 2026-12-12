## The PowerShell that repro prints for a shell hook, and the hooks that
## read it, mean the same whatever code page the console decodes them with.
##
## PowerShell decodes what a native command prints with
## ``[Console]::OutputEncoding``, the console code page unless it is set:
## cp932 on a Japanese Windows, cp1252 on a Western one. Both pwsh hooks
## (``repro shell hook pwsh`` and the block ``repro hooks ensure --shell
## powershell`` writes) read repro's output that way and pass it to
## ``Invoke-Expression``. Decoded as cp932, the UTF-8 of U+3041 followed by
## ``e`` (``E3 81 81 65``) holds ``81 65``, which is U+2018; decoded as
## cp1252, the UTF-8 of U+0451 (``D1 91``) holds ``91``, also U+2018.
## PowerShell ends a single-quoted string at U+2018, and nothing doubled
## that one, so the rest of the value was read as code. Two changes keep
## the scripts intact, and each is pinned on its own:
##
##   - every renderer whose output a hook evaluates writes its values with
##     ``powerShellAsciiString``, so the scripts are printable ASCII, which
##     every console code page reads alike (the ``ascii_*`` cases);
##   - both hooks read repro's output as UTF-8: ``[Console]::OutputEncoding``
##     and ``$OutputEncoding`` are set around each call and put back after
##     it (the ``hook_*`` cases).
##
## The deactivation and the native-shell unload write variable names into
## ``$env:<name>`` and ``Remove-Item Env:<name>`` as they are, and take them
## from files (the rollback manifest, the previous activation's artifact),
## so both refuse a name outside ``^[A-Za-z_][A-Za-z0-9_]*$`` (the
## ``names_*`` cases).
##
## The ``run_*`` cases run the hooks in pwsh with ``[Console]::OutputEncoding``
## set to cp932: on Windows that switches the console's own code page;
## elsewhere it is still what pwsh decodes a native command's output with.
## This binary stands in for repro there: run with
## ``REPRO_TEST_FAKE_REPRO_DIR`` set, it prints the file the case left in
## that directory for the subcommand, and exits. Without pwsh on ``PATH``
## the cases are skipped, naming it, except in a gate run on Linux
## (``REPROBUILD_GATE_RUN=1``) or in the Windows CI leg, which sets
## ``REPRO_PWSH_CODE_PAGE_LEG`` to the code page it switched the console to
## (932); there they fail, and pwsh must start with that code page.
##
## A case that needs a renderer the tree does not declare fails, naming it
## (``needs``), so the file builds against a tree without them.
##
## MOCKS: repro itself in the ``run_*`` cases, where the hooks run this
## binary instead; what it prints is what the real renderers rendered. The
## values, manifests and artifacts are synthetic.

import std/[os, strtabs, strutils, tempfiles, unittest]
from std/unicode import Rune, toUTF8

from repro_core/ambient_execution import uncontrolledFindExe
import repro_core/process_env
import repro_core/powershell_quote
import repro_provider_runtime
import repro_dev_env_activation
import repro_cli_support/dev_env_shell_export
import repro_cli_support/dev_env_shell_hook_templates
import repro_cli_support/dev_env_rollback_manifest
import repro_test_support
import repro_test_support/reasoned_skip

const FakeReproDirVar = "REPRO_TEST_FAKE_REPRO_DIR"

proc fakeReproKey(args: openArray[string]): string =
  ## The file a stand-in run prints: ``shell-hook``, ``dev-env-export``,
  ## ``dev-env-deactivate``, or else its first argument.
  if args.len >= 2 and args[0] in ["shell", "dev-env"]:
    args[0] & "-" & args[1]
  elif args.len >= 1:
    args[0]
  else:
    ""

if existsEnv(FakeReproDirVar):
  # Standing in for repro: print what the case rendered, nothing else.
  let output = getEnv(FakeReproDirVar) /
    (fakeReproKey(commandLineParams()) & ".out")
  if fileExists(output):
    stdout.write(readFile(output))
  quit(0)

const
  Breakout932 = "\u3041e; $env:REPRO_RAN_AS_CODE = 1; #"
    ## ``E3 81 81 65 ...``: decoded as cp932 the literal ends at the U+2018
    ## that ``81 65`` becomes, the rest sets ``REPRO_RAN_AS_CODE``, and ``#``
    ## comments out the closing quote.
  Breakout1252 = "\u0451; $env:REPRO_RAN_AS_CODE = 1; #"
    ## ``D1 91 ...``: decoded as cp1252, ``91`` is U+2018.
  Marks = "\u2018\u2019\u201A\u201B"
  Smile = "\xF0\x9F\x98\x80"
    ## U+1F600, outside the Basic Multilingual Plane: two UTF-16 code units.
  Utf8Text = "\u00E9\u65E5\u672C"
    ## Text whose UTF-8 cp932 decodes into other characters.
  Esc = "\x1b"

proc sampleValues(): seq[string] =
  ## Values a console code page reads differently from UTF-8, and the
  ## control characters a line-based reader would change.
  @[Breakout932, Breakout1252,
    "x" & Marks & "'it's'" & Marks,
    "\u65E5\u672C\u8A9E C:\\Users\\\u5C71\u7530\\\u0451",
    "smile " & Smile & " end",
    "tab\tline\nbreak\r\nesc" & Esc & "[2J"]

proc hexOf(value: string): string =
  for c in value:
    result.add(toHex(ord(c), 2).toLowerAscii)

proc printableAscii(script: string): bool =
  ## Whether every byte of ``script`` is printable ASCII or a line break.
  for c in script:
    if c != '\n' and c notin {' '..'~'}:
      return false
  true

template needs(symbol: untyped; body: untyped) =
  ## ``body`` where the tree declares ``symbol``; elsewhere the case fails,
  ## naming it.
  when declared(symbol):
    body
  else:
    checkpoint(astToStr(symbol) & " is not declared in this tree")
    check false

# ---------------------------------------------------------------------
# The ASCII form, read the way PowerShell evaluates it
# ---------------------------------------------------------------------

proc readSingleQuoted(s: string; start: int):
    tuple[value: string; next: int] =
  ## The ASCII single-quoted literal at byte ``start``: ``''`` stands for
  ## ``'``, and a lone ``'`` closes it. ``next`` is -1 when none is there,
  ## it does not close, or it holds anything but printable ASCII.
  if start >= s.len or s[start] != '\'':
    return ("", -1)
  var i = start + 1
  var value = ""
  while i < s.len:
    if s[i] == '\'':
      if i + 1 < s.len and s[i + 1] == '\'':
        value.add('\'')
        i += 2
      else:
        return (value, i + 1)
    elif s[i] in {' '..'~'}:
      value.add(s[i])
      inc i
    else:
      return ("", -1)
  ("", -1)

proc readAsciiString(s: string; start: int):
    tuple[value: string; next: int] =
  ## The expression ``powerShellAsciiString`` writes, at byte ``start``: a
  ## single-quoted literal, or ``(`` and terms joined by `` + `` and ``)``,
  ## each term a literal or ``[char]0xHHHH``, joined the way PowerShell
  ## joins strings. The result is the UTF-8 of the UTF-16 it evaluates to;
  ## ``next`` is -1 for anything else, a lone surrogate included.
  if start < s.len and s[start] == '\'':
    return readSingleQuoted(s, start)
  if start >= s.len or s[start] != '(':
    return ("", -1)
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
      let lit = readSingleQuoted(s, i)
      if lit.next < 0:
        return ("", -1)
      for c in lit.value:
        units.add(ord(c))
      i = lit.next
    if s.continuesWith(" + ", i):
      i += 3
    elif s.continuesWith(")", i):
      break
    else:
      return ("", -1)
  var value = ""
  var k = 0
  while k < units.len:
    var code = units[k]
    if code in 0xD800..0xDBFF and k + 1 < units.len and
        units[k + 1] in 0xDC00..0xDFFF:
      code = 0x10000 + ((code - 0xD800) shl 10) + (units[k + 1] - 0xDC00)
      inc k
    elif code in 0xD800..0xDFFF:
      return ("", -1)
    value.add(Rune(code).toUTF8)
    inc k
  (value, i + 1)

# ---------------------------------------------------------------------
# The UTF-8 read around a repro call
# ---------------------------------------------------------------------

proc readsUtf8Around(script, statement: string): bool =
  ## Whether exactly one line of ``script`` is ``statement``, and it sits
  ## in a ``try`` that first sets ``[Console]::OutputEncoding`` and
  ## ``$OutputEncoding`` to UTF-8 and whose ``finally`` puts back the values
  ## saved before it.
  let lines = script.splitLines
  var at = -1
  for i, line in lines:
    if line.strip == statement:
      if at >= 0:
        checkpoint("more than one line is " & statement)
        return false
      at = i
  if at < 6 or at + 4 >= lines.len:
    checkpoint("no line in the UTF-8 read is " & statement & " in:\n" &
      script)
    return false
  var got: seq[string] = @[]
  for line in lines[at - 6 .. at + 4]:
    got.add(line.strip)
  let want = @[
    "$reproConsoleEncoding = [Console]::OutputEncoding",
    "$reproOutputEncoding = $OutputEncoding",
    "$reproUtf8 = New-Object System.Text.UTF8Encoding $false",
    "try {",
    "try { [Console]::OutputEncoding = $reproUtf8 } catch {}",
    "$OutputEncoding = $reproUtf8",
    statement,
    "} finally {",
    "try { [Console]::OutputEncoding = $reproConsoleEncoding } catch {}",
    "$OutputEncoding = $reproOutputEncoding",
    "}"]
  if got != want:
    checkpoint("around " & statement & ":\n" & got.join("\n"))
    return false
  true

proc linesHolding(script, text: string): int =
  for line in script.splitLines:
    if text in line:
      inc result

# ---------------------------------------------------------------------
# pwsh
# ---------------------------------------------------------------------

const CodePageLegVar = "REPRO_PWSH_CODE_PAGE_LEG"

template withPwsh(body: untyped) =
  if uncontrolledFindExe("pwsh").len == 0:
    if getEnv(CodePageLegVar).len > 0 or
        (defined(linux) and getEnv("REPROBUILD_GATE_RUN") == "1"):
      checkpoint("pwsh is not on PATH in a gate run")
      check false
    else:
      skip("pwsh is not on PATH; the hooks are run with it")
  else:
    body

proc scratchEnv(scratch: string): StringTableRef =
  result = inheritedEnvTable()
  result["HOME"] = scratch
  result["USERPROFILE"] = scratch
  result["XDG_CONFIG_HOME"] = scratch / ".config"
  result["XDG_DATA_HOME"] = scratch / ".local" / "share"
  result["XDG_CACHE_HOME"] = scratch / ".cache"
  result["POWERSHELL_TELEMETRY_OPTOUT"] = "1"
  result["POWERSHELL_UPDATECHECK"] = "Off"
  result.del("LD_PRELOAD")
  result.del(FakeReproDirVar)

proc runPwsh(script, scratch: string): CmdSplitResult =
  ## ``script`` written to a file in ``scratch`` and run by pwsh without
  ## its profile. pwsh reads the file itself as UTF-8; only what the hooks
  ## read from repro goes through the console code page.
  let file = scratch / "script.ps1"
  writeFile(file, script)
  result = runProgramSplit(uncontrolledFindExe("pwsh"),
    ["-NoLogo", "-NoProfile", "-NonInteractive", "-File", file], scratch,
    scratchEnv(scratch), timeoutMs = 120_000)
  checkpoint("pwsh -> exit " & $result.code & "\nscript:\n" & script &
    "\nstdout:\n" & result.stdout & "\nstderr:\n" & result.stderr)

const ShowVariable = """
function Show-Variable([string]$Name) {
  $v = [Environment]::GetEnvironmentVariable($Name)
  if ($null -eq $v) { [Console]::Out.WriteLine($Name + ' unset'); return }
  $hex = ([Text.Encoding]::UTF8.GetBytes($v) | ForEach-Object { $_.ToString('x2') }) -join ''
  [Console]::Out.WriteLine($Name + ' ' + $hex)
}
"""
  ## Prints a variable's value as the hex of its UTF-8 bytes, so what the
  ## case compares does not depend on the console's encoding.

proc shown(name, value: string): string =
  name & " " & hexOf(value)

proc codePagePrologue(fakeDir: string; codePage = 932): string =
  ## ``Show-Variable``, the console decoding as ``codePage``, and this
  ## binary standing in for repro.
  result = ShowVariable
  result.add("[Console]::Out.WriteLine('initial code page ' + " &
    "[Console]::OutputEncoding.CodePage)\n")
  result.add("try { [Console]::OutputEncoding = " &
    "[System.Text.Encoding]::GetEncoding(" & $codePage & ") } catch {}\n")
  result.add("[Console]::Out.WriteLine('code page ' + " &
    "[Console]::OutputEncoding.CodePage)\n")
  result.add("$env:" & FakeReproDirVar & " = " &
    powerShellSingleQuoted(fakeDir) & "\n")

proc cp932Prologue(fakeDir: string): string =
  codePagePrologue(fakeDir, 932)

proc checkCodePageLeg(lines: seq[string]; codePage = 932) =
  ## The run decoded as ``codePage``, and, in the Windows CI leg, pwsh
  ## started in a console already on the code page the leg switched it to.
  check ("code page " & $codePage) in lines
  let leg = getEnv(CodePageLegVar)
  if leg.len > 0:
    check ("initial code page " & leg) in lines

proc checkCp932Leg(lines: seq[string]) =
  checkCodePageLeg(lines, 932)

suite "dev-env pwsh output is code-page independent":

  test "ascii_literal_spells_out_each_character":
    needs(powerShellAsciiString):
      check powerShellAsciiString("") == "''"
      check powerShellAsciiString("plain $x `y") == "'plain $x `y'"
      check powerShellAsciiString("it's") == "'it''s'"
      check powerShellAsciiString("caf\u00E9") == "('caf' + [char]0x00E9)"
      check powerShellAsciiString("\u00E9") == "('' + [char]0x00E9)"
      check powerShellAsciiString("'\u2019'") ==
        "('''' + [char]0x2019 + '''')"
      check powerShellAsciiString("x\u3041e") ==
        "('x' + [char]0x3041 + 'e')"
      check powerShellAsciiString("a\nb\r\t") ==
        "('a' + [char]0x000A + 'b' + [char]0x000D + [char]0x0009)"
      check powerShellAsciiString(Smile) ==
        "('' + [char]0xD83D + [char]0xDE00)"
      check powerShellAsciiString("\x7f") == "('' + [char]0x007F)"
      # A byte outside well-formed UTF-8 reads back as U+FFFD, one for each
      # longest prefix of a well-formed sequence, as a UTF-8 decoder reads
      # it: a lone continuation byte, a cut-off sequence, a surrogate, an
      # overlong form and a byte no sequence starts with.
      check powerShellAsciiString("a\x80b") ==
        "('a' + [char]0xFFFD + 'b')"
      check powerShellAsciiString("\xE2\x80") == "('' + [char]0xFFFD)"
      check powerShellAsciiString("\xC3(") == "('' + [char]0xFFFD + '(')"
      check powerShellAsciiString("\xED\xA0\x80") ==
        "('' + [char]0xFFFD + [char]0xFFFD + [char]0xFFFD)"
      check powerShellAsciiString("\xC0\xAF\xFF") ==
        "('' + [char]0xFFFD + [char]0xFFFD + [char]0xFFFD)"
      check powerShellAsciiString("\xF4\x8F\xBF\xBF") ==
        "('' + [char]0xDBFF + [char]0xDFFF)"
      check powerShellAsciiString("\xF4\x90\x80\x80") ==
        "('' + [char]0xFFFD + [char]0xFFFD + [char]0xFFFD + [char]0xFFFD)"

  test "ascii_literal_reads_back_as_the_value":
    needs(powerShellAsciiString):
      for v in sampleValues() & @["", "it's", Marks, Utf8Text, Smile & Smile,
          "\u00A0\u0100\u07FF\u0800\uFFFF"]:
        let quoted = powerShellAsciiString(v)
        checkpoint(repr(v) & " -> " & quoted)
        check printableAscii(quoted)
        check '\n' notin quoted
        check readAsciiString(quoted, 0) == (v, quoted.len)

  test "ascii_every_pwsh_renderer_prints_printable_ascii":
    let values = sampleValues() & @["bad \xFF\xFE \xC3 \xED\xA0\x80 end"]
    var plan: ExportPlan = @[]
    for i, v in values:
      plan.add(ExportOp(kind: opSet, name: "V" & $i, value: v))
    plan.add(ExportOp(kind: opUnset, unsetName: "GONE"))
    plan.add(ExportOp(kind: opPrependPath, pathName: "PRE",
      segment: values[0], separator: values[1]))
    plan.add(ExportOp(kind: opAppendPath, pathName: "APP",
      segment: values[2], separator: values[3]))
    plan.appendReproActiveManifestMarker("/tmp/" & values[3] &
      ".rollback.json")
    plan.appendReproAppliedMarker(values[4])
    var scripts: seq[tuple[what, script: string]] = @[]
    scripts.add(("export pwsh", formatExportPlan(plan, skPwsh)))
    scripts.add(("export no-op", emitFastPathNoOpScript(skPwsh)))
    scripts.add(("untrusted-directory warning",
      formatDirectoryNotAllowed(skPwsh, "/work/" & values[0] & values[3])))

    var manifest = RollbackManifest(activationShell: skPwsh)
    for i, v in values:
      manifest.vars.add(RollbackVar(name: "V" & $i, op: rokSet, value: "new",
        previous: v, wasSet: true))
    manifest.vars.add(RollbackVar(name: "__REPRO_APPLIED", op: rokMarker,
      value: values[4]))
    scripts.add(("deactivate pwsh", formatDeactivatePwsh(manifest)))
    scripts.add(("deactivate no-op", emitNoOpScript(skPwsh)))

    for bin in ["", "/opt/" & values[0] & "/repro", "C:\\" & values[3] &
        "\\repro.exe"]:
      scripts.add(("shell hook pwsh " & repr(bin), renderPwshHook(bin)))

    var ops: seq[DevEnvShellOp] = @[]
    for i, v in values:
      ops.add(DevEnvShellOp(kind: deskSetEnv, name: "V" & $i, value: v))
    ops.add(DevEnvShellOp(kind: deskUnsetEnv, name: "GONE"))
    ops.add(DevEnvShellOp(kind: deskPrependPath, name: "PRE",
      value: values[0], separator: values[1]))
    ops.add(DevEnvShellOp(kind: deskAppendPath, name: "APP",
      value: values[2], separator: values[3]))
    ops.add(DevEnvShellOp(kind: deskSetWorkingDirectory, name: "PWD",
      value: "/work/" & values[3]))
    scripts.add(("activation powershell", renderPowerShell(ops)))

    needs(renderPowerShellUnload):
      scripts.add(("native unload", renderPowerShellUnload(["V0", "V1"],
        [(name: "PATH", value: values[0], separator: values[1]),
         (name: "PSModulePath", value: values[3], separator: ";")])))
    needs(renderNativePowerShellHook):
      scripts.add(("native hook",
        renderNativePowerShellHook("REPRO_NATIVE_SHELL_HOOK_RUNNING")))
    for (what, script) in scripts:
      checkpoint(what & ":\n" & script)
      check printableAscii(script)

  test "hook_shell_hook_reads_every_repro_call_as_utf8_and_restores":
    let bin = "/opt/" & Breakout932 & "/repro"
    let hook = renderPwshHook(bin)
    needs(powerShellAsciiString):
      let call = "& " & powerShellAsciiString(bin) &
        " @ReproArgs 2>$null | Out-String"
      check readsUtf8Around(hook, call)
      # The function above is the one place repro runs, and the hook calls
      # it for both subcommands.
      check linesHolding(hook, powerShellAsciiString(bin)) == 1
    check readsUtf8Around(renderPwshHook(""),
      "repro @ReproArgs 2>$null | Out-String")
    let lines = hook.splitLines
    var stripped: seq[string] = @[]
    for line in lines:
      stripped.add(line.strip)
    check "function __Repro-Output([string[]]$ReproArgs) {" in stripped
    check ("$deactScript = __Repro-Output @('dev-env', 'deactivate', " &
      "$env:__REPRO_ACTIVE_MANIFEST, '--shell=pwsh')") in stripped
    check ("$script = __Repro-Output @('dev-env', 'export', 'pwsh', " &
      "'--project-root', $candidate, '--pre-activation-env', $preEnvPath)") in
      stripped

  test "hook_native_hook_reads_the_repro_call_as_utf8_and_restores":
    needs(renderNativePowerShellHook):
      let hook = renderNativePowerShellHook("REPRO_NATIVE_SHELL_HOOK_RUNNING")
      check readsUtf8Around(hook, "$script = & $reproCmd @args")
      check linesHolding(hook, "& $reproCmd") == 1

  test "names_deactivate_pwsh_refuses_a_name_outside_the_allow_list":
    const bad = ["", "1X", "A-B", "A B", "X;Write-Output RAN_AS_CODE",
      "X`n", "X$Y", "ProgramFiles(x86)", "*", "PATH*", "Env:X", "X.Y",
      "\u00C4X", "X\n", "X" & Esc & "[2J"]
    for name in bad:
      for op in [rokSet, rokUnset, rokPrepend, rokAppend, rokMarker]:
        var manifest = RollbackManifest(activationShell: skPwsh)
        manifest.vars.add(RollbackVar(name: "GOOD", op: rokSet, value: "v",
          previous: "p", wasSet: true))
        manifest.vars.add(RollbackVar(name: name, op: op, value: "v",
          previous: "p", wasSet: op != rokUnset))
        checkpoint(repr(name) & " " & $op)
        expect RollbackManifestError:
          discard formatDeactivatePwsh(manifest)
    # The refusal shows a control character in the name as \xNN.
    var manifest = RollbackManifest(activationShell: skPwsh)
    manifest.vars.add(RollbackVar(name: "X" & Esc & "[2J", op: rokSet))
    try:
      discard formatDeactivatePwsh(manifest)
      check false
    except RollbackManifestError as err:
      check "X\\x1b[2J" in err.msg
      check Esc notin err.msg
    var good = RollbackManifest(activationShell: skPwsh)
    for name in ["_", "X", "x1", "Path", "__REPRO_APPLIED", "A_B_9"]:
      good.vars.add(RollbackVar(name: name, op: rokSet, value: "v",
        previous: "p", wasSet: true))
    let script = formatDeactivatePwsh(good)
    for name in ["_", "X", "x1", "Path", "__REPRO_APPLIED", "A_B_9"]:
      check ("$env:" & name & " = 'p'") in script.splitLines

  test "names_native_unload_refuses_a_name_outside_the_allow_list":
    needs(renderPowerShellUnload):
      const bad = ["", "1X", "A-B", "A B", "X;Write-Output RAN_AS_CODE",
        "X$Y", "ProgramFiles(x86)", "*", "PATH*", "Env:X", "\u00C4X", "X\n",
        "X" & Esc & "[2J"]
      for name in bad:
        checkpoint(repr(name))
        expect ValueError:
          discard renderPowerShellUnload(["GOOD", name],
            newSeq[tuple[name, value, separator: string]]())
        expect ValueError:
          discard renderPowerShellUnload(["GOOD"],
            [(name: name, value: "v", separator: ";")])
      try:
        discard renderPowerShellUnload(["X" & Esc & "[2J"],
          newSeq[tuple[name, value, separator: string]]())
        check false
      except ValueError as err:
        check "X\\x1b[2J" in err.msg
        check Esc notin err.msg
      let script = renderPowerShellUnload(["_", "X", "Path", "A_B_9"],
        [(name: "PATH", value: "/v", separator: ":")])
      for name in ["_", "X", "Path", "A_B_9"]:
        check ("Remove-Item Env:" & name & " -ErrorAction SilentlyContinue") in
          script.splitLines

  test "run_pwsh_hook_keeps_a_value_whole_under_cp932_and_cp1252":
    # One value per run, so that a script the code page breaks still parses
    # and runs: the case sees what the rest of a cut-off value does.
    withPwsh:
      for (codePage, value) in [(932, Breakout932), (1252, Breakout1252)]:
        let scratch = createTempDir("repro-pwsh-whole-" & $codePage, "")
        defer: removeDir(scratch)
        let fakeDir = scratch / "fake"
        let project = scratch / "project"
        for dir in [fakeDir, project]:
          createDir(dir)
        writeFile(project / "reprobuild.nim", "")
        var plan: ExportPlan = @[]
        plan.add(ExportOp(kind: opSet, name: "REPRO_V", value: value))
        plan.appendReproActiveManifestMarker(scratch / "x.rollback.json")
        plan.appendReproAppliedMarker("fingerprint")
        writeFile(fakeDir / "dev-env-export.out",
          formatExportPlan(plan, skPwsh))
        writeFile(fakeDir / "shell-hook.out",
          renderPwshHook(getAppFilename()))
        var script = codePagePrologue(fakeDir, codePage)
        script.add("& " & powerShellSingleQuoted(getAppFilename()) &
          " shell hook pwsh | Out-String | Invoke-Expression\n")
        script.add("Set-Location -LiteralPath " &
          powerShellSingleQuoted(project) & "\n__Repro-ShellHook\n")
        script.add("Show-Variable REPRO_V\nShow-Variable REPRO_RAN_AS_CODE\n")
        let run = runPwsh(script, scratch)
        check run.code == 0
        let lines = run.stdout.splitLines
        checkCodePageLeg(lines, codePage)
        check shown("REPRO_V", value) in lines
        check "REPRO_RAN_AS_CODE unset" in lines

  test "run_pwsh_hook_activates_and_deactivates_under_cp932":
    withPwsh:
      let scratch = createTempDir("repro-pwsh-cp932-hook", "")
      defer: removeDir(scratch)
      let fakeDir = scratch / "fake"
      let project = scratch / "project"
      let outside = scratch / "outside"
      for dir in [fakeDir, project, outside]:
        createDir(dir)
      writeFile(project / "reprobuild.nim", "")
      let values = sampleValues()
      var plan: ExportPlan = @[]
      for i, v in values:
        plan.add(ExportOp(kind: opSet, name: "REPRO_V" & $i, value: v))
      plan.appendReproActiveManifestMarker(scratch / "x.rollback.json")
      plan.appendReproAppliedMarker("fingerprint")
      writeFile(fakeDir / "dev-env-export.out", formatExportPlan(plan, skPwsh))
      var manifest = RollbackManifest(activationShell: skPwsh)
      for i, v in values:
        manifest.vars.add(RollbackVar(name: "REPRO_V" & $i, op: rokSet,
          value: v, previous: values[values.high - i], wasSet: true))
      manifest.vars.add(RollbackVar(name: "__REPRO_APPLIED", op: rokMarker,
        value: "fingerprint"))
      writeFile(fakeDir / "dev-env-deactivate.out",
        formatDeactivatePwsh(manifest))
      writeFile(fakeDir / "shell-hook.out", renderPwshHook(getAppFilename()))
      var script = cp932Prologue(fakeDir)
      # Installed the way the hook's header says, read in the console's
      # code page like any native command's output.
      script.add("& " & powerShellSingleQuoted(getAppFilename()) &
        " shell hook pwsh | Out-String | Invoke-Expression\n")
      script.add("Set-Location -LiteralPath " &
        powerShellSingleQuoted(project) & "\n__Repro-ShellHook\n")
      for i in 0 ..< values.len:
        script.add("Show-Variable REPRO_V" & $i & "\n")
      script.add("[Console]::Out.WriteLine('after export ' + " &
        "[Console]::OutputEncoding.CodePage)\n")
      script.add("Set-Location -LiteralPath " &
        powerShellSingleQuoted(outside) & "\n__Repro-ShellHook\n")
      script.add("[Console]::Out.WriteLine('deactivated')\n")
      for i in 0 ..< values.len:
        script.add("Show-Variable REPRO_V" & $i & "\n")
      script.add("Show-Variable __REPRO_APPLIED\nShow-Variable REPRO_RAN_AS_CODE\n")
      script.add("[Console]::Out.WriteLine('after deactivate ' + " &
        "[Console]::OutputEncoding.CodePage)\n")
      let run = runPwsh(script, scratch)
      check run.code == 0
      let lines = run.stdout.splitLines
      checkCp932Leg(lines)
      let split = lines.find("deactivated")
      check split > 0
      if split > 0:
        for i, v in values:
          check shown("REPRO_V" & $i, v) in lines[0 ..< split]
          check shown("REPRO_V" & $i, values[values.high - i]) in
            lines[split .. ^1]
      check "__REPRO_APPLIED unset" in lines
      check "REPRO_RAN_AS_CODE unset" in lines
      # The console's code page is put back after each call.
      check "after export 932" in lines
      check "after deactivate 932" in lines

  test "run_pwsh_hook_reads_repro_output_as_utf8_under_cp932":
    withPwsh:
      let scratch = createTempDir("repro-pwsh-cp932-utf8", "")
      defer: removeDir(scratch)
      let fakeDir = scratch / "fake"
      let project = scratch / "project"
      for dir in [fakeDir, project]:
        createDir(dir)
      writeFile(project / "reprobuild.nim", "")
      # UTF-8 that is not ASCII, as a repro that writes values as they are prints.
      writeFile(fakeDir / "dev-env-export.out",
        "$env:REPRO_W = '" & Utf8Text & "'\n$env:__REPRO_APPLIED = 'x'\n")
      var script = cp932Prologue(fakeDir)
      script.add(renderPwshHook(getAppFilename()))
      script.add("Set-Location -LiteralPath " &
        powerShellSingleQuoted(project) & "\n__Repro-ShellHook\n")
      script.add("Show-Variable REPRO_W\n")
      script.add("[Console]::Out.WriteLine('after export ' + " &
        "[Console]::OutputEncoding.CodePage)\n")
      let run = runPwsh(script, scratch)
      check run.code == 0
      let lines = run.stdout.splitLines
      checkCp932Leg(lines)
      check shown("REPRO_W", Utf8Text) in lines
      check "after export 932" in lines

  test "run_pwsh_native_hook_unloads_and_activates_under_cp932":
    withPwsh:
      needs(renderNativePowerShellHook):
        needs(renderPowerShellUnload):
          let scratch = createTempDir("repro-pwsh-cp932-native", "")
          defer: removeDir(scratch)
          let fakeDir = scratch / "fake"
          createDir(fakeDir)
          let values = sampleValues()
          var ops: seq[DevEnvShellOp] = @[]
          for i, v in values:
            ops.add(DevEnvShellOp(kind: deskSetEnv, name: "REPRO_V" & $i,
              value: v))
          writeFile(fakeDir / "__repro-native-shell-activate.out",
            renderPowerShellUnload(["REPRO_OLD"],
              [(name: "REPRO_LIST", value: values[3], separator: ";")]) &
            renderPowerShell(ops) &
            "$env:REPRO_W = '" & Utf8Text & "'\n")
          let hookFile = scratch / "native-hook.ps1"
          writeFile(hookFile,
            renderNativePowerShellHook("REPRO_NATIVE_SHELL_HOOK_RUNNING"))
          var script = cp932Prologue(fakeDir)
          script.add("$env:REPROBUILD_REPRO = " &
            powerShellSingleQuoted(getAppFilename()) & "\n")
          script.add("$env:REPRO_OLD = 'old'\n")
          # values[3] holds no ``;``, so it is one entry of the list.
          script.add("$env:REPRO_LIST = 'keep;' + " &
            powerShellAsciiString(values[3]) & "\n")
          script.add(". " & powerShellSingleQuoted(hookFile) & "\n")
          for i in 0 ..< values.len:
            script.add("Show-Variable REPRO_V" & $i & "\n")
          script.add("Show-Variable REPRO_OLD\nShow-Variable REPRO_LIST\n" &
            "Show-Variable REPRO_W\nShow-Variable REPRO_RAN_AS_CODE\n")
          script.add("[Console]::Out.WriteLine('after hook ' + " &
            "[Console]::OutputEncoding.CodePage)\n")
          let run = runPwsh(script, scratch)
          check run.code == 0
          let lines = run.stdout.splitLines
          checkCp932Leg(lines)
          for i, v in values:
            check shown("REPRO_V" & $i, v) in lines
          check "REPRO_OLD unset" in lines
          check shown("REPRO_LIST", "keep") in lines
          check shown("REPRO_W", Utf8Text) in lines
          check "REPRO_RAN_AS_CODE unset" in lines
          check "after hook 932" in lines
