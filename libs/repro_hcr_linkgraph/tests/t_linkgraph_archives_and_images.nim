## Archives and linked images, read by `archive.nim` and `binary.nim`, agree
## with the host toolchain's own readers.
##
## Fixtures are built here with the host toolchain, from synthetic sources:
##
## - a C static library of three objects with long member names, written
##   three ways: GNU `ar` (System V long-name table `//`), `llvm-ar
##   --format=bsd` (`#1/<len>` names) and `llvm-lib` from COFF objects;
## - a C executable statically linking it, a shared library built from the
##   same sources and an executable linking that;
## - a Rust rlib (its `.rcgu.o` member names are long, so they live in the
##   archive's long-name table) and a Rust binary using it;
## - where `ld64.lld` and `lld-link` exist, a Mach-O executable and dylib and
##   a PE executable and DLL.
##
## The independent counts: `ar t` / `llvm-ar t` for member lists, and
## `nm -S --defined-only` for the (name, size) multiset of every object and
## image. A defined symbol of non-zero size that `nm` lists and the reader
## does not (or with another size) fails the test. `--size-sort` is not used:
## GNU nm then gives a zero-size symbol (Rust's `GCC_except_table<N>`
## labels) the distance to the next symbol as its size, which is nm's
## estimate rather than the file's `st_size`; without it, nm prints exactly
## the sizes the file records.
##
## ANTI-VACUITY: every fixture contributes at least 20 defined symbols and
## every archive at least two members.
##
## FALSIFYING MUTATIONS (applied by hand when this test was written, each
## turned it red, each reverted): `parseArchive` ignoring the `//` long-name
## table (the rlib's `.rcgu.o` members and the GNU archive's long names
## disappear: "refers to a long-name table that precedes no member"); and
## `parseArchive` treating `#1/<len>` as a plain name (the BSD archive's
## member names become `#1/28` and its members no longer parse).
##
## NO MOCKS: real compilers, linkers, archivers and `nm`.

import std/[algorithm, exitprocs, os, osproc, sequtils, strutils, tables, tempfiles, unittest]
import repro_test_support/reasoned_skip
import repro_hcr_linkgraph

proc run(cmd: string; cwd: string): string =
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

const sourceA = """
static int alpha_hidden_counter = 3;
int alpha_values[16] = {1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16};
const char alpha_banner[] = "alpha component fixture banner";
static int alpha_scale(int x) { return x * alpha_hidden_counter + 1; }
int alpha_one(int x) { return alpha_scale(x) + alpha_values[x & 15]; }
int alpha_two(int x) { return alpha_one(x) * 2 + alpha_banner[x & 7]; }
int alpha_three(int x) { return alpha_two(x) - alpha_one(x + 1); }
int alpha_four(int x) { return alpha_three(x) ^ 0x55; }
long alpha_bss_area[32];
"""
const sourceB = """
extern int alpha_one(int);
int beta_table[8] = {8,7,6,5,4,3,2,1};
const double beta_weights[4] = {0.5, 0.25, 0.125, 0.0625};
static double beta_mix(int x) { return beta_weights[x & 3] * x; }
int beta_one(int x) { return (int)beta_mix(x) + alpha_one(x); }
int beta_two(int x) { return beta_one(x) + beta_table[x & 7]; }
int beta_three(int x) { return beta_two(x) * beta_two(x + 1); }
int beta_four(int x) { return beta_three(x) % 97; }
char beta_scratch[64];
"""
const sourceC = """
extern int beta_four(int);
const char *const gamma_names[3] = {"one", "two", "three"};
int gamma_state = 42;
static int gamma_step(int x) { return x + gamma_state; }
int gamma_one(int x) { return gamma_step(x) + beta_four(x); }
int gamma_two(int x) { return gamma_one(x) + gamma_names[x % 3][0]; }
int gamma_three(int x) { return gamma_two(x) << 1; }
int gamma_four(int x) { return gamma_three(x) | 1; }
"""
# `_fltused` is the MSVC CRT's marker that floating point is used; the
# COFF fixture links without a CRT, so main supplies it.
const mainC = """
#ifdef _WIN32
int _fltused = 0;
#endif
extern int gamma_four(int);
extern int alpha_four(int);
int main(int argc, char **argv) { (void)argv; return gamma_four(argc) + alpha_four(argc) > 0 ? 0 : 1; }
"""
const rustLib = """
#![allow(dead_code)]
pub struct Accumulator { pub total: u64, pub count: u32 }
impl Accumulator {
    pub fn new() -> Self { Accumulator { total: 0, count: 0 } }
    pub fn add(&mut self, v: u64) { self.total = self.total.wrapping_add(v); self.count += 1; }
    pub fn mean(&self) -> u64 { if self.count == 0 { 0 } else { self.total / self.count as u64 } }
}
pub fn fixture_sum(values: &[u64]) -> u64 { let mut a = Accumulator::new(); for v in values { a.add(*v); } a.total }
pub fn fixture_mean(values: &[u64]) -> u64 { let mut a = Accumulator::new(); for v in values { a.add(*v); } a.mean() }
pub fn fixture_label(n: u32) -> String { format!("item-{}", n) }
pub fn fixture_sorted(mut v: Vec<u32>) -> Vec<u32> { v.sort(); v }
pub fn fixture_generic<T: Clone>(v: &T) -> (T, T) { (v.clone(), v.clone()) }
pub fn fixture_pair(n: u64) -> (u64, u64) { fixture_generic(&n) }
pub fn fixture_text(s: &str) -> usize { s.chars().filter(|c| c.is_alphabetic()).count() }
"""
const rustMain = """
fn main() {
    let v: Vec<u64> = std::env::args().map(|a| a.len() as u64).collect();
    println!("{} {} {} {:?} {:?} {}", fixture_rlib::fixture_sum(&v), fixture_rlib::fixture_mean(&v),
        fixture_rlib::fixture_label(3), fixture_rlib::fixture_sorted(vec![3, 1, 2]),
        fixture_rlib::fixture_pair(7), fixture_rlib::fixture_text("abc1"));
}
"""

type NmEntry = tuple[name: string, size: uint64]

proc nmSized(nm, path: string; cwd: string): seq[NmEntry] =
  ## (name, size) of every defined symbol `nm` gives a size, excluding
  ## absolute symbols (`A`/`a`), which belong to no section.
  for line in run(quoteShell(nm) & " -S --defined-only " &
                  quoteShell(path), cwd).splitLines:
    let parts = line.splitWhitespace()
    if parts.len < 4 or parts[2] in ["A", "a", "N", "n"]:
      continue
    result.add (parts[3 .. ^1].join(" "), parseHexInt(parts[1]).uint64)
  result.sort()

proc readerSized(facts: BinaryFacts): seq[NmEntry] =
  for s in facts.symbols:
    if s.size > 0'u64:
      result.add (s.name, s.size)
  result.sort()

template checkAgainstNm(nm: string; facts: BinaryFacts; path, cwd: string) =
  ## A template, so its `check`s fail the enclosing test.
  let expected = nmSized(nm, path, cwd)
  let actual = readerSized(facts)
  checkpoint(path & ": nm " & $expected.len & " sized symbols, reader " & $actual.len)
  check expected.len >= 20
  var mismatches = 0
  if expected != actual:
    let e = expected.toCountTable
    let a = actual.toCountTable
    for k, v in e:
      if a.getOrDefault(k) != v:
        inc mismatches
        if mismatches <= 20: checkpoint("nm-only: " & $k)
    for k, v in a:
      if e.getOrDefault(k) != v:
        inc mismatches
        if mismatches <= 20: checkpoint("reader-only: " & $k)
  check mismatches == 0
  check expected.len == actual.len

proc memberNames(tool, archive, cwd: string): seq[string] =
  for line in run(quoteShell(tool) & " t " & quoteShell(archive), cwd).splitLines:
    if line.strip.len > 0: result.add line.strip
  result.sort()

template checkArchive(arTool, path, cwd: string; expectFormat: ArchiveFormat) =
  ## A template, so its `check`s fail the enclosing test.
  let (archive, data) = readArchive(path)
  var names = archive.members.mapIt(it.name)
  names.sort()
  checkpoint(path & " members: " & names.join(", "))
  check archive.format == expectFormat
  check archive.members.len >= 2
  check names == memberNames(arTool, path, cwd)
  var parsedObjects = 0
  var symbols = 0
  for m in archive.members:
    let bytes = archive.memberData(data, m)
    check bytes.len == m.size
    if m.name.endsWith(".o") or m.name.endsWith(".obj"):
      let facts = parseBinary(bytes, archive.memberLabel(m))
      check facts.kind == bkRelocatable
      inc parsedObjects
      symbols += facts.symbols.len
  check parsedObjects >= 1
  check symbols >= 20

type Fixture = object
  ready: bool
  cc, nm, ar, llvmAr, dir: string

var fixtureState: Fixture

proc fixture(): Fixture =
  ## The tools and the C fixture, built once on first use: the C objects and
  ## the GNU archive every case below reads.
  if not fixtureState.ready:
    var f = Fixture(ready: true, cc: tool("cc", "gcc", "clang"),
      nm: tool("nm", "llvm-nm"), ar: tool("ar", "llvm-ar"),
      llvmAr: tool("llvm-ar"))
    f.dir = createTempDir("linkgraph_images_", "")
    let dir = f.dir
    addExitProc(proc () = removeDir(dir))
    if f.cc.len > 0 and f.ar.len > 0:
      writeFile(dir / "fixture_alpha_component.c", sourceA)
      writeFile(dir / "fixture_beta_component.c", sourceB)
      writeFile(dir / "fixture_gamma_component.c", sourceC)
      writeFile(dir / "main.c", mainC)
      for n in ["alpha", "beta", "gamma"]:
        discard run(quoteShell(f.cc) & " -O1 -fPIC -c fixture_" & n &
          "_component.c -o fixture_" & n & "_component.o", dir)
      discard run(quoteShell(f.ar) & " rcs libfixture.a " &
        "fixture_alpha_component.o fixture_beta_component.o " &
        "fixture_gamma_component.o", dir)
    fixtureState = f
  fixtureState

suite "archives and linked images":
  setup:
    let f = fixture()
    let (cc, nm, ar, llvmAr, dir) = (f.cc, f.nm, f.ar, f.llvmAr, f.dir)
    if cc.len == 0 or nm.len == 0 or ar.len == 0:
      skip("needs a C compiler, nm and ar on PATH")

  test "a GNU static library lists every member, long names included":
    check readArchive(dir / "libfixture.a")[0].members.len == 3
    checkArchive(ar, dir / "libfixture.a", dir, afGnu)

  test "a BSD archive lists every member from its #1/ names":
    if llvmAr.len == 0:
      skip("needs llvm-ar to write a BSD-format archive")
    else:
      discard run(quoteShell(llvmAr) & " rcs --format=bsd libfixture_bsd.a " &
        "fixture_alpha_component.o fixture_beta_component.o " &
        "fixture_gamma_component.o", dir)
      checkArchive(llvmAr, dir / "libfixture_bsd.a", dir, afBsd)

  test "a statically linked executable and a shared library parse and match nm":
    discard run(quoteShell(cc) & " -O1 main.c libfixture.a -o static_exe", dir)
    discard run(quoteShell(cc) & " -shared -O1 fixture_alpha_component.o " &
      "fixture_beta_component.o fixture_gamma_component.o -o libfixture.so", dir)
    discard run(quoteShell(cc) & " -O1 main.c -L. -lfixture -o dynamic_exe", dir)
    let exe = parseBinaryFile(dir / "static_exe")
    check exe.format == bfElf
    check exe.kind == bkExecutable
    checkAgainstNm(nm, exe, dir / "static_exe", dir)
    check "alpha_one" in exe.symbols.mapIt(it.name)
    let so = parseBinaryFile(dir / "libfixture.so")
    check so.kind == bkSharedLibrary
    checkAgainstNm(nm, so, dir / "libfixture.so", dir)
    let dyn = parseBinaryFile(dir / "dynamic_exe")
    check dyn.kind == bkExecutable
    check "libfixture.so" in dyn.needed
    check "alpha_one" notin dyn.symbols.mapIt(it.name)
    # Section roles are read off the image's own sections.
    var roles: CountTable[SectionRole]
    for s in exe.sections: roles.inc s.role
    check roles[srCode] >= 1
    check roles[srReadOnlyData] >= 1
    check roles[srData] >= 1
    for s in exe.sections:
      if s.name == ".bss":
        check s.fileSize == 0'u64
        check s.size > 0'u64

  test "a Rust rlib lists its members from the long-name table, and its binary parses":
    let rustc = tool("rustc")
    if rustc.len == 0:
      skip("needs rustc")
    else:
      writeFile(dir / "fixture_rlib.rs", rustLib)
      writeFile(dir / "fixture_main.rs", rustMain)
      discard run(quoteShell(rustc) & " --edition=2021 --crate-type=rlib " &
        "--crate-name=fixture_rlib -C opt-level=1 -C codegen-units=2 " &
        "fixture_rlib.rs -o libfixture_rlib.rlib", dir)
      let (archive, data) = readArchive(dir / "libfixture_rlib.rlib")
      var names = archive.members.mapIt(it.name)
      names.sort()
      checkpoint("rlib members: " & names.join(", "))
      check names == memberNames(ar, dir / "libfixture_rlib.rlib", dir)
      check "lib.rmeta" in names
      var codegenUnits = 0
      var symbols = 0
      for m in archive.members:
        if m.name.endsWith(".rcgu.o"):
          check m.name.len > 15 # stored in the long-name table
          inc codegenUnits
          let facts = parseBinary(archive.memberData(data, m), archive.memberLabel(m))
          symbols += facts.symbols.len
      check codegenUnits >= 1
      check symbols >= 1
      discard run(quoteShell(rustc) & " --edition=2021 -C opt-level=1 " &
        "--extern fixture_rlib=libfixture_rlib.rlib fixture_main.rs -o rust_exe", dir)
      let exe = parseBinaryFile(dir / "rust_exe")
      check exe.kind == bkExecutable
      checkAgainstNm(nm, exe, dir / "rust_exe", dir)
      check exe.symbols.anyIt(it.name.contains("fixture_sum"))

  test "COFF objects, a COFF .lib and a PE image parse":
    let clang = tool("clang")
    let llvmLib = tool("llvm-lib")
    let lldLink = tool("lld-link")
    if clang.len == 0 or llvmLib.len == 0 or lldLink.len == 0 or llvmAr.len == 0:
      skip("needs clang, llvm-lib, lld-link and llvm-ar for COFF fixtures")
    else:
      for n in ["alpha", "beta", "gamma"]:
        discard run(quoteShell(clang) & " --target=x86_64-pc-windows-msvc -O1 -c " &
          "fixture_" & n & "_component.c -o fixture_" & n & "_component.obj", dir)
      discard run(quoteShell(llvmLib) & " /out:fixture_coff.lib " &
        "fixture_alpha_component.obj fixture_beta_component.obj " &
        "fixture_gamma_component.obj", dir)
      checkArchive(llvmAr, dir / "fixture_coff.lib", dir, afCoff)
      discard run(quoteShell(clang) & " --target=x86_64-pc-windows-msvc -O1 -c " &
        "main.c -o main.obj", dir)
      discard run(quoteShell(lldLink) & " /entry:main /subsystem:console " &
        "/debug:symtab /out:fixture.exe main.obj fixture_coff.lib", dir)
      let pe = parseBinaryFile(dir / "fixture.exe")
      check pe.format == bfPe
      check pe.kind == bkExecutable
      check pe.symbols.anyIt(it.name == "alpha_one")
      discard run(quoteShell(lldLink) & " /dll /noentry /export:alpha_one " &
        "/out:fixture.dll fixture_alpha_component.obj", dir)
      let dll = parseBinaryFile(dir / "fixture.dll")
      check dll.kind == bkSharedLibrary

  test "Mach-O objects, an executable and a dylib parse":
    let clang = tool("clang")
    let ld64 = tool("ld64.lld")
    if clang.len == 0 or ld64.len == 0:
      skip("needs clang and ld64.lld for Mach-O fixtures")
    else:
      var objs: seq[string]
      for n in ["alpha", "beta", "gamma"]:
        let o = "fixture_" & n & "_component.macho.o"
        discard run(quoteShell(clang) & " --target=arm64-apple-macos11 -O1 -c " &
          "fixture_" & n & "_component.c -o " & o, dir)
        objs.add o
      discard run(quoteShell(clang) & " --target=arm64-apple-macos11 -O1 -c " &
        "main.c -o main.macho.o", dir)
      discard run(quoteShell(ld64) & " -arch arm64 -platform_version macos " &
        "11.0 11.0 -e _main -undefined dynamic_lookup -o fixture_macho " &
        "main.macho.o " & objs.join(" "), dir)
      let exe = parseBinaryFile(dir / "fixture_macho")
      check exe.format == bfMachO
      check exe.kind == bkExecutable
      check exe.symbols.len >= 20
      check exe.symbols.anyIt(it.name == "_alpha_one" and it.size > 0'u64)
      discard run(quoteShell(ld64) & " -arch arm64 -platform_version macos " &
        "11.0 11.0 -dylib -undefined dynamic_lookup -o libfixture.dylib " &
        objs.join(" "), dir)
      let dylib = parseBinaryFile(dir / "libfixture.dylib")
      check dylib.kind == bkSharedLibrary
      check dylib.symbols.len >= 20
