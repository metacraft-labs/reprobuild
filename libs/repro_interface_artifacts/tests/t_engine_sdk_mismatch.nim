## The engine/SDK mismatch rule's decision and its record
## (Unified-Locking-And-Hooks.md §13.5, "An engine the recipe's SDK does not
## match", amended 2026-11-29), at the layer the extraction and the pre-push
## gate share: `runnerImportLines` / `locateRunnerError` decide from the
## compiler's output whether the runner's first error is the ENGINE's (in the
## runner, off the recipe's import lines), and the record line round-trips
## through `parseEngineSdkMismatch`.
##
## The end-to-end behaviour (a real runner compile against an SDK that lacks
## `writeInterfaceArtifactRecipeRelative`, the gate's property and remedy, and
## `repro lock refresh`'s lead) is covered by
## `tests/integration/t_a_recipe_sdk_older_than_the_gate_engine_says_so.nim`.
##
## Test-double policy: no mocks. The inputs are compiler diagnostics in the
## exact shape Nim prints them (`<file>(<line>, <col>) Error: <message>`),
## including the line observed in the field.

import std/[strutils, unittest]

import repro_interface_artifacts/engine_sdk_mismatch

const
  RunnerName = "extract_runner_f5078228c243968f.nim"
  RecipePath = "/work/app/repro.nim"
  ResourcePath = "/work/app/src/app/resources.nim"
  RunnerSource =
    "import std/os\n" &
    "import repro_interface_artifacts\n" &
    "import repro_project_dsl\n" &
    "import repro_dsl_stdlib/constructors\n" &
    "static: declareRootRecipeOfThisCompile(\"" & RecipePath & "\")\n" &
    "import \"" & ResourcePath & "\"\n" &
    "import \"" & RecipePath & "\"\n\n" &
    "let artifact = artifactFromRegisteredDsl(paramStr(3))\n" &
    "var anchors: seq[string] = @[]\n" &
    "for i in 5 .. paramCount(): anchors.add(paramStr(i))\n" &
    "writeInterfaceArtifactRecipeRelative(paramStr(1), artifact, " &
    "paramStr(4), anchors)\n" &
    "writeNimInterfaceStub(paramStr(2), artifact)\n"

proc excluded(): seq[int] =
  runnerImportLines(RunnerSource, [RecipePath, ResourcePath])

suite "engine SDK mismatch":
  test "the import lines are found in the runner's own text":
    check excluded() == @[6, 7]
    # The static line names the recipe too, but does not import it.
    check 5 notin excluded()
    # An empty resource path matches nothing.
    check runnerImportLines(RunnerSource, [RecipePath, ""]) == @[7]

  test "an undeclared identifier in the runner is a mismatch (absolute path)":
    let output = "Hint: used config file\n" &
      "/home/u/.cache/repro-nimcache-interface/ab/slot-0/" & RunnerName &
      "(11, 1) Error: undeclared identifier: " &
      "'writeInterfaceArtifactRecipeRelative'\n" &
      "candidates (edit distance, scope distance); see '--spellSuggest':\n"
    let located = locateRunnerError(output, RunnerName, excluded())
    check located.found
    check located.line == 11
    check located.column == 1
    check missingSymbolOf(located.message) ==
      "writeInterfaceArtifactRecipeRelative"
    check located.text.endsWith("'writeInterfaceArtifactRecipeRelative'")

  test "a relative runner path is the runner too":
    let output = RunnerName & "(5, 9) Error: attempting to call undeclared " &
      "routine: 'declareRootRecipeOfThisCompile'\n"
    let located = locateRunnerError(output, RunnerName, excluded())
    check located.found
    check missingSymbolOf(located.message) == "declareRootRecipeOfThisCompile"

  test "a Windows path is the runner too":
    let output = "C:\\Users\\u\\AppData\\Local\\Temp\\" & RunnerName &
      "(11, 1) Error: undeclared identifier: 'x'\n"
    check locateRunnerError(output, RunnerName, excluded()).found

  test "an error at the recipe's import line is the recipe's":
    let output = "/slot/" & RunnerName & "(7, 8) Error: cannot open file: " &
      RecipePath & "\n"
    check not locateRunnerError(output, RunnerName, excluded()).found
    let resource = "/slot/" & RunnerName & "(6, 8) Error: cannot open file\n"
    check not locateRunnerError(resource, RunnerName, excluded()).found

  test "an error in another file is not a mismatch":
    let recipe = RecipePath & "(3, 5) Error: undeclared identifier: 'foo'\n"
    check not locateRunnerError(recipe, RunnerName, excluded()).found
    # A file whose name merely ENDS with the runner's is another file.
    let lookalike = "/x/my_" & RunnerName &
      "(11, 1) Error: undeclared identifier: 'y'\n"
    check not locateRunnerError(lookalike, RunnerName, excluded()).found

  test "only the first error decides":
    let output = RecipePath & "(3, 5) Error: type mismatch\n" &
      "/slot/" & RunnerName & "(11, 1) Error: undeclared identifier: 'z'\n"
    check not locateRunnerError(output, RunnerName, excluded()).found

  test "an error without a location is not a mismatch":
    check not locateRunnerError("Error: unhandled exception: boom\n",
      RunnerName, excluded()).found
    check not locateRunnerError("command failed with exit 1\n", RunnerName,
      excluded()).found

  test "another error names no missing symbol":
    check missingSymbolOf("type mismatch: got <int>") == ""

  test "the record round-trips and survives being wrapped":
    let m = EngineSdkMismatch(engineVersion: "0.2.38",
      engineRevision: "6d7f9babc0000000000000000000000000000000",
      enginePath: "/nix/store/x-reprobuild/bin/reprobuild",
      sdkRoot: "/ws/reprobuild]odd path", sdkVersion: "0.2.20",
      sdkRevision: "3fbceecee0000000000000000000000000000000",
      missing: "writeInterfaceArtifactRecipeRelative",
      firstError: "/slot/" & RunnerName & "(11, 1) Error: undeclared " &
        "identifier: 'writeInterfaceArtifactRecipeRelative'")
    let message = engineSdkMismatchMessage(m)
    check message.contains("the recipe itself is not at fault")
    check message.contains("'writeInterfaceArtifactRecipeRelative'")
    check message.contains("0.2.38")
    check message.contains("3fbceecee")
    let wrapped = "repro interface extract: error: " & message &
      "\ncommand failed: nim c …\n" & m.firstError & "\n"
    let parsed = parseEngineSdkMismatch(wrapped)
    check parsed.found
    check parsed.mismatch == m

  test "a text without a record, or with a damaged one, carries none":
    check not parseEngineSdkMismatch("undeclared identifier: 'x'").found
    check not parseEngineSdkMismatch(EngineSdkMismatchRecordPrefix &
      "zz]").found
    check not parseEngineSdkMismatch(EngineSdkMismatchRecordPrefix &
      "6162").found
