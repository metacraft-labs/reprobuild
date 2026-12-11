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
