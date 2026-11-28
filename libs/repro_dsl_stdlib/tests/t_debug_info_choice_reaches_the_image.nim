## A build's `debugInfo` choice decides whether the images it compiles carry
## debug information, natively and under a zig target alike, and `none` is
## reached by not generating it, start-up objects included.
##
## WHY. Debug information names the directories an image was built in (the
## C library's headers, zig's cache under `$HOME`, the project root). A
## build that does not want it should not generate it and strip it later,
## and a build that asks for it should get it, whatever the target. So
## `nim.c` and the C operations turn the build's choice into compile and
## link flags (`operations/buildtype`): under `none`, `-g0` on every C
## compile and `-Wl,-S` at the link; under `full`, Nim's `--debugger:native`
## (or `-g3` for the C operations) and no strip. The link flag is not
## optional: `zig cc` compiles the target's start-up objects and libc
## components (glibc's `start.S` / `init.c`, compiler-rt) with DWARF of
## their own that no compile flag reaches, so an image whose every compile
## had `-g0` still carried 10 debug sections (zig 0.14.1, armv7 glibc).
## The flag-level half is `t_target_refuses_a_constructor_that_does_not_thread_it`;
## this test checks the bytes the flags produce.
##
## THE CASES. Each builds a hello world for real and counts the `.debug*`
## sections of the image (`readelf -S -W`):
##   1. `nim.c` under the zig target `armv7-unknown-linux-gnueabihf` (zig's
##      `arm-linux-gnueabihf.2.38`, the glibc row an installed prefix uses):
##      `full` has debug sections, `none` and the default have none.
##   2. `nim.c` natively, with the dev shell's gcc: the same answers.
##   3. The C operations (`compile` + `link`) under the same zig target:
##      `full` has debug sections, `none` has none.
##
## NO MOCKS: the real nim, the real `cross_zig` wrapper and zig, the real
## gcc and linkers. The edges are emitted in process through the DSL calls a
## recipe makes, the inline-exec edges a compile orders after (the zig
## wrappers) are run as the engine runs them, and then the compile's argv as
## the engine renders it against the tool on PATH -- the pattern of
## `t_zig_cross_monitor_shim_needs_only_libc`. Without zig, nim, gcc or
## readelf a case skips with the reason, and fails in a gate run
## (`REPROBUILD_GATE_RUN=1`): the dev shell carries all of them.

import std/[os, osproc, strutils, tempfiles, unittest]

import repro_test_support/reasoned_skip
import repro_project_dsl
import repro_cli_support
import repro_tool_profiles
import repro_dsl_stdlib/operations/zig_c
import repro_dsl_stdlib/operations/compile
import repro_dsl_stdlib/operations/link
import repro_dsl_stdlib/packages/nim as nim_module

const
  Glibc = "armv7-unknown-linux-gnueabihf"
  Recipe = "debugInfoImageFixture"

package debugInfoImageFixture:
  nativeBuildDeps:
    # `nim.c` and the C operations under a zig target refuse a package that
    # declares no zig.
    "zig >=0.14 <0.15"

proc toolMissing(tools: openArray[string]): string =
  ## Why a case cannot run here, or "" when it can.
  when not defined(linux):
    return "the images are ELF, built on a Linux host"
  for tool in tools:
    if findExe(tool).len == 0: return tool & " is not on PATH"
  ""

template requireTools(tools: openArray[string]; body: untyped) =
  let missing = toolMissing(tools)
  if missing.len > 0:
    if getEnv("REPROBUILD_GATE_RUN") == "1":
      checkpoint(missing & " in a gate run")
      check false
    else:
      skip(missing)
  else:
    body

proc inlineArgv(act: BuildActionDef): seq[string] =
  ## The argv of an inline-exec action (`sh -c <script>`).
  for arg in act.call.arguments:
    if arg.name == "argv":
      return arg.encodedValue.split('\x1f')

proc run(argv: seq[string]; dir: string;
         env: openArray[(string, string)] = []):
    tuple[output: string, code: int] =
  ## `argv` in `dir`, this process's environment plus `env`, with zig's
  ## caches inside `dir`.
  var cmd = "env ZIG_GLOBAL_CACHE_DIR=" & quoteShell(dir / "zig-global") &
    " ZIG_LOCAL_CACHE_DIR=" & quoteShell(dir / "zig-local")
  for (k, v) in env:
    cmd.add(" " & quoteShell(k & "=" & v))
  cmd.add(" " & quoteShellCommand(argv))
  let r = execCmdEx(cmd, workingDir = dir)
  (r.output, r.exitCode)

proc debugSections(file: string): seq[string] =
  ## The names of `file`'s `.debug*` sections.
  let (output, code) = execCmdEx("readelf -S -W " & quoteShell(file))
  doAssert code == 0, output
  for line in output.splitLines:
    let start = line.find("] ")
    if start < 0: continue
    let name = line[start + 2 .. ^1].strip().split(' ')[0]
    if name.startsWith(".debug"):
      result.add(name)

proc withVariants(value: string; body: proc()) =
  let saved = getEnv("REPRO_VARIANTS")
  if value.len > 0: putEnv("REPRO_VARIANTS", value)
  else: delEnv("REPRO_VARIANTS")
  try: body()
  finally:
    if saved.len > 0: putEnv("REPRO_VARIANTS", saved)
    else: delEnv("REPRO_VARIANTS")

proc runEdges(target: BuildActionDef; dir: string; tool: string;
              env: openArray[(string, string)] = []) =
  ## Run every inline-exec edge `target` orders after, each after its own
  ## dependencies with its outputs' directories created, then `target`'s
  ## argv rendered against `tool` on PATH.
  var done: seq[string]
  proc runDeps(id: string) =
    for act in registeredBuildActions():
      if act.id == id:
        for dep in act.deps:
          if dep notin done: runDeps(dep)
        if id != target.id:
          let argv = inlineArgv(act)
          if argv.len > 0:
            for output in act.outputs:
              createDir(parentDir(dir / output))
            let r = run(argv, dir)
            if r.code != 0: checkpoint(act.id & ":\n" & r.output)
            doAssert r.code == 0
        done.add(id)
  runDeps(target.id)
  for output in target.outputs:
    createDir(parentDir(dir / output))
  let argv = argvForCall(target.call,
    PathOnlyToolProfile(resolvedExecutablePath: findExe(tool)))
  checkpoint(argv.join(" "))
  let r = run(argv, dir, env)
  if r.code != 0: checkpoint(r.output)
  doAssert r.code == 0, "the compile failed; see the checkpoint"

proc buildNimHello(dir, variants, name: string): string =
  ## A Nim hello world built by `nim.c` with `REPRO_VARIANTS = variants`,
  ## in a fresh registry; returns the image's path.
  writeFile(dir / name & ".nim", "echo \"hello\"\n")
  var image = ""
  withVariants(variants, proc() =
    resetBuildActionRegistry()
    resetTargetExportRegistry()
    let state = beginBuildBlock(Recipe)
    try:
      let act = nim.c(source = name & ".nim", binary = "build/bin/" & name,
        nimcache = "build/nimcache/" & name, skipUserCfg = true)
      # The environment a target build's compile gets (`repro.nim`'s image
      # edges); natively, NIX_LDFLAGS is left as the dev shell set it.
      runEdges(act, dir, "nim", [("NIX_DONT_SET_RPATH", "1")])
      image = dir / act.outputs[0]
    finally:
      endBuildBlock(state))
  doAssert fileExists(image), image
  image

proc buildCHello(dir, variants, name: string): string =
  ## A C hello world built by `compile` + `link` with `REPRO_VARIANTS =
  ## variants`; returns the image's path.
  writeFile(dir / name & ".c",
    "#include <stdio.h>\nint main(void) { puts(\"hello\"); return 0; }\n")
  var image = ""
  withVariants(variants, proc() =
    resetBuildActionRegistry()
    resetTargetExportRegistry()
    let state = beginBuildBlock(Recipe)
    try:
      # The object and the image need different implicit target names.
      let obj = compile(name & ".c", "build/" & name & "-obj.o")
      runEdges(obj, dir, "zig")
      let exe = link(@[obj], "build/" & name)
      runEdges(exe, dir, "zig")
      image = dir / exe.outputs[0]
    finally:
      endBuildBlock(state))
  doAssert fileExists(image), image
  image

suite "the debugInfo choice reaches the image":

  test "nim.c under a zig target: full has debug sections, none has none":
    requireTools(["zig", "nim", "readelf"]):
      let dir = createTempDir("debug-info-zig-nim-", "")
      defer: removeDir(dir)
      let target = "targetTriple=" & Glibc & ","
      let full = debugSections(buildNimHello(dir, target & "debugInfo=full",
        "zfull"))
      # Printed as well, so a passing run records what it measured.
      echo "    full: ", full.len, " debug sections: ", full.join(" ")
      checkpoint("full: " & full.join(" "))
      check full.len > 0
      check ".debug_info" in full
      for (variants, name) in [(target & "debugInfo=none", "znone"),
                               ("targetTriple=" & Glibc, "zdefault")]:
        let none = debugSections(buildNimHello(dir, variants, name))
        echo "    ", variants, ": ", none.len, " debug sections"
        checkpoint(variants & ": " & none.join(" "))
        # None at all, so none from zig's start-up objects either.
        check none.len == 0

  test "nim.c natively: full has debug sections, none has none":
    requireTools(["nim", "gcc", "readelf"]):
      let dir = createTempDir("debug-info-native-nim-", "")
      defer: removeDir(dir)
      let full = debugSections(buildNimHello(dir, "debugInfo=full", "nfull"))
      # Printed as well, so a passing run records what it measured.
      echo "    full: ", full.len, " debug sections: ", full.join(" ")
      checkpoint("full: " & full.join(" "))
      check ".debug_info" in full
      for (variants, name) in [("debugInfo=none", "nnone"), ("", "ndefault")]:
        let none = debugSections(buildNimHello(dir, variants, name))
        echo "    ", variants, ": ", none.len, " debug sections"
        checkpoint(variants & ": " & none.join(" "))
        check none.len == 0

  test "compile and link under a zig target: full has debug sections, none has none":
    requireTools(["zig", "readelf"]):
      let dir = createTempDir("debug-info-zig-c-", "")
      defer: removeDir(dir)
      let target = "targetTriple=" & Glibc
      let full = debugSections(buildCHello(dir, target, "cfull"))
      echo "    implicit debug build type: ", full.len, " debug sections"
      checkpoint("implicit debug build type: " & full.join(" "))
      check ".debug_info" in full
      for (variants, name) in [(target & ",debugInfo=none", "cnone"),
                               (target & ",buildType=release", "crelease")]:
        let none = debugSections(buildCHello(dir, variants, name))
        echo "    ", variants, ": ", none.len, " debug sections"
        checkpoint(variants & ": " & none.join(" "))
        check none.len == 0
