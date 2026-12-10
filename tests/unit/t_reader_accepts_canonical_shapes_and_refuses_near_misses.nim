## The manifest reader's shape rules accept the canonical spellings and refuse
## their near misses.
##
## - A branch name follows git's own branch-name rules: one ending in `.` is
##   refused exactly like one ending in `/`.
## - A checkout path recorded in a lock may name a plain directory beneath the
##   workspace root (`ws`) or a sibling (`../ws`); only spellings that resolve
##   to the root itself or to an ancestor of it are refused.
## - A checkout path declared in a manifest may be exactly `.`, the one
##   spelling that declares the workspace root repository; other spellings of
##   the root (`./.`) are refused.
## - `.repro/develop-overrides.toml`: `replaces` is a schema v2 key. A file
##   labelled v1 that carries it is refused naming the key; a v2 file carrying
##   it reads, with the value kept.
##
## No mocks: the exported checks, and real files in a temporary directory.

import std/[options, os, strutils, tempfiles, unittest]

import repro_workspace_manifests

const overrideBody = """

[[override]]
package = "cairo"
local_path = "../cairo"
state = "editable"
created_at = "2026-06-02T10:14:33Z"
replaces = "https://git.example.invalid/cairo#0123abc blake3:feed"
"""

suite "manifest reader shape rules":

  test "a branch name ending in a dot is refused like one ending in a slash":
    # Pins: git forbids a trailing '.' in a branch name, so the reader does.
    check branchNameRejection("release") == ""
    let dotted = branchNameRejection("release.")
    check dotted.len > 0
    check "'release.'" in dotted
    check "end with '/' or '.'" in dotted
    check branchNameRejection("release/").len > 0

  test "a locked checkout path naming one plain directory is accepted":
    # Pins: a single-segment lock path is beneath the root, not the root.
    check lockedCheckoutPathRejection("ws") == ""
    check lockedCheckoutPathRejection("../ws") == ""
    check lockedCheckoutPathRejection("a/b") == ""
    # Controls: the root under another spelling, and an ancestor, are refused.
    check "resolves to the workspace root" in
      lockedCheckoutPathRejection("./.")
    check lockedCheckoutPathRejection("..").len > 0

  test "a manifest may declare the workspace root repository as exactly dot":
    # Pins: `.` is the canonical root declaration and is accepted.
    check declaredCheckoutPathRejection(".") == ""
    check declaredCheckoutPathRejection("libs/x") == ""
    check "resolves to the workspace root" in
      declaredCheckoutPathRejection("./.")

  test "a v1 develop-overrides file carrying replaces is refused naming the key":
    # Pins: `replaces` needs schema v2; a v1 label with it is a refusal.
    let dir = createTempDir("repro-override-schema-", "")
    defer: removeDir(dir)
    let path = dir / "develop-overrides.toml"
    writeFile(path, "schema = \"" & schemaDevelopOverridesV1 & "\"" &
      overrideBody)
    var raised = false
    try:
      discard readDevelopOverrides(path)
    except WorkspaceManifestParseError as e:
      raised = true
      check e.keyPath == "override[0].replaces"
      check e.observedSchema == schemaDevelopOverridesV1
      check e.expectedSchema == schemaDevelopOverridesV2
      check "schema v2 key" in e.innerMessage
    check raised

  test "a v2 develop-overrides file carrying replaces reads with the value kept":
    # Pins: the same entry under the v2 label is accepted.
    let dir = createTempDir("repro-override-schema-", "")
    defer: removeDir(dir)
    let path = dir / "develop-overrides.toml"
    writeFile(path, "schema = \"" & schemaDevelopOverridesV2 & "\"" &
      overrideBody)
    let o = readDevelopOverrides(path)
    check o.`override`.len == 1
    check o.`override`[0].package == "cairo"
    check o.`override`[0].replaces ==
      some("https://git.example.invalid/cairo#0123abc blake3:feed")
