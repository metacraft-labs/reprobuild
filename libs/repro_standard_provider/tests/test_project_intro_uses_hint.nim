## ``readUsesHint``: the ``uses:`` line scan behind the standard provider's
## "no convention matched" diagnostic.
##
## ``project_intro.nim`` documents three shapes the scan recognises
## (``uses: nim``, ``uses: [nim, rust]`` and the indented block form), a
## comment strip, and entries separated by commas or whitespace. Each case
## below writes a project file into its own scratch directory and checks
## the exact list the scan returns, so a scan that keeps a comment, a
## bracket, a colon or a line after the block shows up as a different
## list rather than as a looser one.

import std/[os, unittest]
import repro_test_support

import repro_core/project_file
import repro_standard_provider/project_intro

proc scratchRoot(): string =
  ## This process's scratch directory (one per test case under the
  ## binary-runner protocol).
  getTempDir() / "test_project_intro_uses_hint" / testCaseScratchSlug()

proc projectWith(caseName, fileName, contents: string): string =
  ## A fresh project directory holding one project file.
  result = scratchRoot() / caseName
  if dirExists(result):
    removeDir(result)
  createDir(result)
  writeFile(result / fileName, contents)

suite "readUsesHint":

  test "no project file yields an empty hint":
    let root = scratchRoot() / "empty"
    if dirExists(root):
      removeDir(root)
    createDir(root)
    check readUsesHint(root).len == 0

  test "inline identifier, with its trailing comment dropped":
    let root = projectWith("inline", UsesHintFile,
      "package demo:\n  uses: nim  # the language\n")
    check readUsesHint(root) == @["nim"]

  test "inline list in brackets":
    let root = projectWith("list", UsesHintFile,
      "package demo:\n  uses: [nim, rust]\n")
    check readUsesHint(root) == @["nim", "rust"]

  test "whitespace separates entries as a comma does":
    let root = projectWith("spaces", UsesHintFile,
      "package demo:\n  uses: nim rust\n")
    check readUsesHint(root) == @["nim", "rust"]

  test "block form: a bare uses: line opens a block of indented entries":
    let root = projectWith("block", UsesHintFile,
      "uses:\n  nim\n  rust\n")
    check readUsesHint(root) == @["nim", "rust"]

  test "a blank line ends the block":
    let root = projectWith("block-blank", UsesHintFile,
      "uses:\n  nim\n\n  notAUse\n")
    check readUsesHint(root) == @["nim"]

  test "an unindented line ends the block":
    let root = projectWith("block-dedent", UsesHintFile,
      "uses:\n  nim\nversion: one\n")
    check readUsesHint(root) == @["nim"]

  test "the canonical repro.nim is read as the legacy name is":
    let root = projectWith("canonical", CanonicalProjectFileName,
      "package demo:\n  uses: go\n")
    check readUsesHint(root) == @["go"]
