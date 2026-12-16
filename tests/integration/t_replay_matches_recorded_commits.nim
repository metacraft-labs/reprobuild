## BLO-M3 ``t_replay_matches_recorded_commits``
## (the Build-Layout-Analysis-And-Search plan, BLO-M3;
## spec ``Build-Layout-Analysis-And-Search.md`` T6).
##
## A synthetic C fixture (five compiles, each a recipe ``shell`` edge that
## declares only its ``.c`` source, and a link) is committed, built, and then
## taken
## through a scripted history of 20 commits. After each commit the real
## engine builds it incrementally, and its build report says which actions
## it re-executed (``launched``). At the last commit, ``repro stats replay
## --commits=20`` pushes each of those 20 commits' changed files through the
## PRESENT invalidation map (declared inputs plus the reads the local store
## recorded, closed downstream) without building anything. For every commit
## the set of actions T6 says the commit makes the build redo must equal the
## set the real incremental build at that commit re-executed.
##
## Some commits touch only a header. A header is never a declared input of
## a compile here: the compile's reads of it are OBSERVED (the engine's
## monitor) and recorded in the local store. Those commits are what the
## falsifying mutation targets.
##
## Vacuity guard: at least 15 of the 20 commits invalidate one or more
## actions, and at least one (a README edit) invalidates none; at least one
## commit touches only an observed include.
##
## Falsifying mutation (recorded in the milestone): building the
## invalidation map from declared inputs only (``layoutReplayActions``
## leaving ``observed`` empty) makes the header-only commits replay to no
## actions, and this test goes red.
##
## No mocks: the built ``repro``, the C toolchain on ``PATH``, a real git
## history, the engine's monitor, depfiles and action cache.

from repro_core/process_streams import drainStream
from repro_core/process_env import inheritedEnvTable
import std/[json, os, osproc, sets, sequtils, strtabs, strutils, tables,
  unittest]

import library_cache_sharing_fixture

const
  ReproNim = """
import repro_project_dsl
import repro_dsl_stdlib/packages/sh

package replayFixture:
  defaultToolProvisioning "path"

  uses:
    "sh"
    "gcc"
    "mkdir"

  build:
    let alpha = shell(
      command = "mkdir -p build && gcc -c -I corelib/include corelib/src/alpha.c -o build/alpha.o",
      actionId = "compile-alpha", extraInputs = @["corelib/src/alpha.c"],
      extraOutputs = @["build/alpha.o"])
    let beta = shell(
      command = "mkdir -p build && gcc -c -I corelib/include corelib/src/beta.c -o build/beta.o",
      actionId = "compile-beta", extraInputs = @["corelib/src/beta.c"],
      extraOutputs = @["build/beta.o"])
    let gamma = shell(
      command = "mkdir -p build && gcc -c -I corelib/include corelib/src/gamma.c -o build/gamma.o",
      actionId = "compile-gamma", extraInputs = @["corelib/src/gamma.c"],
      extraOutputs = @["build/gamma.o"])
    let delta = shell(
      command = "mkdir -p build && gcc -c -I corelib/include corelib/src/delta.c -o build/delta.o",
      actionId = "compile-delta", extraInputs = @["corelib/src/delta.c"],
      extraOutputs = @["build/delta.o"])
    let tool = shell(
      command = "mkdir -p build && gcc -c -I corelib/include tool/src/tool.c -o build/tool.o",
      actionId = "compile-tool", extraInputs = @["tool/src/tool.c"],
      extraOutputs = @["build/tool.o"])
    let link = shell(
      command = "gcc build/alpha.o build/beta.o build/gamma.o build/delta.o build/tool.o -o build/tool",
      actionId = "link-tool", after = [alpha, beta, gamma, delta, tool],
      extraInputs = @["build/alpha.o", "build/beta.o", "build/gamma.o",
        "build/delta.o", "build/tool.o"],
      extraOutputs = @["build/tool"])
    discard target("tool", link)
"""

type Step = tuple[path, why: string]

const
  # The scripted history: each step bumps one constant in one file, so every
  # edit changes the generated code (an object whose bytes do not change
  # would let the archive be served from the cache, and the comparison would
  # then be about output identity, not invalidation).
  Steps: array[20, Step] = [
    ("corelib/src/alpha.c", "source"),
    ("corelib/include/corelib/common.h", "observed include of beta and gamma"),
    ("README.md", "no action reads it"),
    ("tool/src/tool.c", "the executable's source"),
    ("corelib/src/delta.c", "source"),
    ("corelib/include/corelib/delta.h", "observed include of delta only"),
    ("corelib/src/beta.c", "source"),
    ("corelib/include/corelib/alpha.h", "observed include of alpha and tool"),
    ("corelib/src/gamma.c", "source"),
    ("corelib/include/corelib/common.h", "observed include of beta and gamma"),
    ("tool/src/tool.c", "the executable's source"),
    ("README.md", "no action reads it"),
    ("corelib/src/alpha.c", "source"),
    ("corelib/include/corelib/delta.h", "observed include of delta only"),
    ("corelib/src/delta.c", "source"),
    ("corelib/src/beta.c", "source"),
    ("corelib/include/corelib/alpha.h", "observed include of alpha and tool"),
    ("corelib/src/gamma.c", "source"),
    ("corelib/include/corelib/common.h", "observed include of beta and gamma"),
    ("tool/src/tool.c", "the executable's source")]

proc writeFixture(root: string) =
  createDir(root / "corelib" / "src")
  createDir(root / "corelib" / "include" / "corelib")
  createDir(root / "tool" / "src")
  writeFile(root / "repro.nim", ReproNim)
  writeFile(root / "README.md", "Fixture for T6 replay. VERSION 0\n")
  writeFile(root / "corelib/include/corelib/common.h",
    "#ifndef COMMON_H\n#define COMMON_H\n#define COMMON_K 0\n#endif\n")
  writeFile(root / "corelib/include/corelib/alpha.h",
    "#ifndef ALPHA_H\n#define ALPHA_H\n#define ALPHA_K 0\n" &
    "int alpha(int x);\nint beta(int x);\nint gamma_(int x);\n" &
    "int delta(int x);\n#endif\n")
  writeFile(root / "corelib/include/corelib/delta.h",
    "#ifndef DELTA_H\n#define DELTA_H\n#define DELTA_K 0\n#endif\n")
  writeFile(root / "corelib/src/alpha.c",
    "#include \"corelib/alpha.h\"\n#define ALPHA_V 0\n" &
    "int alpha(int x) { return x + ALPHA_K + ALPHA_V; }\n")
  writeFile(root / "corelib/src/beta.c",
    "#include \"corelib/common.h\"\n#define BETA_V 0\n" &
    "int beta(int x) { return x * 2 + COMMON_K + BETA_V; }\n")
  writeFile(root / "corelib/src/gamma.c",
    "#include \"corelib/common.h\"\n#define GAMMA_V 0\n" &
    "int gamma_(int x) { return x * 3 + COMMON_K + GAMMA_V; }\n")
  writeFile(root / "corelib/src/delta.c",
    "#include \"corelib/delta.h\"\n#define DELTA_V 0\n" &
    "int delta(int x) { return x * 4 + DELTA_K + DELTA_V; }\n")
  writeFile(root / "tool/src/tool.c",
    "#include <stdio.h>\n#include \"corelib/alpha.h\"\n#define TOOL_V 0\n" &
    "int main(void) { printf(\"%d\\n\", alpha(1) + beta(2) + gamma_(3) + " &
    "delta(4) + ALPHA_K + TOOL_V); return 0; }\n")

proc bump(path: string) =
  ## Increment the one ``<NAME> <n>`` constant the file defines (the last
  ## number on its first ``#define`` line carrying a value, or VERSION).
  var lines = readFile(path).splitLines()
  for i, line in lines:
    let isDefine = line.startsWith("#define ") and
      line.split(' ').len == 3 and line.split(' ')[2].allCharsInSet(Digits)
    let isVersion = line.contains("VERSION ")
    if isDefine or isVersion:
      let parts = line.rsplit(' ', 1)
      lines[i] = parts[0] & " " & $(parseInt(parts[1].strip(chars = {'\n'})) +
        1)
      writeFile(path, lines.join("\n"))
      return
  raise newException(ValueError, "nothing to bump in " & path)

proc git(dir: string; args: varargs[string]) =
  let cmd = "git -c user.email=fixture@example.invalid -c user.name=fixture " &
    "-c commit.gpgsign=false " & args.mapIt(quoteShell(it)).join(" ")
  let res = execCmdEx(cmd, workingDir = dir)
  if res.exitCode != 0:
    raise newException(OSError, cmd & " failed:\n" & res.output)

proc headSha(dir: string): string =
  execCmdEx("git rev-parse HEAD", workingDir = dir).output.strip()

proc launchedIds(run: BuildRun): HashSet[string] =
  for id, edge in run.edges:
    if edge.launched: result.incl id

proc replay(host: SharedHost; project: string): JsonNode =
  let env = inheritedEnvTable()
  env["REPRO_STORE_ROOT"] = host.storeRoot
  env["REPRO_CACHE_DISABLE"] = "1"
  let p = startProcess(reproBinary(), workingDir = project,
    args = ["stats", "replay", "--commits=20", "--format=json",
      "--tool-provisioning=path",
      "--action-cache-root=" & host.actionCacheRoot],
    env = env, options = {})
  let output = drainStream(p.outputStream)
  let code = p.waitForExit()
  p.close()
  checkpoint("repro stats replay exit " & $code & ":\n" & output)
  require code == 0
  parseJson(output)

suite "T6 replay matches the commits a real build re-executed":
  test "per-commit invalidated actions equal the launched actions of each incremental build":
    var host = newSharedHost("repro-t6-replay-")
    defer: cleanup(host)
    let project = host.scratch / "fixture"
    writeFixture(project)
    git(project, "init", "-q")
    git(project, "add", "-A")
    git(project, "commit", "-q", "-m", "base")
    let base = host.build(project, portable = false)
    checkpoint("base build exit " & $base.code & ":\n" & base.output)
    require base.code == 0
    var launchedAt: seq[(string, HashSet[string])]
    for i, step in Steps:
      bump(project / step.path)
      git(project, "commit", "-q", "-am", "step " & $(i + 1) & ": " &
        step.path & " (" & step.why & ")")
      let run = host.build(project, portable = false)
      checkpoint("build after step " & $(i + 1) & " exit " & $run.code &
        ":\n" & run.output)
      require run.code == 0
      launchedAt.add (headSha(project), launchedIds(run))
    let answer = replay(host, project)
    check answer["tool"].getStr() == "replay"
    var byCommit = initTable[string, HashSet[string]]()
    for row in answer["rows"]:
      if row["commit"].getStr() == "total": continue
      var s = initHashSet[string]()
      for id in row["redone"]: s.incl id.getStr()
      check row["actions_redone"].getInt() == s.len
      byCommit[row["commit"].getStr()] = s
    check byCommit.len == 20
    var nonEmpty = 0
    var empty = 0
    var headerOnly = 0
    for i, (sha, launched) in launchedAt:
      require sha in byCommit
      let predicted = byCommit[sha]
      checkpoint("step " & $(i + 1) & " " & Steps[i].path & ": launched " &
        $toSeq(launched) & ", replayed " & $toSeq(predicted))
      check predicted == launched
      if launched.len > 0: inc nonEmpty else: inc empty
      if Steps[i].path.endsWith(".h") and predicted.len > 0: inc headerOnly
    # Vacuity guard.
    check nonEmpty >= 15
    check empty >= 1
    check headerOnly >= 1
