## A dynamically created action may remove its own outputs before it runs
## (`removeBeforeRun`), and the engine holds that removal to the rule a
## declared edge's is held to (Build-Engine-And-Scheduler.md §"Opaque output
## directories"): what an action removes before it runs is its own, so
## nothing another action declares may lie at or under it.
##
## A `create-action` record carries `removeBeforeRun`, where
## every rustc unit edge of a cargo plan lists its outputs there. The graph
## check (`validateGraph`) runs once over the declared graph, so a created
## action is checked against the graph it joins when its record is read
## (`checkCreatedRemovals`), for the pairs it takes part in.
##
## Cases: (1) a created action removes a stale copy of its own output before
## it runs, so it sees the output absent (the control); (2) a created action
## whose removal would take a file another action declares is refused, and
## that file survives; (3) a created action declaring an output inside a
## directory a declared action removes before it runs is refused.
##
## The fixture is plain shell commands. No mocks: the real engine runs the
## producer and ingests its fragment.
##
## Falsifying mutation: not calling `checkCreatedRemovals` for a created
## action fails cases 2 and 3 (both records are accepted, and case 2's
## removal deletes the other action's file).

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[json, os, strutils, tempfiles, unittest]

import repro_build_engine
import repro_core/edge_determinism

proc fragment(root: string; record: JsonNode) =
  writeFile(root / "frag.rbdyn", "repro-dynamic-graph-v1\ncreate-action\t" &
    $record & "\ndep\tcollector\t" & record["id"].getStr & "\n")

proc collector(root: string): BuildAction =
  action("collector", ["/bin/sh", "-c", "true"], cwd = root,
    dynamicDepsFile = "frag.rbdyn",
    governingLockIdentity = lockIdentityOutsideSolvedGraph())

proc run(root: string; actions: seq[BuildAction]): BuildRunResult =
  var config = defaultBuildEngineConfig(root / "cache")
  config.bypassRunQuota = true
  config.maxParallelism = 1'u32
  runBuild(graph(actions), config)

suite "a created action's removal before it runs":

  test "it removes a stale copy of its own output before it runs":
    let root = createTempDir("repro-created-removal-", "")
    defer: removeDir(root)
    writeFile(root / "m.txt", "stale\n")
    # Fails if the stale copy is still there when it runs.
    fragment(root, %*{"id": "member",
      "argv": ["/bin/sh", "-c", "test ! -e m.txt && echo fresh > m.txt"],
      "cwd": root, "outputs": ["m.txt"], "removeBeforeRun": ["m.txt"]})
    let res = run(root, @[collector(root)])
    for r in res.results:
      checkpoint r.id & ": " & $r.status & " " & r.reason
      check r.status == asSucceeded
    check readFile(root / "m.txt") == "fresh\n"

  test "a removal that would take another action's output is refused":
    let root = createTempDir("repro-created-removal-clash-", "")
    defer: removeDir(root)
    createDir(root / "out" / "pkg")
    writeFile(root / "out" / "pkg" / "x.txt", "theirs\n")
    let writer = action("writer", ["/bin/sh", "-c", "true"], cwd = root,
      outputs = @["out/pkg/x.txt"],
      governingLockIdentity = lockIdentityOutsideSolvedGraph())
    fragment(root, %*{"id": "remover",
      "argv": ["/bin/sh", "-c", "mkdir -p out/pkg"],
      "cwd": root, "outputs": ["out/pkg"], "removeBeforeRun": ["out/pkg"]})
    try:
      discard run(root, @[writer, collector(root)])
      checkpoint "the record was accepted"
      check false
    except BuildEngineError as err:
      checkpoint err.msg
      check "removes before it runs" in err.msg
      check "out/pkg/x.txt" in err.msg
    check readFile(root / "out" / "pkg" / "x.txt") == "theirs\n"

  test "an output inside a directory another action removes is refused":
    let root = createTempDir("repro-created-removal-inside-", "")
    defer: removeDir(root)
    var opaque = action("opaque", ["/bin/sh", "-c", "mkdir -p out/opq"],
      cwd = root, outputs = @["out/opq"],
      governingLockIdentity = lockIdentityOutsideSolvedGraph())
    opaque.removeBeforeRun = @["out/opq"]
    fragment(root, %*{"id": "inside",
      "argv": ["/bin/sh", "-c", "echo y > out/opq/y"],
      "cwd": root, "outputs": ["out/opq/y"]})
    try:
      discard run(root, @[opaque, collector(root)])
      checkpoint "the record was accepted"
      check false
    except BuildEngineError as err:
      checkpoint err.msg
      check "removes before it runs" in err.msg
      check "out/opq/y" in err.msg
