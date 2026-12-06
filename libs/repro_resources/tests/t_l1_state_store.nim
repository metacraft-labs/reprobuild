## L1 (Ephemeral-State-Leases.md §3): the persistent resource-state store.
##
## Pins:
##   (a) write -> read -> reconstruct yields an instance EQUAL to the
##       original (address/typeId/determinism/dependsOn/attrs);
##   (b) reconstruct -> observe works with ONLY the store record + the
##       registered provider (the desired graph is cleared first — the
##       reaper's standalone-destroy contract);
##   (c) atomic-write safety — a partial (temp, un-renamed) write leaves
##       the prior record intact;
##   (d) the lease fields (holders / keepHolders / effectiveDeadline /
##       lastRenewed) round-trip;
##   (e) NON-REGRESSION: reconcileResources with NO store configured
##       behaves exactly as before (idempotent digest cache-hit), and no
##       state files are written.

import std/[tables, options, times, os, unittest, algorithm, strutils]

import repro_resources
import repro_project_dsl          # TypedExtensionBox for the round-trip check

# ---------------------------------------------------------------------------
# A hermetic stub provider: an in-memory "world" the driver observes and
# mutates, plus a serializable attrs record registered via
# registerExtension (the attrs marshaller the store reuses).
# ---------------------------------------------------------------------------

type
  StubAttrs = object
    value: string
    size: int

var stubWorld {.threadvar.}: Table[string, string]   ## resourceId -> realized value
var applyLog {.threadvar.}: seq[string]

proc stubIdentity(inst: ResourceInstance): string =
  "stub:" & inst.address

proc stubDigest(inst: ResourceInstance): Digest256 =
  let a = TypedExtensionBox[StubAttrs](inst.attrs).val
  digestString(inst.typeId & "\x00" & inst.address & "\x00" & a.value &
               "\x00" & $a.size)

proc stubObserve(inst: ResourceInstance;
                 recorded: Option[ResourceBinding]): ObservedState =
  let id = stubIdentity(inst)
  if stubWorld.hasKey(id):
    let a = TypedExtensionBox[StubAttrs](inst.attrs).val
    result.present = true
    result.digest = digestString(
      inst.typeId & "\x00" & inst.address & "\x00" & stubWorld[id] &
      "\x00" & $a.size)
  else:
    result.present = false

proc stubApply(inst: ResourceInstance; action: ResourceActionKind;
               observed: ObservedState): ResourceBinding =
  let id = stubIdentity(inst)
  let a = TypedExtensionBox[StubAttrs](inst.attrs).val
  applyLog.add(inst.address)
  stubWorld[id] = a.value
  result = ResourceBinding(
    address: inst.address,
    typeId: inst.typeId,
    resourceId: id,
    postWriteDigest: stubDigest(inst),
    present: true)

proc stubThing(name: string; value: string; size: int = 0;
               dependsOn: seq[string] = @[]): ResourceRef =
  resource("l1.stub", name, StubAttrs(value: value, size: size), dependsOn)

proc registerStub() =
  registerResourceProvider(ResourceProviderDef(
    typeId: "l1.stub",
    determinism: rdVolatile,
    driver: ResourceProviderDriver(
      identity: stubIdentity,
      digest: stubDigest,
      observe: stubObserve,
      apply: stubApply)))
  registerExtension[StubAttrs]("l1.stub")

proc scratchStore(sub: string): StateStore =
  let root = getTempDir() / ("repro-l1-" & $getCurrentProcessId() & "-" & sub)
  removeDir(root)
  openStateStore(root)

suite "L1: persistent resource-state store":

  setup:
    stubWorld = initTable[string, string]()
    applyLog = @[]
    resetDesiredResources()
    registerStub()

  test "write -> read -> reconstruct yields an equal instance":
    discard stubThing("net", "v-net", size = 3, dependsOn = @["base"])
    let inst = collectedResources()[0]
    let binding = ResourceBinding(
      address: inst.address, typeId: inst.typeId,
      resourceId: stubIdentity(inst),
      postWriteDigest: stubDigest(inst), present: true)

    let store = scratchStore("rt")
    writeStateRecord(store, inst, binding)

    let rec = readStateRecord(store, "net")
    let back = reconstructInstance(rec)

    check back.address == inst.address
    check back.typeId == inst.typeId
    check back.determinism == inst.determinism
    check back.dependsOn == inst.dependsOn
    let a0 = TypedExtensionBox[StubAttrs](inst.attrs).val
    let a1 = TypedExtensionBox[StubAttrs](back.attrs).val
    check a1 == a0
    check rec.identity == "stub:net"
    check rec.digest == binding.postWriteDigest

  test "reconstruct -> observe works from ONLY the store record (no graph)":
    # Materialize + persist via a store-backed reconcile.
    discard stubThing("cluster", "up-1")
    let store = scratchStore("reap")
    let r = reconcileResources(collectedResources(), store = some(store))
    check r.actions.len == 1
    check r.actions[0].kind == rakCreate

    # Simulate a FRESH process: drop the in-memory desired graph entirely.
    resetDesiredResources()
    check collectedResources().len == 0

    # A reaper reads the record, reconstructs, and observes via the
    # registered provider — the stub world still has the state, so observe
    # reports it present with the recorded digest.
    let rec = readStateRecord(store, "cluster")
    let inst = reconstructInstance(rec)
    let def = lookupResourceProvider(inst.typeId)
    let obs = def.driver.observe(inst, none(ResourceBinding))
    check obs.present
    check obs.digest == rec.digest

  test "atomic-write safety: a partial (un-renamed) write leaves prior intact":
    discard stubThing("x", "first")
    let inst = collectedResources()[0]
    let store = scratchStore("atomic")
    writeStateRecord(store, inst, ResourceBinding(
      address: "x", typeId: inst.typeId, resourceId: stubIdentity(inst),
      postWriteDigest: stubDigest(inst), present: true))

    # Simulate an interrupted write: drop a temp file that is never
    # renamed over the destination. The store must still return the
    # committed record, and listStateRecords must skip the temp.
    let tmp = store.root / (".tmp-partial.rec")
    writeFile(tmp, "GARBAGE-NOT-A-RECORD")

    let rec = readStateRecord(store, "x")
    let a = TypedExtensionBox[StubAttrs](reconstructInstance(rec).attrs).val
    check a.value == "first"
    check listStateRecords(store).len == 1     # temp skipped

  test "lease fields round-trip (holders / effectiveDeadline / lastRenewed)":
    discard stubThing("leased", "vv")
    let inst = collectedResources()[0]
    let store = scratchStore("lease")

    var holders = initTable[string, Time]()
    holders["run-A"] = fromUnix(1_700_000_100)
    holders["run-B"] = fromUnix(1_700_000_900)
    let effective = some(fromUnix(1_700_000_900))
    let renewed = fromUnix(1_700_000_050)

    writeStateRecord(store, inst, ResourceBinding(
      address: "leased", typeId: inst.typeId, resourceId: stubIdentity(inst),
      postWriteDigest: stubDigest(inst), present: true),
      holders = holders, effectiveDeadline = effective, lastRenewed = renewed)

    let rec = readStateRecord(store, "leased")
    check rec.holders.len == 2
    check rec.holders["run-A"] == fromUnix(1_700_000_100)
    check rec.holders["run-B"] == fromUnix(1_700_000_900)
    check rec.effectiveDeadline == effective
    check rec.lastRenewed == renewed

    # never-reap (keep / no dated holder) round-trips as `none`, NOT an
    # epoch-0/PAST sentinel: the reaper's `deadline < now` gate must never
    # see a past deadline for a pinned state.
    discard stubThing("pinned", "pv")
    let pinnedInst = collectedResources()[^1]
    writeStateRecord(store, pinnedInst, ResourceBinding(
      address: "pinned", typeId: pinnedInst.typeId,
      resourceId: stubIdentity(pinnedInst),
      postWriteDigest: stubDigest(pinnedInst), present: true),
      holders = initTable[string, Time](),
      effectiveDeadline = none(Time), lastRenewed = renewed)
    let pinned = readStateRecord(store, "pinned")
    check pinned.effectiveDeadline.isNone
    # The reap gate a reaper would use never fires on a `none` deadline.
    let nowFar = fromUnix(1_900_000_000)
    check not (pinned.effectiveDeadline.isSome and
               pinned.effectiveDeadline.get < nowFar)

  test "keep holders round-trip through the convenience writer":
    # The keep holders are lease state like the dated map, so the
    # `writeStateRecord(store, inst, binding, ...)` overload a reconcile uses
    # must carry them to disk. A current-format record knows its keep-holder
    # set (`keepHoldersKnown`) unless the caller says otherwise.
    discard stubThing("kept", "kv")
    let inst = collectedResources()[0]
    let store = scratchStore("keepers")
    var holders = initTable[string, Time]()
    holders["run-A"] = fromUnix(1_700_000_100)
    writeStateRecord(store, inst, ResourceBinding(
      address: "kept", typeId: inst.typeId, resourceId: stubIdentity(inst),
      postWriteDigest: stubDigest(inst), present: true),
      holders = holders, effectiveDeadline = none(Time),
      lastRenewed = fromUnix(1_700_000_050),
      keepHolders = @["pin-b", "pin-a"])
    let rec = readStateRecord(store, "kept")
    check rec.keepHolders == @["pin-a", "pin-b"]  # canonical order on disk
    check rec.keepHoldersKnown
    check rec.holders.len == 1
    check rec.effectiveDeadline.isNone

  test "remove + list round-trip":
    discard stubThing("a", "va")
    discard stubThing("b", "vb")
    let store = scratchStore("list")
    for inst in collectedResources():
      writeStateRecord(store, inst, ResourceBinding(
        address: inst.address, typeId: inst.typeId,
        resourceId: stubIdentity(inst),
        postWriteDigest: stubDigest(inst), present: true))
    check listStateRecords(store).len == 2
    removeStateRecord(store, "a")
    check listStateRecords(store).len == 1
    check not hasStateRecord(store, "a")
    check hasStateRecord(store, "b")
    # idempotent removal
    removeStateRecord(store, "a")
    check listStateRecords(store).len == 1

  test "a quarantined file's name gives back its address, however it was escaped":
    # Ephemeral-State-Leases §4.4: the quarantined bytes do not decode, so the
    # address a consume must refuse is recovered from the FILE NAME. The
    # names below exercise every arm of `recordPath`'s encoding: a plain
    # address, escaped bytes (`/`, a space, `%`, multi-byte UTF-8) and an
    # address that itself contains `.rec.` followed by a stamp-like tail.
    let addresses = @["plain", "grp/state one", "pct%41", "ünï",
                      "x.rec.1-2-3", "x.rec.1-2-3.rec"]
    for a in addresses:
      discard stubThing(a, "v-" & a)
    let store = scratchStore("quarantine-names")
    for inst in collectedResources():
      writeStateRecord(store, inst, ResourceBinding(
        address: inst.address, typeId: inst.typeId,
        resourceId: stubIdentity(inst),
        postWriteDigest: stubDigest(inst), present: true))
    # Damage every record, so a real scan quarantines all of them.
    for kind, path in walkDir(store.root):
      if kind == pcFile: writeFile(path, "\x00")
    let scan = scanStateRecords(store)
    check scan.quarantined.len == addresses.len
    # A file of any other shape in `quarantine/` holds no address.
    writeFile(store.root / QuarantineDirName / "operator-notes.txt", "x")
    writeFile(store.root / QuarantineDirName / "plain.rec.not-a-stamp", "x")
    var got: seq[string] = @[]
    for q in listQuarantinedAddresses(store):
      got.add(q.address)
      check fileExists(q.path)
    var want = addresses
    want.sort()
    check got == want
    check quarantinedFilesFor(store, "grp/state one").len == 1
    check quarantinedFilesFor(store, "x.rec.1-2-3").len == 1
    check quarantinedFilesFor(store, "absent").len == 0
    # ...but it is listed as unidentified: the directory is not resolved
    # while it is there, so `repro reap` and `repro health` report it.
    check listQuarantine(store.root).unidentified == @[
      store.root / QuarantineDirName / "operator-notes.txt",
      store.root / QuarantineDirName / "plain.rec.not-a-stamp"]
    expect QuarantinedStateAddressError:
      refuseQuarantinedAddress(store, "ünï")
    refuseQuarantinedAddress(store, "absent")      # nothing quarantined: no raise
    # A store root that does not exist lists nothing and is NOT created.
    let missing = store.root & "-never-created"
    check listQuarantinedAddresses(missing).len == 0
    check not dirExists(missing)

  test "a quarantine directory that cannot be listed fails closed":
    # §4.4: an unlistable `quarantine/` may hold an address whose consume
    # must be refused, so it is an error, never an empty listing; only an
    # ABSENT directory reads as empty.
    let store = scratchStore("quarantine-unlistable")
    let qdir = store.root / QuarantineDirName
    createDir(qdir)
    writeFile(qdir / "cluster.rec.1700000000-1-1", "\x00")
    check listQuarantinedAddresses(store).len == 1
    when not defined(windows):
      setFilePermissions(qdir, {})
      try:
        expect QuarantineListingError:
          discard listQuarantine(store.root)
        # A consume's check fails closed: it raises rather than allow.
        expect QuarantineListingError:
          refuseQuarantinedAddress(store, "anything")
        expect QuarantineListingError:
          discard probeConsumedRecord(store, "anything")
      finally:
        setFilePermissions(qdir, {fpUserRead, fpUserWrite, fpUserExec})
    # Something other than a directory in its place is not "absent" either.
    removeDir(qdir)
    writeFile(qdir, "not a directory")
    expect QuarantineListingError:
      discard listQuarantine(store.root)
    removeFile(qdir)
    check listQuarantine(store.root).addresses.len == 0

  test "a consume's probe reads absent only when neither recorded nor quarantined":
    let store = scratchStore("probe-consumed")
    discard stubThing("db", "v1")
    let inst = collectedResources()[0]
    check probeConsumedRecord(store, "db").isNone
    writeStateRecord(store, inst, ResourceBinding(address: "db",
      typeId: inst.typeId, resourceId: stubIdentity(inst),
      postWriteDigest: stubDigest(inst), present: true))
    check probeConsumedRecord(store, "db").get.address == "db"
    # A record that does not decode and that no sweep has moved yet: the
    # codec error is the answer, never "absent".
    let path = store.root / "db.rec"
    writeFile(path, "\x00")
    try:
      discard probeConsumedRecord(store, "db")
      check false
    except QuarantinedStateAddressError:
      check false
    except CatchableError as err:
      # The decode failure itself, not the concurrent-sweep retry message.
      check not err.msg.contains("kept moving")
    check fileExists(path)
    # Moved aside: the §4.4 refusal, naming the file.
    let scan = scanStateRecords(store)
    check scan.quarantined.len == 1
    try:
      discard probeConsumedRecord(store, "db")
      check false
    except QuarantinedStateAddressError as err:
      check err.files == @[scan.quarantined[0].quarantinePath]

  test "a consume's probe survives a sweep moving a valid record out and back":
    # `quarantineRecord` can carry off a VALID record (a writer replaced the
    # bad bytes before the move) and rename it back. A probe that saw the
    # path empty, then listed `quarantine/` after the put-back, would read
    # an address that IS recorded as never recorded, and the consume would
    # materialize a second instance beside the first.
    let store = scratchStore("probe-put-back")
    discard stubThing("db", "v1")
    let inst = collectedResources()[0]
    writeStateRecord(store, inst, ResourceBinding(address: "db",
      typeId: inst.typeId, resourceId: stubIdentity(inst),
      postWriteDigest: stubDigest(inst), present: true))
    let path = store.root / "db.rec"
    let qdir = store.root / QuarantineDirName
    let qpath = qdir / "db.rec.1700000000-1-1"
    createDir(qdir)
    # The sweep has moved it aside when the consume first looks...
    moveFile(path, qpath)
    var steps: seq[ConsumeProbeStep] = @[]
    let found = probeConsumedRecord(store, "db",
      onStep = proc (step: ConsumeProbeStep) =
        steps.add(step)
        # ...and puts it back before the consume lists `quarantine/`.
        if step == cpsFoundNoRecord and fileExists(qpath):
          moveFile(qpath, path))
    check steps[0] == cpsFoundNoRecord
    check found.isSome
    check found.get.address == "db"

  test "a record moved aside between a consume's probe and its read is refused":
    let store = scratchStore("probe-moved-before-read")
    discard stubThing("db", "v1")
    let inst = collectedResources()[0]
    writeStateRecord(store, inst, ResourceBinding(address: "db",
      typeId: inst.typeId, resourceId: stubIdentity(inst),
      postWriteDigest: stubDigest(inst), present: true))
    let path = store.root / "db.rec"
    let qdir = store.root / QuarantineDirName
    let qpath = qdir / "db.rec.1700000000-1-1"
    createDir(qdir)
    var raised = false
    try:
      discard probeConsumedRecord(store, "db",
        onStep = proc (step: ConsumeProbeStep) =
          if step == cpsFoundRecord and fileExists(path):
            moveFile(path, qpath))
    except QuarantinedStateAddressError as err:
      raised = true
      check err.files == @[qpath]
    check raised

  test "a probe out of rounds with the record in quarantine is refused":
    # A sweep that keeps moving the record (aside during each read, back
    # before each listing) uses up the probe's rounds. If the record ends in
    # quarantine, the answer is the §4.4 refusal naming it, not the generic
    # "re-run" error.
    let store = scratchStore("probe-out-of-rounds")
    discard stubThing("db", "v1")
    let inst = collectedResources()[0]
    writeStateRecord(store, inst, ResourceBinding(address: "db",
      typeId: inst.typeId, resourceId: stubIdentity(inst),
      postWriteDigest: stubDigest(inst), present: true))
    let path = store.root / "db.rec"
    let qdir = store.root / QuarantineDirName
    let qpath = qdir / "db.rec.1700000000-1-1"
    createDir(qdir)
    var steps: seq[ConsumeProbeStep] = @[]
    var raised = false
    try:
      discard probeConsumedRecord(store, "db",
        onStep = proc (step: ConsumeProbeStep) =
          steps.add(step)
          if step == cpsFoundRecord and fileExists(path):
            moveFile(path, qpath)
          elif step == cpsFoundNoRecord and fileExists(qpath):
            moveFile(qpath, path))
    except QuarantinedStateAddressError as err:
      raised = true
      check err.files == @[qpath]
    check raised
    # The record moved on every round: the probe did run out of them.
    check steps == @[cpsFoundRecord, cpsFoundNoRecord, cpsFoundRecord]

  test "every entry in quarantine is listed, and a dangling link is not absent":
    let store = scratchStore("quarantine-entries")
    let qdir = store.root / QuarantineDirName
    createDir(qdir)
    when not defined(windows):
      # A link to a quarantined record still names its address.
      writeFile(store.root / "elsewhere", "\x00")
      createSymlink(store.root / "elsewhere", qdir / "lnk.rec.1700000000-1-1")
    createDir(qdir / "a-directory")
    let listing = listQuarantine(store.root)
    when not defined(windows):
      check listing.addresses == @[QuarantinedAddress(address: "lnk",
        path: qdir / "lnk.rec.1700000000-1-1")]
    check listing.unidentified == @[qdir / "a-directory"]
    when not defined(windows):
      removeDir(qdir)
      createSymlink(store.root / "gone", qdir)
      expect QuarantineListingError:
        discard listQuarantine(store.root)
      removeFile(qdir)
      check listQuarantine(store.root).addresses.len == 0

  test "NON-REGRESSION: no-store reconcile is unchanged + writes nothing":
    let a = stubThing("A", "va")
    discard stubThing("B", "vb", dependsOn = @[a.address])
    let desired = collectedResources()

    # First reconcile: both created (no store passed => legacy path).
    let first = reconcileResources(desired)
    check first.actions.len == 2
    for act in first.actions:
      check act.kind == rakCreate
    check applyLog == @["A", "B"]

    # Second reconcile: idempotent no-op cache-hit.
    applyLog = @[]
    let second = reconcileResources(desired, recorded = first.bindings)
    for act in second.actions:
      check act.kind == rakNoOp
    check applyLog.len == 0

    # A fresh store dir that this reconcile never touched stays empty:
    # prove the no-store path performs no store I/O.
    let probe = scratchStore("noreg")
    check listStateRecords(probe).len == 0
    discard reconcileResources(desired, recorded = first.bindings)
    check listStateRecords(probe).len == 0
