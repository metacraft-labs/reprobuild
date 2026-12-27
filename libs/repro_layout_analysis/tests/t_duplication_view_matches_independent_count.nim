## The duplication join (T3) agrees with an independent `nm` count.
##
## FIXTURE (synthetic C, built here with the host toolchain): a static
## library `libdup.a` of two objects, three executables that each link all
## of it (`--whole-archive`), and a fourth that links the same code as
## `libdup.so`. Each executable's own `main` file defines a `static int
## helper` of a different size and code: same name, different functions.
##
## INDEPENDENT COUNT: `nm -S --defined-only` of every executable, keyed on
## (name, size) over symbols in loaded sections, as the research prototype
## `dup.py` does: summed bytes, union bytes, and the duplicated bytes of the
## (name, size) pairs `nm` reports for the library's own members.
##
## CHECKS: summed, union and duplicated totals equal the `nm` count; the
## library's duplicated bytes are attributed to package `dup`; the fourth
## executable carries none of the library's symbols and leaves the bytes
## attributed to `dup` unchanged (its startup code is the only duplication
## it adds, which the `nm` count also sees). The same holds when the
## executables are linked with `--emit-relocs`, where the join also compares
## relocation-normalized bytes.
##
## NEGATIVE CONTROL: two freestanding executables (no C runtime) with
## disjoint code report duplication factor 1.0 and no duplicated bytes.
##
## FALSIFYING MUTATION (applied by hand when this test was written, red,
## reverted): keying the join on the name only. The three `helper`s then
## merge, the duplicated total exceeds the `nm` count, and the test fails.
##
## NO MOCKS: real compiler, linker, archiver and `nm`.

import std/[algorithm, exitprocs, json, os, osproc, sets, strutils, tables, tempfiles, unittest]
import repro_test_support/reasoned_skip
import repro_hcr_linkgraph/binary
import repro_layout_analysis

proc run(cmd, cwd: string): string =
  let (output, code) = execCmdEx(cmd, workingDir = cwd)
  if code != 0:
    checkpoint(cmd & "\n" & output)
    raise newException(OSError, "command failed (" & $code & "): " & cmd)
  output

proc tool(names: varargs[string]): string =
  for n in names:
    let p = findExe(n, followSymlinks = false)
    if p.len > 0: return p
  ""

proc libSource(prefix: string; count: int): string =
  ## `count` external functions and a few data objects, each distinct.
  result.add "static int " & prefix & "_counter = 7;\n"
  result.add "const char " & prefix & "_text[] = \"" & prefix & " library text constant\";\n"
  result.add "int " & prefix & "_table[24] = {1,2,3,4,5,6,7,8,9,10,11,12};\n"
  result.add "static int " & prefix & "_mix(int x) { return x * " & prefix & "_counter + 3; }\n"
  for i in 0 ..< count:
    result.add "int " & prefix & "_fn" & $i & "(int x) { return " & prefix &
      "_mix(x + " & $i & ") ^ " & prefix & "_table[(x + " & $i & ") % 24] ^ " &
      prefix & "_text[x & 7]; }\n"

proc mainSource(n: int): string =
  ## A `static helper` whose size differs per executable. `r` is volatile, so
  ## every step stays in the code: a compiler that folds the steps into one
  ## multiply and add gives every executable a `helper` of the same size, and
  ## the (name, size) count takes different functions for one.
  result = "extern int dup_a_fn0(int); extern int dup_b_fn3(int);\n"
  result.add "__attribute__((noinline)) static int helper(int x) { volatile int r = x;"
  for i in 0 .. n * 3:
    result.add " r = r * " & $(i + 3) & " + " & $(n * 11 + i) & ";"
  result.add " return r; }\n"
  result.add "int main(int argc, char **argv) { (void)argv; return " &
    "(helper(argc) + dup_a_fn0(argc) + dup_b_fn3(argc)) & 1; }\n"

type Fixture = object
  ready: bool
  cc, nm, ar, dir: string

var fixtureState: Fixture

proc fixture(): Fixture =
  if not fixtureState.ready:
    var f = Fixture(ready: true, cc: tool("cc", "gcc", "clang"),
                    nm: tool("nm", "llvm-nm"), ar: tool("ar", "llvm-ar"))
    f.dir = createTempDir("dup_view_", "")
    let dir = f.dir
    addExitProc(proc () = removeDir(dir))
    if f.cc.len > 0 and f.ar.len > 0 and f.nm.len > 0:
      let cc = quoteShell(f.cc)
      writeFile(dir / "dup_a.c", libSource("dup_a", 14))
      writeFile(dir / "dup_b.c", libSource("dup_b", 12))
      for s in ["dup_a", "dup_b"]:
        discard run(cc & " -O1 -fPIC -c " & s & ".c -o " & s & ".o", dir)
      discard run(quoteShell(f.ar) & " rcs libdup.a dup_a.o dup_b.o", dir)
      discard run(cc & " -shared dup_a.o dup_b.o -o libdup.so", dir)
      for n in 1 .. 4:
        writeFile(dir / ("main" & $n & ".c"), mainSource(n))
      createDir(dir / "plain")
      createDir(dir / "relocs")
      # -ffunction-sections: `main`'s call to its own `helper` then carries a
      # relocation, so the three mains, which differ only in where `helper`
      # lies, normalize to the same bytes -- as the (name, size) count
      # assumes. Without it the call is resolved inside one section, the
      # mains really differ byte for byte, and the --emit-relocs join keeps
      # them apart where `nm` cannot.
      for n in 1 .. 4:
        discard run(cc & " -O1 -ffunction-sections -c main" & $n & ".c -o main" &
          $n & ".o", dir)
      for n in 1 .. 3:
        discard run(cc & " main" & $n & ".o -Wl,--whole-archive libdup.a " &
          "-Wl,--no-whole-archive -o plain/exe" & $n, dir)
        discard run(cc & " main" & $n & ".o -Wl,--whole-archive libdup.a " &
          "-Wl,--no-whole-archive -Wl,--emit-relocs -o relocs/exe" & $n, dir)
      discard run(cc & " main4.o -L. -ldup -o exe4", dir)
      # Freestanding executables with disjoint code: no C runtime at all.
      writeFile(dir / "solo_x.c", "int solo_x_value = 5;\n" &
        "int solo_x_work(int v) { return v * solo_x_value + 1; }\n" &
        "void solo_x_entry(void) { for (;;) solo_x_value = solo_x_work(solo_x_value); }\n")
      writeFile(dir / "solo_y.c", "long solo_y_table[9];\n" &
        "long solo_y_sum(long v) { for (int i = 0; i < 9; i++) v += solo_y_table[i] * i; return v; }\n" &
        "void solo_y_entry(void) { for (;;) solo_y_table[0] = solo_y_sum(solo_y_table[1]); }\n")
      createDir(dir / "solo")
      for s in ["x", "y"]:
        discard run(cc & " -O1 -static -nostdlib -fno-asynchronous-unwind-tables " &
          "-fno-pie -no-pie -Wl,-e,solo_" & s & "_entry solo_" & s & ".c -o solo/solo_" & s, dir)
    fixtureState = f
  fixtureState

type NmKey = (string, uint64)

const LoadedTypes = {'t', 'T', 'r', 'R', 'd', 'D', 'b', 'B', 'v', 'V', 'w',
                     'W', 'i', 'u', 'g', 'G', 's', 'S'}

proc nmKeys(nm, path, cwd: string; definedOnly = true): seq[NmKey] =
  for line in run(quoteShell(nm) & " -S --defined-only " & quoteShell(path), cwd).splitLines:
    let parts = line.splitWhitespace()
    if parts.len < 4 or parts[2].len != 1 or parts[2][0] notin LoadedTypes:
      continue
    let size = parseHexInt(parts[1]).uint64
    if size > 0'u64:
      result.add (parts[3 .. ^1].join(" "), size)

type NmCount = object
  summed, union, duplicated, libDuplicated: uint64

proc nmCount(nm, cwd: string; images: openArray[string];
             libKeys: HashSet[NmKey]): NmCount =
  ## The `dup.py` count: union over (name, size), summed over images.
  var copies = initCountTable[NmKey]()
  for img in images:
    for k in nmKeys(nm, img, cwd):
      copies.inc k
      result.summed += k[1]
  for k, c in copies:
    result.union += k[1]
    if k in libKeys:
      result.libDuplicated += k[1] * uint64(c - 1)
  result.duplicated = result.summed - result.union

proc load(paths: openArray[string]): seq[ArtifactSummary] =
  var store: LinkFactsStore # closed: no caching
  for p in paths: result.add loadArtifact(p, store)

proc totalRow(env: Envelope): JsonNode =
  for r in env.rows:
    if r["row"].getStr == "total": return r
  nil

proc value(n: JsonNode): uint64 = uint64(n["value"].getBiggestInt)

proc packageDuplicated(env: Envelope; package: string): uint64 =
  for r in env.rows:
    if r["row"].getStr == "package" and r["package"].getStr == package:
      return value(r["duplicated_bytes"])
  0'u64

const scope = EnvelopeScope(repo: "fixture")

template checkStaticConsumers(nm, dir: string; libKeys: HashSet[NmKey];
                              variant: string) =
  ## Three static consumers: totals and attribution match nm. A template so
  ## its `check`s fail the enclosing test.
  let images = [dir / variant / "exe1", dir / variant / "exe2", dir / variant / "exe3"]
  check libKeys.len >= 26 # 26 library functions, plus data
  # The count below tells the helpers apart only while their sizes differ.
  var helperSizes = initHashSet[uint64]()
  for img in images:
    for k in nmKeys(nm, img, dir):
      if k[0] == "helper": helperSizes.incl k[1]
  check helperSizes.len == images.len
  let expected = nmCount(nm, dir, images, libKeys)
  checkpoint("nm: " & $expected)
  check expected.libDuplicated > 0'u64
  var inputs = @images
  inputs.add dir / "libdup.a"
  let env = duplicationEnvelope(load(inputs), duPackage, scope, MeasuredAgainst())
  let total = env.totalRow
  checkpoint($total)
  check env.status in {esOk, esPartial}
  check total["images"].getInt == 3
  check value(total["summed_bytes"]) == expected.summed
  check value(total["union_bytes"]) == expected.union
  check value(total["duplicated_bytes"]) == expected.duplicated
  check packageDuplicated(env, "dup") == expected.libDuplicated
  check value(total["unattributed_duplicated_bytes"]) ==
    expected.duplicated - expected.libDuplicated
  # The three `helper`s are three functions, never one duplicated one.
  let bySymbol = duplicationEnvelope(load(inputs), duSymbol, scope, MeasuredAgainst())
  for r in bySymbol.rows:
    if r["row"].getStr == "symbol":
      check r["symbol"].getStr != "helper"
  if variant == "relocs":
    check "relocation information" notin bySymbol.gaps.join("\n")
    var digests = 0
    for r in bySymbol.rows:
      if r["row"].getStr == "symbol" and r["identity"].kind == JString: inc digests
    check digests >= 26

suite "duplication view against an independent nm count":
  setup:
    let f = fixture()
    let (nm, dir) = (f.nm, f.dir)
    if f.cc.len == 0 or f.nm.len == 0 or f.ar.len == 0:
      skip("needs a C compiler, ar and nm")
    var libKeys = initHashSet[NmKey]()
    if f.nm.len > 0:
      for k in nmKeys(nm, dir / "libdup.a", dir): libKeys.incl k

  test "three static consumers: totals and attribution match nm":
    check fileExists(dir / "plain" / "exe1")
    checkStaticConsumers(nm, dir, libKeys, "plain")

  test "with --emit-relocs the join also compares normalized bytes":
    check fileExists(dir / "relocs" / "exe1")
    checkStaticConsumers(nm, dir, libKeys, "relocs")

  test "a consumer of the shared library adds nothing to the library's duplication":
    let images = [dir / "plain/exe1", dir / "plain/exe2", dir / "plain/exe3"]
    let withShared = @images & @[dir / "exe4"]
    let before = duplicationEnvelope(load(@images & @[dir / "libdup.a"]), duPackage,
      scope, MeasuredAgainst())
    let after = duplicationEnvelope(load(withShared & @[dir / "libdup.a"]), duPackage,
      scope, MeasuredAgainst())
    let exe4 = parseBinaryFile(dir / "exe4")
    check "libdup.so" in exe4.needed
    for s in exe4.symbols:
      check (s.name, s.size) notin libKeys
    check packageDuplicated(after, "dup") == packageDuplicated(before, "dup")
    let expected = nmCount(nm, dir, withShared, libKeys)
    check value(after.totalRow["duplicated_bytes"]) == expected.duplicated
    check value(after.totalRow["summed_bytes"]) == expected.summed

  test "negative control: disjoint executables have duplication factor 1.0":
    let env = duplicationEnvelope(load([dir / "solo/solo_x", dir / "solo/solo_y"]),
      duObject, scope, MeasuredAgainst())
    let total = env.totalRow
    checkpoint($total)
    check value(total["union_bytes"]) > 0'u64
    check value(total["duplicated_bytes"]) == 0'u64
    check total["duplication_factor"]["value"].getFloat == 1.0
    check env.findings.len == 0
