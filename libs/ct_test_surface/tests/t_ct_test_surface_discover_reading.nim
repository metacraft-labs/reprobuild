## t_ct_test_surface_discover_reading — what ``ct_test_surface`` does with
## the output of the program it spawns, and how it reads the document out.
##
## Why this exists
## ---------------
## ``t_ct_test_surface_locator`` pins WHICH program is used and WHAT identity a
## case gets. This file pins the other half of the module: the command it
## spawns, the three channels it keeps (exit code, output, parsed document),
## and the catalog items and counts it reads out of a document. Each of those
## can drift while the integration test still passes, because a real
## ``ct test`` over this repository prints a clean document, exits 0 and
## writes nothing to stderr: a reader that dropped the exit code, lost a crash
## message, or took the first ``{``-prefixed log line for the document would
## look identical there until the day the surface misbehaved.
##
## What the programs below are
## ---------------------------
## Each one is a real executable — a shell script in a temporary directory —
## that records its argv and prints fixed text. None of them simulates the
## ``ct test`` surface: they print whatever the case needs (log lines around
## a document, a crash on stderr, a truncated object) so the module's own
## handling of that text can be checked. The surface's real behaviour is
## asserted against the real binary in
## ``tests/integration/t_ct_test_surface_case_addressability.nim``.
##
## The documents fed to ``catalogItems`` and ``counts`` follow the shape of a
## real ``ct-test test discover --json`` response (``catalogs[].provider``,
## ``catalogs[].items[]`` with ``range``, ``catalogs[].diagnostics`` and a
## top-level ``diagnostics``), trimmed to the fields this module reads.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[json, os, sequtils, strutils, tempfiles, unittest]

import ct_test_surface

const PrettyDocument = """{
  "schemaVersion": 1,
  "catalogs": [],
  "diagnostics": []
}"""

proc fakeProgram(dir, stdoutText: string; stderrText = "";
                 exitCode = 0): CtTestSurface =
  ## A program at ``dir/program`` that writes its argv, one per line, to
  ## ``dir/argv``, prints ``stdoutText`` and ``stderrText`` on their
  ## channels, and exits with ``exitCode``.
  writeFile(dir / "stdout.txt", stdoutText)
  writeFile(dir / "stderr.txt", stderrText)
  let program = dir / "program"
  writeFile(program,
    "#!/bin/sh\n" &
    "for a in \"$@\"; do printf '%s\\n' \"$a\"; done > " &
      quoteShell(dir / "argv") & "\n" &
    "cat " & quoteShell(dir / "stdout.txt") & "\n" &
    "cat " & quoteShell(dir / "stderr.txt") & " >&2\n" &
    "exit " & $exitCode & "\n")
  setFilePermissions(program, {fpUserRead, fpUserWrite, fpUserExec})
  CtTestSurface(binary: program, origin: ctsoEnvironment)

proc argvSeen(dir: string): seq[string] =
  readFile(dir / "argv").splitLines().filterIt(it.len > 0)

proc outcomeOf(document: JsonNode): CtTestDiscoverOutcome =
  CtTestDiscoverOutcome(document: document)

suite "ct_test_surface reads what the spawned program prints":

  test "discoverFile spawns `test discover --workspace --file --json`":
    let sandbox = createTempDir("ct-test-surface-argv-file-", "")
    defer: removeDir(sandbox)
    let surface = fakeProgram(sandbox, PrettyDocument & "\n")
    let outcome = surface.discoverFile("/some/root", "libs/x/tests/t_x.nim")
    let expected = @["test", "discover", "--workspace", "/some/root",
                     "--file", "libs/x/tests/t_x.nim", "--json"]
    check argvSeen(sandbox) == expected
    # The recorded command is what was run, binary first, so an evidence
    # line can be pasted into a shell.
    check outcome.command == @[surface.binary] & expected

  test "discoverWorkspace passes no --scope unless one is given":
    # The surface's own default decides the scope when the caller does not.
    let sandbox = createTempDir("ct-test-surface-argv-ws-", "")
    defer: removeDir(sandbox)
    let surface = fakeProgram(sandbox, PrettyDocument & "\n")
    let outcome = surface.discoverWorkspace("/some/root")
    let expected = @["test", "discover", "--workspace", "/some/root", "--json"]
    check argvSeen(sandbox) == expected
    check outcome.command == @[surface.binary] & expected

  test "discoverWorkspace passes a given scope through":
    let sandbox = createTempDir("ct-test-surface-argv-scope-", "")
    defer: removeDir(sandbox)
    let surface = fakeProgram(sandbox, PrettyDocument & "\n")
    discard surface.discoverWorkspace("/some/root", scope = "unscoped")
    check argvSeen(sandbox) == @["test", "discover", "--workspace",
                                 "/some/root", "--json",
                                 "--scope", "unscoped"]

  test "the document is read out of a stream that also carries log lines":
    # A one-line JSON log record before the document and a second
    # pretty-printed object after it: neither is the document, and neither
    # may stop the document being read.
    let sandbox = createTempDir("ct-test-surface-noise-", "")
    defer: removeDir(sandbox)
    let stream =
      "log: starting\n" &
      "{\"level\": \"info\", \"msg\": \"scanning\"}\n" &
      PrettyDocument & "\n" &
      "log: done\n" &
      "{\n  \"trailer\": true\n}\n"
    let outcome = fakeProgram(sandbox, stream).discoverFile("/r", "f.nim")
    check outcome.parseError == ""
    require not outcome.document.isNil
    check outcome.document{"schemaVersion"}.getInt() == 1
    check not outcome.document.hasKey("trailer")
    check not outcome.document.hasKey("level")
    # The raw output is kept whole, noise included.
    check outcome.rawStdout == stream

  test "the exit code is the program's own, kept beside the document":
    # Three channels, kept separately: a document printed by a program that
    # then failed is not a success.
    let sandbox = createTempDir("ct-test-surface-exit-", "")
    defer: removeDir(sandbox)
    let outcome = fakeProgram(sandbox, PrettyDocument & "\n",
                              exitCode = 3).discoverFile("/r", "f.nim")
    check outcome.exitCode == 3
    check not outcome.document.isNil

  test "a crash written to stderr is kept, not turned into an empty catalog":
    let sandbox = createTempDir("ct-test-surface-crash-", "")
    defer: removeDir(sandbox)
    let outcome = fakeProgram(sandbox, "",
                              stderrText = "fatal: provider registry crashed\n",
                              exitCode = 1).discoverWorkspace("/r")
    check outcome.exitCode == 1
    check "fatal: provider registry crashed" in outcome.rawStdout
    check outcome.document.isNil
    check outcome.parseError.len > 0

  test "a program that prints nothing yields no document and says so":
    let sandbox = createTempDir("ct-test-surface-silent-", "")
    defer: removeDir(sandbox)
    let outcome = fakeProgram(sandbox, "").discoverWorkspace("/r")
    check outcome.exitCode == 0
    check outcome.document.isNil
    check outcome.parseError.contains("no pretty-printed JSON object")

  test "a document cut off before its closing brace is reported as absent":
    # Output that stopped mid-document is "no document", not "a document
    # that failed to decode".
    let sandbox = createTempDir("ct-test-surface-truncated-", "")
    defer: removeDir(sandbox)
    let outcome = fakeProgram(sandbox,
      "{\n  \"schemaVersion\": 1,\n  \"catalogs\": [\n").discoverWorkspace("/r")
    check outcome.document.isNil
    check outcome.parseError.contains("no pretty-printed JSON object")

  test "an undecodable document is reported, not dropped":
    let sandbox = createTempDir("ct-test-surface-garbled-", "")
    defer: removeDir(sandbox)
    let outcome = fakeProgram(sandbox,
      "{\n  this is not json\n}\n").discoverWorkspace("/r")
    check outcome.document.isNil
    check outcome.parseError.startsWith("could not decode the JSON object")

suite "ct_test_surface reads items and counts out of a document":

  let twoCatalogs = parseJson("""{
    "schemaVersion": 1,
    "catalogs": [
      {
        "provider": {"id": "nim-unittest"},
        "items": [
          {"id": "nim-unittest/nim/std/unittest/t_a.nim::s::",
           "providerId": "nim-unittest", "language": "nim",
           "framework": "std/unittest", "name": "s", "kind": "suite",
           "file": "t_a.nim", "selector": "s::",
           "range": {"startLine": 4, "startColumn": 1}},
          {"id": "nim-unittest/nim/std/unittest/t_a.nim::s::one",
           "providerId": "nim-unittest", "language": "nim",
           "framework": "std/unittest", "name": "One", "kind": "case",
           "file": "t_a.nim", "selector": "s::One",
           "range": {"startLine": 6, "startColumn": 3}}
        ],
        "diagnostics": [
          {"severity": "error", "message": "e1"},
          {"severity": "warning", "message": "w1"},
          {"severity": "info", "message": "i1"}
        ]
      },
      {
        "provider": {"id": "second-provider"},
        "items": [
          {"id": "second-provider/x/y/t_b.x::two",
           "language": "x", "framework": "y", "name": "two",
           "kind": "case", "file": "t_b.x", "selector": "::two",
           "range": {"startLine": 10, "startColumn": 7}},
          {"id": "second-provider/x/y/t_b.x::fixture",
           "providerId": "named-by-the-item", "language": "x",
           "framework": "y", "name": "fixture", "kind": "fixture",
           "file": "t_b.x", "selector": "::fixture",
           "range": {"startLine": 12, "startColumn": 1}}
        ],
        "diagnostics": [
          {"severity": "warning", "message": "w2"}
        ]
      }
    ],
    "diagnostics": [
      {"severity": "error", "message": "top-level"}
    ]
  }""")

  test "catalogItems flattens every catalog and keeps every field":
    let items = catalogItems(outcomeOf(twoCatalogs))
    require items.len == 4
    check items[1] == CtTestCatalogItem(
      id: "nim-unittest/nim/std/unittest/t_a.nim::s::one",
      providerId: "nim-unittest", language: "nim",
      framework: "std/unittest", name: "One", kind: "case",
      file: "t_a.nim", selector: "s::One", startLine: 6, startColumn: 3)
    check items[2].id == "second-provider/x/y/t_b.x::two"
    check items[2].startLine == 10
    check items[2].startColumn == 7

  test "an item without a providerId takes its catalog's provider":
    let items = catalogItems(outcomeOf(twoCatalogs))
    require items.len == 4
    check items[2].providerId == "second-provider"
    # ...and an item that names one keeps its own.
    check items[3].providerId == "named-by-the-item"

  test "counts keeps item kinds and diagnostic severities apart":
    # An unrecognised kind is counted as `other`, never as a case, and a
    # diagnostic counts once whether it sits on a catalog or on the response.
    check counts(outcomeOf(twoCatalogs)) == CtTestCatalogCounts(
      catalogs: 2, items: 4, caseItems: 2, suiteItems: 1, otherItems: 1,
      errorDiagnostics: 2, warningDiagnostics: 2, otherDiagnostics: 1)

  test "no document, or one that is not an object, reads as empty":
    for document in [JsonNode(nil), parseJson("[1, 2, 3]"),
                     parseJson("\"text\"")]:
      check catalogItems(outcomeOf(document)).len == 0
      check counts(outcomeOf(document)) == CtTestCatalogCounts()
