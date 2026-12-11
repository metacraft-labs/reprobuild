## What the resolution layer promises around the solve, checked without
## running it: the `nimble:` identity, a project requirement renamed to the
## canonical identity, the chosen records read back from a solution table,
## module collisions, the requirement chain and the failure report, and the
## roots of the closure.

import std/[sequtils, strutils, tables, unittest]

import repro_nimble_index
import repro_solver/version_encoder

import ./resolution_fixtures

proc chainPackages(): seq[PackageEnvelope] =
  ## `top` -> `mid` -> `ghost`, which the index does not hold.
  @[package("top", @[tagged("top", "1.0.0", @[req("mid")])]),
    package("mid", @[tagged("mid", "2.0.0", @[req("ghost", ">= 1.0.0")])])]

proc inputOf(packages: seq[PackageEnvelope]; roots: seq[string];
             options = NimbleSolveOptions(excludeNewer: -1)):
    NimbleSolverInput =
  let built = buildIndex(buildInput(packages))
  var idx = openIndex(memorySource(objectTable(built)), built.rootId)
  solverInput(idx, roots, LinuxAmd64, options)

suite "Nimble resolution: lowering, chosen records and diagnostics":

  test "a bare `nimble:` prefix is not a package identity":
    check isNimbleIdentity("nimble:a")
    check not isNimbleIdentity("nimble:")
    check nimbleNameOf("nimble:") == "nimble:"
    check nimbleNameOf("nimble:a") == "a"

  test "a requirement is renamed to the canonical identity the closure resolved":
    let input = inputOf(@[package("chronicles", @[tagged("chronicles",
      "1.0.0")])], @["Chronicles"])
    let d = canonicalRequirement(input,
      newDependency("nimble:Chronicles", ">= 1.0.0"))
    check d.name == "nimble:chronicles"
    check d.range == ">= 1.0.0"
    # A name the index does not hold keeps its spelling.
    check canonicalRequirement(input,
      newDependency("nimble:Elsewhere", ">= 1.0.0")).name == "nimble:Elsewhere"

  test "a chosen package's dependencies are listed sorted":
    let input = inputOf(@[
      package("a", @[tagged("a", "1.0.0", @[req("z"), req("b")])]),
      package("b", @[tagged("b", "1.0.0")]),
      package("z", @[tagged("z", "1.0.0")])], @["a"])
    let chosen = chosenNimblePackages(input, {"nimble:a": "1.0.0",
      "nimble:b": "1.0.0", "nimble:z": "1.0.0"}.toTable)
    check chosen.mapIt(it.name) == @["a", "b", "z"]
    check chosen[0].depends == @["nimble:b", "nimble:z"]

  test "one owner exporting a module twice is not a collision":
    check moduleCollisions(@[(who: "nimble:a 1.0.0",
      modules: @["utils", "utils"])]).len == 0
    let two = moduleCollisions(@[
      (who: "nimble:a 1.0.0", modules: @["utils", "utils"]),
      (who: "nimble:b 1.0.0", modules: @["utils"])])
    check two.len == 1
    check "by nimble:a 1.0.0 and nimble:b 1.0.0;" in two[0]

  test "the requirement chain runs from the project down":
    var options = NimbleSolveOptions(excludeNewer: -1)
    options.roots = @[RootRequirement(requirer: "app", name: "top")]
    let input = inputOf(chainPackages(), @["top"], options)
    check requirementChain(input, "ghost") == @[
      "app requires nimble:top",
      "nimble:top 1.0.0 requires mid",
      "nimble:mid 2.0.0 requires ghost >= 1.0.0"]

  test "the failure report lists a package no candidate of which is offered":
    let input = inputOf(@[
      package("x", @[pseudo("x", rvkHead, "main", commitOf("x@main"))]),
      package("y", @[tagged("y", "1.0.0")])], @["x", "y"])
    let report = explainNimbleFailure(input, "the fixture index")
    check "\n  nimble:x: 0 candidate(s) offered" in report
    check "nimble:y:" notin report

  test "the roots are the project's own `nimble:` requirements":
    var app = newPackage("app", ["0.1.0"])
    app.depends.add newDependency("nimble:a", ">= 1.0.0")
    app.depends.add newDependency("nim", ">= 2.0.0")
    var a = newPackage("nimble:a", ["1.0.0"])
    a.depends.add newDependency("nimble:b", "")
    let roots = nimbleRootsOf(@[app, a])
    check roots.len == 1
    check roots[0].requirer == "app"
    check roots[0].name == "a"
    check roots[0].range == ">= 1.0.0"
