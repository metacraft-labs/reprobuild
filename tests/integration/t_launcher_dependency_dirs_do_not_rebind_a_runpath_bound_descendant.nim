## A RUNPATH-bound program binds the libraries of its own prefix, whatever
## the home-profile launcher that started its parent put in the environment.
##
## Launching one package instance must not accidentally bind it to another
## package's libraries. On Linux a realized binary is bound to its own
## dependency directories through an embedded ``DT_RUNPATH``
## (``--enable-new-dtags``). A home-profile command whose package has runtime
## library directories gets them from its launcher, for "the one launched
## command". glibc searches ``LD_LIBRARY_PATH`` before ``DT_RUNPATH``, and an
## exported variable reaches every descendant, so a launcher that exports its
## directories makes a RUNPATH-bound program its command starts bind a
## library of the same soname from those directories instead of its own.
##
## The hostile input: two libraries with the soname ``libw.so.1``. Prefix A
## holds the one ``tool`` is linked against (``DT_RUNPATH`` = A/lib); prefix B,
## a runtime-library provider of the ``shell`` profile command, holds the
## other. Each prints its own name. Whatever ``shell`` runs must print A:
## - ``shell -c <tool's launcher>``: a second profile command;
## - ``shell -c <tool>``: the realized binary itself, with no launcher of its
##   own in between. A launcher that only reset the search path to its own
##   directories would pass the first and fail this one.
##
## CONTROLS, so a red cannot come from setup and a green cannot come from a
## launcher that drops its directories:
## - ``tool``'s own launcher, run with no loader variables, prints A (the
##   RUNPATH binding works and the launcher of a package without runtime
##   library directories adds nothing);
## - ``bprobe``, a second command of the ``shell`` package, is the same
##   program linked against ``libw.so.1`` with no RUNPATH: run bare it cannot
##   load the library, and run through its launcher it prints B. So the
##   package's launchers do hand B's directory to the program they launch,
##   observed by what that program loads rather than by the script's text.
## The second suite is a compatibility probe of the glibc behaviour the
## property depends on: a bare ``tool`` binds A, and the same ``tool`` run by
## a parent that exports ``LD_LIBRARY_PATH=B`` binds B. That suite is
## expected to pass; if glibc stopped preferring ``LD_LIBRARY_PATH`` over
## ``DT_RUNPATH`` the first suite would pass for a reason unrelated to the
## launchers.
##
## WHAT IS EXERCISED, AND WHAT IS MOCKED. The launchers are written by
## ``materializeLaunchers``, the step home apply uses to write every
## profile command, from DSL packages declared below (``runtimeLibrary`` on
## the provider, ``runtimeDeps:`` on the consumer) and realized records
## pointing at scratch prefixes. The realized records stand in for the
## realize step, which would fetch real packages: the test needs prefixes it
## controls byte for byte, and the realize step's own output shape is what
## ``RealizedRecord`` carries. Because ``tool`` is linked here and not
## realized, the test judges what the launchers hand down, not how the
## realize step links a binary. The libraries and the two programs are built
## with the host C compiler. The property is about the Linux ELF loader, so
## the file skips by name on another platform; on Linux a missing
## ``cc``/``gcc`` or ``sh`` fails the case instead of skipping it.

import std/[os, osproc, strtabs, strutils, unittest]

import repro_local_store
import repro_core/ambient_execution
import repro_home_apply
import repro_project_dsl
import repro_test_support/reasoned_skip

# Prefix B: provides a runtime library directory holding a ``libw.so.1``.
package rbdLauncherDirProvider:
  runtimeLibrary "w", dir = "lib"

# The first profile command's package: a shell (and ``bprobe``) whose
# package depends on prefix B's runtime library, so its launchers bind B's
# directory.
#
# The second profile command's package, ``rbdRunpathTool``, is RUNPATH-bound
# to prefix A and declares nothing: a package with no ``runtimeDeps:`` block
# contributes no runtime library directories to its launcher.
package rbdShellCommand:
  runtimeDeps:
    "rbdLauncherDirProvider"

const
  LibSource = """
const char *w_name(void) { return "$1"; }
"""
  ToolSource = """
#include <stdio.h>
const char *w_name(void);
int main(void) { printf("libw from prefix %s\n", w_name()); return 0; }
"""

proc hostPrerequisites(): tuple[cc, sh: string] =
  ## The host C compiler (``cc``, else ``gcc``) and ``sh``; "" when absent.
  let cc = uncontrolledFindExe("cc")
  result.cc = if cc.len > 0: cc else: uncontrolledFindExe("gcc")
  result.sh = uncontrolledFindExe("sh")

proc cleanLoaderEnv(): StringTableRef =
  ## The process environment without loader variables, with the Nix
  ## compiler wrapper told not to add RPATHs from ``-L`` (it would otherwise
  ## add a ``DT_RUNPATH`` entry this test did not ask for).
  result = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    if k notin ["LD_LIBRARY_PATH", "LD_PRELOAD", "LD_AUDIT"]:
      result[k] = v
  result["NIX_DONT_SET_RPATH"] = "1"

proc runCommand(argv: seq[string];
                env: StringTableRef): tuple[output: string, code: int] =
  checkpoint("$ " & argv.join(" "))
  let p = uncontrolledStartProcess(argv[0], args = argv[1 .. ^1], env = env,
    options = {poStdErrToStdOut})
  defer: p.close()
  for line in p.lines(keepNewLines = true):
    result.output.add(line)
  result.code = p.waitForExit()
  checkpoint("exit " & $result.code & ": " & result.output.strip())

proc requireSuccess(argv: seq[string]; env: StringTableRef) =
  let r = runCommand(argv, env)
  if r.code != 0:
    raise newException(OSError, "setup command failed (" & $r.code & "): " &
      argv.join(" ") & "\n" & r.output)

type Fixture = object
  root, prefixA, prefixB, prefixShell, binDir, tool, probe: string
  env: StringTableRef

proc newFixture(): Fixture =
  ## Names the scratch tree without creating it, so the caller registers
  ## its cleanup before anything is written.
  result.root = getTempDir() / ("repro-rbd-" & $getCurrentProcessId())
  result.prefixA = result.root / "prefix-a"
  result.prefixB = result.root / "prefix-b"
  result.prefixShell = result.root / "prefix-shell"
  result.binDir = result.root / "profile" / "bin"
  result.tool = result.prefixA / "bin" / "tool"
  result.probe = result.prefixShell / "bin" / "bprobe"
  result.env = cleanLoaderEnv()

proc buildLibw(cc, libDir, name: string; env: StringTableRef) =
  createDir(libDir)
  let src = libDir / "w.c"
  writeFile(src, LibSource % name)
  requireSuccess(@[cc, "-shared", "-fPIC", "-Wl,-soname,libw.so.1",
                   "-o", libDir / "libw.so.1", src], env)
  removeFile(src)

proc build(f: Fixture; cc: string) =
  removeDir(f.root)
  createDir(f.root)
  buildLibw(cc, f.prefixA / "lib", "A", f.env)
  buildLibw(cc, f.prefixB / "lib", "B", f.env)
  let src = f.root / "tool.c"
  writeFile(src, ToolSource)
  # ``tool``: bound to prefix A's library by ``DT_RUNPATH``.
  createDir(f.tool.parentDir)
  requireSuccess(@[cc, "-o", f.tool, src, f.prefixA / "lib" / "libw.so.1",
                   "-Wl,--enable-new-dtags",
                   "-Wl,-rpath," & (f.prefixA / "lib")], f.env)
  # ``bprobe``: the same program with no RUNPATH, so it can load
  # ``libw.so.1`` only from a directory its launcher hands it.
  createDir(f.probe.parentDir)
  requireSuccess(@[cc, "-o", f.probe, src, f.prefixB / "lib" / "libw.so.1"],
                 f.env)

proc realized(pkg, prefix, exe: string): RealizedRecord =
  result.packageId = pkg
  result.prefixAbsolutePath = prefix
  result.resolvedExecutablePath = exe

proc materialize(f: Fixture; sh: string) =
  ## Write the profile commands' launchers as home apply does.
  var store = openStore(f.root / "store")
  let mats = materializeLaunchers(store, f.binDir, @[
      realized("rbdShellCommand", f.prefixShell, sh),
      realized("rbdLauncherDirProvider", f.prefixB, ""),
      realized("rbdRunpathTool", f.prefixA, f.tool)],
    @[PlannedLauncher(commandName: "shell", fromPackageId: "rbdShellCommand"),
      PlannedLauncher(commandName: "bprobe", fromPackageId: "rbdShellCommand",
        executableRelPath: "bin" / "bprobe"),
      PlannedLauncher(commandName: "tool", fromPackageId: "rbdRunpathTool")])
  doAssert mats.len == 3, "expected three materialized launchers"

const Linux = defined(linux)

suite "a home-profile launcher does not rebind a RUNPATH-bound descendant":

  test "a program a profile command runs binds its own prefix's library":
    when not Linux:
      skip("platform N/A: the property is about the Linux ELF loader")
    else:
      let host = hostPrerequisites()
      checkpoint("prerequisites: cc or gcc, and sh, on PATH (cc='" &
        host.cc & "', sh='" & host.sh & "')")
      require host.cc.len > 0 and host.sh.len > 0
      let f = newFixture()
      defer: removeDir(f.root)
      f.build(host.cc)
      materialize(f, host.sh)
      checkpoint("shell launcher:\n" & readFile(f.binDir / "shell"))
      # Control: bprobe has no binding of its own...
      let bare = runCommand(@[f.probe], f.env)
      check bare.code != 0
      check "libw.so.1" in bare.output
      # ...and its launcher, a launcher of the shell's package, hands it B.
      let launched = runCommand(@[f.binDir / "bprobe"], f.env)
      check launched.code == 0
      check launched.output.strip() == "libw from prefix B"
      # Control: the second command alone binds its RUNPATH prefix.
      let alone = runCommand(@[f.binDir / "tool"], f.env)
      check alone.code == 0
      check alone.output.strip() == "libw from prefix A"
      # The property, for a second profile command the first one runs...
      let viaLauncher = runCommand(@[f.binDir / "shell", "-c",
        quoteShell(f.binDir / "tool")], f.env)
      check viaLauncher.code == 0
      check viaLauncher.output.strip() == "libw from prefix A"
      # ...and for the realized program run directly, with no launcher of
      # its own between it and the first command.
      let direct = runCommand(@[f.binDir / "shell", "-c", quoteShell(f.tool)],
        f.env)
      check direct.code == 0
      check direct.output.strip() == "libw from prefix A"

suite "glibc compatibility probe: LD_LIBRARY_PATH outranks DT_RUNPATH":

  test "a parent's exported LD_LIBRARY_PATH reaches a RUNPATH-bound child":
    when not Linux:
      skip("platform N/A: the probe is about the Linux ELF loader")
    else:
      let host = hostPrerequisites()
      checkpoint("prerequisites: cc or gcc, and sh, on PATH (cc='" &
        host.cc & "', sh='" & host.sh & "')")
      require host.cc.len > 0 and host.sh.len > 0
      let f = newFixture()
      defer: removeDir(f.root)
      f.build(host.cc)
      let bare = runCommand(@[f.tool], f.env)
      check bare.code == 0
      check bare.output.strip() == "libw from prefix A"
      let exported = newStringTable(modeCaseSensitive)
      for k, v in f.env: exported[k] = v
      exported["LD_LIBRARY_PATH"] = f.prefixB / "lib"
      let child = runCommand(@[host.sh, "-c", quoteShell(f.tool)], exported)
      check child.code == 0
      check child.output.strip() == "libw from prefix B"
