## A directory the action only PROBED or opened is in the determinism-probe
## key by its kind, not by its listing; one it LISTED is keyed by its listing.
##
## The probe key used to identify every directory input by its membership,
## whatever the action did to it. cargo's plan edge resolves `/nix/store`
## (`realpath`, a probe of each component) as the spelling of a root, and the
## store's thousands of entries change whenever anything else on the host
## builds: every run of the edge got a new key, each was a new candidate, and
## the edge, which draws entropy and so can only be admitted by the probe,
## never was. The local record attaches a membership digest only to a
## directory the action enumerated; the probe key now agrees with it.
##
## Keying less of a directory can only make two runs comparable; outputs
## that differ still fail closed. What must not happen is that a listing the
## action READ stops being an input: the second case keeps it.
##
## Falsifying mutation: identifying every directory input by its membership
## again (the old `elif isDir: "d" & membershipHex(path)`) makes the first
## case record a second candidate instead of verifying.
##
## Mocks: none. The capture is the record shapes io-mon emits, read by the
## engine's own fold, as in `t_transient_directory_contents_leave_the_probe_key`;
## the action runs through `runBuild` against a real directory whose listing
## changes between the runs.

import std/[os, strutils, unittest]

from repro_test_support import testCaseScratchSlug

import repro_build_engine
import repro_core
import io_mon/[capabilities, types, writer]

let TmpDir = absolutePath(
  "build/test-tmp/t_probed_directory_listing_leaves_the_probe_key-" &
  testCaseScratchSlug())

const PlanId = "t-plan"

proc observed(kind: MonitorRecordKind; observation: MonitorObservationKind;
              path: string; detail = ""): MonitorRecord =
  MonitorRecord(kind: kind, observationKind: observation,
    osPid: 4242, threadId: 4242, path: path, detail: detail)

proc writeCapture(path: string; records: seq[MonitorRecord]) =
  let raw = encodeCanonical(profileRecords(defaultHooksMonitorProfile()) &
    records)
  var text = newString(raw.len)
  if raw.len > 0:
    copyMem(addr text[0], unsafeAddr raw[0], raw.len)
  writeFile(path, text)

proc planGraph(root, project, hostDir: string; listed: bool;
               pattern = ""): BuildGraph =
  ## One edge that read entropy (so only the determinism probe can admit
  ## it), read its source, and probed `hostDir` (resolving it, as `realpath`
  ## does) or, with `listed`, enumerated it: wholly, or with `pattern` the
  ## entries glob(3) matches against it (a pattern-scoped scan).
  let capture = root / "plan.rdep"
  var records = @[
    observed(mrFileRead, moFileRead, project / "src" / "main.rs"),
    observed(mrPathProbe, moPathProbe, hostDir)]
  if listed:
    records.add(observed(mrDirectoryEnumerate, moDirectoryEnumerate, hostDir,
      (if pattern.len > 0: GlobPatternDetailPrefix & pattern else: "")))
  records.add(observed(mrNonDeterministic, moNonDeterministic,
    "getrandom", "entropy source=getrandom caller=program"))
  writeCapture(capture, records)
  var plan = builtinAction(bakWriteText, PlanId, cwd = project,
    inputs = [project / "src" / "main.rs"],
    outputs = [project / "out" / "plan"],
    text = "plan\n",
    governingLockIdentity = lockIdentityOutsideSolvedGraph())
  plan.monitorDepfile = capture
  plan.nonDeterminism = ndpUnblessed
  graph(@[plan], newSeq[BuildPool]())

proc freshRoot(name: string): string =
  ## A scratch root with nothing left in it by an earlier run: a candidate
  ## an earlier run recorded would decide this run's probe.
  result = TmpDir / name
  removeDir(result)
  createDir(result)

proc freshProject(root: string): string =
  result = root / "proj"
  createDir(result / "src")
  createDir(result / "out")
  writeFile(result / "src" / "main.rs", "fn main() {}\n")

proc configFor(root: string): BuildEngineConfig =
  result = defaultBuildEngineConfig(root / "cache")
  result.maxParallelism = 1
  result.actionCacheRoot = root / "shared"

proc probeEvents(run: BuildRunResult): seq[string] =
  for r in run.results:
    checkpoint(r.id & ": " & $r.status & " " & r.reason)
    require r.status in {asSucceeded, asCacheHit, asUpToDate}
  for item in run.trace:
    if item.actionId == PlanId and
        item.event.startsWith("determinism-probe-"):
      result.add(item.event)

proc twoRuns(name: string; listed: bool): seq[seq[string]] =
  ## The probe events of two runs of the edge, with an entry added to the
  ## host directory between them, as another build on the host would.
  let root = freshRoot(name)
  let project = freshProject(root)
  let hostDir = root / "host-store"
  createDir(hostDir / "a-entry")
  result.add probeEvents(runBuild(planGraph(root, project, hostDir, listed),
    configFor(root)))
  createDir(hostDir / "another-entry")
  removeFile(project / "out" / "plan")
  result.add probeEvents(runBuild(planGraph(root, project, hostDir, listed),
    configFor(root)))

suite "a probed directory's listing and the determinism-probe key":

  test "a directory the action only probed is keyed by its kind":
    let events = twoRuns("probed", listed = false)
    check events[0] == @["determinism-probe-candidate"]
    check events[1] == @["determinism-probe-verified"]

  test "a probed directory that is gone is still a change":
    # Keyed by its kind, not dropped: the run that finds it absent has other
    # inputs than the one that found it, and is a new candidate.
    let root = freshRoot("probed-removed")
    let project = freshProject(root)
    let hostDir = root / "host-store"
    createDir(hostDir / "a-entry")
    let first = probeEvents(runBuild(planGraph(root, project, hostDir,
      listed = false), configFor(root)))
    removeDir(hostDir)
    removeFile(project / "out" / "plan")
    let second = probeEvents(runBuild(planGraph(root, project, hostDir,
      listed = false), configFor(root)))
    check first == @["determinism-probe-candidate"]
    check second == @["determinism-probe-candidate"]

  test "a directory the action listed is keyed by its listing":
    let events = twoRuns("listed", listed = true)
    check events[0] == @["determinism-probe-candidate"]
    check events[1] == @["determinism-probe-candidate"]

  test "a pattern-scoped scan is keyed by the entries that match":
    # glob(3) over `*.toml`: a new entry that does not match leaves the key,
    # one that matches changes it.
    let root = freshRoot("scoped")
    let project = freshProject(root)
    let hostDir = root / "host-store"
    createDir(hostDir)
    writeFile(hostDir / "a.toml", "")
    proc once(): seq[string] =
      removeFile(project / "out" / "plan")
      probeEvents(runBuild(planGraph(root, project, hostDir, listed = true,
        pattern = "*.toml"), configFor(root)))
    check once() == @["determinism-probe-candidate"]
    writeFile(hostDir / "b.txt", "")
    check once() == @["determinism-probe-verified"]
    writeFile(hostDir / "c.toml", "")
    check once() == @["determinism-probe-candidate"]

  removeDir(TmpDir)
