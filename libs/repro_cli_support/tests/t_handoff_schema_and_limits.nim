## The ``reprobuild.lock-handoff.v1`` file: every schema rule and limit is
## refused by the decoder that both the verify-only writer (before it writes)
## and the publisher (before it checks anything else) run, and the writer
## creates the file only the one safe way. Unified-Locking-And-Hooks.md §18.3.

import std/[json, os, posix, strutils, unittest]
import repro_cli_support/lock_handoff

const
  tipSha = "1111111111111111111111111111111111111111"
  oldSha = "2222222222222222222222222222222222222222"
  sibSha = "3333333333333333333333333333333333333333"

proc recordToml(project, repo, sha: string): string =
  "schema = \"reprobuild.workspace.lock.v1\"\n\n[lock]\n" &
  "project = \"" & project & "\"\ncreated_at = \"2026-12-19T00:00:00Z\"\n\n" &
  "[[repo]]\nname = \"" & repo & "\"\npath = \".\"\nremote = \"origin\"\n" &
  "revision = \"" & sha & "\"\n\n" &
  "[[repo]]\nname = \"sib\"\npath = \"sib\"\nremote = \"origin\"\n" &
  "revision = \"" & sibSha & "\"\n"

proc goodHandoff(): LockHandoff =
  LockHandoff(repo: "https://example.invalid/app", remoteUrl:
    "https://example.invalid/app.git",
    pushed: @[HandoffPushed(refName: "refs/heads/agents", oldSha: oldSha,
      newSha: tipSha)],
    records: @[newHandoffRecord("locks/proj/app/" & tipSha & ".toml",
      recordToml("proj", "app", tipSha))],
    producer: HandoffProducer(tool: "repro", revision: "abc",
      mode: "verify-only"))

proc refused(text: string; needle: string): bool =
  try:
    discard decodeHandoff(text)
    checkpoint("accepted: " & text[0 ..< min(text.len, 200)])
    false
  except HandoffError as e:
    if needle.len > 0 and needle notin e.msg:
      checkpoint("refused for another reason: " & e.msg)
      return false
    true

proc mutate(f: proc (n: JsonNode)): string =
  let n = parseJson(encodeHandoff(goodHandoff()))
  f(n)
  $n

suite "§18.3 handoff schema and limits":
  test "a well-formed handoff decodes (vacuity guard)":
    let h = decodeHandoff(encodeHandoff(goodHandoff()))
    check h.records.len == 1
    check h.pushed[0].newSha == tipSha
    let b = bindRecord(h.records[0])
    check b.revision == tipSha
    check b.repoName == "app"
    check b.pins.len == 1 and b.pins[0].revision == sibSha

  test "unknown keys are refused at every level":
    check refused(mutate(proc (n: JsonNode) = n["extra"] = %"x"),
      "unknown key 'extra'")
    check refused(mutate(proc (n: JsonNode) = n["pushed"][0]["x"] = %"y"),
      "unknown key 'x'")
    check refused(mutate(proc (n: JsonNode) = n["records"][0]["x"] = %"y"),
      "unknown key 'x'")
    check refused(mutate(proc (n: JsonNode) = n["producer"]["x"] = %"y"),
      "unknown key 'x'")

  test "a missing key, a wrong schema or a non-string value is refused":
    check refused(mutate(proc (n: JsonNode) = n.delete("remote_url")),
      "missing key 'remote_url'")
    check refused(mutate(proc (n: JsonNode) = n["schema"] = %"other"),
      "schema")
    check refused(mutate(proc (n: JsonNode) = n["repo"] = %5), "")
    check refused(mutate(proc (n: JsonNode) = n["repo"] = newJNull()), "")
    check refused(mutate(proc (n: JsonNode) =
      n["producer"]["mode"] = %"ordinary"), "producer.mode")

  test "duplicate JSON keys are refused, at the top and nested":
    let text = encodeHandoff(goodHandoff())
    check refused(text.replace("\"repo\":", "\"repo\": \"x\", \"repo\":"),
      "duplicate key 'repo'")
    check refused(text.replace("\"old\":", "\"old\": \"" & oldSha &
      "\", \"old\":"), "duplicate key 'old'")

  test "non-UTF-8 input is refused":
    var text = encodeHandoff(goodHandoff())
    text = text.replace("example.invalid/app\"", "example.invalid/app\xff\"")
    check refused(text, "UTF-8")

  test "more than 64 records is refused":
    let n = mutate(proc (n: JsonNode) =
      let r = n["records"][0]
      for i in 0 ..< HandoffMaxRecords: n["records"].add(r))
    check refused(n, "more than 64")

  test "an oversize record or file is refused":
    var h = goodHandoff()
    let big = recordToml("proj", "app", tipSha) & "#" &
      repeat('x', HandoffMaxRecordBytes)
    h.records[0] = newHandoffRecord(h.records[0].path, big)
    check refused(encodeHandoff(h), "record content is larger")
    check refused(encodeHandoff(goodHandoff()) & repeat(' ', HandoffMaxBytes),
      "larger than")

  test "a bad path is refused: .., absolute, depth, bad sha, other directory":
    for bad in ["locks/proj/../" & tipSha & ".toml",
                "/locks/proj/app/" & tipSha & ".toml",
                "locks/proj/app/sub/" & tipSha & ".toml",
                "locks/proj/app/" & tipSha[0 ..< 39] & ".toml",
                "locks/proj/app/" & repeat('A', 40) & ".toml",
                # A SHA-256 name: refused, as pins are (SHA-1 only).
                "locks/proj/app/" & repeat('a', 64) & ".toml",
                "locks/proj/./" & tipSha & ".toml",
                "notlocks/proj/app/" & tipSha & ".toml",
                "locks/proj/app/" & tipSha & ".json"]:
      var h = goodHandoff()
      h.records[0].path = bad
      checkpoint("path: " & bad)
      check refused(encodeHandoff(h), "")
    var h = goodHandoff()
    h.records.add(newHandoffRecord("locks/proj/other/" & oldSha & ".toml",
      recordToml("proj", "other", oldSha)))
    check refused(encodeHandoff(h), "outside the pushed repo's directory")

  test "object names are SHA-1 only, in paths and pins alike":
    check isFullSha(tipSha)                       # vacuity guard
    check not isFullSha(repeat('a', 64))          # a SHA-256 name
    # A name with letters: the digits-only tipSha reads the same in upper case.
    const lettered = "0123456789abcdef0123456789abcdef01234567"
    check isFullSha(lettered)                     # vacuity guard
    check not isFullSha(lettered.toUpperAscii())
    check not isFullSha(tipSha[0 ..< 12])
    check not isFullSha("--upload-pack=x")

  test "a wrong sha256 is refused":
    var h = goodHandoff()
    h.records[0].sha256 = sha256Hex("something else")
    check refused(encodeHandoff(h), "sha256 does not match")

  test "the writer refuses what the reader refuses, and writes nothing":
    let dir = getTempDir() / ("t-handoff-writer-" & $getpid())
    createDir(dir)
    defer: removeDir(dir)
    var h = goodHandoff()
    h.records[0].sha256 = sha256Hex("wrong")
    expect HandoffError:
      writeHandoffFile(dir / "h.json", h)
    check not fileExists(dir / "h.json")

  test "the writer: O_EXCL, never through a link, 0640, safe directory":
    let dir = getTempDir() / ("t-handoff-writer2-" & $getpid())
    createDir(dir)
    defer: removeDir(dir)
    let p = dir / "h.json"
    discard umask(0o000.Mode)
    writeHandoffFile(p, goodHandoff())
    discard umask(0o022.Mode)
    var st: Stat
    check stat(p.cstring, st) == 0
    check (st.st_mode.int and 0o7777) == 0o640
    check decodeHandoff(readFile(p)).records.len == 1
    expect HandoffError:            # exists: never overwritten
      writeHandoffFile(p, goodHandoff())
    createSymlink(dir / "target", dir / "link.json")
    expect HandoffError:            # a dangling link is not followed
      writeHandoffFile(dir / "link.json", goodHandoff())
    check not fileExists(dir / "target")
    let ww = dir / "ww"
    createDir(ww)
    check chmod(ww.cstring, 0o777.Mode) == 0
    expect HandoffError:            # world-writable, no sticky bit
      writeHandoffFile(ww / "h.json", goodHandoff())
    check chmod(ww.cstring, 0o1777.Mode) == 0
    writeHandoffFile(ww / "h.json", goodHandoff())   # sticky: allowed
    check fileExists(ww / "h.json")

  test "a record whose TOML names another repo, revision or project":
    var h = goodHandoff()
    h.records[0] = newHandoffRecord(h.records[0].path,
      recordToml("proj", "app", oldSha))
    expect HandoffError: discard bindRecord(h.records[0])
    h.records[0] = newHandoffRecord(h.records[0].path,
      recordToml("proj", "elsewhere", tipSha))
    expect HandoffError: discard bindRecord(h.records[0])
    h.records[0] = newHandoffRecord(h.records[0].path,
      recordToml("otherproj", "app", tipSha))
    expect HandoffError: discard bindRecord(h.records[0])
    h.records[0] = newHandoffRecord(h.records[0].path, "not = toml = at all")
    expect HandoffError: discard bindRecord(h.records[0])
