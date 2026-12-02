## The executed tool is an input of its own role in a portable record
## (Edge-Derived-Identities.md §3.1, `rbpm-v3` rider item 3; ReproOS M17
## deliverable 2: "the executed tool's content identity").
##
## `computePortableFingerprint` takes the image the engine's launcher
## resolves for an action's own command (`executedTool`) and states it as one
## read with role `irTool`:
##   * under a tracked root, by its logical path and its read identity, so a
##     tool whose bytes change is a different strong fingerprint even when
##     nothing else the action observed changed, and the record round-trips
##     through the `rbpm-v3` codec with the tool in its own slot;
##   * under the Nix store, by the bound store path the image LANDS in
##     (through a link such as `bin/cc -> ../libexec/cc`), NAR-identified; a
##     store path the resolver does not bind makes the record non-portable;
##   * outside every root, the record is not portable, naming the tool;
##   * an empty `executedTool` (a builtin) states none, and the fingerprint
##     is exactly what it was without the parameter.
##
## Each case calls the function WITHOUT the image among the observed reads,
## so what binds the tool is the tool slot alone (the engine also folds the
## image into the reads; that is a separate input).
##
## MOCK POLICY: as `t_portable_nix_store_root` -- the store directory is a
## temporary directory passed through `nixStoreDir`, and the store resolver
## is a table, because querying a real store is the resolver's job, tested
## with it. Every file and link is real.

import std/[options, os, strutils, tables, tempfiles, unittest]

import repro_core/paths
import repro_local_store

const ToolStoreName = "0123456789abcdfghijklmnpqrsvwxyz-cc-wrapper-14"

proc tableResolver(hashes: Table[string, string]): NixStoreResolver =
  let table = hashes
  result = proc(basename: string): NixStoreBinding {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      if basename in table:
        try:
          NixStoreBinding(kind: nsbBound, basename: basename,
            narHash: table[basename])
        except KeyError:
          NixStoreBinding(kind: nsbStoreUnqueryable, basename: basename)
      else:
        NixStoreBinding(kind: nsbUnregistered, basename: basename,
          detail: "no valid path")

proc toolInputs(fp: PortableFingerprint): seq[PortableInput] =
  for input in fp.inputs:
    if input.role == irTool:
      result.add(input)

suite "t_executed_tool_is_a_bound_input":
  let base = createTempDir("repro-tool-input-", "")
  let project = base / "project"
  let store = base / "store"
  createDir(project / "tools")
  createDir(store / ToolStoreName / "bin")
  createDir(store / ToolStoreName / "libexec")
  writeFile(project / "tools" / "gen", "#!/bin/sh\necho one\n")
  writeFile(store / ToolStoreName / "libexec" / "cc", "\x7fELF compiler")
  when defined(posix):
    createSymlink("../libexec/cc", store / ToolStoreName / "bin" / "cc")
  let roots = @[LogicalRoot(label: "project", path: project,
    kind: lrkTracked)]

  proc fp(tool: string; resolver: NixStoreResolver = nil):
      PortableFingerprint =
    computePortableFingerprint(roots, @["tool"], project, @[], @[], @[],
      @[], @[], nixStore = resolver, nixStoreDir = store,
      executedTool = tool)

  test "a tool under a tracked root is one read with role tool":
    let first = fp(project / "tools" / "gen")
    require first.portable
    let tools = toolInputs(first)
    require tools.len == 1
    check tools[0].kind == pikRead
    check tools[0].path == "project:tools/gen"
    check tools[0].digest == readIdentity(roots, project / "tools" / "gen")
    # A consumer computes the same strong fingerprint from its own files,
    # the tool included (it is verified like any other input).
    check strongForPathSet(roots, first.weakHex, pathSetOf(first.inputs)) ==
      some(first.strongHex)
    # The record carries it in its own slot, through the v3 codec.
    let record = newPortableMemoRecord(first.weakHex, first.inputs,
      first.strongHex, @[], ffpChecksum, elComplete, MonitoredEvidence)
    check record.tool.len == 1
    check decodeMemo(encodeMemo(record)).tool == record.tool

  test "a tool whose bytes change is another strong fingerprint":
    let before = fp(project / "tools" / "gen")
    writeFile(project / "tools" / "gen", "#!/bin/sh\necho two\n")
    let after = fp(project / "tools" / "gen")
    check before.weakHex == after.weakHex
    check before.strongHex != after.strongHex

  test "no tool (a builtin) states none and changes nothing":
    let none = fp("")
    check toolInputs(none).len == 0
    check none.strongHex == computePortableFingerprint(roots, @["tool"],
      project, @[], @[], @[], @[], @[], nixStoreDir = store).strongHex

  when defined(posix):
    test "a store tool is bound by the store path it lands in":
      let resolver = tableResolver({ToolStoreName: "sha256-ccAAAA"}.toTable)
      let bound = fp(store / ToolStoreName / "bin" / "cc", resolver)
      require bound.portable
      let tools = toolInputs(bound)
      require tools.len == 1
      check tools[0].path == NixStoreLabel & ":" & ToolStoreName
      check tools[0].digest == nixStoreRootIdentity("sha256-ccAAAA")
      check strongForPathSet(roots, bound.weakHex, pathSetOf(bound.inputs),
        nixStore = resolver) == some(bound.strongHex)
      let other = fp(store / ToolStoreName / "bin" / "cc",
        tableResolver({ToolStoreName: "sha256-ccBBBB"}.toTable))
      check other.strongHex != bound.strongHex

    test "a store tool linked into another store path is bound by where it lands":
      # The wrapper pattern: `<wrapper>/bin/cc -> <compiler>/bin/cc`. What
      # runs is the compiler's image, so the tool slot names the compiler's
      # store path, not the wrapper's (the wrapper is bound as an observed
      # read when the action reads it).
      const CompilerName = "zyxwvsrqpnmlkjihgfdcba9876543210-compiler-14"
      createDir(store / CompilerName / "bin")
      writeFile(store / CompilerName / "bin" / "cc", "\x7fELF real compiler")
      createDir(store / ToolStoreName / "wrap")
      createSymlink(store / CompilerName / "bin" / "cc",
        store / ToolStoreName / "wrap" / "cc")
      let resolver = tableResolver({ToolStoreName: "sha256-ccAAAA",
        CompilerName: "sha256-compilerCCCC"}.toTable)
      let landed = fp(store / ToolStoreName / "wrap" / "cc", resolver)
      require landed.portable
      let tools = toolInputs(landed)
      require tools.len == 1
      check tools[0].path == NixStoreLabel & ":" & CompilerName
      check tools[0].digest == nixStoreRootIdentity("sha256-compilerCCCC")

    test "a store tool the resolver does not bind is not portable":
      let unbound = fp(store / ToolStoreName / "bin" / "cc",
        tableResolver(initTable[string, string]()))
      check not unbound.portable
      check "executed tool" in unbound.reason

  test "a tool outside every root is not portable, naming it":
    let outside = fp(base / "elsewhere-tool")
    check not outside.portable
    check "executed tool" in outside.reason
    check "elsewhere-tool" in outside.reason

  removeDir(extendedPath(base))
