## The cargo shim and a repository's own `cargo` wrapper (a `dev-bin/cargo`
## that takes the first `cargo` on PATH that is not itself and execs it) must
## not call each other for ever, whatever order PATH puts them in, and a
## genuine loop must fail loudly instead of hanging.
##
## THE SHIM UNDER TEST IS THIS BINARY. Run under the name `cargo` (a symlink
## to it), it does exactly what `apps/repro-cargo-shim` does: it hands its
## command line to `repro_cargo_gc/shim.runShim`. That keeps the case free of
## a dependency on the app's build edge while exercising the same library
## entry point, with the shim's own identity check (`getAppFilename`) seeing a
## symlink to its own image, as an installed shim does.
##
## The wrapper, the "real" cargo and the self-copying wrapper are shell
## scripts the case writes; no compiler runs. Every run is bounded by a
## timeout, so a regression to the loop fails the case instead of wedging the
## suite.
##
## Measured against the unfixed shim (findRealCargo skipping only the PATH
## entries up to its own): every case except "wrapper before the shim" and
## the REPRO_CARGO_REAL case ran into the timeout.

import std/[os, strutils, tempfiles, unittest]
import repro_test_support
import repro_cargo_gc/shim

when isMainModule:
  if paramStr(0).extractFilename == "cargo":
    stdout.flushFile()
    quit(runShim(commandLineParams()))

const
  Marker = "REAL-CARGO-REACHED"
  RunTimeoutMs = 60_000

type Rig = object
  root, shimDir, wrapDir, realDir, absDir: string
  bash: string

proc writeScript(path, body: string) =
  createDir(path.parentDir)
  writeFile(path, body)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec,
                            fpGroupRead, fpGroupExec, fpOthersRead,
                            fpOthersExec})

proc newRig(): Rig =
  for name in ["REPRO_CARGO_SHIM_ACTIVE", "REPRO_CARGO_RECORD",
               "REPRO_CARGO_REAL", "REPRO_CARGO_SHIM_TRIED",
               "REPRO_CARGO_SHIM_DEPTH", "REPRO_CARGO_SHIM_CHAIN_PID",
               "CARGO_TARGET_DIR", "CARGO_BUILD_TARGET_DIR", "WRAP_PREPEND",
               "T_HOP", "T_HOPROOT", "T_SHIMDIR"]:
    delEnv(name)
  result.bash = findExe("bash")
  doAssert result.bash.len > 0, "this case needs bash on PATH"
  result.root = createTempDir("rqe-cg2-shim-loop-", "")
  result.shimDir = result.root / "shim-bin"
  result.wrapDir = result.root / "dev-bin"
  result.realDir = result.root / "real-bin"
  result.absDir = result.root / "abs"
  createDir(result.shimDir)
  createDir(result.absDir)
  createSymlink(getAppFilename(), result.shimDir / "cargo")
  createSymlink(getAppFilename(), result.absDir / "cargo")
  # The repository wrapper, shaped like agent-harbor's dev-bin/cargo: the
  # first `cargo` on PATH that is not in its own directory, exec'd. With
  # WRAP_PREPEND it first puts a directory in front of PATH (a wrapper that
  # re-runs cargo through a PATH it rewrote).
  writeScript(result.wrapDir / "cargo", "#!" & result.bash & "\n" &
    "self_dir=\"$(cd \"$(dirname \"${BASH_SOURCE[0]}\")\" && pwd)\"\n" &
    "if [ -n \"${WRAP_PREPEND:-}\" ]; then export PATH=\"$WRAP_PREPEND:$PATH\"; fi\n" &
    "IFS=':'\n" &
    "for dir in $PATH; do\n" &
    "  if [ \"$dir\" != \"$self_dir\" ] && [ -x \"$dir/cargo\" ]; then\n" &
    "    exec \"$dir/cargo\" \"$@\"\n" &
    "  fi\n" &
    "done\n" &
    "echo 'wrapper: no cargo on PATH' >&2\n" &
    "exit 127\n")
  # The real cargo: says it was reached, under which argv[0], with what
  # arguments. `nest` runs a child that runs `cargo inner` through PATH, the
  # way a build script calls cargo, and keeps running after it (no exec).
  writeScript(result.realDir / "cargo", "#!" & result.bash & "\n" &
    "echo \"" & Marker & " argv0=${0##*/} args=$*\"\n" &
    "if [ \"${1:-}\" = nest ]; then\n" &
    "  " & result.bash & " -c 'cargo inner; echo nested-status=$?'\n" &
    "fi\n" &
    "exit 0\n")

proc cleanup(rig: Rig) =
  removeDirEventually(rig.root)

proc run(rig: Rig; program: string; args: seq[string]; path: string;
         extra: openArray[tuple[name, value: string]] = []): CmdResult =
  var env = @[("PATH", path)]
  for e in extra: env.add e
  runShell(shellCommand(@[program] & args, env), rig.root,
    timeoutMs = RunTimeoutMs)

proc systemPath(rig: Rig): string =
  ## `:` and a directory of links to the tools the scripts need, so no
  ## `cargo` of the caller's environment sits among the ones under test.
  let tools = rig.root / "tools"
  if not dirExists(tools):
    createDir(tools)
    for name in ["bash", "dirname", "cp", "mkdir"]:
      let exe = findExe(name)
      doAssert exe.len > 0, "this case needs " & name & " on PATH"
      createSymlink(exe, tools / name)
  ":" & tools

suite "the cargo shim with a repository cargo wrapper on PATH":

  test "wrapper before the shim: the call reaches the real cargo":
    let rig = newRig()
    defer: rig.cleanup()
    let r = rig.run(rig.wrapDir / "cargo", @["--version"],
      rig.wrapDir & ":" & rig.shimDir & ":" & rig.realDir & systemPath(rig))
    check r.code == 0
    check (Marker & " argv0=cargo args=--version") in r.output

  test "wrapper after the shim: the call reaches the real cargo instead " &
      "of looping":
    let rig = newRig()
    defer: rig.cleanup()
    let r = rig.run(rig.shimDir / "cargo", @["--version"],
      rig.shimDir & ":" & rig.wrapDir & ":" & rig.realDir & systemPath(rig))
    check r.code == 0
    check (Marker & " argv0=cargo args=--version") in r.output

  test "wrapper after the shim, recording subcommand: the child cargo " &
      "reaches the real cargo instead of looping":
    let rig = newRig()
    defer: rig.cleanup()
    let r = rig.run(rig.shimDir / "cargo", @["check"],
      rig.shimDir & ":" & rig.wrapDir & ":" & rig.realDir & systemPath(rig),
      [("CARGO_TARGET_DIR", rig.root / "target")])
    check r.code == 0
    check (Marker & " argv0=cargo args=check") in r.output

  test "shim run by absolute path, wrapper on PATH: plain, and with a " &
      "wrapper that puts the shim back in front of PATH":
    let rig = newRig()
    defer: rig.cleanup()
    let path = rig.wrapDir & ":" & rig.realDir & systemPath(rig)
    let plain = rig.run(rig.absDir / "cargo", @["--version"], path)
    check plain.code == 0
    check (Marker & " argv0=cargo args=--version") in plain.output
    let rewritten = rig.run(rig.absDir / "cargo", @["--version"], path,
      [("WRAP_PREPEND", rig.shimDir)])
    check rewritten.code == 0
    check (Marker & " argv0=cargo args=--version") in rewritten.output

  test "a cargo nested inside the real cargo is not refused and reaches " &
      "the real cargo again":
    let rig = newRig()
    defer: rig.cleanup()
    let r = rig.run(rig.shimDir / "cargo", @["nest"],
      rig.shimDir & ":" & rig.wrapDir & ":" & rig.realDir & systemPath(rig))
    check r.code == 0
    check (Marker & " argv0=cargo args=nest") in r.output
    check (Marker & " argv0=cargo args=inner") in r.output
    check "nested-status=0" in r.output

  test "REPRO_CARGO_REAL still takes precedence over PATH":
    let rig = newRig()
    defer: rig.cleanup()
    let other = rig.root / "other-bin" / "cargo"
    writeScript(other, "#!" & rig.bash & "\necho OTHER-CARGO $*\n")
    let r = rig.run(rig.shimDir / "cargo", @["--version"],
      rig.shimDir & ":" & rig.wrapDir & ":" & rig.realDir & systemPath(rig),
      [("REPRO_CARGO_REAL", other)])
    check r.code == 0
    check "OTHER-CARGO --version" in r.output
    check Marker notin r.output

  test "no real cargo: fails loudly naming the wrapper, does not hang":
    let rig = newRig()
    defer: rig.cleanup()
    let r = rig.run(rig.shimDir / "cargo", @["--version"],
      rig.shimDir & ":" & rig.wrapDir & systemPath(rig))
    check r.code != runShellTimedOutCode
    check r.code != 0
    check "ran the shim again" in r.output
    check (rig.wrapDir / "cargo") in r.output
    check Marker notin r.output

  test "a wrapper that defeats the tried list (a fresh copy of itself on " &
      "every call) hits the depth cap and fails loudly, naming the chain":
    let rig = newRig()
    defer: rig.cleanup()
    let hopRoot = rig.root / "hops"
    writeScript(hopRoot / "hop0" / "cargo", "#!" & rig.bash & "\n" &
      "n=$(( ${T_HOP:-0} + 1 )); export T_HOP=$n\n" &
      "d=\"$T_HOPROOT/hop$n\"; mkdir -p \"$d\"; cp \"$0\" \"$d/cargo\"\n" &
      "export PATH=\"$T_SHIMDIR:$d:$PATH\"\n" &
      "exec \"$T_SHIMDIR/cargo\" \"$@\"\n")
    let r = rig.run(rig.shimDir / "cargo", @["--version"],
      rig.shimDir & ":" & (hopRoot / "hop0") & systemPath(rig),
      [("T_HOPROOT", hopRoot), ("T_SHIMDIR", rig.shimDir)])
    check r.code != runShellTimedOutCode
    check r.code != 0
    check "times in one process ancestry" in r.output
    check (hopRoot / "hop0" / "cargo") in r.output
    check (hopRoot / "hop1" / "cargo") in r.output
