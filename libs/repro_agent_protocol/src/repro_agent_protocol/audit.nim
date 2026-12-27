## The hash-chained, append-only audit log (spec §"Audit").
##
## Each record names the digest of the one before it, so removing,
## reordering or editing any record breaks verification at that point. The
## host appends a record BEFORE making the decision's effect visible
## (I-AGT-6), and, when the log has a file, the record is on disk before
## `append` returns.
##
## Appends to a file are serialised across processes: each holds an
## exclusive lock (`<log>.lock`) from reading the last record to the
## durable write of the new one, and first takes in whatever another
## writer appended since, so two writers of one log never chain to the
## same `prevDigest`.
##
## A record that only takes authority away (a revocation, a cancellation,
## a suspension, the voiding of approvals) never holds its action back
## (I-AGT-6): `appendWithdrawal` may use the disk reserve that ordinary
## records may not, and when even that cannot be written the record is
## OWED, kept in order and written before anything else. While a record is
## owed, every ordinary `append` refuses, so the host serves no request
## that has an effect until the log has caught up.

import std/os

import cbor

import repro_core/file_lock

when defined(posix):
  import std/posix
else:
  proc getDiskFreeSpaceExW(dir: WideCString; available, total,
                           free: ptr uint64): int32
    {.stdcall, dynlib: "kernel32", importc: "GetDiskFreeSpaceExW".}

const DefaultAuditReserveBytes* = 1'i64 shl 20
  ## Room kept for withdrawals' and crash recovery's records: thousands of
  ## records, against a volume that is otherwise full.

import ./[types, canonical]

type
  AuditRecord* = object
    seq*: uint64
    prevDigest*: Digest32
    time*: int64
    sessionId*: string
    provider*: string
    family*: string
    kind*: string
    decision*: string
      ## `allowed`, `refused`, or an event name (`grant`, `revoke`,
      ## `approve`, `reject`, `consume`, `cancel`, `suspend`, `recover`,
      ## `result`).
    reason*: string
    planId*: string     ## hex, or ""
    intentId*: string   ## hex, or ""
    approvalId*: string
    grant*: string
    resultDigest*: string ## hex, or ""

  AuditLog* = ref object
    records*: seq[AuditRecord]
    digests: seq[Digest32]
    path: string ## "" for an in-memory log
    consumed: int ## bytes of the file already in `records`
    reserveBytes*: int64
      ## Free space on the log's volume that only withdrawals and crash
      ## recovery may use. An ordinary record that would eat into it is
      ## refused `bounds-exceeded`.
    freeSpace*: proc (dir: string): int64 {.gcsafe.}
      ## The bytes available on the volume holding `dir`; tests replace it
      ## to stand in for a full disk.
    owed: seq[AuditRecord]
      ## Withdrawals that took effect but could not be written yet, oldest
      ## first.

  ReserveExceeded = object of IOError

proc encodeRecord*(r: AuditRecord): seq[byte] =
  encodeDeterministic(cMap([
    tp("seq", cUInt(r.seq)),
    tp("prev", cDigest(r.prevDigest)),
    tp("time", cUInt(uint64(max(r.time, 0)))),
    tp("session", cText(r.sessionId)),
    tp("provider", cText(r.provider)),
    tp("family", cText(r.family)),
    tp("kind", cText(r.kind)),
    tp("decision", cText(r.decision)),
    tp("reason", cText(r.reason)),
    tp("plan", cText(r.planId)),
    tp("intent", cText(r.intentId)),
    tp("approval", cText(r.approvalId)),
    tp("grant", cText(r.grant)),
    tp("result", cText(r.resultDigest))]))

proc decodeAuditRecord*(bytes: openArray[byte]): AuditRecord =
  let v = canonical.decodeRecord(bytes)
  v.requireOnlyKeys(["seq", "prev", "time", "session", "provider", "family",
                     "kind", "decision", "reason", "plan", "intent",
                     "approval", "grant", "result"])
  template t(k: string): string = asText(v.field(k), "audit " & k)
  result.seq = asUInt(v.field("seq"), "audit seq")
  result.prevDigest = asDigest(v.field("prev"), "audit prev")
  result.time = int64(asUInt(v.field("time"), "audit time"))
  result.sessionId = t("session")
  result.provider = t("provider")
  result.family = t("family")
  result.kind = t("kind")
  result.decision = t("decision")
  result.reason = t("reason")
  result.planId = t("plan")
  result.intentId = t("intent")
  result.approvalId = t("approval")
  result.grant = t("grant")
  result.resultDigest = t("result")

proc recordDigest*(r: AuditRecord): Digest32 =
  id(AuditContext, encodeRecord(r))

proc head*(log: AuditLog): Digest32 =
  if log.digests.len > 0: log.digests[^1] else: default(Digest32)

proc catchUp(log: AuditLog) =
  ## Take in the records appended to the file beyond what `log` holds,
  ## verifying that they continue its chain. A file that does not verify
  ## is refused (`audit-corrupt`): the host must not extend a broken chain.
  if log.path.len == 0 or not fileExists(log.path):
    return
  # Only what lies beyond the records already held is read.
  let size = int(getFileSize(log.path))
  if size < log.consumed:
    refuse(arAuditCorrupt, "the log is shorter than the records held")
  if size == log.consumed:
    return
  var data = newString(log.consumed)
  block:
    let f = open(log.path, fmRead)
    try:
      f.setFilePos(log.consumed)
      data.add f.readAll()
    finally:
      f.close()
  var pos = log.consumed
  var prev = log.head
  while pos < data.len:
    if pos + 4 > data.len:
      refuse(arAuditCorrupt, "truncated frame header")
    let n = (uint32(ord(data[pos])) shl 24) or
            (uint32(ord(data[pos + 1])) shl 16) or
            (uint32(ord(data[pos + 2])) shl 8) or uint32(ord(data[pos + 3]))
    pos += 4
    if int(n) > data.len - pos:
      refuse(arAuditCorrupt, "truncated record")
    let rec =
      try: decodeAuditRecord(data[pos ..< pos + int(n)].toBytes)
      except AgentRefusal as e: refuse(arAuditCorrupt, e.msg)
    pos += int(n)
    if rec.seq != uint64(log.records.len) or rec.prevDigest != prev:
      refuse(arAuditCorrupt, "chain broken at record " & $log.records.len)
    prev = recordDigest(rec)
    log.records.add rec
    log.digests.add prev
    log.consumed = pos

proc lockPath(log: AuditLog): string = log.path & ".lock"

proc volumeFreeBytes*(dir: string): int64 {.gcsafe.} =
  ## The bytes an unprivileged writer can still use on `dir`'s volume;
  ## `high(int64)` when the platform cannot say.
  when defined(posix):
    var st: Statvfs
    if statvfs(dir.cstring, st) != 0:
      return high(int64)
    int64(st.f_bavail) * int64(st.f_frsize)
  else:
    var available, total, free: uint64
    if getDiskFreeSpaceExW(newWideCString(dir), addr available, addr total,
                           addr free) == 0:
      return high(int64)
    int64(min(available, uint64(high(int64))))

proc newAuditLog*(path = ""): AuditLog =
  ## A log, empty or loaded from `path` (`audit-corrupt` when it does not
  ## verify).
  result = AuditLog(path: path, reserveBytes: DefaultAuditReserveBytes,
                    freeSpace: volumeFreeBytes)
  if path.len > 0 and fileExists(path):
    var lock = acquireExclusiveFileLock(result.lockPath)
    try:
      result.catchUp()
    finally:
      releaseExclusiveFileLock(lock)

proc writeDurably(path, data: string) =
  ## Append `data` to `path`. On POSIX it returns once `fsync` has
  ## succeeded on the file, which is stable storage as far as the kernel
  ## promises: macOS `fsync` does not flush the drive's cache (that is
  ## `F_FULLFSYNC`), and the parent directory is not synced, so a newly
  ## created log's directory entry is not yet durable. Elsewhere (Windows)
  ## it only flushes the runtime's buffer to the OS. A write that fails
  ## part-way (a full disk) is cut back off on POSIX, so the file never
  ## ends in a torn frame.
  when defined(posix):
    let fd = posix.open(path.cstring, O_WRONLY or O_APPEND or O_CREAT or
                        O_CLOEXEC, Mode(0o600))
    if fd < 0:
      raise newException(IOError, "open " & path & ": " & $strerror(errno))
    try:
      var st: Stat
      if fstat(fd, st) != 0:
        raise newException(IOError, "fstat " & path & ": " & $strerror(errno))
      let before = st.st_size
      var off = 0
      while off < data.len:
        let n = posix.write(fd, unsafeAddr data[off], data.len - off)
        if n < 0:
          if errno == EINTR: continue
          let why = $strerror(errno)
          discard ftruncate(fd, before)
          raise newException(IOError, "write " & path & ": " & why)
        off += n
      if fsync(fd) != 0:
        let why = $strerror(errno)
        discard ftruncate(fd, before)
        raise newException(IOError, "fsync " & path & ": " & why)
    finally:
      discard posix.close(fd)
  else:
    let f = open(path, fmAppend)
    try:
      f.write(data)
      f.flushFile()
    finally:
      f.close()

proc writeRecord(log: AuditLog; r: AuditRecord; useReserve: bool): uint64 =
  ## Chain `r` to the log's head and write it. Raises `ReserveExceeded`
  ## when an ordinary record would use the reserve, and IOError when the
  ## volume cannot take it at all.
  var rec = r
  var bytes: seq[byte]
  if log.path.len > 0:
    createDir(log.path.parentDir)
    var lock = acquireExclusiveFileLock(log.lockPath)
    try:
      log.catchUp()
      rec.seq = uint64(log.records.len)
      rec.prevDigest = log.head
      bytes = encodeRecord(rec)
      let n = uint32(bytes.len)
      var data = newStringOfCap(4 + bytes.len)
      data.add char((n shr 24) and 0xff)
      data.add char((n shr 16) and 0xff)
      data.add char((n shr 8) and 0xff)
      data.add char(n and 0xff)
      data.add bytes.toStr
      let free =
        if log.freeSpace.isNil: high(int64)
        else: log.freeSpace(log.path.parentDir)
      if free < int64(data.len):
        raise newException(IOError, "the audit log's volume is full")
      if not useReserve and free - int64(data.len) < log.reserveBytes:
        raise newException(ReserveExceeded,
          "the audit log's volume is down to its reserve")
      writeDurably(log.path, data)
      log.consumed += data.len
    finally:
      releaseExclusiveFileLock(lock)
  else:
    rec.seq = uint64(log.records.len)
    rec.prevDigest = log.head
    bytes = encodeRecord(rec)
  log.records.add rec
  log.digests.add id(AuditContext, bytes)
  rec.seq

proc owes*(log: AuditLog): bool = log.owed.len > 0
  ## Whether a withdrawal took effect that the log does not hold yet.

proc flushOwed*(log: AuditLog): bool =
  ## Write the owed withdrawals, oldest first; whether none is left.
  while log.owed.len > 0:
    try:
      discard log.writeRecord(log.owed[0], useReserve = true)
    except CatchableError:
      # Any failure, a torn or corrupt log (`audit-corrupt`) included,
      # keeps the withdrawal owed; it never holds the action back.
      return false
    log.owed.delete(0)
  true

proc append*(log: AuditLog; r: AuditRecord): uint64 =
  ## Append `r` (its `seq` and `prevDigest` are assigned here) and return
  ## its sequence number. With a file, the record is durable before
  ## returning, and the whole step, from reading the last record to that
  ## write, holds the log's lock. Refuses `bounds-exceeded` while a
  ## withdrawal is owed or when the record would use the reserve.
  if not log.flushOwed():
    refuse(arBoundsExceeded, "an earlier withdrawal of authority is not " &
      "in the audit log yet, and nothing with an effect is served until it is")
  var reserveHit = ""
  try:
    result = log.writeRecord(r, useReserve = false)
  except ReserveExceeded as e:
    reserveHit = e.msg
  if reserveHit.len > 0:
    refuse(arBoundsExceeded, reserveHit)

proc appendWithdrawal*(log: AuditLog; r: AuditRecord): bool =
  ## Append a record of an action that only takes authority away. It may
  ## use the reserve, and it never fails: when it cannot be written, for
  ## any reason (a full volume, a torn or corrupt log), it is owed
  ## (`owes`), and the action takes effect all the same. Whether it was
  ## written now.
  if log.flushOwed():
    try:
      discard log.writeRecord(r, useReserve = true)
      return true
    except CatchableError:
      discard # owed below, whatever the failure (`audit-corrupt` included)
  log.owed.add r
  false

proc verify*(records: seq[AuditRecord]): int =
  ## Index of the first record that breaks the chain, or -1 when the whole
  ## sequence verifies.
  var prev: Digest32
  for i, r in records:
    if r.seq != uint64(i) or r.prevDigest != prev:
      return i
    prev = recordDigest(r)
  -1

proc verify*(log: AuditLog): bool = verify(log.records) == -1
