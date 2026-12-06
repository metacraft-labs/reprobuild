## A declared credential file is bound by its presence, never its content.
##
## A Nix user configuration commonly `!include`s a file of access tokens.
## Read by the realisation like any other input, its bytes were bound: the
## published key held a BLAKE3 digest of the token and the local key an
## XXH3 hash of it. So two hosts whose tokens differ never shared a record,
## and two records with one digest showed that their hosts held one token.
## A configuration root may now declare credential files
## (`LogicalRoot.credentials`); a read or probe of one is identified by what
## kind of entry is there and nothing else, in both keys.
##
## What is pinned, each against the falsifier named in its case:
##
##   * PUBLISHED IDENTITY: two roots at different paths whose token files
##     differ give one read identity, the constant presence identity, and
##     it holds nothing of the token. Falsifier: the same roots WITHOUT the
##     declaration identify the two files by content, and they differ.
##   * NOTHING BUT PRESENCE: the executable bit and a link's target text
##     move neither the read nor the probe identity; absence, and a link
##     that does not resolve, do.
##   * ONLY WHAT IS DECLARED: a sibling configuration file under the same
##     root, and the same file name under a root that does not declare it,
##     are still identified by content.
##   * LOCAL RECORD, every policy: the token changing (size and time moving)
##     is still a hit, through the full lookup and through the metadata-only
##     one; the file going away, appearing where it was absent, or becoming
##     a directory is a miss. A directory or a dangling link at the
##     credential's path is a hit while it stays so (no perpetual miss).
##     Falsifier: the same record without the declaration misses on the
##     token change.
##   * THE CONTENT RE-CHECKS (`inputContentStillRecorded`,
##     `hashedInputContentChanged`) take a credential by presence too: a
##     re-minted token passes, a removed one does not.
##   * NO DIGEST STORED: no file of the local action cache holds the token's
##     bytes, its content hash (as bytes, decimal or hex) or its published
##     digest.
##
## MOCK POLICY -- NO MOCKS: real files in a scratch directory, the real
## identity functions and the real local action cache and CAS.

import std/[os, strutils, tables, tempfiles, unittest]

import repro_hash
import repro_local_store
import repro_local_store/portable_fingerprint
import repro_test_support/reasoned_skip

proc weakFor(text: string): ContentDigest =
  var payload = newSeq[byte](text.len)
  for i, ch in text:
    payload[i] = byte(ord(ch))
  blake3DomainDigest(payload, hdActionFingerprint)

proc userRoot(dir: string; credentials: seq[string] = @[]): LogicalRoot =
  LogicalRoot(label: "nix-user-config.0", path: dir, kind: lrkTracked,
    credentials: credentials)

const Declared = @["access-tokens.conf"]

proc bytesOf(value: uint64): string =
  ## `value`'s eight bytes, little-endian, as the record frame writes them.
  result = newString(8)
  for i in 0 ..< 8:
    result[i] = char((value shr (8 * i)) and 0xff)

proc filesUnder(dir: string): seq[string] =
  for path in walkDirRec(dir):
    result.add(path)

proc localHashOf(text: string): uint64 =
  ## The local content hash of a file holding `text`, computed without
  ## reading any file (so nothing is memoized in a content table).
  var payload = newSeq[byte](text.len)
  for i, ch in text:
    payload[i] = byte(ord(ch))
  localHash(payload).value

proc presence(path: string): uint64 =
  credentialMetadata(path).sizeBytes

suite "a declared credential is identified by presence":
  var root = ""
  setup:
    root = createTempDir("repro-t-credential-", "")
    for host in ["a", "b"]:
      createDir(root / host / "nix")
      writeFile(root / host / "nix" / "nix.conf", "log-lines = 30\n")
    writeFile(root / "a" / "nix" / "access-tokens.conf",
      "access-tokens = github.com=ghp_tokenOfHostA\n")
    writeFile(root / "b" / "nix" / "access-tokens.conf",
      "access-tokens = github.com=ghp_theTokenOfHostB_longer\n")
  teardown:
    removeDir(root)

  test "two hosts whose tokens differ agree, and nothing of the token " &
      "is in the identity":
    let a = root / "a" / "nix"
    let b = root / "b" / "nix"
    let here = readIdentity([userRoot(a, Declared)], a / "access-tokens.conf")
    let there = readIdentity([userRoot(b, Declared)], b / "access-tokens.conf")
    check here == there
    check here == "file:" & credentialPresentDigest()
    check fileContentHex(a / "access-tokens.conf") notin here
    # The falsifier: undeclared, the two are told apart by content.
    let hereByContent = readIdentity([userRoot(a)], a / "access-tokens.conf")
    let thereByContent = readIdentity([userRoot(b)], b / "access-tokens.conf")
    check hereByContent != thereByContent
    check fileContentHex(a / "access-tokens.conf") in hereByContent
    # The capture the recorder hands over is not consulted for a credential.
    var captured = initTable[string, string]()
    captured[a / "access-tokens.conf"] = fileContentHex(a / "access-tokens.conf")
    check readIdentity([userRoot(a, Declared)], a / "access-tokens.conf",
      captured) == here
    check probeIdentity([userRoot(a, Declared)], a / "access-tokens.conf") ==
      "file"

  test "the mode and a link's target are not part of it; presence is":
    when not defined(posix):
      skip("[platform N/A] links and the executable bit are POSIX facts")
    else:
      let a = root / "a" / "nix"
      let roots = [userRoot(a, Declared)]
      let token = a / "access-tokens.conf"
      let present = readIdentity(roots, token)
      setFilePermissions(token, {fpUserRead, fpUserWrite, fpUserExec})
      check readIdentity(roots, token) == present
      check probeIdentity(roots, token) == "file"
      # A secrets manager keeps the token elsewhere and links to it.
      createDir(root / "run" / "agenix")
      moveFile(token, root / "run" / "agenix" / "token")
      createSymlink(root / "run" / "agenix" / "token", token)
      check readIdentity(roots, token) == present
      check probeIdentity(roots, token) == "file"
      # The link left dangling: nothing usable is there.
      removeFile(root / "run" / "agenix" / "token")
      check readIdentity(roots, token) == "absent"
      check probeIdentity(roots, token) == "absent"
      removeFile(token)
      check readIdentity(roots, token) == "absent"
      check present != "absent"

  test "only a declared path is a credential":
    let a = root / "a" / "nix"
    let b = root / "b" / "nix"
    writeFile(b / "nix.conf", "log-lines = 31\n")
    # A sibling under the declaring root is still bound by content.
    check readIdentity([userRoot(a, Declared)], a / "nix.conf") !=
      readIdentity([userRoot(b, Declared)], b / "nix.conf")
    # The same name under a root that declares nothing, while another root
    # declares it: still by content.
    let other = LogicalRoot(label: "elsewhere", path: root / "elsewhere",
      kind: lrkTracked, credentials: Declared)
    check readIdentity([userRoot(a), other], a / "access-tokens.conf") ==
      readIdentity([userRoot(a)], a / "access-tokens.conf")
    check not isDeclaredCredential([userRoot(a), other],
      a / "access-tokens.conf")
    check isDeclaredCredential([userRoot(a, Declared)],
      a / "access-tokens.conf")
    # A declaration spelled with a leading or trailing separator is the
    # same relative path.
    check isDeclaredCredential([userRoot(a, @["/access-tokens.conf"])],
      a / "access-tokens.conf")

suite "the local record keeps a declared credential by presence":
  var root = ""
  setup:
    root = createTempDir("repro-t-credential-local-", "")
    writeFile(root / "access-tokens.conf",
      "access-tokens = github.com=ghp_firstToken\n")
  teardown:
    removeDir(root)

  proc tokenChangeIsAHit(policy: FileFingerprintPolicy;
                         declared: bool): bool =
    let token = root / "access-tokens.conf"
    let cacheRoot = root / ("cache-" & $policy & "-" & $declared)
    var cache = openActionCache(cacheRoot, attachShm = false)
    defer: cache.closeShmTier()
    let cas = openLocalCas(root / "cas")
    let weak = weakFor("credential.local." & $policy & "." & $declared)
    let credentials = if declared: @[token] else: @[]
    let record = cache.recordActionResult(cas, weak, policy, [token], [],
      credentialInputs = credentials)
    if declared:
      doAssert record.inputs[0].metadata.kind == ffkCredential
    doAssert cache.lookupActionResult(cas, weak, policy).status == aclHit
    # A re-minted token: another length, written later.
    sleep(20)
    writeFile(token, "access-tokens = github.com=ghp_theSecondToken_longer\n")
    cache.lookupActionResult(cas, weak, policy).status == aclHit

  for policy in [ffpChecksum, ffpHybrid, ffpTimestamp]:
    test "a re-minted token is still a hit, " & $policy:
      check tokenChangeIsAHit(policy, declared = true)

    test "the falsifier: undeclared, a re-minted token misses, " & $policy:
      check not tokenChangeIsAHit(policy, declared = false)

    test "the token going away, or appearing, is a miss, " & $policy:
      let token = root / "access-tokens.conf"
      var cache = openActionCache(root / "cache", attachShm = false)
      defer: cache.closeShmTier()
      let cas = openLocalCas(root / "cas")
      let weak = weakFor("credential.presence." & $policy)
      discard cache.recordActionResult(cas, weak, policy, [token], [],
        credentialInputs = [token])
      removeFile(token)
      check cache.lookupActionResult(cas, weak, policy).status != aclHit
      let absentWeak = weakFor("credential.absence." & $policy)
      let absent = cache.recordActionResult(cas, absentWeak, policy, [token],
        [], credentialInputs = [token])
      check absent.inputs[0].metadata.kind == ffkCredential
      check absent.inputs[0].metadata.sizeBytes == uint64(ord(cpAbsent))
      check cache.lookupActionResult(cas, absentWeak, policy).status == aclHit
      writeFile(token, "access-tokens = github.com=ghp_new\n")
      check cache.lookupActionResult(cas, absentWeak, policy).status != aclHit

    test "the metadata-only lookup takes it by presence, " & $policy:
      if policy == ffpChecksum:
        # The metadata-only path serves timestamp and hybrid records only.
        check true
      else:
        let token = root / "access-tokens.conf"
        var cache = openActionCache(root / "cache-hot", attachShm = false)
        defer: cache.closeShmTier()
        let cas = openLocalCas(root / "cas")
        let weak = weakFor("credential.hot." & $policy)
        discard cache.recordActionResult(cas, weak, policy, [token], [],
          storeOutputBlobs = false, credentialInputs = [token])
        var metadata = initFileMetadataCache()
        template hot(): ActionCacheLookupStatus =
          cache.lookupActionResult(cas, weak, policy, verifyOutputBlobs = false,
            allowMetadataOnlyHit = true, metadataCache = addr metadata).status
        check hot() == aclHit
        sleep(20)
        writeFile(token, "access-tokens = github.com=ghp_reMinted_longerOne\n")
        metadata = initFileMetadataCache()
        check hot() == aclHit
        removeFile(token)
        metadata = initFileMetadataCache()
        check hot() != aclHit

    test "a directory or a dangling link there stays a hit, " & $policy:
      when not defined(posix):
        skip("[platform N/A] a dangling link is a POSIX fact")
      else:
        let token = root / "access-tokens.conf"
        var cache = openActionCache(root / "cache-odd", attachShm = false)
        defer: cache.closeShmTier()
        let cas = openLocalCas(root / "cas")
        removeFile(token)
        createDir(token)
        let dirWeak = weakFor("credential.dir." & $policy)
        discard cache.recordActionResult(cas, dirWeak, policy, [token], [],
          credentialInputs = [token])
        check presence(token) == uint64(ord(cpDirectory))
        check cache.lookupActionResult(cas, dirWeak, policy).status == aclHit
        removeDir(token)
        writeFile(token, "access-tokens = github.com=ghp_back\n")
        check cache.lookupActionResult(cas, dirWeak, policy).status != aclHit
        removeFile(token)
        createSymlink(root / "nowhere", token)
        let linkWeak = weakFor("credential.dangling." & $policy)
        discard cache.recordActionResult(cas, linkWeak, policy, [token], [],
          credentialInputs = [token])
        check presence(token) == uint64(ord(cpAbsent))
        check cache.lookupActionResult(cas, linkWeak, policy).status == aclHit
        # The link's target appears: the credential is present now.
        writeFile(root / "nowhere", "access-tokens = github.com=ghp_x\n")
        check cache.lookupActionResult(cas, linkWeak, policy).status != aclHit

    test "the content re-checks take it by presence, " & $policy:
      let token = root / "access-tokens.conf"
      var cache = openActionCache(root / "cache-recheck", attachShm = false)
      defer: cache.closeShmTier()
      let cas = openLocalCas(root / "cas")
      let record = cache.recordActionResult(cas,
        weakFor("credential.recheck." & $policy), policy, [token], [],
        credentialInputs = [token])
      sleep(20)
      writeFile(token, "access-tokens = github.com=ghp_reMinted_again\n")
      check inputContentStillRecorded(record).ok
      check hashedInputContentChanged(record) == ""
      removeFile(token)
      check not inputContentStillRecorded(record).ok
      check hashedInputContentChanged(record) == token

  test "the scan's hash is the one a record of the file would hold":
    # So the scan below looks for the right number. On a copy outside the
    # cache, so the file the scan covers is never hashed.
    createDir(root / "elsewhere")
    writeFile(root / "elsewhere" / "copy", readFile(root / "access-tokens.conf"))
    check observeFile(root / "elsewhere" / "copy", ffpChecksum).localHash.value ==
      localHashOf(readFile(root / "access-tokens.conf"))

  test "no file of the cache holds the token, its hash or its digest":
    let token = root / "access-tokens.conf"
    let content = readFile(token)
    let contentHash = localHashOf(content)
    let published = fileContentHex(token)
    var cache = openActionCache(root / "cache", attachShm = false)
    defer: cache.closeShmTier()
    let cas = openLocalCas(root / "cas")
    for policy in [ffpChecksum, ffpHybrid, ffpTimestamp]:
      discard cache.recordActionResult(cas, weakFor("credential.scan." &
        $policy), policy, [token], [], credentialInputs = [token])
    var scanned = 0
    for path in filesUnder(root / "cache") & filesUnder(root / "cas"):
      let bytes = readFile(path)
      inc scanned
      check "ghp_firstToken" notin bytes
      check bytesOf(contentHash) notin bytes
      check $contentHash notin bytes
      check toHex(contentHash).toLowerAscii() notin bytes.toLowerAscii()
      check published notin bytes
    checkpoint "scanned " & $scanned & " files"
    check scanned > 0
