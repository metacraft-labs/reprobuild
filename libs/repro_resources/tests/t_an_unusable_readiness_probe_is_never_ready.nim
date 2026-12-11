## A readiness probe that cannot say "ready" is never read as ready.
##
## `readinessSatisfied` gates a service's registrations on its declared
## readiness probe. An `httpGet` probe with no URL names nothing to ask, so
## it is not satisfied, and that answer must not depend on whether an HTTP
## prober happens to be installed: an empty URL is never "ready".

import std/[os, tempfiles, unittest]

import repro_resources
import repro_resources/readiness_edge

suite "a readiness probe that cannot answer is not ready":
  test "an httpGet probe with no url is not ready, with no prober installed":
    clearReadinessEdgeCollaborators()
    let probe = ServiceReadinessProbe(kind: "httpGet", url: "")
    check serviceCompletionRule(probe) == scrDeclaredReadiness
    check not readinessSatisfied(probe)

  test "a fileExists probe is ready exactly when its file exists":
    let dir = createTempDir("readiness-", "")
    defer: removeDir(dir)
    let marker = dir / "ready"
    let probe = ServiceReadinessProbe(kind: "fileExists", path: marker)
    check not readinessSatisfied(probe)
    writeFile(marker, "")
    check readinessSatisfied(probe)

  test "a fileExists probe with no path is not ready":
    check not readinessSatisfied(ServiceReadinessProbe(kind: "fileExists"))

suite "the registration edge refuses a mismatched plan":
  let probe = ServiceReadinessProbe(kind: "fileExists", path: "/nonexistent")

  test "more contributors than members is refused":
    expect ReadinessEdgeError:
      discard planRegistrationEdge("svc", "service:x", probe,
                                   ["client-a"], ["pkg-a", "pkg-b"])

  test "more members than contributors is refused":
    expect ReadinessEdgeError:
      discard planRegistrationEdge("svc", "service:x", probe,
                                   ["client-a", "client-b"], ["pkg-a"])

  test "parallel lists plan the node and the registration":
    let plan = planRegistrationEdge("svc", "service:x", probe,
                                    ["client-a"], ["pkg-a"])
    check plan.len >= 2

suite "the service node's desired state includes its whole probe":
  test "changing only the readiness url changes the node's digest":
    registerReadinessEdgeProviders()
    proc nodeDigest(url: string): Digest256 =
      for inst in planServiceReadinessEdge("svc", "service:x",
          ServiceReadinessProbe(kind: "httpGet", url: url)):
        if inst.typeId == SharedServiceNodeTypeId:
          return lookupResourceProvider(inst.typeId).driver.digest(inst)
      raise newException(AssertionDefect, "no service node planned")
    check nodeDigest("http://localhost:8080/ready") ==
      nodeDigest("http://localhost:8080/ready")
    check nodeDigest("http://localhost:8080/ready") !=
      nodeDigest("http://localhost:9090/ready")
