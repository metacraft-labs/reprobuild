## A CMake build directory's build report and the graph inspection of the
## same build name every action alike.
##
## `repro cache key`, `repro cache explain` and `repro cache sharing` take an
## action as `<project>#<action-id>` (CLI/cache.md §"Subcommands"), and the
## natural place to read an id from is a build's report. The Reprobuild CMake
## generator writes two descriptions of one build directory: `reprobuild.nim`
## and the `trycompile.rbsz` envelope. A build with path-only provisioning
## graphs the envelope through the shipped direct provider (`providerRoute`
## `tier2a-trycompile-direct`; Provider-Compile-Tiering.md §"2a", §"2c"), and
## the inspection must lower that same graph: whichever description the
## build reads, the inspection reads.
##
## The generator used to write a link-only target as the one-action
## `target("featlib_alpha", <link>)` in `reprobuild.nim` (a target that
## names one action renames it) while the envelope listed the compile and
## the link (so nothing was renamed). The inspection graphed
## `reprobuild.nim`, so the report called a link `link-featlib_alpha`,
## `repro cache key build#link-featlib_alpha` answered "no action
## `link-featlib_alpha` in the graph" and `repro cache sharing` listed
## `featlib_alpha`. The id is part of the action's key, so the inspection
## was also keying an action the build never ran.
##
## The generator now names every member of a target in both descriptions
## (Provider-Compile-Tiering.md §"2c"), which hides that symptom without
## making the inspection follow the build. So the test restores the
## one-action form in the configured `reprobuild.nim` itself: it rewrites
## `target("featlib_alpha", @[<compile>, <link>])` to
## `target("featlib_alpha", <link>)` (a CMake build that predates that
## change wrote exactly this). The two descriptions then differ, as they
## would for any generator defect of that kind, and only an inspection that
## reads what the build reads lists the build's ids. Editing a generated
## file is the one substitution in this test; it stands in for a generator
## that writes two descriptions that disagree, which the current generator
## no longer does.
##
## So, for the `tests/fixtures/cmake-feature-libraries` fixture configured
## with `-G Reprobuild`:
##
## * the actions `repro graph build#all --json` lowers and the actions
##   `repro cache sharing build#all` declares, both asked before the build,
##   are, by id, the actions the build report lists; and
## * `repro cache key build#<id>` answers, for that action, for every id the
##   report lists.
##
## The keys themselves are not compared with the engine's: these actions'
## input check is by timestamp, so the engine gives them no portable
## identity and records no portable key to compare against (`repro cache
## key` says so in its `refusal`). The ids are the part of the key the two
## routes disagreed on.
##
## PRECONDITIONS, so the test cannot pass vacuously: after the rewrite,
## `reprobuild.nim` renames the `featlib_alpha` link with a one-action
## `target(...)` (the shape that makes the two graphs differ), the envelope is
## present, and the build took the direct-provider route and its report lists
## the four links under their declared ids.
##
## No mocks: the built `repro` and its direct provider, the workspace's
## forked CMake, the dev shell's gcc, a real Git checkout and the engine's
## build report. The one substitution is the rewrite of the generated
## `reprobuild.nim` described above.
##
## Skip rule: POSIX only, and skipped loudly when
## `../reprobuild-cmake/build/bin/cmake` or gcc is missing; a skip is not a
## pass.

import std/[json, os, osproc, sets, strtabs, strutils, tables, unittest]
import repro_test_support/reasoned_skip

import library_cache_sharing_fixture

const
  CMakeFixture = ReprobuildRoot / "tests" / "fixtures" /
    "cmake-feature-libraries"
  LinkIds = ["link-featlib_alpha", "link-featlib_beta", "link-app_alpha",
    "link-app_beta"]

proc forkedCMake(): string =
  ## The workspace's `reprobuild-cmake` build, beside this repository.
  let candidate = ReprobuildRoot.parentDir / "reprobuild-cmake" / "build" /
    "bin" / "cmake"
  if fileExists(candidate): candidate else: ""

proc renamesWithOneAction(generated, targetName, actionSuffix: string): bool =
  ## Whether `generated` (a `reprobuild.nim`) declares `targetName` as
  ## `target("<targetName>", <one action variable ending in actionSuffix>)`.
  let opening = "target(\"" & targetName & "\", "
  var at = generated.find(opening)
  while at >= 0:
    let start = at + opening.len
    let stop = generated.find(')', start)
    if stop > start:
      let argument = generated[start ..< stop]
      if argument.startsWith("action") and argument.endsWith(actionSuffix) and
          not argument.contains({',', '@', '['}):
        return true
    at = generated.find(opening, start)
  false

proc withOneActionTarget(generated, targetName, actionSuffix: string): string =
  ## `generated` (a `reprobuild.nim`) with `targetName` declared as the
  ## one-action `target("<targetName>", <the action ending in actionSuffix>)`.
  ## A generator that names every member writes
  ## `target("<targetName>", @[<action>, ...])`; that list is cut down to
  ## the one action. Returns `generated` unchanged when the target already
  ## has the one-action form, and "" when neither form is found.
  if renamesWithOneAction(generated, targetName, actionSuffix):
    return generated
  let opening = "target(\"" & targetName & "\", @["
  let at = generated.find(opening)
  if at < 0:
    return ""
  let start = at + opening.len
  let stop = generated.find(']', start)
  if stop <= start:
    return ""
  var link = ""
  for member in generated[start ..< stop].split(','):
    let name = member.strip()
    if name.startsWith("action") and name.endsWith(actionSuffix):
      link = name
  if link.len == 0:
    return ""
  generated[0 ..< at] & "target(\"" & targetName & "\", " & link &
    generated[stop + 1 .. ^1]

proc reproGraph(host: SharedHost; selector: string): JsonNode =
  ## The `reprobuild.graph.build.v1` document `repro graph <selector> --json`
  ## prints, planned in the configuration `reproKeyCommand` gives `repro
  ## cache`: path-only provisioning, the host's store, no remote cache and no
  ## lease daemon. Stderr goes to a file so a notice cannot corrupt the JSON.
  let env = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    env[key] = value
  env["REPRO_STORE_ROOT"] = host.storeRoot
  env["REPRO_CACHE_DISABLE"] = "1"
  env["REPROBUILD_NO_RUNQUOTA"] = "1"
  let errPath = host.scratch / "repro-graph-stderr.txt"
  let command = quoteShellCommand([reproBinary(), "graph", selector,
    "--json", "--tool-provisioning=path"]) & " 2> " & quoteShell(errPath)
  let res = execCmdEx(command, env = env, workingDir = host.scratch)
  if res.exitCode != 0:
    raise newException(OSError, "repro graph " & selector & " exited " &
      $res.exitCode & ":\n" & readFile(errPath) & res.output)
  parseJson(res.output)

proc runChecked(args: openArray[string]; workingDir: string) =
  let res = execCmdEx(quoteShellCommand(args), workingDir = workingDir)
  if res.exitCode != 0:
    raise newException(OSError, args.join(" ") & " exited " &
      $res.exitCode & ":\n" & res.output)

suite "a CMake build directory's report and its graph inspection agree":
  test "every id the build report lists is the inspection's id for that action":
    when not defined(posix):
      skip("POSIX only: the fixture is built with POSIX tools")
    else:
      let cmake = forkedCMake()
      if cmake.len == 0 or findExe("gcc").len == 0:
        skip("needs ../reprobuild-cmake/build/bin/cmake and gcc on PATH")
      else:
        var host = newSharedHost("cmake-report-inspection-ids-")
        defer: host.cleanup()
        let project = host.scratch / "proj"
        let buildDir = project / "build"
        copyCheckout(CMakeFixture, project)
        runChecked([cmake, "-S", project, "-B", buildDir, "-G", "Reprobuild",
          "-DCMAKE_MAKE_PROGRAM=" & reproBinary(),
          "-DCMAKE_BUILD_TYPE=Release"], project)

        # Make the two descriptions differ in the way that matters: the
        # link named alone in `reprobuild.nim` (see the module comment).
        # Returns whether the precondition holds afterwards: the two
        # descriptions differ, and the envelope is there.
        proc divergeDescriptions(): bool =
          let rewritten = withOneActionTarget(
            readFile(buildDir / "reprobuild.nim"), "featlib_alpha",
            "_link_featlib_alpha")
          if rewritten.len == 0:
            return false
          writeFile(buildDir / "reprobuild.nim", rewritten)
          renamesWithOneAction(readFile(buildDir / "reprobuild.nim"),
            "featlib_alpha", "_link_featlib_alpha") and
            fileExists(buildDir / "trycompile.rbsz")
        require divergeDescriptions()

        # Inspect first, as `repro cache sharing` is meant to be used: it is
        # computed from the planned graph before anything is built
        # (CLI/cache.md §"Subcommands"). An inspection after the build could
        # be answered from what the build left behind (its regenerated
        # `reprobuild.nim`, its provider-graph store) and so pass without
        # choosing the build's route itself.
        let graph = host.reproGraph(buildDir & "#all")
        var graphIds = initHashSet[string]()
        for action in graph["actions"]:
          graphIds.incl(action["id"].getStr())
        let declaration = host.cacheSharing(buildDir & "#all",
          provisioning = "path")
        checkpoint("declaration:\n" & pretty(declaration))
        var declaredIds = initHashSet[string]()
        for action in declaration["actions"]:
          declaredIds.incl(action["id"].getStr())

        let run = host.build(project, portable = false, provisioning = "path",
          target = "build#all")
        checkpoint(run.output)
        checkpoint(run.allEngineReasons())
        require run.code == 0
        let report = parseJson(readFile(run.reportPath))
        require report["providerRoute"].getStr() == "tier2a-trycompile-direct"
        var reportIds = initHashSet[string]()
        for id in run.edges.keys:
          reportIds.incl(id)
        for id in LinkIds:
          require id in reportIds

        # `repro graph` lowered the build's actions under its ids, and
        # `repro cache sharing` declared them under its ids.
        check graphIds == reportIds
        check declaredIds == reportIds

        # `repro cache key` answers for every id of the report, with the two
        # descriptions still differing (the build may have regenerated
        # `reprobuild.nim`).
        require divergeDescriptions()
        for id in reportIds:
          let res = host.reproKeyCommand(["key", buildDir & "#" & id],
            provisioning = "path")
          checkpoint("repro cache key " & id & " exited " & $res.code &
            ":\n" & res.stderr & res.output)
          check res.code == 0
          if res.code == 0:
            check parseJson(res.output)["actionId"].getStr() == id
