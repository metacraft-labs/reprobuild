## PowerShell single-quoted string literals.
##
## Inside a single-quoted string PowerShell expands nothing, and the one
## sequence it reads specially is a quote character followed by another,
## which stands for the second of the two. A quote character on its own ends
## the string. PowerShell counts five characters as single quotes: the ASCII
## ``'`` and the typographic U+2018, U+2019, U+201A and U+201B
## (about_Quoting_Rules,
## https://learn.microsoft.com/powershell/module/microsoft.powershell.core/about/about_quoting_rules).
## A literal that doubles only the ASCII quote therefore ends early at a
## typographic one, and the rest of the value is read as PowerShell code.
## ``powerShellSingleQuoted`` doubles all five, each with itself, so the
## literal reads back as the value, character for character.

import std/strutils

const PowerShellSingleQuoteMarks* = ["'", "\u2018", "\u2019", "\u201A",
                                     "\u201B"]
  ## Every character PowerShell reads as a single quote, in UTF-8.

proc powerShellSingleQuoted*(value: string): string =
  ## ``value`` as a PowerShell single-quoted string literal, quotes included.
  ## Every character PowerShell reads as a single quote
  ## (``PowerShellSingleQuoteMarks``) is doubled; everything else, line
  ## breaks and ``$`` included, is kept as it is.
  result = newStringOfCap(value.len + 2)
  result.add('\'')
  var i = 0
  while i < value.len:
    var mark = ""
    for candidate in PowerShellSingleQuoteMarks:
      if value.continuesWith(candidate, i):
        mark = candidate
        break
    if mark.len > 0:
      result.add(mark)
      result.add(mark)
      i += mark.len
    else:
      result.add(value[i])
      inc i
  result.add('\'')

# ---------------------------------------------------------------------
# Code-page independent literals
# ---------------------------------------------------------------------
#
# PowerShell decodes what a native command prints with
# ``[Console]::OutputEncoding``, the console code page unless the reader
# sets it, so a script that ``repro`` prints and a shell hook reads through
# ``Invoke-Expression`` is decoded as cp932, cp1252 and so on, not as the
# UTF-8 it is written in. Read that way, the UTF-8 form of a character can
# turn into other characters, a typographic quote among them: U+0451 is
# ``D1 91`` and cp1252 reads ``91`` as U+2018; U+3041 followed by ``e`` is
# ``E3 81 81 65`` and cp932 reads ``81 65`` as U+2018. Such a quote is not
# doubled, so it ends the literal early. Printable ASCII reads back the same
# in every code page a console uses, so a literal written in it does too.

proc wellFormedUtf8At(s: string; i: int): tuple[codePoint, len: int] =
  ## The code point of the well-formed UTF-8 sequence that starts at byte
  ## ``i`` of ``s``, and its length. When none starts there, ``codePoint``
  ## is -1 and ``len`` is the length of the longest prefix of one, at least
  ## 1: the bytes a UTF-8 decoder replaces with one U+FFFD (the Unicode
  ## Standard, table 3-7 and "U+FFFD Substitution of Maximal Subparts").
  let lead = ord(s[i])
  var need = 0
  var lo = 0x80
  var hi = 0xBF
  var cp = 0
  case lead
  of 0x00..0x7F: return (lead, 1)
  of 0xC2..0xDF: need = 1; cp = lead and 0x1F
  of 0xE0: need = 2; cp = lead and 0x0F; lo = 0xA0
  of 0xE1..0xEC, 0xEE, 0xEF: need = 2; cp = lead and 0x0F
  of 0xED: need = 2; cp = lead and 0x0F; hi = 0x9F
  of 0xF0: need = 3; cp = lead and 0x07; lo = 0x90
  of 0xF1..0xF3: need = 3; cp = lead and 0x07
  of 0xF4: need = 3; cp = lead and 0x07; hi = 0x8F
  else: return (-1, 1)
  var j = i + 1
  for _ in 1 .. need:
    if j >= s.len or ord(s[j]) < lo or ord(s[j]) > hi:
      return (-1, j - i)
    cp = (cp shl 6) or (ord(s[j]) and 0x3F)
    lo = 0x80
    hi = 0xBF
    inc j
  (cp, j - i)

proc powerShellCharCast(codeUnit: int): string =
  "[char]0x" & toHex(codeUnit, 4)

proc powerShellAsciiString*(value: string): string =
  ## ``value`` as a PowerShell string expression written in printable ASCII
  ## only, so it reads back as ``value`` whatever code page its bytes are
  ## decoded with. A value that is printable ASCII is
  ## ``powerShellSingleQuoted(value)``. Any other value is a parenthesized
  ## concatenation of the single-quoted runs of its printable ASCII and one
  ## ``[char]0xHHHH`` per UTF-16 code unit of every other character, line
  ## breaks and other control characters included, so the expression stays
  ## on one line: ``('caf' + [char]0x00E9)``. It opens with ``''`` when the
  ## value does not start with printable ASCII, so every ``+`` joins
  ## strings. A byte that is not part of well-formed UTF-8 reads back as
  ## U+FFFD, as a UTF-8 decoder reads it. Windows PowerShell 5.1 and
  ## PowerShell 7 read the expression alike, anywhere a single-quoted
  ## literal may stand: an argument, an operand, the target of ``&``.
  var plain = true
  for c in value:
    if c notin {' '..'~'}:
      plain = false
      break
  if plain:
    return powerShellSingleQuoted(value)
  var parts: seq[string] = @[]
  var run = ""
  var i = 0
  while i < value.len:
    if value[i] in {' '..'~'}:
      run.add(value[i])
      inc i
      continue
    if run.len > 0:
      parts.add(powerShellSingleQuoted(run))
      run = ""
    let (codePoint, len) = wellFormedUtf8At(value, i)
    let code = if codePoint < 0: 0xFFFD else: codePoint
    if code > 0xFFFF:
      parts.add(powerShellCharCast(0xD800 + ((code - 0x10000) shr 10)))
      parts.add(powerShellCharCast(0xDC00 + ((code - 0x10000) and 0x3FF)))
    else:
      parts.add(powerShellCharCast(code))
    i += len
  if run.len > 0:
    parts.add(powerShellSingleQuoted(run))
  if not parts[0].startsWith("'"):
    parts.insert("''", 0)
  "(" & parts.join(" + ") & ")"

proc isPowerShellEnvName*(name: string): bool =
  ## Whether ``name`` may be written into ``$env:<name>`` and
  ## ``Remove-Item Env:<name>`` as it is: a letter or ``_``, then letters,
  ## digits and ``_`` (``^[A-Za-z_][A-Za-z0-9_]*$``). In either place any
  ## other character either ends the name, so the rest of the line is read
  ## as code, or changes what it names (``Env:`` takes wildcards). The
  ## renderers refuse such a name instead of quoting it.
  if name.len == 0 or name[0] notin {'A'..'Z', 'a'..'z', '_'}:
    return false
  for c in name:
    if c notin {'A'..'Z', 'a'..'z', '0'..'9', '_'}:
      return false
  true
