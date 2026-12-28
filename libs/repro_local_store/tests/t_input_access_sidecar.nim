## The input-access sidecar (Cache-Scope P3.4b): how the execution behind a
## local action record accessed each path it observed, kept beside the `.rec`
## because the record frame cannot grow (see `ActionRecordVersion`).
##
## Pinned here: the codec round-trips, and refuses -- as `none`, never as a
## guess -- a sidecar for another record, from another version, or torn; and
## the sidecar lives and dies with its record (written beside it, untouched by
## a republish that never saw it, reaped once the record is gone).
##
## No mocks: entries are written through the production `recordActionResult`
## into a real `ActionCache` on a real temporary directory.

import std/[options, os, strutils, tempfiles, unittest]

import repro_core
import repro_hash
import repro_local_store

proc weakOf(name: string): ContentDigest =
  ## `repro_build_engine.weakFingerprintFromText`'s construction, written out
  ## so this layer does not import the one above it.
  var bytes = newSeq[byte](name.len)
  for i, ch in name:
    bytes[i] = byte(ord(ch))
  blake3DomainDigest(bytes, hdActionFingerprint)

proc sample(): InputAccesses =
  InputAccesses(
    reads: @["C:/work/proj/src/main.c", "C:/work/proj/src/util.c",
             "C:/work/proj/src/missing.h", "/other/root"],
    probes: @["C:/work/proj/include", "C:/work/proj/include/x.h"],
    enumerations: @[])

proc sidecarPaths(cache: ActionCache): seq[string] =
  if not dirExists(cache.hotRecordsRoot):
    return
  for path in walkDirRec(cache.hotRecordsRoot):
    if path.endsWith(InputAccessFileExt):
      result.add(path)

suite "input-access sidecar":

  test "the codec round-trips, front-coding included":
    let accesses = sample()
    let raw = encodeInputAccesses("ab12", accesses)
    let decoded = decodeInputAccesses(raw, "ab12")
    require decoded.isSome
    check decoded.get() == accesses
    # Shared prefixes are stored once: an action's observations cluster
    # under a few directories, and the sidecar stays well under the plain
    # concatenation of its paths.
    var clustered: InputAccesses
    var plain = 0
    for i in 0 ..< 200:
      let path = "C:/Users/someone/work/checkout/node_modules/pkg-" & $i &
        "/package.json"
      clustered.reads.add(path)
      plain += path.len
    let compact = encodeInputAccesses("ab12", clustered)
    check compact.len * 2 < plain
    check decodeInputAccesses(compact, "ab12").get() == clustered
    check decodeInputAccesses(encodeInputAccesses("ab12", InputAccesses()),
      "ab12").get() == InputAccesses()

  test "the host-bound reason round-trips, and a version 3 sidecar decodes as host-bound unknown":
    # The build engine sets it when its volatile-runtime fold dropped a
    # runtime object under `/run` (a socket, a FIFO, a device node) the
    # execution read; a portable record derived from a later local hit must
    # stay on this host exactly as the live one did.
    var accesses = sample()
    accesses.hostBoundReason = "/run/nscd/socket"
    let raw = encodeInputAccesses("ab12", accesses)
    let decoded = decodeInputAccesses(raw, "ab12")
    require decoded.isSome
    check decoded.get().hostBoundReason == "/run/nscd/socket"
    check decoded.get() == accesses
    # A version 3 sidecar is the current one without the undeclared writes
    # (v6, a u32 length), the network level byte (v5) and the host-bound
    # string before it (a u32 length): its producer never recorded them.
    var v3 = encodeInputAccesses("ab12", sample())
    v3.setLen(v3.len - 9)
    # version-literal-ok: frozen historical sidecar version 3, the last one written before the host-bound reason; must not move with the current version
    v3[4] = 3'u8
    # version-literal-ok: high byte of the same frozen little-endian version 3
    v3[5] = 0'u8
    let older = decodeInputAccesses(v3, "ab12")
    require older.isSome
    check older.get().hostBoundReason == ""
    check older.get().reads == sample().reads
    # ...and an empty reason from it is NOT "nothing was read there": its
    # producer dropped every input under `/run` unrecorded, so the build
    # engine keeps such a record on this host (`hostBoundUnknown`).
    check older.get().hostBoundUnknown
    check older.get().undeclaredWritesUnknown
    check not decoded.get().hostBoundUnknown

  test "the network level round-trips, and a version 4 sidecar decodes as unstated":
    # Sandbox-And-Monitoring.md, SRE-M3, "Where M3-b and M3-w1 apply": the
    # `netDenied` level of the execution behind the record, which a later
    # local hit's publishers read (binary-cache publish refuses
    # enforced-lossy and observed).
    for level in NetworkEnforcementLevel:
      var accesses = sample()
      accesses.networkLevel = level
      let decoded = decodeInputAccesses(encodeInputAccesses("ab12", accesses),
        "ab12")
      checkpoint $level
      require decoded.isSome
      check decoded.get().networkLevel == level
      check decoded.get() == accesses
    # A version 4 sidecar is the current one without the level byte and the
    # undeclared writes after it.
    var v4 = encodeInputAccesses("ab12", sample())
    v4.setLen(v4.len - 5)
    # version-literal-ok: frozen historical sidecar version 4, the last one written before the network level; must not move with the current version
    v4[4] = 4'u8
    # version-literal-ok: high byte of the same frozen little-endian version 4
    v4[5] = 0'u8
    let older = decodeInputAccesses(v4, "ab12")
    require older.isSome
    check older.get().networkLevel == nelUnstated
    check older.get().undeclaredWritesUnknown
    check older.get().reads == sample().reads
    # A level byte this build does not know is a newer writer's: refused.
    var unknownLevel = encodeInputAccesses("ab12", sample())
    unknownLevel[^5] = 0xff'u8
    check decodeInputAccesses(unknownLevel, "ab12").isNone

  test "the undeclared writes round-trip, and a version 5 sidecar decodes as unknown":
    # The build engine derives no portable record from an execution that left
    # files it does not declare: a hit could not make them.
    var accesses = sample()
    accesses.undeclaredWrites = "/work/out/extra.txt and 2 more"
    let decoded = decodeInputAccesses(encodeInputAccesses("ab12", accesses),
      "ab12")
    require decoded.isSome
    check decoded.get() == accesses
    check not decoded.get().undeclaredWritesUnknown
    # A version 5 sidecar is the current one without the trailing text.
    var v5 = encodeInputAccesses("ab12", sample())
    v5.setLen(v5.len - 4)
    # version-literal-ok: frozen historical sidecar version 5, the last one written before the undeclared writes; must not move with the current version
    v5[4] = 5'u8
    # version-literal-ok: high byte of the same frozen little-endian version 5
    v5[5] = 0'u8
    let older = decodeInputAccesses(v5, "ab12")
    require older.isSome
    check older.get().undeclaredWrites == ""
    check older.get().undeclaredWritesUnknown
    check older.get().reads == sample().reads

  test "a sidecar for another record, version or shape is refused":
    let raw = encodeInputAccesses("ab12", sample())
    check decodeInputAccesses(raw, "cd34").isNone
    var future = raw
    future[4] = byte(firstUnknownInputAccessVersion() and 0xff'u16)
    check decodeInputAccesses(future, "ab12").isNone
    var magic = raw
    magic[0] = byte(ord('X'))
    check decodeInputAccesses(magic, "ab12").isNone
    check decodeInputAccesses(raw[0 ..< raw.len - 1], "ab12").isNone
    check decodeInputAccesses(raw & @[0'u8], "ab12").isNone
    check decodeInputAccesses(newSeq[byte](), "ab12").isNone

  test "written beside its record, kept across a republish, reaped after":
    let root = createTempDir("repro-input-access-", "")
    defer:
      try: removeDir(root)
      except OSError: discard
    let work = root / "work"
    createDir(work)
    writeFile(work / "in.txt", "input\n")
    writeFile(work / "out.txt", "output\n")
    var cache = openActionCache(root / "action-cache", attachShm = false)
    defer: cache.closeShmTier()
    var cas = openLocalCas(root / "cas")
    let weak = weakOf("input-access.lifecycle")
    let record = cache.recordActionResult(cas, weak, ffpTimestamp,
      [work / "in.txt"], [work / "out.txt"])
    check cache.inputAccessesFor(weak, record.strongFingerprint).isNone
    cache.recordInputAccesses(weak, record.strongFingerprint, sample())
    let stored = cache.inputAccessesFor(weak, record.strongFingerprint)
    require stored.isSome
    check stored.get() == sample()
    # The cache daemon and the peer installer republish records they decoded
    # from a plain frame; neither knows the accesses, and neither may erase
    # them.
    cache.writePerEdgeRecords(weak, [record])
    check cache.inputAccessesFor(weak, record.strongFingerprint).isSome
    # Another record for the same edge cannot read this one's accesses.
    writeFile(work / "in.txt", "changed input\n")
    let other = cache.recordActionResult(cas, weak, ffpTimestamp,
      [work / "in.txt"], [work / "out.txt"])
    require other.strongFingerprint != record.strongFingerprint
    check cache.inputAccessesFor(weak, other.strongFingerprint).isNone
    # Once its record is gone, the next publish in the edge reaps it.
    require cache.sidecarPaths.len == 1
    let owner = cache.sidecarPaths[0].changeFileExt(".rec")
    require fileExists(extendedPath(owner))
    removeFile(extendedPath(owner))
    writeFile(work / "in.txt", "third input\n")
    discard cache.recordActionResult(cas, weak, ffpTimestamp,
      [work / "in.txt"], [work / "out.txt"])
    check cache.sidecarPaths.len == 0
    check cache.inputAccessesFor(weak, record.strongFingerprint).isNone
