## A package's ``validate:`` predicate is evaluated on the build path,
## before the package emits, and a false predicate stops the build.
##
## Configurable-System.md §"Combined pattern: variant for installability,
## configurable for default": the predicate "runs at finalize, and again
## at refinalize when one of its inputs changes, before any edge of the
## package is emitted; a false predicate raises ``EConfigViolation`` and
## the build stops there". The spec writes the predicate as a plain
## expression over the package's configurables.
##
## ``t_dsl_validate.nim`` pins the registry: it calls ``evaluateValidates``
## itself. This file asks the question that test cannot: does a BUILD
## evaluate the predicate? It drives the real ``package`` macro's output
## through ``buildPackageFragment`` -- the call a provider binary makes
## for every graph request (``runPackageProvider`` ->
## ``dispatchProviderGraphRequest``) -- and never calls
## ``evaluateValidates`` directly.
##
## MOCK POLICY -- NO MOCKS ARE USED IN THIS FILE, AND NONE MAY BE ADDED.
## The fixture packages are real ``package`` blocks
## (``validate_build_fixtures.nim``); the fragment comes from the real
## ``buildPackageFragment``.
##
## Compiled with ``--define:reproProviderMode`` (registered in
## ``scripts/generate_test_edges.nim``'s ``isProviderModePath``) because
## ``buildPackageFragment`` exists only in that mode.
##
## Cases:
##
## * the closure form (``proc(): bool = ...``) with ``port = 70000``
##   against ``port <= 65535``: the build raises ``EConfigViolation``
##   naming the predicate and the package, and the ``build:`` body --
##   which declares the action reading ``port`` -- does not run;
## * the plain-expression form (``port <= 65535``), the spelling the spec
##   uses: the same;
## * control: with ``port`` overridden to 8080 both packages build, and
##   the fragment carries the action with the overridden port;
## * refinalize: putting the violating value back fails the next build
##   again, so the predicate is not evaluated once and remembered.

import std/[os, strutils, tempfiles, unittest]

from repro_core/codec import toBytes
import repro_project_dsl

import validate_build_fixtures

proc fixturePackage(name: string): PackageDef =
  for pkg in registeredPackages():
    if pkg.packageName == name:
      return pkg
  raise newException(ValueError, "fixture package missing: " & name)

# A provider invocation names a project root, and the shell action's
# source cache identity is derived from the recipe file found there, so
# the root carries one.
let fixtureRoot = createTempDir("repro-validate-build-", "-root")
writeFile(fixtureRoot / "repro.nim",
  "# project root for t_dsl_validate_runs_before_the_package_emits\n")

proc graphRequest(pkg: PackageDef): ProviderGraphRequest =
  ProviderGraphRequest(
    kind: prkGraphInvocation,
    providerArtifactId: "test-provider",
    entryPointId: pkg.packageName & ".root",
    entryPointBodyHash: pkg.packageName & ".build.v1",
    reason: girExplicitUserRequest,
    arguments: fixtureRoot,
    namespace: "project-" & pkg.packageName)

type BuildOutcome = object
  violated: bool
  message: string
  fragment: GraphFragment

proc buildFixture(name: string; buildProc: proc ()): BuildOutcome =
  let pkg = fixturePackage(name)
  try:
    result.fragment = buildPackageFragment(pkg, graphRequest(pkg),
      buildProc, includeDefault = false)
  except EConfigViolation as err:
    result.violated = true
    result.message = err.msg

proc serveAction(fragment: GraphFragment):
    tuple[found: bool; call: string] =
  ## The action the fixture's ``build:`` body declares: the one whose
  ## command runs ``serve --port <port>``.
  for node in fragment.nodes:
    if node.kind != gnkAction:
      continue
    let call = $decodeBuildActionPayload(toBytes(node.payload)).call
    if "serve --port " in call:
      return (true, call)

const
  closureKey = "package.validatePortClosure.port"
  expressionKey = "package.validatePortExpression.port"

suite "a package validate: predicate runs before the package emits":

  test "closure form: a violated predicate stops the build":
    resetConfigurable(closureKey)
    check readConfigurable[int](closureKey) == 70000
    validatePortClosureBodyRuns = 0
    let outcome = buildFixture("validatePortClosure",
      buildValidatePortClosurePackage)
    checkpoint "build raised EConfigViolation: " & $outcome.violated &
      "; message: " & outcome.message
    check outcome.violated
    check "65535" in outcome.message
    check "validatePortClosure" in outcome.message
    # The body declaring the action that reads `port` never ran.
    check validatePortClosureBodyRuns == 0
    check not serveAction(outcome.fragment).found

  test "plain-expression form: a violated predicate stops the build":
    resetConfigurable(expressionKey)
    check readConfigurable[int](expressionKey) == 70000
    validatePortExpressionBodyRuns = 0
    let outcome = buildFixture("validatePortExpression",
      buildValidatePortExpressionPackage)
    checkpoint "build raised EConfigViolation: " & $outcome.violated &
      "; message: " & outcome.message
    check outcome.violated
    check "port <= 65535" in outcome.message
    check "validatePortExpression" in outcome.message
    check validatePortExpressionBodyRuns == 0
    check not serveAction(outcome.fragment).found

  test "control: a satisfied predicate builds and emits the action":
    for (name, key, buildProc) in [
        ("validatePortClosure", closureKey,
         buildValidatePortClosurePackage),
        ("validatePortExpression", expressionKey,
         buildValidatePortExpressionPackage)]:
      checkpoint name
      setConfigurable(key, 8080)
      let outcome = buildFixture(name, buildProc)
      checkpoint "message: " & outcome.message
      check not outcome.violated
      let emitted = serveAction(outcome.fragment)
      check emitted.found
      check "serve --port 8080" in emitted.call
      resetConfigurable(key)

  test "refinalize: restoring the violating value fails the next build":
    setConfigurable(closureKey, 8080)
    check not buildFixture("validatePortClosure",
      buildValidatePortClosurePackage).violated
    setConfigurable(closureKey, 70000)
    validatePortClosureBodyRuns = 0
    let outcome = buildFixture("validatePortClosure",
      buildValidatePortClosurePackage)
    check outcome.violated
    check validatePortClosureBodyRuns == 0
    resetConfigurable(closureKey)
