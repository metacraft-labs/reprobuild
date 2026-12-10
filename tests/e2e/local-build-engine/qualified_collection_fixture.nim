## Fixture for ``t_repro_build_qualified_collection_keeps_members_its_package_enrolled``.
## The packages live in their own module because the provider-mode shim the
## ``package`` macro emits runs only in the main module; the test drives
## ``buildPackageFragment`` directly instead.

import repro_project_dsl

var qcFixtureBExports*: tuple[bTest: BuildTargetDef]
  ## The handle ``qcFixtureB`` exports, as a package that uses it sees it
  ## (``b.bTest``). Filled by ``qcFixtureB``'s build body, so the test
  ## builds that fragment first.

# B exports a test target and contributes a test of its own to its own
# ``test`` collection.
package qcFixtureB:
  build:
    let bTest = buildAction("qcb.b_test",
      inlineExecCall(["/bin/true", "b-test"]),
      outputs = ["build/qcb-b-test.stamp"])
    qcFixtureBExports.bTest = exportTarget("bTest", bTest)
    let bOther = buildAction("qcb.b_other",
      inlineExecCall(["/bin/true", "b-other"]),
      outputs = ["build/qcb-b-other.stamp"])
    discard collect("test", [bOther])

# A enrols B's exported test target and its own test in A's ``test``
# collection.
package qcFixtureA:
  build:
    doAssert qcFixtureBExports.bTest.name.len > 0,
      "build qcFixtureB's fragment before qcFixtureA's"
    let aTest = buildAction("qca.a_test",
      inlineExecCall(["/bin/true", "a-test"]),
      outputs = ["build/qca-a-test.stamp"])
    discard collect("test", [aTest], [qcFixtureBExports.bTest])

# One package, two members of its ``test`` collection: the shape every
# provider run has, since a run evaluates one package.
package qcFixtureSolo:
  build:
    let first = buildAction("qcs.first_test",
      inlineExecCall(["/bin/true", "first"]),
      outputs = ["build/qcs-first.stamp"])
    let second = buildAction("qcs.second_test",
      inlineExecCall(["/bin/true", "second"]),
      outputs = ["build/qcs-second.stamp"])
    discard collect("test", [first, second])

export buildQcFixtureBPackage
export buildQcFixtureAPackage
export buildQcFixtureSoloPackage
