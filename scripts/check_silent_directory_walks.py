#!/usr/bin/env python3
"""Refuse a directory walk that hides a failure where its answer decides
what is deleted, overwritten or kept.

WHY THIS EXISTS
===============

``std/os.walkDir`` yields nothing for a directory it cannot open, unless it
is told ``checkDir = true``; on POSIX it ends the same way at the last entry
and at a read error, with ``checkDir = true`` too. ``walkDirRec`` with
``checkDir = true`` checks the top directory only, and ``walkFiles``, ``walkDirs`` and ``walkPattern`` report
nothing. "It could not be read" then looks like "nothing is there".

HOW TO SATISFY IT
=================

Use ``repro_core/directory_listing.listDirectory``: every entry, or an
``OSError`` that names the directory. A walk that may stay silent says why, on
its own line or in the whole-line comments directly above it::

    # silent-walk-ok: <reason>

The reason is mandatory.

WHAT IT COVERS
==============

The routines named in ``scripts/deletion-deciding-routines.tsv``: a path, and
a routine of that file or ``*`` for all of it. Every walk written directly in
one of them is checked, however it is called, and also when it is only passed
on. A row whose file or routine is gone is refused, so that a rename does not
silently end the check. Comments and string literals are not code here.

A change that adds a routine whose walk of a directory decides what is
deleted, overwritten or kept adds that routine to the list.

``python3 scripts/check_silent_directory_walks.py --self-test`` runs
the shapes at the end of this file: refused ones and allowed ones.
"""
import argparse
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
NAME = "check_silent_directory_walks"
TABLE = "scripts/deletion-deciding-routines.tsv"

WALKS = {"walkdir", "walkdirrec", "walkdirs", "walkfiles", "walkpattern",
         "staticwalkdir"}
IDENTIFIER = re.compile(r"[A-Za-z_\x80-\uffff][\w]*")
NOT_A_USE = re.compile(r"^\s*(?:import|from|export|include|except)\b")
WAIVER = re.compile(r"silent-walk-ok:\s*\S")
ROUTINE = re.compile(r"^(\s*)(?:proc|func|iterator|template|method|macro)\s+"
                     r"`?(\w+)`?")


def norm(name: str) -> str:
    """Nim ignores case and underscores after an identifier's first letter."""
    return name[:1] + name[1:].replace("_", "").lower()


def same_name(a: str, b: str) -> bool:
    return norm(a) == norm(b)


def uses_walk(line: str) -> bool:
    """Whether ``line`` (code only) names a walk other than to import or
    define it: however it is called, and also when it is only passed on."""
    if NOT_A_USE.match(line):
        return False
    defined = ROUTINE.match(line)
    start = defined.end() if defined else 0
    return any(norm(m.group()) in WALKS
               for m in IDENTIFIER.finditer(line, start))


def code_lines(text: str) -> list[str]:
    """``text`` by lines, with comments and string contents blanked."""
    out = []
    i, n = 0, len(text)
    while i < n:
        if text.startswith("#[", i) or text.startswith("##[", i):
            opening, closing = (("##[", "]##") if text.startswith("##[", i)
                                else ("#[", "]#"))
            depth = 0
            while i < n:
                if text.startswith(opening, i):
                    depth += 1
                    out.append(" " * len(opening))
                    i += len(opening)
                elif text.startswith(closing, i):
                    depth -= 1
                    out.append(" " * len(closing))
                    i += len(closing)
                    if depth == 0:
                        break
                else:
                    out.append("\n" if text[i] == "\n" else " ")
                    i += 1
        elif text[i] == "#":
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
        elif text.startswith('"""', i):
            end = text.find('"""', i + 3)
            end = n if end < 0 else end + 3
            while end < n and text[end] == '"':
                end += 1
            out.append("".join("\n" if c == "\n" else " " for c in text[i:end]))
            i = end
        elif text[i] == '"':
            raw = i > 0 and (text[i - 1].isalnum() or text[i - 1] == "_")
            j = i + 1
            while j < n and text[j] != "\n":
                if not raw and text[j] == "\\":
                    j += 2
                elif text[j] == '"':
                    if raw and text.startswith('""', j):
                        j += 2
                        continue
                    break
                else:
                    j += 1
            j = min(j + 1, n) if j < n and text[j] == '"' else min(j, n)
            out.append(" " * (j - i))
            i = j
        elif text[i] == "'" and not (i > 0 and
                                     (text[i - 1].isalnum() or
                                      text[i - 1] == "_")):
            # The closing quote: after an escape, not the escaped character.
            j = text.find("'", i + (3 if text.startswith("'\\", i) else 2))
            if j < 0 or "\n" in text[i:j]:
                j = i
            out.append(" " * (j + 1 - i))
            i = j + 1
        else:
            out.append(text[i])
            i += 1
    return "".join(out).split("\n")


def routine_spans(code: list[str], name: str) -> list[tuple[int, int]]:
    """Line ranges [first, last) of every routine ``name``."""
    spans = []
    for start, line in enumerate(code):
        match = ROUTINE.match(line)
        if not match or not same_name(match.group(2), name):
            continue
        indent = len(match.group(1))
        end = start + 1
        # A signature may close on a line indented no deeper than the routine.
        depth = line.count("(") - line.count(")")
        while end < len(code):
            text = code[end]
            if depth <= 0 and text.strip() and \
                    len(text) - len(text.lstrip()) <= indent:
                break
            depth += text.count("(") - text.count(")")
            end += 1
        spans.append((start, end))
    return spans


def waived(lines: list[str], code: list[str], index: int) -> bool:
    """Whether a comment on the line, or in the whole-line comments directly
    above it, carries the waiver. ``code`` has only code: what a line has and
    its code has not is a comment, or a string, which no waiver is read from."""
    def in_comment(k: int) -> bool:
        match = WAIVER.search(lines[k])
        return bool(match) and "#" in lines[k][:match.start()] and \
            comment_start(lines[k], code[k]) <= match.start()
    if in_comment(index):
        return True
    above = index - 1
    while above >= 0 and lines[above].lstrip().startswith("#"):
        if in_comment(above):
            return True
        above -= 1
    return False


def comment_start(line: str, code: str) -> int:
    """Where the line's trailing comment starts: the first `#` after the last
    code character."""
    at = line.find("#", len(code.rstrip()))
    return at if at >= 0 else len(line)


def scan(text: str, routine: str) -> tuple[list[int], bool]:
    """Refused line numbers, and whether ``routine`` was found."""
    lines = text.split("\n")
    code = code_lines(text)
    spans = ([(0, len(code))] if routine == "*"
             else routine_spans(code, routine))
    found = [i + 1 for first, last in spans for i in range(first, last)
             if uses_walk(code[i]) and not waived(lines, code, i)]
    return sorted(set(found)), bool(spans)


def read_table(text: str) -> list[tuple[str, str]]:
    rows = []
    for number, line in enumerate(text.splitlines(), 1):
        if not line.strip() or line.startswith("#"):
            continue
        cells = line.split("\t")
        if len(cells) != 3 or not all(cell.strip() for cell in cells):
            raise ValueError(f"{TABLE}:{number}: want <path>\\t<routine or *>"
                             "\\t<what its answer decides>")
        rows.append((cells[0], cells[1]))
    return rows


def check(root: pathlib.Path) -> int:
    rows = read_table((root / TABLE).read_text(encoding="utf-8"))
    if not rows:
        print(f"{NAME}: {TABLE} names no routine", file=sys.stderr)
        return 1
    problems = []
    for path, routine in rows:
        file = root / path
        if not file.is_file():
            problems.append(f"{path}: named in {TABLE} and not there")
            continue
        refused, present = scan(file.read_text(encoding="utf-8"), routine)
        if not present:
            problems.append(f"{path}: {TABLE} names the routine {routine}, "
                            "which is not in it")
        for number in refused:
            problems.append(f"{path}:{number}: this walk does not say when it "
                            "could not read a directory, and its answer "
                            "decides what is deleted or kept")
    for problem in problems:
        print(problem, file=sys.stderr)
    if problems:
        print(f"{NAME}: use repro_core/directory_listing.listDirectory, or "
              "say why the walk may stay silent: `# silent-walk-ok: "
              "<reason>`", file=sys.stderr)
        return 1
    print(f"{NAME}: OK ({len(rows)} rows)")
    return 0


SELF_TEST = [
    # (source, routine, refused lines, routine found)
    ('proc f() =\n  for k, p in walkDir(d):\n    discard\n', "f", [2], True),
    ('proc f() =\n  for p in walkDir(d, checkDir = true): discard\n', "f",
     [2], True),
    ('proc f() =\n  for p in walkDirRec(d): discard\n', "*", [2], True),
    ('proc f() =\n  for p in walkFiles(d / "*"): discard\n', "f", [2], True),
    ('proc f() =\n  for p in walk_dir(d): discard\n', "f", [2], True),
    ('proc f() =\n  for p in walkPattern d: discard\n', "f", [2], True),
    ('proc f() =\n  for p in d.walkDirs(): discard\n', "f", [2], True),
    ('proc f(a: int;\n  b: int\n): int =\n  for p in walkDir(d): discard\n',
     "f", [4], True),
    ('proc f() =\n  for e in listDirectory(d): discard\n', "f", [], True),
    ('proc f() =\n  # silent-walk-ok: only counted\n'
     '  for p in walkDir(d): discard\n', "f", [], True),
    ('proc f() =\n  for p in walkDir(d): discard # silent-walk-ok: a log\n',
     "f", [], True),
    ('proc f() =\n  for p in walkDir(d): discard # silent-walk-ok:\n', "f",
     [2], True),
    ('proc f() =\n  ## walkDir(d) is silent\n  echo "walkDir(d)"\n', "f", [],
     True),
    ('proc f() =\n  #[ walkDir(d) #[ x ]# ]# discard walkDir(d)\n', "f", [2],
     True),
    ('proc g() =\n  for p in walkDir(d): discard\nproc f() =\n  discard\n',
     "f", [], True),
    ('proc g() = discard\n', "f", [], False),
    ('iterator walkDirs2(d: string) = discard\n', "*", [], True),
    ('proc f() =\n  for k, p in d.walkDir:\n    discard\n', "f", [2], True),
    ('proc f() =\n  let a = toSeq(d.walkDir)\n', "f", [2], True),
    ('proc f() =\n  for p in walkFiles "*.x": discard\n', "f", [2], True),
    ('proc f() =\n  for p in walkDir $d: discard\n', "f", [2], True),
    ('proc f() =\n  for p in `walkDir`(d): discard\n', "f", [2], True),
    ('from std/os import walkDir\n', "*", [], True),
    ("proc f() =\n  if c == '\\'': (for p in walkDir(d): g('x'))\n", "f", [2],
     True),
    ("proc f() =\n  if c == ')' or c == '\\'':\n    discard\n"
     "proc g() =\n  for p in walkDir(d): discard\n", "f", [], True),
    ('##[ a lone #[ here ]##\nproc f() =\n  discard walkDir(d)\n', "f", [3],
     True),
    ('proc f() =\n  discard r"C:\\"; discard walkDir(d)\n', "f", [2], True),
    ('proc f() =\n  discard """x "walkDir" """; g()\n', "f", [], True),
    ('proc f() =\n  echo "# silent-walk-ok: x"; discard walkDir(d)\n', "f",
     [2], True),
    ('proc f() =\n  when a:\n    discard\n  else:\n    discard walkDir(d)\n',
     "f", [5], True),
    ('proc f(a: int) = discard\nproc f() =\n  discard walkDir(d)\n', "f",
     [3], True),
]


def self_test() -> int:
    bad = 0
    for source, routine, refused, present in SELF_TEST:
        got = scan(source, routine)
        if got != (refused, present):
            bad += 1
            print(f"{NAME}: self-test: {source!r} {routine}: got {got}, "
                  f"want {(refused, present)}", file=sys.stderr)
    if bad:
        return 1
    print(f"{NAME}: self-test OK ({len(SELF_TEST)} shapes)")
    return 0


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--root", type=pathlib.Path, default=ROOT)
    args = parser.parse_args(argv)
    return self_test() if args.self_test else check(args.root)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
