## One C source compiled to an ELF, a Mach-O and two COFF objects (x86-64
## each, so the code is comparable) yields the same code / rodata / data /
## debug split, within what each format is known to add.
##
## Measured on the clang that wrote this test (23.1), `-O1`:
##
## | role | ELF | Mach-O | COFF (gnu) | COFF (msvc) | tolerance |
## |---|---|---|---|---|---|
## | code | 147 | 148 | 145 | 145 | 16 bytes: the Windows calling convention uses other registers |
## | rodata | 80 | 80 | 80 | 72 | 16 bytes: alignment padding between the two constants |
## | data | 516 | 516 | 516 | 516 | exact: the source fixes every width |
## | debug (no -g) | 0 | 0 | 72 | 72 | COFF: clang always writes the 72-byte CodeView compiler record |
##
## With `-g` every format has debug bytes, and the T2 envelope raises its
## `debuginfo-dominates` finding exactly for the objects whose section bytes
## are mostly debug information.
##
## The roles also hold per symbol: the function lies in a code section, the
## initialized and zero-filled variables in data sections, the constants in
## a read-only data section, in every format.
##
## NO MOCKS: clang compiles every object.

import std/[json, os, osproc, strutils, tables, tempfiles, unittest]
import repro_test_support/reasoned_skip
import repro_hcr_linkgraph/[binary, section_roles]
import repro_layout_analysis

const source = """
int counter = 3;
unsigned char zeroed[512];
const char banner[] = "a constant banner string of some length";
const int lookup[8] = {1,2,3,4,5,6,7,8};
static int scale(int x) { return x * counter + lookup[x & 7]; }
int api_one(int x) { return scale(x) + banner[x & 15]; }
int api_two(int x) { int s = 0; for (int i = 0; i < x; i++) s += api_one(i) ^ zeroed[i & 511]; return s; }
"""

const targets = ["x86_64-linux-gnu", "x86_64-apple-macos11",
                 "x86_64-windows-gnu", "x86_64-pc-windows-msvc"]

type Split = array[SectionRole, uint64]

proc split(path: string): Split =
  for s in parseBinaryFile(path).sections:
    result[s.role] += s.size

proc compile(clang, dir, target: string; debug: bool): string =
  result = dir / (target & (if debug: ".g.o" else: ".o"))
  let cmd = quoteShell(clang) & " --target=" & target & " -O1 " &
    (if debug: "-g " else: "") &
    "-fno-asynchronous-unwind-tables -fno-unwind-tables -c x.c -o " &
    quoteShell(result)
  let (output, code) = execCmdEx(cmd, workingDir = dir)
  if code != 0:
    checkpoint(cmd & "\n" & output)
    raise newException(OSError, "clang failed for " & target)

proc symbolRole(path, name: string): SectionRole =
  let f = parseBinaryFile(path)
  for s in f.symbols:
    if s.name == name or s.name == "_" & name:
      return f.sections[s.sectionIndex].role
  raise newException(KeyError, name & " not defined in " & path)

suite "section roles across ELF, Mach-O and COFF":
  setup:
    let clang = findExe("clang", followSymlinks = false)
    if clang.len == 0:
      skip("needs clang for its cross-format targets")
    # A Nix compiler wrapper adds its hardening flags for every target, and
    # clang refuses `-fPIC` for x86_64-pc-windows-msvc. The sizes compared
    # here are those of the flags in `compile` alone.
    putEnv("NIX_HARDENING_ENABLE", "")
    let dir = createTempDir("section_roles_", "")
    writeFile(dir / "x.c", source)

  teardown:
    removeDir(dir)

  test "the same source has the same role split in every format":
    var plain = initTable[string, Split]()
    var debug = initTable[string, Split]()
    for t in targets:
      plain[t] = split(compile(clang, dir, t, debug = false))
      debug[t] = split(compile(clang, dir, t, debug = true))
      checkpoint(t & " plain " & $plain[t] & " -g " & $debug[t])
    let base = plain["x86_64-linux-gnu"]
    check base[srCode] > 100'u64
    check base[srReadOnlyData] >= 72'u64
    check base[srData] == 516'u64
    for t in targets:
      let s = plain[t]
      check abs(int(s[srCode]) - int(base[srCode])) <= 16
      check abs(int(s[srReadOnlyData]) - int(base[srReadOnlyData])) <= 16
      check s[srData] == base[srData]
      # -g changes only the debug role.
      check debug[t][srCode] == s[srCode]
      check debug[t][srData] == s[srData]
      check debug[t][srDebug] > s[srDebug] + 500'u64
      if t.contains("windows"):
        check s[srDebug] <= 128'u64
      else:
        check s[srDebug] == 0'u64

  test "each symbol's section has the role of what it is":
    for t in targets:
      let o = compile(clang, dir, t, debug = true)
      check symbolRole(o, "api_one") == srCode
      check symbolRole(o, "counter") == srData
      check symbolRole(o, "zeroed") == srData
      check symbolRole(o, "banner") == srReadOnlyData
      check symbolRole(o, "lookup") == srReadOnlyData

  test "the sections view reports the split and flags debug-dominated objects":
    var store: LinkFactsStore
    var artifacts: seq[ArtifactSummary]
    for t in targets:
      artifacts.add loadArtifact(compile(clang, dir, t, debug = false), store)
    artifacts.add loadArtifact(compile(clang, dir, "x86_64-apple-macos11", debug = true), store)
    let env = sectionsEnvelope(artifacts, EnvelopeScope(repo: "fixture"), MeasuredAgainst())
    check env.status == esOk
    check env.rows.len == targets.len + 1
    for r in env.rows:
      check r["roles"]["code"]["bytes"]["basis"].getStr == "artifact"
      check r["roles"]["code"]["bytes"]["value"].getInt > 100
      check r["roles"]["data"]["bytes"]["value"].getInt == 516
    # Mach-O -g: its file bytes are mostly __DWARF (zero-fill takes no file
    # bytes). The four objects without -g carry at most the COFF record.
    check env.findings.len == 1
    check env.findings[0].kind == "debuginfo-dominates"
    check env.findings[0].subjects == @[dir / "x86_64-apple-macos11.g.o"]
    check "x86_64-apple-macos11.g.o" in env.findings[0].recipeChange
