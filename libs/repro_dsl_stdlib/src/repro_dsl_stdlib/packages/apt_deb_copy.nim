## The fleet's copy of a closure lock's ``.deb`` files (ReproOS Add-On Mode
## §8.3 item 1, "A lock against a live mirror is kept obtainable by the
## fleet").
##
## A live mirror (Raspbian) drops a superseded ``.deb`` at its next point
## update, so a lock against it stays correct but stops being obtainable
## from the archive. When such a lock is committed, every ``.deb`` it names
## is copied into the fleet's binary cache (``publishAptDebCopies``), and
## the realiser and image synthesis read that copy before the archive
## (``fleetCopyFirst``).
##
## **How a copy is addressed.** One binary-cache entry per ``.deb``, whose
## entry key is derived from the ``.deb``'s SHA-256 alone
## (``aptDebCopyEntryKeyHex``): package ``repro-apt-deb:<sha256>``, version
## ``AptDebCopyVersion``, the ``.deb``'s architecture as an option. Its one
## payload is the binary cache's archive of a single file,
## ``<sha256>.deb``. The key is a pure function of the lock line, so a
## consumer computes it offline.
##
## **Who is the authority.** The lock, as for a download from the archive:
## a copy is used only when its size and SHA-256 equal the lock's, and the
## manifest that names it must verify against its embedded producer key and,
## when the endpoint lists trusted signers, be signed by one of them. A copy
## that fails any check is discarded and the archive is tried next. The copy
## supplies bytes; it never decides which bytes.
##
## **How a copy is kept.** The cache's soft-cap sweep never evicts a payload
## its pin list protects, and an entry key in that list protects every
## payload of its entry (``repro_binary_cache_server.resolvePins``). The pin
## lines of a set of locks are ``aptDebCopyPinLines``; a publisher adds a
## lock's lines to the list with ``mergeAptDebCopyPins`` before it copies,
## and the list's owner regenerates it from every committed lock and every
## generation a host can roll back to. ``verifyAptDebCopies`` says whether
## each copy a lock names is obtainable now.

import std/[algorithm, options, os, sets, strutils, tables, tempfiles]

import repro_binary_cache_client/cache_key
import repro_binary_cache_client/http_pool
import repro_binary_cache_client/in_process
import repro_binary_cache_client/manifest_codec
import repro_binary_cache_client/types
import repro_core/file_lock
import repro_peer_cache/auth as peerAuth

import ./apt_closure
from ./apt_jammy import sha256OfFile

const AptDebCopyMutation {.strdefine: "reproAddonMutation".} = ""
  ## The falsifying mutation this module carries (``-d:reproAddonMutation``
  ## builds only): ``deb-copy-skips-lock-check`` uses a copy without
  ## checking its size and SHA-256 against the lock;
  ## ``deb-copy-skips-hash-check`` checks its size but not its SHA-256;
  ## ``deb-copy-predictable-scratch`` extracts into ``<dest>.copy-extract``,
  ## a name anyone who reads the lock can predict, removing whatever is there
  ## first; ``deb-copy-pin-lock-visible`` locks a pin-list merge on
  ## ``<list>.lock``, which the cache reads as a pin list when the list is in
  ## its pin directory.

const
  AptDebCopyPackagePrefix* = "repro-apt-deb:"
    ## The entry's package name is this prefix and the ``.deb``'s SHA-256.
  AptDebCopyVersion* = "1"
    ## The addressing scheme's version; a change of the layout bumps it.
  AptDebCopyToolchain = "repro-apt-deb-copy"
  CopyArchiveOverhead = 64 * 1024
    ## Bytes the archive of one file may add to the ``.deb``'s size (its
    ## header and the compressor's framing). A larger payload is refused
    ## before it is read.

type
  AptDebCopyStatus* = enum
    adcPublished = "published"   ## copied into the cache now
    adcPresent = "present"       ## the cache held a copy already
    adcFailed = "failed"         ## not copied; ``detail`` says why

  AptDebCopyReport* = object
    name*, version*, sha256*: string
    status*: AptDebCopyStatus
    detail*: string

proc aptDebCopyIdentity*(d: AptLockedDeb): CacheEntryIdentity =
  ## The cache entry identity of ``d``'s copy: a function of its SHA-256
  ## and architecture only.
  ##
  ## The platform is the cache's platform-neutral triple
  ## (``publicInterfaceTriple``): the bytes are an archive, not objects the
  ## publishing or consuming host runs, and a copy is read directly by its
  ## key, never through the substitute path's platform match.
  result = newCacheEntryIdentity(
    packageName = AptDebCopyPackagePrefix & d.sha256,
    packageVersion = AptDebCopyVersion,
    platform = publicInterfaceTriple(),
    toolchain = publicInterfaceToolchain(AptDebCopyToolchain),
    providerRevision = d.sha256)
  result.addOption("deb.architecture", d.architecture)

proc aptDebCopyEntryKeyHex*(d: AptLockedDeb): string =
  ## The entry key a consumer GETs (``/manifests/<key>``) for ``d``'s copy.
  deriveCacheEntryKeyHex(aptDebCopyIdentity(d))

proc fetchAptDebCopy*(endpoint: SubstituteEndpoint; d: AptLockedDeb;
                      dest: string; pool: HttpPool = nil): Option[string] =
  ## Fetch ``d``'s copy from ``endpoint`` into ``dest``. ``none`` when the
  ## copy is there and matches the lock (``dest`` then holds it); otherwise
  ## the reason it was not used (the cache holds none, or what it holds
  ## failed a check), and ``dest`` does not exist.
  let ownPool = pool.isNil
  let p = if ownPool: newHttpPool(forBinaryCache = true) else: pool
  defer:
    if ownPool: p.close()
  let key = aptDebCopyEntryKeyHex(d)
  let base = endpoint.baseUrl.strip(leading = false, chars = {'/'})
  try:
    let m = p.getEntireBody(base & "/manifests/" & key)
    if m.statusCode == 404:
      return some("the cache holds no copy (" & key & ")")
    if m.statusCode != 200:
      return some("manifest " & key & ": HTTP " & $m.statusCode)
    let manifest = decodeAndVerify(m.body)
    if endpoint.trustedSigners.len > 0 and
        manifest.producerPubKey notin endpoint.trustedSigners:
      return some("the copy " & key & " is signed by a key the cache's " &
        "trusted-public-keys do not list")
    if manifest.payloads.len != 1:
      return some("the copy " & key & " names " & $manifest.payloads.len &
        " payloads, not one")
    let payload = manifest.payloads[0]
    if payload.declaredSize > uint64(d.size + CopyArchiveOverhead):
      return some("the copy " & key & " is larger than the lock's size")
    var archive: seq[byte]
    var buf = newSeq[byte](256 * 1024)
    let sink: StreamChunkCallback = proc(chunk: openArray[byte]) =
      let at = archive.len
      archive.setLen(at + chunk.len)
      if chunk.len > 0: copyMem(addr archive[at], unsafeAddr chunk[0], chunk.len)
    let r = p.streamGet(base & "/payloads/" & payloadDigestHex(payload), sink,
                        buf, maxBodyBytes = int64(payload.declaredSize))
    if r.statusCode != 200:
      return some("payload of " & key & ": HTTP " & $r.statusCode)
    # A directory of our own, created exclusively under a name nobody can
    # predict, beside ``dest`` so the copy moves into place by a rename. A
    # name derived from ``dest`` (and so from the public SHA-256) could be
    # planted first by another user -- a link to a directory whose contents
    # the clean-up would then delete.
    var scratch: string
    when AptDebCopyMutation == "deb-copy-predictable-scratch":
      scratch = dest & ".copy-extract"
      removeDir(scratch)
      createDir(scratch)
    else:
      scratch = createTempDir("repro-apt-deb-copy-", "", parentDir(dest))
    defer: removeDir(scratch)
    extractPrefix(archive, scratch)
    let got = scratch / (d.sha256 & ".deb")
    if not fileExists(got) or symlinkExists(got):
      return some("the copy " & key & " holds no " & d.sha256 & ".deb")
    when AptDebCopyMutation != "deb-copy-skips-lock-check":
      if getFileSize(got) != d.size:
        return some("the copy of " & d.name & " is " & $getFileSize(got) &
          " bytes, the lock says " & $d.size)
      if AptDebCopyMutation != "deb-copy-skips-hash-check" and
          sha256OfFile(got) != d.sha256:
        return some("the copy of " & d.name & " does not match the lock's " &
          "sha256 " & d.sha256)
    moveFile(got, dest)
    none(string)
  except CatchableError as e:
    try: removeFile(dest) except CatchableError: discard
    some("the copy " & key & ": " & e.msg)

proc fleetCopyFirst*(lock: AptClosureLock; endpoints: seq[SubstituteEndpoint];
                     archive: AptDebFetcher;
                     notes: ref seq[string] = nil): AptDebFetcher =
  ## A fetcher for ``lock``'s members that reads the fleet's copy first, from
  ## each endpoint in turn, and the archive (``archive``) after. A URL that is
  ## not one of the lock's members goes to the archive. When the archive
  ## then does not serve the file either, its error names the ``.deb``'s
  ## SHA-256 and says the cache had no copy. ``notes`` collects why a copy
  ## was not used.
  result = proc (url, dest: string; expectedSize: int64) =
    var member = -1
    for i, d in lock.debs:
      if debUrl(lock, d) == url:
        member = i
        break
    if member < 0:
      archive(url, dest, expectedSize)
      return
    let d = lock.debs[member]
    var why: seq[string]
    for ep in endpoints:
      let miss = fetchAptDebCopy(ep, d, dest)
      if miss.isNone: return
      why.add(ep.baseUrl & ": " & miss.get)
    if not notes.isNil:
      for w in why: notes[].add(d.name & ": " & w)
    try:
      archive(url, dest, expectedSize)
    except EAptDebUnserved as e:
      raise newException(EAptDebUnserved, e.msg & " (sha256 " & d.sha256 &
        "; " & (if endpoints.len == 0: "no binary cache is configured"
                else: "the fleet's binary cache holds no copy: " &
                  why.join("; ")) & ")")

proc copyPresent(endpoint: string; d: AptLockedDeb): bool =
  ## Whether the cache at ``endpoint`` holds a copy that matches the lock.
  let scratch = createTempDir("repro-apt-deb-check-", "")
  defer: removeDir(scratch)
  fetchAptDebCopy(SubstituteEndpoint(baseUrl: endpoint), d,
                  scratch / "copy.deb").isNone

proc publishAptDebCopies*(lock: AptClosureLock; endpoint: string;
                          keypair: peerAuth.PeerKeypair;
                          archive: AptDebFetcher = nil):
    seq[AptDebCopyReport] =
  ## Copy every ``.deb`` ``lock`` names into the binary cache at
  ## ``endpoint``, signed with ``keypair``: each is downloaded from the
  ## archive (``archive``, default ``httpDebFetcher``), checked against the
  ## lock, and published under ``aptDebCopyEntryKeyHex``. A ``.deb`` the
  ## cache already holds a matching copy of is not downloaded again. Never
  ## raises for one member: each has its report. Each member is staged in a
  ## private directory of its own (``createTempDir``), never at a path
  ## derived from its public SHA-256.
  let fetch = if archive.isNil: httpDebFetcher() else: archive
  for d in lock.debs:
    var rep = AptDebCopyReport(name: d.name, version: d.version,
                               sha256: d.sha256)
    if copyPresent(endpoint, d):
      rep.status = adcPresent
      result.add(rep)
      continue
    var stage = ""
    try:
      stage = createTempDir("repro-apt-deb-stage-", "")
      let deb = stage / (d.sha256 & ".deb")
      fetch(debUrl(lock, d), deb, d.size)
      if getFileSize(deb) != d.size or sha256OfFile(deb) != d.sha256:
        rep.status = adcFailed
        rep.detail = "the archive's file does not match the lock"
      else:
        let idy = aptDebCopyIdentity(d)
        let res = publishInProcess(PublishInProcessRequest(
          entryKeyHex: deriveCacheEntryKeyHex(idy), prefixDir: stage,
          identity: idy, endpoint: endpoint, keypair: keypair))
        if res.ok:
          rep.status = adcPublished
        else:
          rep.status = adcFailed
          rep.detail = "publish failed: " & res.error
    except CatchableError as e:
      rep.status = adcFailed
      rep.detail = e.msg
    finally:
      if stage.len > 0:
        try: removeDir(stage) except CatchableError: discard
    result.add(rep)

# ---------------------------------------------------------------------------
# Keeping the copies: the cache's pin list.
# ---------------------------------------------------------------------------

proc aptDebCopyPinLines*(locks: openArray[AptClosureLock]): seq[string] =
  ## The pin-list lines that keep every ``.deb`` copy ``locks`` name: one
  ## ``<entry key>  # <name> <version> <architecture>`` line per distinct
  ## copy, sorted by key. The format is the cache's pin list
  ## (``repro_local_store.parsePinList`` reads the key and ignores the
  ## comment), so the output of the same locks is the same bytes wherever it
  ## is computed. A ``.deb`` two locks name is one line, commented with the
  ## first lock's member.
  var byKey = initOrderedTable[string, string]()
  for lock in locks:
    for d in lock.debs:
      let key = aptDebCopyEntryKeyHex(d)
      if key notin byKey:
        byKey[key] = d.name & " " & d.version & " " & d.architecture
  var keys: seq[string]
  for key in byKey.keys: keys.add(key)
  keys.sort()
  for key in keys:
    result.add(key & "  # " & byKey[key])

proc pinListKeys(text: string): HashSet[string] =
  ## The keys of a pin list, read as ``parsePinList`` reads them: the first
  ## token of each line that is not blank or a ``#`` comment, lower-cased.
  result = initHashSet[string]()
  for line in text.splitLines:
    let t = line.strip()
    if t.len == 0 or t[0] == '#': continue
    var stop = 0
    while stop < t.len and t[stop] notin {' ', '\t', '#'}: inc stop
    if stop > 0: result.incl(t[0 ..< stop].toLowerAscii())

proc mergeAptDebCopyPins*(path: string;
                          locks: openArray[AptClosureLock]): int =
  ## Add the pin lines of ``locks`` (``aptDebCopyPinLines``) that the pin
  ## list at ``path`` lacks, and return how many were added. Every line
  ## already there, comments included, is kept as it was: the list may name
  ## other entries, and removing what no committed lock names is its
  ## owner's sweep, not a publisher's. The new list is written beside the
  ## old one under a ``.``-prefixed temporary name and renamed over it, so
  ## the cache never reads half of it, and writers serialise on
  ## ``.<name>.lock`` beside it, so two publishers never drop each other's
  ## lines. Both names start with ``.``: when ``path`` is a file in the
  ## cache's pin directory, the daemon skips them (``loadPinSource``), so a
  ## lock file the daemon's user cannot read never stops its sweep.
  if dirExists(path):
    raise newException(IOError, "the pin list " & path & " is a " &
      "directory; name one file in it")
  let dir = parentDir(absolutePath(path))
  createDir(dir)
  let lockPath =
    when AptDebCopyMutation == "deb-copy-pin-lock-visible": path & ".lock"
    else: dir / ("." & extractFilename(path) & ".lock")
  var held = acquireExclusiveFileLock(lockPath)
  try:
    let before = if fileExists(path): readFile(path) else: ""
    let present = pinListKeys(before)
    var added: seq[string]
    for line in aptDebCopyPinLines(locks):
      if line.split(' ', 1)[0] notin present: added.add(line)
    if added.len == 0:
      return 0
    var text = before
    if text.len > 0 and not text.endsWith("\n"): text.add('\n')
    for line in added: text.add(line & "\n")
    let (f, tmp) = createTempFile("." & extractFilename(path) & "-", ".tmp",
                                  dir)
    try:
      f.write(text)
      f.flushFile()
      f.close()
      setFilePermissions(tmp, {fpUserRead, fpUserWrite, fpGroupRead,
                               fpOthersRead})
      moveFile(tmp, path)
    except CatchableError:
      try: f.close() except CatchableError: discard
      try: removeFile(tmp) except CatchableError: discard
      raise
    result = added.len
  finally:
    releaseExclusiveFileLock(held)

proc verifyAptDebCopies*(lock: AptClosureLock;
                         endpoints: seq[SubstituteEndpoint]):
    seq[AptDebCopyReport] =
  ## Whether each ``.deb`` ``lock`` names is obtainable from the fleet's
  ## cache now, checked as the realiser checks it (``fetchAptDebCopy``:
  ## the manifest's signature and signer, the payload, the size and the
  ## SHA-256 against the lock), from each of ``endpoints`` in turn. One
  ## report per member: ``adcPresent`` when an endpoint serves a copy that
  ## passes, ``adcFailed`` otherwise, with every endpoint's reason.
  for d in lock.debs:
    var rep = AptDebCopyReport(name: d.name, version: d.version,
                               sha256: d.sha256, status: adcFailed)
    if endpoints.len == 0:
      rep.detail = "no binary cache is configured"
    var why: seq[string]
    for ep in endpoints:
      let scratch = createTempDir("repro-apt-deb-verify-", "")
      try:
        let miss = fetchAptDebCopy(ep, d, scratch / "copy.deb")
        if miss.isNone:
          rep.status = adcPresent
          break
        why.add(ep.baseUrl & ": " & miss.get)
      finally:
        try: removeDir(scratch) except CatchableError: discard
    if rep.status == adcFailed and why.len > 0:
      rep.detail = why.join("; ")
    result.add(rep)
