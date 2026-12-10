## Portable memoization store (Cache-Scope P3.3): BuildXL's weak -> candidate
## path sets -> strong -> record, over portable identities.
##
## The properties: a record made on one checkout is found from ANOTHER checkout
## at a different absolute path; a content change misses; with several
## candidate path sets the one matching the current state wins; and — the
## lookup-without-materialization property P3.4 builds on — a downstream
## action is found when its input is an upstream OUTPUT that is not on disk,
## identified only through the upstream record's output digest.

import std/[options, os, strutils, tempfiles, unittest]

import repro_core/paths
import repro_local_store/portable_fingerprint
import repro_local_store/portable_memo

proc rec(fp: PortableFingerprint;
         outputs: openArray[PortableOutput]): PortableMemoRecord =
  ## The `rbpm-v2` record the engine stores for a checksum, monitored,
  ## Level-0 execution with fingerprint `fp`.
  newPortableMemoRecord(fp.weakHex, fp.inputs, fp.strongHex, outputs,
    ffpChecksum, elComplete, MonitoredEvidence)

proc roots(project: string): seq[LogicalRoot] =
  @[LogicalRoot(label: "project", path: project, kind: lrkTracked)]

proc checkout(base, source: string): string =
  result = base / "p"
  createDir(result / "src")
  writeFile(result / "src" / "a.c", source)

proc execute(project: string): PortableMemoRecord =
  ## "Run" an action that reads src/a.c and writes out/a.o, and return the
  ## portable memo record the engine would store for it. Keyed by the
  ## action's OWN portable weak fingerprint, as the engine keys it.
  let fp = computePortableFingerprint(roots(project), argv = @["cc", "a.c"],
    cwd = project, env = @[], declaredInputs = @[],
    reads = @[project / "src" / "a.c"], probes = @[], enumerations = @[])
  doAssert fp.portable
  createDir(project / "out")
  writeFile(project / "out" / "a.o",
    "object(" & readFile(project / "src" / "a.c") & ")")
  let outs = portableOutputs(roots(project), [project / "out" / "a.o"])
  doAssert outs.portable
  rec(fp, outs.outputs)

suite "portable memo store":

  test "path set and memo codecs round-trip and are deterministic":
    let record = newPortableMemoRecord("w", [
        PortableInput(kind: pikRead, path: "project:b",
          digest: "file:" & "0".repeat(64)),
        PortableInput(kind: pikProbe, path: "project:a", digest: "absent")],
      "s", [PortableOutput(path: "project:o", digest: "d", directory: true)],
      ffpChecksum, elComplete, MonitoredEvidence)
    let bytes = encodeMemo(record)
    check encodeMemo(record) == bytes
    let back = decodeMemo(bytes)
    check back.weakHex == "w"
    check back.strongHex == "s"
    check back.pathSet == pathSetOf([
      PortableInput(kind: pikRead, path: "project:b"),
      PortableInput(kind: pikProbe, path: "project:a")])
    check back.outputs == record.outputs
    check decodePathSet(encodePathSet(record.pathSet)) == back.pathSet
    expect MemoCodecError:
      discard decodeMemo(encodePathSet(record.pathSet))  # wrong tag

  test "a record made on one checkout is found from another checkout":
    let a = createTempDir("repro-memo-a-", "")
    let b = createTempDir("repro-memo-bbbbbbbbbbbb-", "")
    let store = createTempDir("repro-memo-store-", "")
    defer:
      removeDir(a)
      removeDir(b)
      removeDir(extendedPath(store))
    let produced = execute(checkout(a, "int x;\n"))
    recordMemo(store, produced)
    let pb = checkout(b, "int x;\n")
    let found = lookupMemo(store, roots(pb), produced.weakHex)
    check found.isSome
    check found.get().outputs == produced.outputs
    # And its promised output is exactly what a local execution would make.
    check execute(pb).outputs == produced.outputs

  test "a content change misses":
    let a = createTempDir("repro-memo-miss-a-", "")
    let b = createTempDir("repro-memo-miss-b-", "")
    let store = createTempDir("repro-memo-miss-store-", "")
    defer:
      removeDir(a)
      removeDir(b)
      removeDir(extendedPath(store))
    let produced = execute(checkout(a, "int x;\n"))
    recordMemo(store, produced)
    check lookupMemo(store, roots(checkout(b, "int y;\n")),
      produced.weakHex).isNone

  test "with several candidate path sets, the one matching now wins":
    let a = createTempDir("repro-memo-multi-", "")
    let store = createTempDir("repro-memo-multi-store-", "")
    defer:
      removeDir(a)
      removeDir(extendedPath(store))
    let project = checkout(a, "int x;\n")
    # Execution 1 looked for a header and found none — an include search.
    let fp1 = computePortableFingerprint(roots(project), @["cc", "a.c"],
      project, @[], @[], reads = @[project / "src" / "a.c"],
      probes = @[project / "src" / "a.h"], enumerations = @[])
    let first = rec(fp1,
      @[PortableOutput(path: "project:out/a.o", digest: "first")])
    recordMemo(store, first)
    # Execution 2 of the SAME static action found the header and read it,
    # producing different bytes.
    writeFile(project / "src" / "a.h", "")
    let fp2 = computePortableFingerprint(roots(project), @["cc", "a.c"],
      project, @[], @[],
      reads = @[project / "src" / "a.c", project / "src" / "a.h"],
      probes = @[], enumerations = @[])
    check fp2.weakHex == first.weakHex
    recordMemo(store, rec(fp2,
      @[PortableOutput(path: "project:out/a.o", digest: "second")]))
    check candidatePathSets(store, first.weakHex).len == 2
    # Now the header exists: execution 1's observed absence no longer holds,
    # so only execution 2's path set matches.
    let withHeader = lookupMemo(store, roots(project), first.weakHex)
    check withHeader.isSome
    check withHeader.get().outputs[0].digest == "second"
    # Remove it: execution 2's read cannot be identified, and execution 1's
    # observed absence holds again.
    removeFile(project / "src" / "a.h")
    let without = lookupMemo(store, roots(project), first.weakHex)
    check without.isSome
    check without.get().strongHex == first.strongHex

  test "lookup without materialization: an upstream output need not exist":
    let a = createTempDir("repro-memo-lazy-", "")
    let store = createTempDir("repro-memo-lazy-store-", "")
    defer:
      removeDir(a)
      removeDir(extendedPath(store))
    let project = checkout(a, "int x;\n")
    # Upstream: compile src/a.c -> out/a.o.
    let upstream = execute(project)
    recordMemo(store, upstream)
    # Downstream: link out/a.o -> out/app. Recorded while out/a.o exists.
    let link = computePortableFingerprint(roots(project), @["ld", "a.o"],
      project, @[], @[], reads = @[project / "out" / "a.o"], probes = @[],
      enumerations = @[])
    recordMemo(store, rec(link,
      @[PortableOutput(path: "project:out/app", digest: "app")]))
    # Now a FRESH host state: the object file was never built here.
    removeDir(project / "out")
    check lookupMemo(store, roots(project), link.weakHex).isNone
    # Resolving out/a.o from the upstream RECORD finds the downstream result
    # with no upstream bytes on disk and nothing executed.
    let hitUp = lookupMemo(store, roots(project), upstream.weakHex)
    require hitUp.isSome
    let hitDown = lookupMemo(store, roots(project), link.weakHex,
      outputResolver([hitUp.get()]))
    check hitDown.isSome
    check hitDown.get().outputs[0].path == "project:out/app"

  test "a record is published again when its content changes under one key":
    # A key can come to describe different outputs: a fetch whose tree a
    # later action used to mutate was recorded with the mutated tree, and the
    # record re-derived once that stopped is a correction under the same
    # name. The published marker names the content, so the correction goes
    # out instead of the stale record staying on the remote for good.
    let base = createTempDir("repro-memo-marker-", "")
    # Marker names run past MAX_PATH under the host temp directory.
    defer: removeDir(extendedPath(base))
    let project = checkout(base, "int a;\n")
    let store = base / "store"
    var record = execute(project)
    recordMemo(store, record)
    check not memoPublished(store, record, withOutputs = false)
    markMemoPublished(store, record, withOutputs = false)
    check memoPublished(store, record, withOutputs = false)
    # Published without its bytes is not published with them.
    check not memoPublished(store, record, withOutputs = true)
    markMemoPublished(store, record, withOutputs = true)
    check memoPublished(store, record, withOutputs = true)
    # Same weak, path set and strong, different outputs: not published.
    record.outputs[0].digest = "0".repeat(64)
    check not memoPublished(store, record, withOutputs = true)
    check not memoPublished(store, record, withOutputs = false)

  test "an output with the record's bytes but another executable bit is not the record's":
    when not defined(posix):
      skip()
    else:
      let a = createTempDir("repro-memo-execbit-", "")
      defer: removeDir(a)
      let project = checkout(a, "int x;\n")
      let record = execute(project)
      check outputsOnDiskReason(roots(project), record) == ""
      let output = project / "out" / "a.o"
      setFilePermissions(output, getFilePermissions(output) + {fpUserExec})
      let why = outputsOnDiskReason(roots(project), record)
      check why.len > 0
      check "executable" in why

  test "an input past MAX_PATH is identified, not read as absent":
    # Which files passed 260 characters depended on how deep the checkout
    # was, so the same probe answered "present" under one checkout and
    # "absent" under a longer one.
    let base = createTempDir("repro-memo-long-", "")
    defer: removeDir(extendedPath(base))
    let project = base / "p"
    let rel = "a".repeat(100) & "/" & "b".repeat(100) & "/" &
      "c".repeat(60) & ".snap.svg"
    check (project / rel).len > 260
    createDir(extendedPath((project / rel).parentDir))
    writeFile(extendedPath(project / rel), "<svg/>")
    check currentIdentity(roots(project),
      PathSetEntry(kind: pikProbe, path: "project:" & rel)) == some("file")
    check currentIdentity(roots(project),
      PathSetEntry(kind: pikRead, path: "project:" & rel)).isSome

  test "a read of a file that does not exist is an input like any other":
    # node's module resolution opens `package.json` at every level it walks,
    # and most of them are not there. The recorder identified such a read as
    # "" and the lookup as "cannot identify", so no lookup could evaluate the
    # path set at all.
    let base = createTempDir("repro-memo-absent-", "")
    defer: removeDir(extendedPath(base))
    var records: seq[PortableMemoRecord] = @[]
    for name in ["a", "b-at-a-deeper-path"]:
      let project = checkout(base / name, "int a;\n")
      let fp = computePortableFingerprint(roots(project), argv = @["node"],
        cwd = project, env = @[], declaredInputs = @[],
        reads = @[project / "src" / "a.c", project / "src" / "package.json"],
        probes = @[], enumerations = @[])
      require fp.portable
      records.add(rec(fp, @[]))
    check records[0].strongHex == records[1].strongHex
    let store = base / "store"
    recordMemo(store, records[0])
    let other = base / "b-at-a-deeper-path" / "p"
    let hit = lookupMemo(store, roots(other), records[0].weakHex)
    check hit.isSome
    # Creating the file is a change, as it should be.
    writeFile(other / "src" / "package.json", "{}")
    check lookupMemo(store, roots(other), records[0].weakHex).isNone
