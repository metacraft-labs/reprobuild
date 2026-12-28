## Names from workspace metadata, as `repro prompt` prints them.

import std/unicode

proc promptText*(name: string): string =
  ## ``name`` with every character a shell or prompt framework may give a
  ## meaning of its own shown as ``?``. A prompt is expanded after it is
  ## assembled (bash's ``PS1``, zsh's ``%`` sequences), and the frameworks
  ## differ, so what passes is listed: ASCII letters and digits, the
  ## punctuation usual in branch names, and characters outside ASCII except
  ## control and text-direction ones.
  const Plain = {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '.', '_', '/', '-', '+',
    '@', '=', ':', ','}
  for rune in name.runes:
    let code = int(rune)
    if code < 0x80:
      result.add(if char(code) in Plain: char(code) else: '?')
    elif code in 0x80 .. 0x9F or code == 0x061C or
        code in 0x200E .. 0x200F or code in 0x2028 .. 0x202E or
        code in 0x2066 .. 0x2069:
      result.add('?')
    else:
      result.add(rune)
