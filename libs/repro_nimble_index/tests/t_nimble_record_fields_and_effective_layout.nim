## A version record and what a consumer reads of it.
##
## ``recordFromNimbleFile`` (``repro_nimble_index/from_reader``) joins what
## the static `.nimble` reader read with the facts of one commit, field by
## field: the commit in lower case, a URL requirement with its `?subdir=`,
## `or` conditions that still evaluate as `or`, the `dev` feature as
## root-only, `namedBin`, the hook flag, the `.nimble` digest, a
## pseudo-version for a branch, and `unreadable` only when neither an
## override nor a probe supplied the file.
##
## ``effectiveLayout`` (``repro_nimble_index/layout``) reads the layout and
## binary fields on one platform: an entry whose condition holds replaces
## the field when it assigns and extends it when it appends, in record order;
## one whose condition is false is not applied; one that depends on the Nim
## version is decided at the Nim given, and without one is listed as
## undecided instead of applied.

import std/[options, sequtils, unittest]

import repro_nimble_reader
import repro_nimble_index

import ./index_fixtures

const ToolNimble = """
version = "1.0.0"
requires "nim >= 1.6.0"
requires "https://example.invalid/org/repo?subdir=pkg >= 1.0"
when defined(windows) or defined(macosx):
  requires "winmac"
feature "dev":
  requires "unittest2"
feature "extra":
  requires "extradep"
namedBin["src/tool"] = "tool"
before install:
  echo "installing"
"""

proc toolFile(): NimbleFile =
  result = readNimbleSource(ToolNimble, "tool.nimble")
  doAssert result.isStaticallyReadable, $result.readerClass

proc facts(tag = "v1.0.0"; flags: set[RecordFlag] = {}): VersionFacts =
  VersionFacts(tag: tag, commit: "ABCDEF0123456789ABCDEF0123456789ABCDEF01",
    tree: digestOf("tree"), archiveSha256: digestOf("archive"), size: 10,
    firstSeen: 1_790_000_000, nimbleFile: some(digestOf("tool.nimble")),
    modules: @["tool"], flags: flags)

let onLinux = @[ConditionNode(kind: cnDefinedOs, name: "linux")]
let onWindows = @[ConditionNode(kind: cnDefinedOs, name: "windows")]
let onNim2 = @[ConditionNode(kind: cnNimVersion, term: nvMajor, op: opGe,
  ints: @[2'u64])]

proc entry(field: RecordField; values: seq[string];
           condition: seq[ConditionNode]; append = false;
           pairs: seq[NamedBin] = @[]): RecordConditionalField =
  RecordConditionalField(field: field, append: append, values: values,
    pairs: pairs, condition: condition)

proc plainRecord(): VersionRecord =
  result = record("tool", "1.0.0")
  result.layout.srcDir = "src"
  result.layout.paths = @["p"]
  result.layout.modules = @["tool"]
  result.binaries = RecordBinaries(bin: @["a"],
    namedBin: @[NamedBin(key: "src/x", value: "x")], binDir: "bin",
    backend: "c")

suite "a record from what the static reader read":

  test "the record carries each field the file and the facts state":
    let rec = recordFromNimbleFile(toolFile(), facts())
    check rec.version.kind == rvkTag
    check rec.version.tag == "v1.0.0"
    check rec.commit == "abcdef0123456789abcdef0123456789abcdef01"
    check rec.nimbleFile == some(digestOf("tool.nimble"))
    check rec.layout.modules == @["tool"]
    let url = rec.requires.filterIt(it.targetKind == rtUrl)
    check url.len == 1
    check url[0].target == "https://example.invalid/org/repo"
    check url[0].subdir == "pkg"
    check url[0].constraint.len > 0
    check rec.features.mapIt((it.name, it.rootOnly)) ==
      @[("dev", true), ("extra", false)]
    check rec.binaries.namedBin == @[NamedBin(key: "src/tool", value: "tool")]
    check RecordFlag.flHasHooks in rec.flags

  test "an `or` condition is recorded as `or` and still evaluates as one":
    let rec = recordFromNimbleFile(toolFile(), facts())
    let winmac = rec.requires.filterIt(it.target == "winmac")
    check winmac.len == 1
    let nodes = winmac[0].condition
    check nodes[0].kind == cnOr
    check activeOn(nodes, WindowsAmd64)
    check not activeOn(nodes, LinuxAmd64)
    check conditionNodes(conditionOf(nodes)) == nodes

  test "a branch read as a pseudo-version is recorded as one, not as a tag":
    let rec = recordFromNimbleFile(toolFile(),
      VersionFacts(tag: "main", pseudo: some(rvkHead),
        commit: commitOf("main"), tree: digestOf("tree")))
    check rec.version.kind == rvkHead
    check rec.version.tag == "main"

  test "a file the reader could not read is unreadable unless an override or a probe supplied it":
    var f = toolFile()
    f.flags.incl Flag.flUnreadable
    check RecordFlag.flUnreadable in recordFromNimbleFile(f, facts()).flags
    check RecordFlag.flUnreadable notin
      recordFromNimbleFile(f, facts(flags = {flOverrideApplied})).flags
    check RecordFlag.flUnreadable notin
      recordFromNimbleFile(f, facts(flags = {flUsesProbe})).flags

suite "the effective layout of a record on one platform":

  test "an entry whose condition holds assigns or appends in record order; a false one is not applied":
    var rec = plainRecord()
    rec.layout.conditional = @[
      entry(rfSrcDir, @["lin"], onLinux),
      entry(rfSrcDir, @["/sub"], onLinux, append = true),
      entry(rfBin, @["b"], onLinux, append = true),
      entry(rfPaths, @["q"], onLinux),
      entry(rfNamedBin, @[], onLinux, append = true,
        pairs = @[NamedBin(key: "src/y", value: "y")]),
      entry(rfBinDir, @["out"], onLinux),
      entry(rfBackend, @["cpp"], onWindows)]
    let linux = effectiveLayout(rec, LinuxAmd64)
    check linux.layout.srcDir == "lin/sub"
    check linux.layout.paths == @["q"]
    check linux.layout.modules == @["tool"]
    check linux.layout.conditional.len == 0
    check linux.binaries.bin == @["a", "b"]
    check linux.binaries.namedBin ==
      @[NamedBin(key: "src/x", value: "x"), NamedBin(key: "src/y", value: "y")]
    check linux.binaries.binDir == "out"
    check linux.binaries.backend == "c"
    check linux.undecided.len == 0
    let windows = effectiveLayout(rec, WindowsAmd64)
    check windows.layout.srcDir == "src"
    check windows.layout.paths == @["p"]
    check windows.binaries.bin == @["a"]
    check windows.binaries.binDir == "bin"
    check windows.binaries.backend == "cpp"

  test "an entry that depends on the Nim version is decided at the Nim given, and undecided without one":
    var rec = plainRecord()
    rec.layout.conditional = @[entry(rfSrcDir, @["new"], onNim2)]
    let unknown = effectiveLayout(rec, LinuxAmd64)
    check unknown.layout.srcDir == "src"
    check unknown.undecided.len == 1
    check unknown.undecided[0].field == rfSrcDir
    check undecidedText(unknown, {rfSrcDir, rfPaths}) ==
      renderCondition(onNim2)
    check undecidedText(unknown, {rfBin, rfBinDir}) == ""
    let at2 = effectiveLayout(rec, LinuxAmd64, nimVersionValueOf("2.2.0"))
    check at2.layout.srcDir == "new"
    check at2.undecided.len == 0
    let at1 = effectiveLayout(rec, LinuxAmd64, nimVersionValueOf("1.6.20"))
    check at1.layout.srcDir == "src"
    check at1.undecided.len == 0

  test "a conditional `version` assignment is not a layout field: it is neither applied nor undecided":
    var rec = plainRecord()
    rec.layout.conditional = @[entry(rfVersion, @["9.9.9"], onNim2)]
    let e = effectiveLayout(rec, LinuxAmd64)
    check e.undecided.len == 0
    check e.layout.srcDir == "src"
