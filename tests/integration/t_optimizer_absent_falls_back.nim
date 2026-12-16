## BLO-M3 ``t_optimizer_absent_falls_back``
## (spec ``Build-Layout-Analysis-And-Search.md`` D3, § The optimizer package).
##
## With ``reprobuild-optimizer`` absent from ``PATH`` (and
## ``$REPROBUILD_OPTIMIZER`` unset), ``repro graph
## --view=partition-candidates --kind=test-groups`` still answers: exit
## status 0, every instance and the candidate labelled backend ``greedy-fm``
## and quality ``heuristic``, and a gap naming the missing package. The
## answer is in the spec's envelope and carries a recipe change.
##
## The fixture is synthetic: a git repository whose 60 tests under
## ``tests/`` each import one of three library modules, interleaved by name,
## so sorted chunks mix the three closures and the search can separate them.
## Negative control: the same command with ``REPROBUILD_OPTIMIZER=none``
## answers identically, so "absent" is what the search sees in both.
##
## No mocks: the built ``repro`` and a real git checkout.

from repro_core/process_streams import drainStream
from repro_core/process_env import inheritedEnvTable
import std/[json, os, osproc, strtabs, strutils, tempfiles, unittest]

import library_cache_sharing_fixture

proc writeFixture(root: string) =
  createDir(root / "src")
  createDir(root / "tests")
  for lib in ["alpha", "beta", "gamma"]:
    var body = "## library " & lib & "\n"
    for i in 0 ..< 200:
      body.add "proc " & lib & "_" & $i & "*(x: int): int = x + " & $i & "\n"
    writeFile(root / "src" / lib & ".nim", body)
  for i in 0 ..< 60:
    let lib = ["alpha", "beta", "gamma"][i mod 3]
    writeFile(root / "tests" / ("t_case_" & align($i, 2, '0') & ".nim"),
      "import ../src/" & lib & "\nimport std/unittest\n" &
      "test \"case " & $i & "\":\n  check " & lib & "_1(1) == 2\n")

proc graphJson(project: string; env: StringTableRef): (int, string) =
  let p = startProcess(reproBinary(), workingDir = project,
    args = ["graph", "--view=partition-candidates", "--kind=test-groups",
      "--format=json"], env = env, options = {poStdErrToStdOut})
  let output = drainStream(p.outputStream)
  let code = p.waitForExit()
  p.close()
  (code, output)

proc envWithoutOptimizer(): StringTableRef =
  result = inheritedEnvTable()
  if result.hasKey("REPROBUILD_OPTIMIZER"): result.del("REPROBUILD_OPTIMIZER")
  var kept: seq[string]
  for dir in getEnv("PATH").split(PathSep):
    if dir.len > 0 and not fileExists(dir / "reprobuild-optimizer"):
      kept.add dir
  result["PATH"] = kept.join($PathSep)

suite "the layout search without the optimizer package":
  test "test-groups answers with greedy-fm, heuristic, exit 0":
    let root = createTempDir("repro-optimizer-absent-", "")
    defer: removeDir(root)
    writeFixture(root)
    for cmd in ["git init -q", "git add -A",
        "git -c user.email=fixture@example.invalid -c user.name=fixture " &
          "-c commit.gpgsign=false commit -q -m fixture"]:
      let r = execCmdEx(cmd, workingDir = root)
      require r.exitCode == 0
    let env = envWithoutOptimizer()
    let (code, output) = graphJson(root, env)
    checkpoint("exit " & $code & ":\n" & output)
    check code == 0
    let answer = parseJson(output.strip().splitLines()[^1])
    check answer["tool"].getStr() == "partition-candidates"
    check answer["schema"].getInt() == 1
    check answer["status"].getStr() in ["ok", "partial"]
    # Vacuity guard: there is an instance to search, with two groups.
    require answer["rows"].len >= 1
    for row in answer["rows"]:
      check row["backend"].getStr() == "greedy-fm"
      check row["quality"].getStr() == "heuristic"
      check row["tests"].getInt() == 60
      # At least the two groups sorted chunks use; a smaller-capacity
      # variant may win on the Pareto front (same cold cost, smaller peak).
      check row["k"].getInt() >= 2
    let cands = answer["candidates"]
    require cands.len >= 1
    check cands[0]["backend"].getStr() == "greedy-fm"
    check cands[0]["quality"].getStr() == "heuristic"
    check cands[0]["recipe_change"].getStr().contains("NamedTestGroup(")
    var named = false
    for g in answer["gaps"]:
      if g.getStr().contains("reprobuild-optimizer is not installed"):
        named = true
    check named
    # The search separated the three closures better than sorted chunks.
    check cands[0]["delta"]["cold_build"]["p50"].getFloat() < 0
    # Negative control: forcing the built-in backend gives the same answer.
    env["REPROBUILD_OPTIMIZER"] = "none"
    let (code2, output2) = graphJson(root, env)
    check code2 == 0
    check parseJson(output2.strip().splitLines()[^1])["candidates"] == cands
