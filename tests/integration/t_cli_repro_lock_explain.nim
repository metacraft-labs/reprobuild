## Spec-Implementation M2e — ``repro lock explain <variant>`` CLI
## integration test.
##
## Drives a built ``./build/bin/repro`` binary against a fixture file
## describing variants + packages, asserts the structured output
## (text default + ``--json``) is correct, and verifies the unsat
## path emits the assumption-interface core via the JSON surface.
##
## The test refuses to run unless ``./build/bin/repro`` already
## exists — it does NOT trigger a build itself. The repro suite's
## ``run_tests.sh`` ensures the binary is present before running
## integration tests.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[json, os, osproc, strutils, unittest]

const ReprobuildRepoRoot = currentSourcePath().parentDir().parentDir().parentDir()
  ## The reprobuild checkout root, resolved from THIS SOURCE FILE's path
  ## rather than from the process working directory.
  ##
  ## The previous spelling (``"./build/bin/" & addFileExt("repro", ExeExt)``)
  ## made the working directory an unstated fixture input: from the repo root
  ## the case ran, from any other directory ``fileExists`` was false and it
  ## SKIPPED, and from a scratch directory that happened to carry a staged
  ## ``build/bin/repro`` it ran against THAT binary and reported failures that
  ## read as product refusals. ``currentSourcePath()`` is absolute on both
  ## platforms, so this constant is the same from every cwd.
const reproBinary = ReprobuildRepoRoot / "build/bin/repro".addFileExt(ExeExt)

proc writeFixture(path: string; content: string) =
  writeFile(path, content)

proc runStdoutOnly(command: string): tuple[output: string; exitCode: int] =
  ## Run ``command`` capturing STDOUT ONLY, leaving stderr on the test's own
  ## stderr where it stays visible in the run log.
  ##
  ## The ``--json`` cases below parse the captured text, and the solver writes
  ## clingo ``info:`` notes to stderr, so the merge ``execCmdEx`` performs by
  ## default would make the JSON unparseable. The previous spelling appended a
  ## literal ``2>/dev/null`` to the command string, which is a SHELL redirect —
  ## and ``execCmdEx`` runs no shell (``poEvalCommand`` hands the string to
  ## ``CreateProcessW`` on Windows), so the token reached ``repro`` as an
  ## argument and it refused with "at most one variant positional accepted".
  ## Dropping ``poStdErrToStdOut`` expresses the same intent through the API.
  execCmdEx(command, options = {poUsePath, poEvalCommand})

suite "Spec-Implementation M2e: repro lock explain":

  test "explain a satisfied variant — text output":
    if not fileExists(reproBinary):
      skip()
    else:
      let fixturePath = getTempDir() / "m2e-cli-basic.txt"
      writeFixture(fixturePath, """
variant compiler
kind: enum
values: gcc, clang
default: gcc
set: clang
""")
      defer: removeFile(fixturePath)
      let (output, exitCode) = execCmdEx(reproBinary &
        " lock explain compiler --fixture " & fixturePath)

      # 1. Exit 0 — satisfied.
      check exitCode == 0
      # 2. The text rendering names the chosen value.
      check "chosen: clang" in output
      # 3. Both contributions surface, set first.
      check "set -> clang" in output
      check "default -> gcc" in output
      # 4. The structural section headers are present.
      check "gating constraints:" in output
      check "parent influences:" in output

  test "explain a satisfied variant — JSON output":
    if not fileExists(reproBinary):
      skip()
    else:
      let fixturePath = getTempDir() / "m2e-cli-json.txt"
      writeFixture(fixturePath, """
variant compiler
kind: enum
values: gcc, clang
default: gcc
set: clang
""")
      defer: removeFile(fixturePath)
      let (output, exitCode) = runStdoutOnly(reproBinary &
        " lock explain compiler --fixture " & fixturePath & " --json")

      check exitCode == 0
      # 1. Output is valid JSON.
      var parsed: JsonNode
      var parseOk = true
      try:
        parsed = parseJson(output.strip())
      except JsonParsingError:
        parseOk = false
      check parseOk
      # 2. Top-level shape: variant + chosen + contributions array.
      check parsed["variant"].getStr() == "compiler"
      check parsed["chosen"].getStr() == "clang"
      check parsed["contributions"].len == 2
      # 3. Highest-priority contribution lands at index 0.
      check parsed["contributions"][0]["priority"].getStr() == "set"
      check parsed["contributions"][0]["value"].getStr() == "clang"

  test "explain an unsat fixture — minimal core in JSON":
    if not fileExists(reproBinary):
      skip()
    else:
      let fixturePath = getTempDir() / "m2e-cli-unsat.txt"
      writeFixture(fixturePath, """
variant a
kind: enum
values: on
force: on
requires: on -> b = on

variant b
kind: enum
values: on, off
default: off
conflicts: on -> c = on

variant c
kind: enum
values: on
force: on
""")
      defer: removeFile(fixturePath)
      let (output, exitCode) = runStdoutOnly(reproBinary &
        " lock explain a --fixture " & fixturePath & " --json")

      # 1. Exit code 3 — unsat (CLI contract).
      check exitCode == 3
      # 2. JSON parses.
      var parsed: JsonNode
      var parseOk = true
      try:
        parsed = parseJson(output.strip())
      except JsonParsingError:
        parseOk = false
      check parseOk
      # 3. The status field is ``unsat``.
      check parsed["status"].getStr() == "unsat"
      # 4. The core array is non-empty — the assumption-interface
      #    re-solve drove the binding successfully.
      check parsed["core"].len >= 1
      # 5. At least one entry has kind ``constraint`` (variant
      #    requires / conflicts).
      var sawConstraint = false
      for entry in parsed["core"]:
        if entry["kind"].getStr() == "constraint":
          sawConstraint = true
      check sawConstraint

  test "missing variant positional emits exit 2":
    if not fileExists(reproBinary):
      skip()
    else:
      let (_, exitCode) = execCmdEx(reproBinary & " lock explain")
      check exitCode == 2

  test "unknown verb emits exit 2":
    if not fileExists(reproBinary):
      skip()
    else:
      let (_, exitCode) = execCmdEx(reproBinary & " lock bogus")
      check exitCode == 2
