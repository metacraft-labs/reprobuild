"""scripts/check_doc_anchors.py refuses a link fragment that names no heading.

Ten user-guide pages linked to `three-modes.md#mode-1--layout-as-manifest`
while the heading read `## Mode 1 — layout-as-manifest *(supported for Nim,
...)*`. github.com derives the anchor from the whole heading text, so the real
anchor carried the language list and every link opened the page at its top.

The first case runs the real script over this checkout's docs/: it fails while
any such link exists. The rest run the real script, with the real Python, over
scratch Markdown trees, because those cases need pages this checkout must not
carry (a broken link, a code block that only looks like one). Nothing is
mocked.
"""

from pathlib import Path
import importlib.util
import subprocess
import sys
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "check_doc_anchors.py"

_spec = importlib.util.spec_from_file_location("check_doc_anchors", SCRIPT)
anchors = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(anchors)


def run(root: Path, *dirs: str) -> subprocess.CompletedProcess:
    return subprocess.run(
        [sys.executable, "-I", str(SCRIPT), str(root), *dirs],
        capture_output=True,
        text=True,
        check=False,
    )


class ThisCheckout(unittest.TestCase):
    def test_every_docs_fragment_names_a_heading(self):
        r = run(ROOT)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("doc anchors: OK", r.stdout)

    def test_the_mode_1_links_resolve(self):
        # The ten links the defect was about, held by name: the target page
        # must produce the anchor they use.
        page = ROOT / "docs" / "user-guide" / "three-modes.md"
        self.assertIn("mode-1--layout-as-manifest", anchors.anchors_of(page))


class Slug(unittest.TestCase):
    def test_github_slug_of_the_old_mode_1_heading(self):
        # The slug the issue derived by GitHub's rule; the old links did not
        # use it, which is the defect.
        text = "Mode 1 — layout-as-manifest *(supported for Nim, Rust, Go, Python, JS/TS, C/C++, Fortran, Zig, D)*"
        self.assertEqual(
            anchors.slugify(anchors.heading_text(text)),
            "mode-1--layout-as-manifest-supported-for-nim-rust-go-python-jsts-cc-fortran-zig-d",
        )

    def test_markup_is_rendered_away(self):
        self.assertEqual(
            anchors.slugify(anchors.heading_text("Mode 1 debugging — `repro show-conventions`")),
            "mode-1-debugging--repro-show-conventions",
        )
        self.assertEqual(
            anchors.slugify(anchors.heading_text("See [the guide](x.md) _now_")),
            "see-the-guide-now",
        )

    def test_code_span_content_is_literal(self):
        # github.com keeps `<identifier>` and `__init__` inside backticks as
        # text; only markup outside a code span is rendered away.
        self.assertEqual(
            anchors.slugify(anchors.heading_text("`kernel = <identifier>`")),
            "kernel--identifier",
        )
        self.assertEqual(
            anchors.slugify(anchors.heading_text("The `__init__` hook <em>now</em>")),
            "the-__init__-hook-now",
        )

    def test_literal_text_github_keeps(self):
        # `_` emphasis does not work inside a word, an entity renders as its
        # character and a backslash escape is literal (CommonMark 6.2, 2.5,
        # 2.4). Reading any of them as markup moves the anchor.
        cases = {
            "foo__bar__baz": "foo__bar__baz",
            "snake_case and _emph_": "snake_case-and-emph",
            "A &amp; B": "a--b",
            "Use \\_x\\_ literally": "use-_x_-literally",
            "`a &amp; b`": "a-amp-b",
        }
        for heading, slug in cases.items():
            with self.subTest(heading=heading):
                self.assertEqual(anchors.slugify(anchors.heading_text(heading)), slug)


class Scratch(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="doc-anchors-"))
        self.addCleanup(lambda: __import__("shutil").rmtree(self.root, ignore_errors=True))
        (self.root / "docs" / "sub").mkdir(parents=True)

    def write(self, rel: str, body: str) -> None:
        (self.root / rel).write_text(textwrap.dedent(body), encoding="utf-8")

    def test_the_issue_reproduced_is_refused(self):
        self.write("docs/modes.md", "# Modes\n\n## Mode 1 — layout *(for Nim, Go)*\n\ntext\n")
        self.write("docs/sub/go.md", "See [Mode 1](../modes.md#mode-1--layout).\n")
        r = run(self.root, "docs")
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("docs/sub/go.md:1: link `../modes.md#mode-1--layout`", r.stderr)

    def test_the_fixed_shape_passes(self):
        self.write("docs/modes.md", "# Modes\n\n## Mode 1 — layout\n\n*For Nim, Go.*\n")
        self.write("docs/sub/go.md", "See [Mode 1](../modes.md#mode-1--layout).\n")
        r = run(self.root, "docs")
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_same_page_fragment_and_duplicates(self):
        self.write(
            "docs/a.md",
            """\
            # Top

            ## Notes

            ## Notes

            [first](#notes) [second](#notes-1) [third](#notes-2)
            """,
        )
        r = run(self.root, "docs")
        self.assertEqual(r.returncode, 1)
        self.assertIn("#notes-2", r.stderr)
        self.assertNotIn("`#notes-1`", r.stderr)
        self.assertNotIn("`#notes`", r.stderr)

    def test_explicit_html_anchor_counts(self):
        self.write("docs/a.md", '<a id="pinned"></a>\n\n[go](#pinned)\n')
        self.assertEqual(run(self.root, "docs").returncode, 0)

    def test_code_is_neither_a_heading_nor_a_link(self):
        self.write(
            "docs/a.md",
            """\
            # Top

            ```nim
            # not-a-heading
            [x](#nowhere)
            ```

            Inline `[y](#nowhere)` is code too. [z](#not-a-heading)
            """,
        )
        r = run(self.root, "docs")
        self.assertEqual(r.returncode, 1)
        self.assertIn("`#not-a-heading`", r.stderr)
        self.assertNotIn("#nowhere", r.stderr)

    def test_a_shorter_fence_does_not_close_a_longer_one(self):
        self.write(
            "docs/a.md",
            "# Top\n\n````md\n```\n## inner\n```\n````\n\n[x](#inner)\n",
        )
        r = run(self.root, "docs")
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("`#inner`", r.stderr)

    def test_external_and_missing_targets_are_out_of_scope(self):
        self.write("docs/a.md", "[x](https://example.invalid/p.md#q) [y](gone.md#z)\n")
        self.assertEqual(run(self.root, "docs").returncode, 0)

    def test_a_missing_directory_is_an_error_not_a_pass(self):
        r = run(self.root, "no-such-dir")
        self.assertEqual(r.returncode, 2)


if __name__ == "__main__":
    unittest.main()
