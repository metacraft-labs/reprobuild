## ``readCargoWorkspaceMembers``: the ``[workspace]`` reader the Rust
## convention's ``cargo metadata`` emit cache keys its glob members on.
##
## The contract in ``cargo_workspace_toml.nim``: ``ok`` is false when the
## manifest cannot be read, is not TOML, or ``members`` is not an array of
## strings (Cargo refuses those too), and the caller then treats the
## members as unknown; ``hasWorkspace`` says whether there is a
## ``[workspace]`` table; ``patterns`` are the ``members`` strings in
## manifest order, as written. A reader that turns any refusal into ``ok``
## would let the emit cache key a workspace on members it never read.

import std/[os, unittest]
import repro_test_support

import repro_standard_provider/conventions/cargo_workspace_toml

proc scratchRoot(): string =
  ## This process's scratch directory (one per test case under the
  ## binary-runner protocol).
  getTempDir() / "test_cargo_workspace_toml" / testCaseScratchSlug()

proc manifestWith(caseName, contents: string): string =
  ## A ``Cargo.toml`` holding ``contents`` in a fresh directory.
  let dir = scratchRoot() / caseName
  if dirExists(dir):
    removeDir(dir)
  createDir(dir)
  result = dir / "Cargo.toml"
  writeFile(result, contents)

suite "readCargoWorkspaceMembers":

  test "a package manifest has no workspace":
    let members = readCargoWorkspaceMembers(manifestWith("package",
      "[package]\nname = \"demo\"\nversion = \"0.1.0\"\n"))
    check members.ok
    check not members.hasWorkspace
    check members.patterns.len == 0

  test "members are read in manifest order, as written":
    let members = readCargoWorkspaceMembers(manifestWith("members",
      "[workspace]\n" &
      "# a comment Cargo ignores\n" &
      "members = [\n  \"crates/*\",\n  'tools/cli',\n]\n"))
    check members.ok
    check members.hasWorkspace
    check members.patterns == @["crates/*", "tools/cli"]

  test "a workspace without members is ok and empty":
    let members = readCargoWorkspaceMembers(manifestWith("no-members",
      "[workspace]\nresolver = \"2\"\n"))
    check members.ok
    check members.hasWorkspace
    check members.patterns.len == 0

  test "members that is not an array is refused":
    let members = readCargoWorkspaceMembers(manifestWith("members-string",
      "[workspace]\nmembers = \"crates/*\"\n"))
    check not members.ok

  test "a member that is not a string is refused":
    let members = readCargoWorkspaceMembers(manifestWith("members-int",
      "[workspace]\nmembers = [\"crates/a\", 1]\n"))
    check not members.ok

  test "a workspace key that is not a table is refused":
    let members = readCargoWorkspaceMembers(manifestWith("workspace-string",
      "workspace = \"crates\"\n"))
    check not members.ok

  test "a manifest that is not TOML is refused":
    let members = readCargoWorkspaceMembers(manifestWith("not-toml",
      "[workspace\nmembers = [\n"))
    check not members.ok
