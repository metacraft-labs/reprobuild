## Edge cases of the two-phase memo store and the `$WORKSPACE` path markers
## (`memo_store.nim` and `workspace_paths.nim`):
##
## * the PathSet blob is canonical (sorted AND de-duplicated) and refuses a
##   duplicate entry or trailing bytes;
## * the strong fingerprint covers the PathSet digest and length-frames
##   every identity;
## * memo entry versions: a v1 entry (no attestation) and a v3 entry (stated
##   level, no source) still decode; this build's own version is not "newer";
##   an issuer signature of exactly 128 bytes is accepted, 129 is not;
## * the on-disk store: first writer wins unless `replace`, a file whose weak
##   OR strong fingerprint disagrees with its name is not served, and the
##   advertisement set carries the PathSet digest;
## * the advertisement key of a weak fingerprint is domain-separated from the
##   plain content digest of the same 32 bytes;
## * `$WORKSPACE` rebasing refuses a `..` part (and only that), a sibling
##   sharing the root's string prefix is not inside the workspace, the most
##   specific root spelling wins, the root is not its own ancestor, and
##   `$WORKSPACEX` is not a marker.
##
## No mocks: pure codecs and real files in a fresh temp dir. Imports only the
## memo/workspace submodules so it compiles without the engine.

import std/[options, os, strutils, tempfiles, unittest]

import repro_peer_cache/types
import repro_peer_cache/memo_store
import repro_peer_cache/workspace_paths

proc digestN(seed: byte): BlobDigest =
  var raw: array[32, byte]
  for i in 0 ..< 32:
    raw[i] = byte((int(seed) * 17 + i * 3 + 1) and 0xff)
  blobDigestFromBytes(raw)

proc putU16(dst: var seq[byte]; v: uint16) =
  dst.add(byte(v and 0xff))
  dst.add(byte((v shr 8) and 0xff))

proc putU32(dst: var seq[byte]; v: uint32) =
  for shift in countup(0, 24, 8):
    dst.add(byte((v shr uint32(shift)) and 0xff'u32))

proc putDigest(dst: var seq[byte]; d: BlobDigest) =
  for b in bytes(d):
    dst.add(b)

proc pathSetBytes(entries: openArray[string]): seq[byte] =
  ## A hand-built current-version PathSet blob, entries in the order given
  ## (the documented shape: "RPPS" u16 version u32 count {u32 len, bytes}*).
  for ch in "RPPS":
    result.add(byte(ord(ch)))
  result.putU16(PathSetVersion)
  result.putU32(uint32(entries.len))
  for e in entries:
    result.putU32(uint32(e.len))
    for ch in e:
      result.add(byte(ord(ch)))

proc entryFor(weak: BlobDigest; seed: byte;
              outputs: seq[BlobDigest] = @[]): MemoEntry =
  let psd = digestOf(encodePeerPathSet(@["$WORKSPACE/in-" & $seed & ".c"]))
  MemoEntry(weakFingerprint: weak, pathSetDigest: psd,
    strongFingerprint: twoPhaseStrongFingerprint(weak, psd, @["id-" & $seed]),
    recordBytes: @[seed, 1'u8, 2, 3],
    outputDigests: outputs,
    issuerHostId: peerIdFromBytes(bytes(digestN(seed + 90))),
    issuerLeafDer: @[0x30'u8, 0x03, 0x02, 0x01, seed],
    issuedAtUnix: 1_700_000_000'i64 + int64(seed),
    issuerSignature: @[seed, 7'u8, 7, 7],
    evidenceLevel: elComplete, evidenceSource: MonitoredEvidence)

proc writeBytes(path: string; data: seq[byte]) =
  var text = newString(data.len)
  for i, b in data:
    text[i] = char(b)
  writeFile(path, text)

proc entryFile(root: string; weak, strong: BlobDigest): string =
  ## The documented layout: `<root>/v1/<weakHex>/<strongHex>.rpme`.
  root / "v1" / $weak / ($strong & ".rpme")

suite "peer-cache memo store edges: PathSet blob":

  test "canonicalPathSet sorts and drops a repeated path":
    check canonicalPathSet(@["b", "a", "b", "a"]) == @["a", "b"]
    check encodePeerPathSet(@["x", "x", "y"]) == encodePeerPathSet(@["y", "x"])
    check digestOf(encodePeerPathSet(@["x", "x"])) ==
      digestOf(encodePeerPathSet(@["x"]))
    check decodePeerPathSet(encodePeerPathSet(@["q", "p", "q"])) ==
      @["p", "q"]

  test "a PathSet blob listing the same path twice is refused":
    # Sorted but not de-duplicated: a second encoding of one observation.
    let raw = pathSetBytes(@["a", "a"])
    var refused = false
    try:
      discard decodePeerPathSet(raw)
    except PeerMemoStoreError as err:
      refused = true
      check "not canonical" in err.msg
    check refused
    # Positive control: the same hand-built shape without the repeat decodes.
    check decodePeerPathSet(pathSetBytes(@["a", "b"])) == @["a", "b"]

  test "a PathSet blob with trailing bytes is refused":
    var raw = encodePeerPathSet(@["$WORKSPACE/a.c", "$WORKSPACE/b.c"])
    check decodePeerPathSet(raw) == @["$WORKSPACE/a.c", "$WORKSPACE/b.c"]
    raw.add(0'u8)
    var refused = false
    try:
      discard decodePeerPathSet(raw)
    except PeerMemoStoreError as err:
      refused = true
      check "trailing" in err.msg
    check refused

suite "peer-cache memo store edges: strong fingerprint":

  test "the strong fingerprint changes with the PathSet digest alone":
    let weak = digestN(1)
    let ids = @["content-a", "absent"]
    let psA = digestOf(encodePeerPathSet(@["$WORKSPACE/a"]))
    let psB = digestOf(encodePeerPathSet(@["$WORKSPACE/b"]))
    check twoPhaseStrongFingerprint(weak, psA, ids) ==
      twoPhaseStrongFingerprint(weak, psA, ids)
    check twoPhaseStrongFingerprint(weak, psA, ids) !=
      twoPhaseStrongFingerprint(weak, psB, ids)

  test "identity boundaries are length framed in the strong fingerprint":
    let weak = digestN(2)
    let psd = digestN(3)
    check twoPhaseStrongFingerprint(weak, psd, @["ab", "c"]) !=
      twoPhaseStrongFingerprint(weak, psd, @["a", "bc"])
    check twoPhaseStrongFingerprint(weak, psd, @["", "xy"]) !=
      twoPhaseStrongFingerprint(weak, psd, @["xy", ""])

suite "peer-cache memo store edges: entry versions":

  test "this build's own entry version is not reported as a newer format":
    let encoded = encodeMemoEntry(entryFor(digestN(4), 4))
    let own = memoEntryIsNewerFormat(encoded)
    check own.version == MemoEntryVersion
    check not own.newer
    var future = encoded
    future[4] = byte((MemoEntryVersion + 1) and 0xff)
    future[5] = byte((MemoEntryVersion + 1) shr 8)
    let next = memoEntryIsNewerFormat(future)
    check next.newer
    check next.version == MemoEntryVersion + 1

  test "an issuer signature of exactly 128 bytes decodes and 129 does not":
    var entry = entryFor(digestN(5), 5)
    entry.issuerSignature = newSeq[byte](128)
    for i in 0 ..< 128:
      entry.issuerSignature[i] = byte(i + 1)
    let decoded = decodeMemoEntry(encodeMemoEntry(entry))
    check decoded.issuerSignature == entry.issuerSignature
    entry.issuerSignature.add(0xaa'u8)
    expect PeerMemoStoreError:
      discard decodeMemoEntry(encodeMemoEntry(entry))

  test "a v3 memo entry with a stated level and no source round-trips":
    var entry = entryFor(digestN(6), 6, @[digestN(60)])
    entry.evidenceSource = UnstatedEvidence
    let encoded = encodeMemoEntry(entry)
    check encoded[4] == 3'u8 and encoded[5] == 0'u8
    var decoded = decodeMemoEntry(encoded)
    check decoded.formatVersion == 3'u16
    check decoded.evidenceLevel == elComplete
    check decoded.evidenceSource.kind == eskUnstated
    check decoded.issuerSignature == entry.issuerSignature
    decoded.formatVersion = 0
    check decoded == entry
    check encodeMemoEntry(decoded) == encoded

  test "a version-1 memo entry without an attestation still decodes":
    # v1 is the v2 layout without the issuer attestation that v2 appends.
    let weak = digestN(7)
    let psd = digestN(8)
    let strong = digestN(9)
    let record = @[5'u8, 4, 3, 2, 1]
    let outputs = @[digestN(10), digestN(11)]
    var raw: seq[byte] = @[]
    for ch in "RPME":
      raw.add(byte(ord(ch)))
    raw.putU16(1'u16)
    raw.putDigest(weak)
    raw.putDigest(psd)
    raw.putDigest(strong)
    raw.putU32(uint32(record.len))
    raw.add(record)
    raw.putU32(uint32(outputs.len))
    for d in outputs:
      raw.putDigest(d)
    let decoded = decodeMemoEntry(raw)
    check decoded.formatVersion == 1'u16
    check decoded.weakFingerprint == weak
    check decoded.pathSetDigest == psd
    check decoded.strongFingerprint == strong
    check decoded.recordBytes == record
    check decoded.outputDigests == outputs
    check decoded.issuerLeafDer.len == 0
    check decoded.issuerSignature.len == 0
    check decoded.evidenceLevel == elUnstated
    check not memoEntryIsNewerFormat(raw).newer

suite "peer-cache memo store edges: on-disk store":

  test "a second write for a selector is refused unless replace is asked":
    let root = createTempDir("memo-edges-replace-", "")
    defer: removeDir(root)
    let memo = openPeerMemoStore(root)
    let weak = digestN(20)
    let first = entryFor(weak, 21)
    var second = first
    second.recordBytes = @[0xee'u8]
    second.issuedAtUnix = first.issuedAtUnix + 60
    check memo.writeMemoEntry(first)
    check not memo.writeMemoEntry(second)
    check memo.readMemoEntryBytes(weak, first.strongFingerprint).get() ==
      encodeMemoEntry(first)
    check memo.writeMemoEntry(second, replace = true)
    check memo.readMemoEntryBytes(weak, first.strongFingerprint).get() ==
      encodeMemoEntry(second)

  test "a file whose strong fingerprint disagrees with its name is not served":
    let root = createTempDir("memo-edges-strong-name-", "")
    defer: removeDir(root)
    let memo = openPeerMemoStore(root)
    let weak = digestN(22)
    let named = entryFor(weak, 23)
    let other = entryFor(weak, 24) # same weak, different strong
    require named.strongFingerprint != other.strongFingerprint
    check memo.writeMemoEntry(named)
    let path = entryFile(root, weak, named.strongFingerprint)
    require fileExists(path)
    writeBytes(path, encodeMemoEntry(other))
    check memo.readMemoEntryBytes(weak, named.strongFingerprint).isNone
    check memo.readMemoEntry(weak, named.strongFingerprint).isNone

  test "a file whose weak fingerprint disagrees with its directory is not served":
    let root = createTempDir("memo-edges-weak-name-", "")
    defer: removeDir(root)
    let memo = openPeerMemoStore(root)
    let elsewhere = entryFor(digestN(25), 26)
    let dirWeak = digestN(27)
    require dirWeak != elsewhere.weakFingerprint
    let path = entryFile(root, dirWeak, elsewhere.strongFingerprint)
    createDir(path.parentDir)
    writeBytes(path, encodeMemoEntry(elsewhere))
    check memo.readMemoEntryBytes(dirWeak, elsewhere.strongFingerprint).isNone
    # Positive control: under its own name the same entry is served.
    check memo.writeMemoEntry(elsewhere)
    check memo.readMemoEntryBytes(elsewhere.weakFingerprint,
      elsewhere.strongFingerprint).isSome

  test "the advertisement set carries an entry's PathSet digest":
    let root = createTempDir("memo-edges-advert-", "")
    defer: removeDir(root)
    let memo = openPeerMemoStore(root)
    let weak = digestN(28)
    let entry = entryFor(weak, 29) # no outputs: only the memo key and PathSet
    check memo.writeMemoEntry(entry)
    let keys = memo.advertisedKeys()
    check memoAdvertKey(weak) in keys
    check entry.pathSetDigest in keys
    check keys.len == 2

  test "the advertisement key is domain-separated from the bare digest":
    for seed in [30'u8, 31, 32]:
      let weak = digestN(seed)
      let key = memoAdvertKey(weak)
      # Not the plain content digest of the fingerprint's 32 bytes: that is
      # what a CAS blob holding those bytes would be advertised as.
      check key != digestOf(bytes(weak))
      check key != weak
      check key == memoAdvertKey(weak)

suite "peer-cache workspace path edges":

  test "a dot-dot part escaping the workspace is refused, a triple dot is a name":
    let root = createTempDir("ws-edges-dotdot-", "")
    defer: removeDir(root)
    expect WorkspacePathError:
      discard rebaseWorkspacePath("$WORKSPACE/../outside", root)
    expect WorkspacePathError:
      discard rebaseWorkspacePath("$WORKSPACE/src/../../outside", root)
    check rebaseWorkspacePath("$WORKSPACE/.../x", root) ==
      normalizedPath(normalizedPath(absolutePath(root)) / "..." / "x")

  test "a sibling sharing the root's string prefix is not inside the workspace":
    let base = createTempDir("ws-edges-prefix-", "")
    defer: removeDir(base)
    let root = base / "ws"
    let sibling = base / "ws-other"
    createDir(root)
    createDir(sibling)
    check normalizeWorkspacePath(sibling / "x.c", root) == sibling / "x.c"
    check normalizeWorkspacePath(root & "x.c", root) == root & "x.c"
    check normalizeWorkspacePath(root / "x.c", root) == "$WORKSPACE/x.c"

  test "a path under the longer of two nested root spellings uses that spelling":
    # The configured root is a symlink INSIDE its own target, so its resolved
    # spelling is a proper prefix of the configured one; the most specific
    # (longest) spelling must win.
    let base = expandFilename(createTempDir("ws-edges-spelling-", ""))
    let real = base / "a"
    let link = real / "b" / "link"
    defer:
      if symlinkExists(link):
        removeFile(link) # never let the directory walk follow the loop
      removeDir(base)
    createDir(real / "b")
    createSymlink(real, link)
    require expandFilename(link) == real
    check normalizeWorkspacePath(link / "x.c", link) == "$WORKSPACE/x.c"
    check normalizeWorkspacePath(real / "y.c", link) == "$WORKSPACE/y.c"

  test "the workspace root is not its own proper ancestor":
    let base = createTempDir("ws-edges-ancestor-", "")
    defer: removeDir(base)
    let root = base / "ws"
    createDir(root)
    check not isWorkspaceAncestor(root, root)
    check not isWorkspaceAncestor(root & "/", root)
    check isWorkspaceAncestor(base, root)

  test "a marker-prefixed name that is not the marker is left alone":
    let root = createTempDir("ws-edges-marker-", "")
    defer: removeDir(root)
    check not isWorkspaceMarked("$WORKSPACEX/a")
    check not isWorkspaceMarked("$WORKSPACE_OTHER")
    check isWorkspaceMarked("$WORKSPACE")
    check isWorkspaceMarked("$WORKSPACE/a")
    check rebaseWorkspacePath("$WORKSPACEX/a", root) == "$WORKSPACEX/a"
    check rebaseWorkspacePath("$WORKSPACEX/a", "") == "$WORKSPACEX/a"
