## A readiness probe that cannot say "ready" is never read as ready.
##
## `readinessSatisfied` gates a service's registrations on its declared
## readiness probe. An `httpGet` probe with no URL names nothing to ask, so
## it is not satisfied, and that answer must not depend on whether an HTTP
## prober happens to be installed: an empty URL is never "ready".
##
## Nor is a `fileExists` marker that an earlier run left behind: the probe
## carries the identity of the file that was there before the start, and only
## a file written since satisfies it. Real files on the real filesystem.

import std/[os, strutils, tempfiles, times, unittest]

import repro_resources
import repro_resources/readiness_edge
import repro_resources/readiness_marker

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

suite "a fileExists marker left by an earlier run is not ready":
  setup:
    let dir = createTempDir("readiness-stale-", "")
    let marker = dir / "ready"
    writeFile(marker, "ready\n")
    # An hour old, so that "written again" is a later modification time on
    # a file system of any resolution.
    setLastModificationTime(marker, getTime() - initDuration(hours = 1))
    let probe = ServiceReadinessProbe(kind: "fileExists", path: marker,
      timeoutMs: 100, priorMarker: readinessMarkerIdentity(marker))
  teardown:
    removeDir(dir)

  test "it is not ready while the file is untouched":
    check probe.priorMarker.len > 0
    check not readinessSatisfied(probe)

  test "it is ready once the file is written again in place, same bytes":
    writeFile(marker, "ready\n")
    check readinessSatisfied(probe)

  test "it is ready once the file is replaced by one of the same age":
    let mtime = getLastModificationTime(marker)
    writeFile(dir / "next", "ready\n")
    setLastModificationTime(dir / "next", mtime)
    moveFile(dir / "next", marker)
    check getLastModificationTime(marker) == mtime
    check readinessSatisfied(probe)

  test "removing it is not ready, and writing it afresh is":
    removeFile(marker)
    check not readinessSatisfied(probe)
    writeFile(marker, "ready\n")
    check readinessSatisfied(probe)

  when defined(posix):
    test "changing its permissions is not writing it":
      # A launcher that fixes up its state directory (`chown -R`,
      # `chmod -R`) has not reported ready by doing so.
      setFilePermissions(marker, {fpUserRead})
      check not readinessSatisfied(probe)

    test "a symbolic link counts when it, or its target, is renewed":
      let old = getTime() - initDuration(hours = 1)
      let target = dir / "target"
      let link = dir / "link"
      writeFile(target, "")
      setLastModificationTime(target, old)
      createSymlink(target, link)
      let linked = ServiceReadinessProbe(kind: "fileExists", path: link,
        priorMarker: readinessMarkerIdentity(link))
      check not readinessSatisfied(linked)
      writeFile(target, "again")
      check readinessSatisfied(linked)
      setLastModificationTime(target, old)
      check not readinessSatisfied(linked)
      # The new link is made beside the old one, so it cannot be given the
      # old one's inode.
      createSymlink(target, dir / "next-link")
      moveFile(dir / "next-link", link)
      check readinessSatisfied(linked)

  test "the planned service node waits for it and says why it timed out":
    var message = ""
    try:
      discard reconcileResources(
        planServiceReadinessEdge("svc", "service:x", probe))
    except CatchableError as err:
      message = err.msg
    check "readiness probe (fileExists" in message
    check "before this start" in message
    check readFile(marker) == "ready\n"

  test "a missing marker is not described as a stale one":
    removeFile(marker)
    check describeStaleReadinessMarker(marker, probe.priorMarker) == ""
    check describeStaleReadinessMarker(marker, "") == ""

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
