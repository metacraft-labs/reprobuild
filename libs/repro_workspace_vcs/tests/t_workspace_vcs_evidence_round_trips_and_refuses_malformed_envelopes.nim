## Workspace-VCS evidence is persisted as an SSZ body inside a small
## envelope: the magic string, a u16 schema version, a u32 body length and the
## body. Every field survives the round trip, and a reader refuses -- with
## `WorkspaceVcsEvidenceCodecError` -- an envelope of another schema version,
## one whose declared length disagrees with what follows (trailing bytes
## included), and a body whose booleans are not 0 or 1.

import std/[json, strutils, unittest]

import git_actions
import evidence

proc sample(): seq[WorkspaceVcsEvidence] =
  let clean = GitQueryResult(status: gqsOk, headSha: "a".repeat(40),
    isClean: true, isPublished: false)
  let published = GitQueryResult(status: gqsOk, headSha: "b".repeat(40),
    isClean: false, isPublished: true)
  @[
    evidenceFor(clean, "libs/a", wvqIsClean, "d1", 1_700_000_000_000'i64),
    evidenceFor(published, "libs/b", wvqIsPublished, "d2", -5'i64),
    WorkspaceVcsEvidence(vcsKind: wvkHg, path: "hg/c", op: wvqHeadSha,
      status: wvesFailed, diagnostic: "abort: no repository found",
      vcsToolDigestHex: "d3", observedAtUnixMs: 42)]

proc expectRefused(bytes: seq[byte]) =
  expect WorkspaceVcsEvidenceCodecError:
    discard fromSsz(bytes)

const versionAt = 4 + WorkspaceVcsEvidenceMagic.len

suite "workspace-vcs evidence codec":
  test "every field survives the SSZ envelope and the JSON inspection form":
    let items = sample()
    check items[0].isClean and not items[0].isPublished
    check items[1].isPublished and not items[1].isClean
    check fromSsz(toSsz(items)) == items
    check fromJson(toJson(items)) == items
    check fromSsz(toSsz(newSeq[WorkspaceVcsEvidence]())).len == 0

  test "another schema version is refused":
    var bytes = toSsz(sample())
    check bytes[versionAt] == byte(WorkspaceVcsEvidenceSchemaVersion)
    bytes[versionAt] = byte(WorkspaceVcsEvidenceSchemaVersion + 1)
    expectRefused(bytes)

  test "trailing bytes after the declared body are refused, and so is a short body":
    let bytes = toSsz(sample())
    expect WorkspaceVcsEvidenceCodecError:
      discard fromSsz(bytes & @[0'u8])
    expect WorkspaceVcsEvidenceCodecError:
      discard fromSsz(bytes[0 ..< bytes.len - 1])

  test "a boolean byte that is neither 0 nor 1 is refused":
    # Two single-item envelopes that differ only in `isClean`: the one byte
    # where they differ is that boolean.
    var item = sample()[1]
    item.isClean = false
    let off = toSsz([item])
    item.isClean = true
    let on = toSsz([item])
    check off.len == on.len
    var at = -1
    for i in 0 ..< off.len:
      if off[i] != on[i]:
        check at == -1
        at = i
    check at >= 0
    if at >= 0:
      check fromSsz(on)[0].isClean
      var bad = on
      bad[at] = 2
      expectRefused(bad)
