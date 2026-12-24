## `repro graph --view=sections|duplication` and `repro stats footprint`
## answer on the command line in the layout envelope, with its exit codes.
##
## The command line is the built `repro`; the artifacts are synthetic C
## built here; the footprint reads a synthetic bundle and action cache. The
## views' arithmetic is tested against independent counts by the library's
## own tests; this test pins what only the command line decides: which
## inputs are read, the JSON and table forms, the exit codes (0 for
## `ok`/`partial`, 3 for `no-data`) and the refusals.
##
## NO MOCKS: the real binary, compiler and filesystem.

import std/[json, os, osproc, strutils, tempfiles, unittest]
import repro_test_support
import repro_test_support/reasoned_skip
from repro_core/process_streams import drainStream

proc repoRoot(): string = getCurrentDir()

proc publicReproBin(): string =
  ## SPELLED WITH THE LITERAL ``build/bin/repro`` so ``generate_test_edges``
  ## declares the engine-built binary as this test's input.
  requireBinary(repoRoot() / addFileExt("build/bin/repro", ExeExt),
    "reprobuild.apps.repro")

proc repro(args: openArray[string]; cwd: string): tuple[output: string, code: int] =
  let p = startProcess(publicReproBin(), workingDir = cwd, args = args,
                       options = {poStdErrToStdOut})
  result.output = drainStream(p.outputStream)
  result.code = p.waitForExit()
  p.close()
  checkpoint("repro " & args.join(" ") & " -> " & $result.code & "\n" & result.output)

proc firstJson(output: string): JsonNode =
  for line in output.splitLines:
    if line.startsWith("{"): return parseJson(line)
  raise newException(ValueError, "no JSON object in output")

suite "layout views on the command line":
  setup:
    let cc = findExe("cc", followSymlinks = false)
    if cc.len == 0:
      skip("needs a C compiler")
    let dir = createTempDir("layout_cli_", "")
    writeFile(dir / "lib.c", "int lib_value = 4;\n" &
      "int lib_one(int x) { return x * lib_value; }\n" &
      "int lib_two(int x) { return lib_one(x) + 9; }\n")
    for n in 1 .. 2:
      writeFile(dir / ("main" & $n & ".c"),
        "extern int lib_two(int); int main(int c, char **v) { (void)v; return lib_two(c + " &
        $n & "); }\n")
    let build = execCmdEx(quoteShell(cc) & " -O1 -c lib.c -o lib.o && ar rcs liblib.a lib.o && " &
      "mkdir -p out && " & quoteShell(cc) & " -O1 main1.c liblib.a -o out/app1 && " &
      quoteShell(cc) & " -O1 main2.c liblib.a -o out/app2 && cp liblib.a out/", workingDir = dir)
    check build.exitCode == 0
    createDir(dir / "empty")

  teardown:
    removeDir(dir)

  test "duplication over named artifacts answers in the envelope":
    let (output, code) = repro(["graph", "--view=duplication", "--unit=package",
      "--artifact=" & dir / "out", "--json"], dir)
    check code == 0
    let env = firstJson(output)
    check env["tool"].getStr == "duplication"
    check env["schema"].getInt == 1
    check env["status"].getStr in ["ok", "partial"]
    for key in ["scope", "measured_against", "window", "gaps", "rows", "findings"]:
      check env.hasKey(key)
    let total = env["rows"][0]
    check total["row"].getStr == "total"
    check total["images"].getInt == 2
    check total["duplicated_bytes"]["value"].getInt > 0
    var attributed = false
    for r in env["rows"]:
      if r["row"].getStr == "package" and r["package"].getStr == "lib":
        attributed = r["duplicated_bytes"]["value"].getInt > 0
    check attributed

  test "sections prints a table by default and JSON on request":
    let (text, code) = repro(["graph", "--view=sections", "--artifact=" & dir / "out" / "app1"], dir)
    check code == 0
    check text.startsWith("sections: ok")
    check "app1" in text
    check "debug" in text
    let (output, code2) = repro(["graph", "--view=sections", "--artifact=" & dir / "out",
      "--format=json"], dir)
    check code2 == 0
    let env = firstJson(output)
    check env["rows"].len == 3 # app1, app2, liblib.a
    for r in env["rows"]:
      check r["roles"]["code"]["file_bytes"]["value"].getInt > 0

  test "nothing to read is no-data, exit 3":
    let (output, code) = repro(["graph", "--view=sections",
      "--artifact=" & dir / "empty", "--json"], dir)
    check code == 3
    check firstJson(output)["status"].getStr == "no-data"

  test "the layout flags are refused where they mean nothing":
    let (_, dotCode) = repro(["graph", "--view=duplication",
      "--artifact=" & dir / "out", "--format=dot"], dir)
    check dotCode != 0
    let (_, unitCode) = repro(["graph", "--view=inputs", "--unit=symbol"], dir)
    check unitCode != 0

  test "stats footprint measures a bundle and an action cache without RunQuota":
    let bundle = dir / "bundle"
    createDir(bundle / "x86_64-linux/nix/aaa111")
    writeFile(bundle / "x86_64-linux/nix/aaa111/part-0000", repeat('x', 4000))
    writeFile(bundle / "x86_64-linux/latest.json", """{"halves": {"nix": "aaa111"}}""")
    let cache = dir / "action-cache"
    createDir(cache / "ab")
    writeFile(cache / "ab/rec", repeat('z', 1000))
    let (output, code) = repro(["stats", "footprint", "--project-root=" & dir,
      "--bundle=" & bundle, "--action-cache-root=" & cache, "--json"], dir)
    check code == 0
    let env = firstJson(output)
    check env["tool"].getStr == "footprint"
    var seen: seq[string]
    for r in env["rows"]:
      seen.add r["bucket"].getStr
      if r["bucket"].getStr == "bundle-nix":
        check r["bytes"]["value"].getInt == 4000
      if r["bucket"].getStr == "action-cache":
        check r["bytes"]["value"].getInt == 1000
    check "total" in seen
    check "stale" in seen
