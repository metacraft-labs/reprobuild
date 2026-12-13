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

import std/[options, os, strutils, tempfiles]

import repro_binary_cache_client/cache_key
import repro_binary_cache_client/http_pool
import repro_binary_cache_client/in_process
import repro_binary_cache_client/manifest_codec
import repro_binary_cache_client/types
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
  ## first.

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
  let p = if ownPool: newHttpPool() else: pool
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
