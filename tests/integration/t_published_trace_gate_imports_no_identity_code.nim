## The published-trace gate does not compile the identity code, directly or
## through anything it imports.
##
## `t_published_trace_consumer_mutations_rebuild` judges the engine's cache
## identity by comparing bytes. An expected value computed with the identity
## code itself (the fingerprinting, the trace codec, the cache-entry key, the
## logical-root resolver) would agree with the code under test by
## construction, so the gate must not reach that code at all. The gate's own
## sources are checked token by token at compile time; this test covers what
## they import, transitively.
##
## It runs `nim check` on the gate with only Nim's `Processing` hint, in its
## file-name form, which names every module the compilation reads by its full
## path (the reading `test_cs_m14_reprobuild_repro_nim_imports_thin` uses).
## No module may sit in `libs/repro_local_store/` or carry a forbidden name.
##
## Anti-vacuity: the gate's own fixture must be among the modules, or the
## check proves nothing (a gate compiled without its optional gosti sibling
## reduces to a skip and reads no fixture; this test then skips too).
## Negative control: a scratch program that imports `repro_local_store`,
## checked the same way, must be refused by the same classification.
##
## MOCK POLICY: none. The compiler is the real one, run on the real gate.

import std/[os, osproc, strutils, unittest]

import repro_test_support
import repro_test_support/reasoned_skip

const
  Gate = ReprobuildRepoRoot / "tests" / "integration" /
    "t_published_trace_consumer_mutations_rebuild.nim"
  Fixture = ReprobuildRepoRoot / "tests" / "integration" /
    "published_trace_consumer_fixture.nim"
  ForbiddenDirs = ["libs/repro_local_store/"]
  ForbiddenModules = ["portable_fingerprint.nim", "portable_memo.nim",
    "trace_codec.nim", "logical_root.nim", "repro_binary_cache_client.nim",
    "cache_key.nim"]
    ## The same list the gate checks in its own sources.

proc processedModules(source: string): tuple[ok: bool; output: string;
    modules: seq[string]] =
  ## `nim check` of `source` from the checkout root, so this repository's
  ## `config.nims` resolves the paths exactly as it does for the gate.
  let args = @["nim", "check", "--hint:all:off", "--hint:Processing:on",
    "--processing:filenames", "--warnings:off", source]
  let (output, code) = execCmdEx(quoteShellCommand(args),
    workingDir = ReprobuildRepoRoot)
  (code == 0, output, nimProcessedModules(output))

proc identityModules(modules: seq[string]): seq[string] =
  for path in modules:
    let rel = path.relativePath(ReprobuildRepoRoot).replace('\\', '/')
    var forbidden = false
    for dir in ForbiddenDirs:
      if rel.startsWith(dir):
        forbidden = true
    if path.extractFilename in ForbiddenModules:
      forbidden = true
    if forbidden:
      result.add(path)

suite "the published-trace gate imports no identity code":

  test "the gate's transitive imports name no identity module":
    let r = processedModules(Gate)
    checkpoint(r.output)
    check r.ok
    if Fixture notin r.modules:
      skip("the gate compiled without its fixture: no gosti sibling is " &
        "checked out, so there is nothing to check")
    else:
      let found = identityModules(r.modules)
      checkpoint("identity modules the gate reaches:\n  " &
        found.join("\n  "))
      check found.len == 0

  test "negative control: a program importing repro_local_store is refused":
    # Inside the checkout's tests directory tree the paths resolve as they
    # do for the gate; a scratch file outside it would not read config.nims.
    let program = ReprobuildRepoRoot / "tests" / "integration" /
      ("gate_imports_control_" & $getCurrentProcessId() & ".nim")
    writeFile(program, "import repro_local_store\n")
    defer: removeFile(program)
    let r = processedModules(program)
    checkpoint(r.output)
    check r.modules.len > 0
    check identityModules(r.modules).len > 0
