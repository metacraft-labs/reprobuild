## What the manifest editor and the lock writer put into TOML text.
##
## A value carrying a double quote or a backslash is escaped so the written
## file reads back to the same value; an optional lock field left empty is
## omitted rather than written as an empty string; a locked repo with no
## revision is refused instead of written; and removing a key that sat between
## two blank lines takes one of them with it, so repeated edits do not leave
## growing gaps in the file.
##
## No mocks: the real editor, the real writer and the real strict reader.

import std/[strutils, unittest]

import repro_workspace_manifests

proc sampleLock(): WorkspaceLockFile =
  WorkspaceLockFile(
    project: "demo",
    createdAt: "2026-01-02T03:04:05Z",
    repos: @[WorkspaceLockEntry(name: "core", path: "core",
      remoteName: "origin",
      revision: "0123456789abcdef0123456789abcdef01234567")])

suite "manifest and lock writers escape values and omit empty fields":

  test "a double quote inside a manifest value is written escaped":
    # Pins: tomlQuote escapes '"' as \" so the string does not end early.
    check tomlQuote("say \"hi\"") == "\"say \\\"hi\\\"\""

  test "removing a key between two blank lines leaves a single blank line":
    # Pins: removeKey drops one of the two surrounding blank lines.
    var doc = manifestDocFromText(
      "a = \"1\"\n\nb = \"2\"\n\nc = \"3\"\n")
    check doc.removeKey("", "b")
    check doc.manifestDocText == "a = \"1\"\n\nc = \"3\"\n"

  test "a backslash in a lock field is escaped and reads back unchanged":
    # Pins: the lock writer escapes '\' so the strict reader recovers it.
    var lock = sampleLock()
    lock.repos[0].path = "vendor\\core"
    let text = serializeLockToToml(lock)
    check "path = \"vendor\\\\core\"" in text
    let parsed = readLockFromContent(text, "lock.toml")
    check parsed.repo.len == 1
    check parsed.repo[0].path == "vendor\\core"

  test "an empty lock creator is omitted from the lock text":
    # Pins: optional keys are absent, not emitted as empty strings.
    let text = serializeLockToToml(sampleLock())
    check "created_by" notin text
    var named = sampleLock()
    named.createdBy = "ci"
    check "created_by = \"ci\"" in serializeLockToToml(named)

  test "a locked repo without a revision is refused by the lock writer":
    # Pins: the writer refuses a [[repo]] with an empty revision.
    var lock = sampleLock()
    lock.repos[0].revision = ""
    var raised = false
    try:
      discard serializeLockToToml(lock)
    except WorkspaceManifestParseError as e:
      raised = true
      check e.keyPath == "repo[].revision"
      check "empty revision" in e.innerMessage
    check raised
