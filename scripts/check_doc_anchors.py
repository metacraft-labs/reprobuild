#!/usr/bin/env python3
"""Fail on a Markdown link whose `#fragment` names no heading of its target.

Usage:
    python3 scripts/check_doc_anchors.py [ROOT] [DIR ...]

ROOT defaults to this checkout; each DIR (relative to ROOT) is scanned for
`*.md` files, default `docs`. For every inline link
`[text](target#fragment)` whose target is a Markdown file that exists (or is
empty, meaning the page itself), the fragment must equal an anchor the target
page produces on github.com. A finding names file, line, link and target, and
the exit status is 1; a clean tree prints `doc anchors: OK` and exits 0.

Why this exists: ten pages linked to `three-modes.md#mode-1--layout-as-manifest`
while the heading carried an italic language list, so its real anchor was
`mode-1--layout-as-manifest-supported-for-nim-rust-...` and every link opened
the page at its top. The heading now carries no language list, so adding a
language no longer moves the anchor; this gate holds every such link.
The published site under docs/users/ has its own gate (`just check-links`,
docs/users/src/check_links.nim); this one covers the Markdown read on
github.com, which nothing checked.

Scope, deliberately narrow:
- Only fragments are judged. A link to a file that does not exist is a
  different defect class with its own issues; it is skipped here rather than
  half-checked.
- Links inside fenced code blocks and inline code spans are not links.
- External URLs (`scheme:`) are skipped.

Anchors are computed the way GitHub's renderer does it (the rule is documented
at https://docs.github.com/en/get-started/writing-on-github/getting-started-with-writing-and-formatting-on-github/basic-writing-and-formatting-syntax#section-links
and implemented in github/cmark-gfm's toc filter): take the heading's rendered
text, lower-case it, drop every character that is not a letter, digit, space,
hyphen or underscore, turn each space into a hyphen, and suffix `-1`, `-2`, ...
to repeats. Explicit `<a id="...">` / `<a name="...">` anchors count too.
"""

from __future__ import annotations

import html
import pathlib
import re
import sys
import unicodedata

ROOT = pathlib.Path(__file__).resolve().parent.parent
DEFAULT_DIRS = ["docs"]

FENCE_RE = re.compile(r"^\s{0,3}(```+|~~~+)")
ATX_RE = re.compile(r"^\s{0,3}(#{1,6})\s+(.*?)\s*#*\s*$")
SETEXT_RE = re.compile(r"^\s{0,3}(=+|-+)\s*$")
HTML_ANCHOR_RE = re.compile(r"""<a\s+[^>]*?(?:id|name)\s*=\s*["']([^"']+)["']""", re.I)
CODE_SPAN_RE = re.compile(r"(`+)(.+?)\1")
# An inline link or image: `](target)` with an optional "title". The target
# may not contain whitespace or parentheses, which covers every link these
# documents write.
LINK_RE = re.compile(r"\]\(\s*<?([^()\s>]*)>?(?:\s+\"[^\"]*\")?\s*\)")


def heading_text(raw: str) -> str:
    """The rendered text of a heading line: inline markup removed.

    Code spans and backslash-escaped characters are set aside first and
    restored last: their content renders literally, so `<identifier>` or
    `__init__` inside backticks must survive the tag, entity and emphasis
    stripping applied to the rest of the heading.
    """
    spans: list[str] = []

    def hold(m: re.Match) -> str:
        body = m.group(2)
        # CommonMark 6.1: one space is stripped from each side, only when
        # both sides carry one and the span is not all spaces.
        if len(body) >= 2 and body[0] == body[-1] == " " and body.strip():
            body = body[1:-1]
        return hold_literal(body)

    def hold_literal(body: str) -> str:
        spans.append(body)
        return f"\x00{len(spans) - 1}\x00"

    text = CODE_SPAN_RE.sub(hold, raw)
    # CommonMark 2.4: a backslash before ASCII punctuation makes it literal,
    # so `\_x\_` renders `_x_` and must not be read as emphasis below.
    text = re.sub(r"\\([!-/:-@\[-`{-~])", lambda m: hold_literal(m.group(1)), text)
    text = re.sub(r"!?\[([^\]]*)\]\([^)]*\)", r"\1", text)  # links, images
    text = re.sub(r"<[^>]+>", "", text)  # inline HTML tags
    # An entity renders as its character: `A &amp; B` reads `A & B`, whose
    # `&` the slug then drops (anchor `a--b`, not `a-amp-b`).
    text = html.unescape(text)
    text = re.sub(r"\*+", "", text)  # `*` emphasis works intraword too
    # `_` / `__` emphasis does not open or close inside a word (CommonMark
    # 6.2), so `snake_case` and `foo__bar__baz` keep their underscores. The
    # `\w` guards include `_`, so a delimiter run is taken whole.
    text = re.sub(r"(?<!\w)(_+)(?=\S)(.+?)(?<=\S)\1(?!\w)", r"\2", text)
    return re.sub(r"\x00(\d+)\x00", lambda m: spans[int(m.group(1))], text)


def slugify(text: str) -> str:
    """GitHub's heading slug of already-rendered heading text."""
    out = []
    for ch in text.lower():
        if ch in " -_" or ch.isalnum() or unicodedata.category(ch).startswith("M"):
            out.append("-" if ch == " " else ch)
    return "".join(out)


def strip_code(lines: list[str]) -> list[tuple[int, str]]:
    """(1-based line number, text) of every line outside a fenced block."""
    kept, fence = [], None
    for number, line in enumerate(lines, 1):
        m = FENCE_RE.match(line)
        if fence is None and m:
            # The closing fence uses the same character and is at least as
            # long as the opening one (CommonMark 4.5), so a ``` line inside
            # a ```` block does not end it.
            fence = m.group(1)
            continue
        if fence is not None:
            closer = line.strip()
            if closer.startswith(fence) and set(closer) == {fence[0]}:
                fence = None
            continue
        kept.append((number, line))
    return kept


def anchors_of(path: pathlib.Path) -> set[str]:
    """Every anchor github.com produces for the Markdown file at `path`."""
    lines = strip_code(path.read_text(encoding="utf-8").splitlines())
    seen: dict[str, int] = {}
    anchors: set[str] = set()
    previous = ""
    for _, line in lines:
        anchors.update(m.lower() for m in HTML_ANCHOR_RE.findall(line))
        text = None
        m = ATX_RE.match(line)
        if m:
            text = m.group(2)
        elif SETEXT_RE.match(line) and previous.strip() and not previous.startswith((" " * 4, "\t")):
            # A setext underline promotes the paragraph line above it. A lone
            # `---` after a blank line is a thematic break, not a heading.
            text = previous.strip()
        previous = line
        if text is None:
            continue
        slug = slugify(heading_text(text))
        count = seen.get(slug, 0)
        seen[slug] = count + 1
        anchors.add(slug if count == 0 else f"{slug}-{count}")
    return anchors


def check(root: pathlib.Path, dirs: list[str]) -> list[str]:
    findings: list[str] = []
    cache: dict[pathlib.Path, set[str]] = {}
    for d in dirs:
        for page in sorted((root / d).rglob("*.md")):
            for number, line in strip_code(page.read_text(encoding="utf-8").splitlines()):
                prose = CODE_SPAN_RE.sub("", line)
                for target in LINK_RE.findall(prose):
                    if "#" not in target or re.match(r"^[a-zA-Z][a-zA-Z0-9+.-]*:", target):
                        continue
                    file_part, fragment = target.split("#", 1)
                    dest = (page.parent / file_part).resolve() if file_part else page
                    if dest.suffix != ".md" or not dest.is_file():
                        continue
                    if dest not in cache:
                        cache[dest] = anchors_of(dest)
                    if fragment.lower() not in cache[dest]:
                        rel = page.relative_to(root)
                        findings.append(
                            f"{rel}:{number}: link `{target}` names no heading of "
                            f"{dest.relative_to(root) if dest.is_relative_to(root) else dest}"
                        )
    return findings


def main(argv: list[str]) -> int:
    root = pathlib.Path(argv[0]).resolve() if argv else ROOT
    dirs = argv[1:] or DEFAULT_DIRS
    for d in dirs:
        if not (root / d).is_dir():
            # Never a silent pass over a directory that is not there.
            print(f"check_doc_anchors: {root / d} is not a directory", file=sys.stderr)
            return 2
    findings = check(root, dirs)
    for f in findings:
        print(f, file=sys.stderr)
    if findings:
        print(f"check_doc_anchors: {len(findings)} broken anchor(s)", file=sys.stderr)
        return 1
    print("doc anchors: OK")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
