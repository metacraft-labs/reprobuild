## The REMOTE half of the portable memoization store — Cache-Scope P3.3.
##
## ``repro_local_store/portable_memo`` keeps BuildXL's
##
##   portable weak fingerprint -> candidate path sets -> portable strong
##   fingerprint -> memo record (outputs by content)
##
## on one host. This module ships the same records, and the output bytes they
## promise, through the existing signed binary-cache transport, so a record
## made on one host is found — and its outputs restored — on another host whose
## checkout sits at a different absolute path.
##
## ## Three kinds of entry
##
## The transport maps an entry key to one signed manifest and one archived
## prefix, and it cannot list keys. A lookup therefore has to be able to NAME
## every key it reads:
##
## * **Record entry** — key over (weak, path-set hash, strong); the prefix holds
##   the encoded memo record and nothing else. Metadata, like BuildXL's
##   memoization store: small, and published for every portable action, because
##   lookup without materialization (P3.4) resolves a downstream action's inputs
##   from its UPSTREAM records.
## * **Outputs entry** — the same triple under another package name; the prefix
##   holds the record again and each output's bytes. BuildXL's content store,
##   published only where the binary-cache scope publishes bytes: tagged
##   actions, or every action in an intermediate cache.
## * **Path-set slot** — key over (weak, slot number). Slot ``k`` holds one
##   encoded candidate path set. A publisher fills the first empty slot; a
##   lookup probes slots ``0, 1, …`` until the first miss.
##
## Record and outputs keys are functions of everything the record claims, so a
## republish can only write the same claim again. The server never lets a
## publish replace another producer's entry, nor its own with different
## content unless the publish names the manifest it replaces
## (``recipes/cache/EVICTION-POLICY.md`` covers an evicted entry), so of
## two publishers racing for one free SLOT the second is refused (``409``)
## and moves on to the next slot. A publisher names a manifest in one case:
## to fill again a slot of its own that the cache evicted. A publisher
## re-reads its slot after writing it, so a slot it lost is never counted as
## its own.
##
## ## What makes a hit safe
##
## Nothing about a hit is taken on trust from the producer beyond its signature:
## the consumer recomputes the strong fingerprint from ITS OWN inputs (or from
## upstream records, for lookup without materialization), fetches the record
## under the key that computation names, and checks the record states that same
## weak/path-set/strong triple. Restoring checks every fetched output's BLAKE3
## content digest against the record before anything is placed in the
## checkout. A producer that published bytes other than the ones its record
## names is refused, not served — and a host does not publish a record whose
## outputs on its own disk do not match it.
##
## Entries are scoped to the concrete build platform, the same channel the
## provider-compile cache uses: the portable weak fingerprint does not hash a
## tool found in an untracked system directory, and an output made by one
## platform's tool must not be reachable from another.

import std/[algorithm, options, os, strutils]

import repro_core
import repro_local_store/portable_fingerprint
import repro_local_store/portable_memo

import ./cache_key
import ./caches_config
from ./closure_walk import evictedManifestName
import ./compat_check
import ./in_process
import ./types
import ./provider_compile_cache
import ../../../repro_peer_cache/src/repro_peer_cache/auth as peerAuth
import ../../../repro_build_engine/src/repro_build_engine/platform as enginePlatform

const
  MemoCacheToolchain* = "reprobuild-memo"
  MemoCacheVersion* = "5"
    ## "5" with `rbpm-v5` (a probed link states what it lands on): no lookup
    ## fetches a v4 path set, whose probes of links name the target text
    ## alone and could match a consumer whose helper behind the link is now
    ## executable.
    ## "4" with `rbpm-v4` (a probed file states its executable bit): no
    ## lookup fetches a v3 path set, whose probes of executable files read
    ## `file` and could match a consumer whose file is not executable.
    ## "3" with `rbpm-v3`: legacy path sets would otherwise keep occupying
    ## the per-weak-fingerprint slots that v3 path sets publish into, and
    ## every lookup would fetch them only to skip them.
    ## "2" since the published-trace record `rbpm-v2` (campaign M17 chunk 2):
    ## every key moved with it, so no `rbpm-v1` entry is ever fetched by a
    ## lookup -- the one-time re-key of Edge-Derived-Identities.md §3.3's
    ## rider. A v1 record or path set met under a v2 key all the same (a
    ## non-conforming publisher) is refused, naming its format.
  MemoRecordPackage* = "reprobuild-memo.record"
  MemoOutputsPackage* = "reprobuild-memo.outputs"
  MemoPathSetPackage* = "reprobuild-memo.pathset"
  MaxPathSetSlots* = 16
    ## Candidate path sets kept per weak fingerprint. One static action
    ## rarely observes more than a handful of distinct input sets; the bound
    ## keeps a lookup's miss path to a known number of requests.

  # Stable layout inside a published prefix.
  StagedMemoName* = "memo.rbpm"
  StagedPathSetName* = "pathset.rbps"
  StagedOutputsDir* = "outputs"

type
  MemoRemote* = object
    endpoints*: seq[SubstituteEndpoint]
      ## Trusted endpoints consulted by lookups.
    publishEndpoint*: string
    keypair*: PeerKeypair
    canPublish*: bool
      ## A signing keypair is available. Lookups need none.
    scratchRoot*: string
      ## Where fetches are staged. Each fetch uses (and removes) its own
      ## directory beneath it.

  RemoteMemoLookup* = object
    hit*: Option[PortableMemoRecord]
    reason*: string
      ## Populated on a miss. A refused entry says why it was refused.
    failure*: string
      ## Populated on a miss when a configured cache could not give its
      ## answer: a read of a path-set slot or of a matching record failed for
      ## any reason other than the key being absent (the cache could not be
      ## reached or did not answer in time, refused the request, or sent an
      ## entry that failed trust or verification). It carries that read's
      ## reason, which names the cache's URL and the error. Empty on a hit
      ## and on a miss that every cache answered: Binary-Caches.md
      ## §"Preferred Consumption Model" requires the two kinds of miss to be
      ## reported apart.

  MemoPublishAttempt* = object
    ok*: bool
    reason*: string
    recordKeyHex*: string
    outputsPublished*: bool
    slot*: int
      ## The path-set slot that makes the record discoverable; -1 if none.

var fetchCounter {.threadvar.}: int

proc memoRemoteFromEnv*(scratchRoot: string): Option[MemoRemote] =
  ## Trust and credentials, resolved exactly as the provider-compile cache
  ## resolves them (and disabled by the same ``REPRO_CACHE_DISABLE``).
  let cfg = resolveProviderCompileCacheConfig()
  if not cfg.configured:
    return none(MemoRemote)
  var remote = MemoRemote(endpoints: cfg.endpoints,
    publishEndpoint: cfg.publishEndpoint, scratchRoot: scratchRoot)
  if cfg.keypairOk:
    remote.keypair = peerAuth.loadOrGenerateKeypair(cfg.certPath, cfg.keyPath)
    remote.canPublish = true
  some(remote)

# --- identities --------------------------------------------------------------

proc memoIdentity(remote: MemoRemote; package, revision: string):
    CacheEntryIdentity =
  let local = detectLocalPlatform(
    if remote.scratchRoot.len > 0: remote.scratchRoot else: getTempDir())
  result = newCacheEntryIdentity(
    packageName = package,
    packageVersion = MemoCacheVersion,
    platform = PlatformTriple(cpu: local.cpu, os: local.os,
                              abi: local.abi, libcVariant: local.libcVariant),
    toolchain = ToolchainIdentity(
      name: MemoCacheToolchain,
      version: MemoCacheVersion,
      hostLdSoAbi: "",
      extraFingerprint: revision),
    providerRevision = revision)
  result.addOption(enginePlatform.CachePlatformTagOptionKey,
    enginePlatform.buildPlatformTriple())

proc tripleRevision(weakHex, pathSetHashHex, strongHex: string): string =
  weakHex & "/" & pathSetHashHex & "/" & strongHex

proc memoRecordIdentity*(remote: MemoRemote; weakHex, pathSetHashHex,
                         strongHex: string): CacheEntryIdentity =
  memoIdentity(remote, MemoRecordPackage,
    tripleRevision(weakHex, pathSetHashHex, strongHex))

proc memoOutputsIdentity*(remote: MemoRemote; weakHex, pathSetHashHex,
                          strongHex: string): CacheEntryIdentity =
  memoIdentity(remote, MemoOutputsPackage,
    tripleRevision(weakHex, pathSetHashHex, strongHex))

proc pathSetSlotIdentity*(remote: MemoRemote; weakHex: string; slot: int):
    CacheEntryIdentity =
  memoIdentity(remote, MemoPathSetPackage, weakHex & "/slot/" & $slot)

# --- staging -----------------------------------------------------------------

proc sortedOutputs(record: PortableMemoRecord): PortableMemoRecord =
  ## ``encodeMemo`` orders outputs by path; staging uses the same order so an
  ## output's index in the decoded record names its staged bytes.
  result = record
  result.outputs.sort(proc (a, b: PortableOutput): int = cmp(a.path, b.path))

proc stagedOutputPath(stageDir: string; index: int): string =
  stageDir / StagedOutputsDir / $index

proc outputDigest(path: string; directory: bool): Option[string] =
  if directory:
    if not dirExists(extendedPath(path)):
      return none(string)
    some(treeContentHex(path))
  else:
    if not fileExists(extendedPath(path)):
      return none(string)
    some(fileContentHex(path))

proc writeBytes(path: string; bytes: openArray[byte]) =
  createDir(extendedPath(parentDir(path)))
  writeFile(extendedPath(path), bytes)

proc copyOutput(src, dst: string; directory: bool) =
  createDir(extendedPath(parentDir(dst)))
  if directory:
    removeDir(extendedPath(dst))
    copyDirWithPermissions(extendedPath(src), extendedPath(dst))
  else:
    copyFileWithPermissions(extendedPath(src), extendedPath(dst))

proc checkOutputsOnDisk*(record: PortableMemoRecord;
                         roots: openArray[LogicalRoot]): string =
  ## "" when every output the record names is on THIS host with the content
  ## the record names; otherwise why not. A record is a claim about its
  ## outputs, and this host does not publish a claim it has not checked.
  outputsOnDiskReason(roots, record)

proc stageMemoRecord*(record: PortableMemoRecord; stageDir: string) =
  removeDir(extendedPath(stageDir))
  createDir(extendedPath(stageDir))
  writeBytes(stageDir / StagedMemoName, encodeMemo(sortedOutputs(record)))

proc stageMemoOutputs*(record: PortableMemoRecord;
                       roots: openArray[LogicalRoot]; stageDir: string):
    string =
  ## Lay out an outputs entry's prefix from the outputs on THIS host. Returns
  ## "" or the reason it cannot (see ``checkOutputsOnDisk``).
  let record = sortedOutputs(record)
  let refusal = checkOutputsOnDisk(record, roots)
  if refusal.len > 0:
    return refusal
  stageMemoRecord(record, stageDir)
  for i, output in record.outputs:
    copyOutput(toPhysicalPath(roots, output.path).get(),
      stagedOutputPath(stageDir, i), output.directory)
  ""

proc verifyStagedEntry*(stageDir, weakHex, pathSetHashHex, strongHex: string;
                        requireOutputs: bool):
    tuple[record: Option[PortableMemoRecord], reason: string] =
  ## Decide whether a fetched entry may be used: its record must state the
  ## triple its key names, and — for an outputs entry — every staged output
  ## must carry the content its record promises.
  let memoPath = stageDir / StagedMemoName
  if not fileExists(extendedPath(memoPath)):
    return (none(PortableMemoRecord), "the entry carries no memo record")
  let record =
    try:
      let raw = readFile(extendedPath(memoPath))
      decodeMemo(raw.toOpenArrayByte(0, raw.high))
    except LegacyMemoFormatError as err:
      return (none(PortableMemoRecord), "refused " & err.msg)
    except CatchableError as err:
      return (none(PortableMemoRecord), "undecodable memo record: " & err.msg)
  if record.weakHex != weakHex or record.strongHex != strongHex or
      pathSetHash(record.pathSet) != pathSetHashHex:
    return (none(PortableMemoRecord),
      "the memo record does not describe the key it was published under")
  let inconsistent = recordConsistencyReason(record)
  if inconsistent.len > 0:
    return (none(PortableMemoRecord), inconsistent)
  if not manifestsConsistent(record):
    return (none(PortableMemoRecord),
      "a directory listing in the memo record is not the tree its digest names")
  if requireOutputs:
    for i, output in record.outputs:
      let actual = outputDigest(stagedOutputPath(stageDir, i),
        output.directory)
      if actual.isNone:
        return (none(PortableMemoRecord),
          "the entry does not carry output " & output.path)
      if actual.get() != output.digest:
        return (none(PortableMemoRecord),
          "the entry's bytes for " & output.path &
          " are not the content its record names")
      if not output.directory and
          executableBit(stagedOutputPath(stageDir, i)) != output.executable:
        return (none(PortableMemoRecord),
          "the entry's " & output.path & " does not have the executable " &
          "bit its record names")
  (some(record), "")

# --- transport ---------------------------------------------------------------

proc freshDir(remote: MemoRemote; label: string): string =
  inc fetchCounter
  let base = if remote.scratchRoot.len > 0: remote.scratchRoot
             else: getTempDir()
  base / "portable-memo-remote" /
    (label & "-" & $getCurrentProcessId() & "-" & $fetchCounter)

proc removeQuietly(dir: string) =
  try: removeDir(extendedPath(dir))
  except CatchableError: discard

type
  FetchState = enum
    fsFetched     ## extracted into the requested directory
    fsAbsent      ## every endpoint answered that the key does not exist
    fsUnreadable  ## anything else: transport, trust, verification, extraction

  FetchResult = object
    state: FetchState
    reason: string
      ## Why nothing was extracted; empty when fetched.
    evictedManifest: string
      ## With ``fsAbsent``: the cache evicted the entry, and this is the
      ## digest of the manifest it keeps (``evictedManifestHex``).

proc fetchEntry(remote: MemoRemote; identity: CacheEntryIdentity;
                extractDir: string): FetchResult =
  ## Fetch one entry and extract its prefix. A miss is ``fsAbsent`` only
  ## when every endpoint answered that the key does not exist; every other
  ## failure is ``fsUnreadable``, so a caller that treats an absent key as
  ## free (a path-set slot) never takes an entry it could not read for one.
  ## Each fetch uses a fresh client store: a path-set slot is the one kind of
  ## key whose content can change, and a warm local index would keep
  ## answering with what it saw first.
  let store = freshDir(remote, "store")
  try:
    createDir(extendedPath(store))
    let res = substituteInProcess(deriveCacheEntryKeyHex(identity), store,
      remote.endpoints)
    if not res.ok:
      return FetchResult(
        state: (if res.rootAbsent: fsAbsent else: fsUnreadable),
        reason: res.reason, evictedManifest: res.evictedManifestHex)
    if res.outcomes.len == 0:
      return FetchResult(state: fsUnreadable,
        reason: "the substitution produced no entry")
    let root = res.outcomes[^1]
    if root.casPath.len == 0 or not fileExists(root.casPath):
      return FetchResult(state: fsUnreadable,
        reason: "the substituted entry's archive is not in the client store")
    let archive = readFile(root.casPath)
    removeDir(extendedPath(extractDir))
    extractPrefix(archive.toOpenArrayByte(0, archive.high), extractDir)
    FetchResult(state: fsFetched)
  except CatchableError as err:
    FetchResult(state: fsUnreadable, reason: err.msg)
  finally:
    removeQuietly(store)

proc publishEntry(remote: MemoRemote; identity: CacheEntryIdentity;
                  stageDir: string; replaceManifest = ""):
    tuple[ok: bool, status: int, reason: string] =
  let res = publishInProcess(PublishInProcessRequest(
    entryKeyHex: deriveCacheEntryKeyHex(identity),
    prefixDir: stageDir,
    identity: identity,
    endpoint: remote.publishEndpoint,
    keypair: remote.keypair,
    replaceManifestDigestHex: replaceManifest))
  if res.ok:
    (true, res.statusCode, "")
  else:
    (false, res.statusCode,
     "publish failed (status " & $res.statusCode & "): " & res.error)

type
  SlotState = enum
    ssMissing   ## nothing published there: the slot is free
    ssEvicted
      ## the cache evicted the path set. It serves nothing, but the slot is
      ## still its producer's, and later slots may be filled
    ssUnreadable
      ## no path set was read, and the cache did not say the slot is free
      ## (transport, trust, verification): neither free nor anyone's
    ssCorrupt   ## occupied, but its path set does not decode
    ssLegacy    ## occupied by an `rbps-v1` path set: well formed, refused
    ssPresent

  SlotRead = object
    state: SlotState
    pathSet: PathSet
    reason: string
      ## Why an ``ssUnreadable`` slot could not be read.
    evictedManifest: string
      ## The manifest an ``ssEvicted`` slot's producer names to fill it again.

proc fetchPathSetSlot(remote: MemoRemote; weakHex: string; slot: int):
    SlotRead =
  ## An EMPTY path set is a legitimate one — a fixed-output fetch with no
  ## declared inputs is keyed by its description alone — so "occupied but
  ## unreadable" is its own state rather than an empty value. (It was once
  ## the empty value, and every such record was published, confirmed by its
  ## publisher, and then never offered to a lookup.)
  let dir = freshDir(remote, "slot")
  defer: removeQuietly(dir)
  let fetched = fetchEntry(remote, pathSetSlotIdentity(remote, weakHex, slot),
    dir)
  case fetched.state
  of fsAbsent:
    if fetched.evictedManifest.len > 0:
      return SlotRead(state: ssEvicted,
        evictedManifest: fetched.evictedManifest)
    return SlotRead(state: ssMissing)
  of fsUnreadable:
    return SlotRead(state: ssUnreadable, reason: fetched.reason)
  of fsFetched: discard
  try:
    let raw = readFile(extendedPath(dir / StagedPathSetName))
    SlotRead(state: ssPresent,
      pathSet: decodePathSet(raw.toOpenArrayByte(0, raw.high)))
  except LegacyMemoFormatError:
    SlotRead(state: ssLegacy)
  except CatchableError:
    SlotRead(state: ssCorrupt)

proc unreadableSlotReason(slot: int; read: SlotRead): string =
  "path-set slot " & $slot & " cannot be read (" & read.reason & ")"

proc remoteCandidatePathSets*(remote: MemoRemote; weakHex: string;
                              legacy: var int; unreadable: var string):
    seq[PathSet] =
  ## Every candidate path set published for ``weakHex``: slots are filled in
  ## order, so the first missing slot ends the walk. A corrupt slot is
  ## skipped, never trusted and never treated as free. So is one the cache
  ## evicted, whose later slots may still be filled, and a legacy
  ## ``rbps-v1`` one, counted in ``legacy`` so a miss can name it. A slot
  ## that cannot be read also ends the walk (whether a later slot exists is
  ## unknown), and ``unreadable`` names it so a miss can say why.
  for slot in 0 ..< MaxPathSetSlots:
    let read = fetchPathSetSlot(remote, weakHex, slot)
    case read.state
    of ssMissing: break
    of ssUnreadable:
      unreadable = unreadableSlotReason(slot, read)
      break
    of ssCorrupt, ssEvicted: continue
    of ssLegacy:
      inc legacy
      continue
    of ssPresent: result.add(read.pathSet)

proc remoteCandidatePathSets*(remote: MemoRemote; weakHex: string):
    seq[PathSet] =
  var legacy = 0
  var unreadable = ""
  remoteCandidatePathSets(remote, weakHex, legacy, unreadable)

# --- lookup ------------------------------------------------------------------

proc lookupRemoteMemo*(remote: MemoRemote; roots: openArray[LogicalRoot];
                       weakHex: string; resolve: IdentityResolver = nil;
                       nixStore: NixStoreResolver = nil;
                       nixStorePrefetch: NixStorePrefetch = nil):
    RemoteMemoLookup =
  ## BuildXL's two-phase lookup against the remote plane. For each candidate
  ## path set, compute the strong fingerprint from what is true HERE (the
  ## filesystem, or ``resolve`` — upstream records, for lookup without
  ## materialization), fetch the record that computation names, and verify it
  ## names that computation. Metadata only: executes nothing, fetches no
  ## output bytes and places nothing in the checkout.
  ##
  ## Before the candidates are evaluated, ``nixStorePrefetch`` is told every
  ## store-path basename they name, once, so the resolver can ask the store
  ## about them in one batch rather than once per input.
  var legacy = 0
  var unreadable = ""
  let candidates = remoteCandidatePathSets(remote, weakHex, legacy,
    unreadable)
  if nixStore != nil and nixStorePrefetch != nil:
    var basenames: seq[string] = @[]
    for pathSet in candidates:
      for entry in pathSet:
        # Only reads: a store-path entry of any other access is refused
        # without asking the store, so a remote record cannot make this host
        # ask about names it will never resolve.
        if entry.kind == pikRead and entry.path.startsWith(NixStoreLabel & ":"):
          let base = entry.path[NixStoreLabel.len + 1 .. ^1]
          if base notin basenames:
            basenames.add(base)
    if basenames.len > 0:
      nixStorePrefetch(basenames)
  if unreadable.len > 0:
    # The walk ended on a slot the cache did not answer for, so whatever
    # the candidates read so far say, this miss is not the cache's answer.
    result.failure = unreadable
  if candidates.len == 0:
    result.reason =
      if unreadable.len > 0:
        "no candidate path set could be read: " & unreadable
      elif legacy > 0:
        "refused: the only path sets published for this weak fingerprint " &
          "are in a legacy format (" & LegacyPathSetTag & ", " &
          LegacyV2PathSetTag & " or " & LegacyV3PathSetTag &
          "), from before the published-trace record " &
          MemoTag & "; they are not used across hosts"
      else:
        "no path set published for this weak fingerprint"
    return
  var refusals: seq[string] = @[]
  for pathSet in candidates:
    let strong = strongForPathSet(roots, weakHex, pathSet, resolve, nixStore)
    if strong.isNone:
      continue
    let psHash = pathSetHash(pathSet)
    let dir = freshDir(remote, "record")
    defer: removeQuietly(dir)
    let fetched = fetchEntry(remote,
      memoRecordIdentity(remote, weakHex, psHash, strong.get()), dir)
    case fetched.state
    of fsAbsent: continue
    of fsUnreadable:
      let failed = "the record for a matching path set cannot be read (" &
        fetched.reason & ")"
      refusals.add(failed)
      if result.failure.len == 0:
        result.failure = failed
      continue
    of fsFetched: discard
    let verdict = verifyStagedEntry(dir, weakHex, psHash, strong.get(),
      requireOutputs = false)
    if verdict.record.isNone:
      refusals.add(verdict.reason)
      continue
    # The publication rule, applied by the CONSUMER to what another host
    # published (campaign M17; Edge-Derived-Identities.md §3.3a, §3.4, §3.1):
    # the same rule its publisher should have applied, over what the record
    # states, whatever that publisher's version or conformance. A miss, with
    # the reason.
    let ruleRefusal = portableRecordRefusal(verdict.record.get())
    if ruleRefusal.len > 0:
      refusals.add("the record may not cross hosts: " & ruleRefusal)
      continue
    result.hit = verdict.record
    # A hit is the cache's answer, whatever an earlier read could not get.
    result.failure = ""
    return
  result.reason =
    if refusals.len > 0:
      "entry refused: " & refusals.join("; ")
    else:
      "no candidate path set matches this host's inputs"

proc restoreMemoOutputs*(remote: MemoRemote; record: PortableMemoRecord;
                         roots: openArray[LogicalRoot]): string =
  ## Fetch a record's output bytes, check each against the record, and place
  ## them at the paths THIS host's roots give them. Returns "" or the reason
  ## nothing was placed — every output is verified before the first is
  ## written, so a refusal leaves the checkout as it was.
  let psHash = pathSetHash(record.pathSet)
  let dir = freshDir(remote, "outputs")
  defer: removeQuietly(dir)
  let fetched = fetchEntry(remote, memoOutputsIdentity(remote,
    record.weakHex, psHash, record.strongHex), dir)
  case fetched.state
  of fsAbsent: return "no outputs published for this record"
  of fsUnreadable:
    return "the record's outputs cannot be read (" & fetched.reason & ")"
  of fsFetched: discard
  let verdict = verifyStagedEntry(dir, record.weakHex, psHash,
    record.strongHex, requireOutputs = true)
  if verdict.record.isNone:
    return "outputs refused: " & verdict.reason
  let staged = verdict.record.get()
  var targets: seq[string] = @[]
  for output in staged.outputs:
    let physical = toPhysicalPath(roots, output.path)
    if physical.isNone:
      return "output " & output.path & " has no location on this host"
    targets.add(physical.get())
  for i, output in staged.outputs:
    try:
      copyOutput(stagedOutputPath(dir, i), targets[i], output.directory)
    except CatchableError as err:
      return "cannot restore " & output.path & ": " & err.msg
  ""

# --- publish -----------------------------------------------------------------

proc publishTargetRemote(remote: MemoRemote): MemoRemote =
  ## `remote` reading only the cache it publishes to. A record is
  ## discoverable on a cache only when that cache holds a path-set slot
  ## naming it, so the slot a publish looks for, writes and confirms is read
  ## there and nowhere else: a matching slot on another trusted cache says
  ## nothing about what this cache's consumers can find. Lookups keep every
  ## trusted endpoint. The publish endpoint is matched against the trusted
  ## endpoints by URL, ignoring a trailing `/`; when none is it, the result
  ## has no endpoints and no slot can be confirmed.
  result = remote
  result.endpoints = @[]
  let target = remote.publishEndpoint.strip(leading = false, chars = {'/'})
  for endpoint in remote.endpoints:
    if endpoint.baseUrl.strip(leading = false, chars = {'/'}) == target:
      result.endpoints.add(endpoint)

proc publishMemo*(remote: MemoRemote; roots: openArray[LogicalRoot];
                  record: PortableMemoRecord; withOutputs = true):
    MemoPublishAttempt =
  ## Publish a record — with its output bytes when ``withOutputs`` — then make
  ## it discoverable through a path-set slot. Outputs go first and the slot
  ## last, so a consumer that finds a slot finds a record, and one that finds
  ## a record finds the bytes it was published with. Best-effort: every
  ## failure is reported, none raises.
  result.slot = -1
  if not remote.canPublish:
    result.reason = "no publisher keypair"
    return
  # The path-set slot that makes a record discoverable is read back from
  # the cache it is published to, so that cache must be one this host
  # substitutes from. Checked before anything is uploaded: a record without
  # a slot is never found.
  let own = publishTargetRemote(remote)
  if own.endpoints.len == 0:
    result.reason = "refusing to publish: the cache it would go to (" &
      remote.publishEndpoint & ") is not among the configured substitution " &
      "endpoints, so the path-set slot that makes a record discoverable " &
      "cannot be read back"
    return
  let psHash = pathSetHash(record.pathSet)
  let recordId = memoRecordIdentity(remote, record.weakHex, psHash,
    record.strongHex)
  result.recordKeyHex = deriveCacheEntryKeyHex(recordId)
  let stage = freshDir(remote, "publish")
  defer: removeQuietly(stage)
  try:
    let refusal = checkOutputsOnDisk(record, roots)
    if refusal.len > 0:
      result.reason = "refusing to publish: " & refusal
      return
    if withOutputs:
      let staged = stageMemoOutputs(record, roots, stage)
      if staged.len > 0:
        result.reason = "refusing to publish: " & staged
        return
      let outputs = publishEntry(remote, memoOutputsIdentity(remote,
        record.weakHex, psHash, record.strongHex), stage)
      if not outputs.ok:
        result.reason = outputs.reason
        return
      result.outputsPublished = true
    stageMemoRecord(record, stage)
    let published = publishEntry(remote, recordId, stage)
    if not published.ok:
      result.reason = published.reason
      return
    # Discoverability, on the cache the record was published to (`own`).
    removeDir(extendedPath(stage))
    createDir(extendedPath(stage))
    writeBytes(stage / StagedPathSetName, encodePathSet(record.pathSet))
    var evicted: seq[tuple[slot: int, manifest: string]]
      ## Evicted slots seen on the way, tried once the walk has shown that
      ## no later slot holds this path set already.
    var next = 0
    while true:
      # Where to write: the evicted slots first, then the first free one.
      var free = -1
      while next < MaxPathSetSlots and free < 0:
        let held = fetchPathSetSlot(own, record.weakHex, next)
        case held.state
        of ssUnreadable:
          # Neither free nor ours: writing into it could replace another
          # path set, and skipping past it could leave this one after a free
          # slot, where no lookup walks.
          result.reason = "record published, path set not: " &
            unreadableSlotReason(next, held)
          return
        of ssPresent:
          if pathSetHash(held.pathSet) == psHash:
            result.ok = true
            result.slot = next
            return
        of ssEvicted: evicted.add((next, held.evictedManifest))
        of ssMissing: free = next
        of ssCorrupt, ssLegacy: discard
        inc next
      var targets = evicted
      evicted.setLen(0)
      if free >= 0: targets.add((free, ""))
      if targets.len == 0:
        break
      for (slot, manifest) in targets:
        let written = publishEntry(remote,
          pathSetSlotIdentity(remote, record.weakHex, slot), stage,
          replaceManifest =
            (if manifest.len > 0: evictedManifestName(manifest) else: ""))
        # A 409 is the cache refusing to replace a path set another publisher
        # wrote: into this slot after it read as free, or into the slot the
        # cache then evicted it from. It also refuses an evicted slot that was
        # filled again since it was read, by a publisher that was told the slot
        # is its own, and one whose path set was not signed before ours (in
        # the same second, or a clock is wrong). Read it back like any
        # other write, and go on to the next slot if it is not ours.
        if not written.ok and written.status != 409:
          result.reason = "record published, path set not: " & written.reason
          return
        # Another publisher may have taken the same free slot a moment
        # earlier or later; only a slot that reads back as ours counts.
        let confirm = fetchPathSetSlot(own, record.weakHex, slot)
        if confirm.state == ssPresent and
            pathSetHash(confirm.pathSet) == psHash:
          result.ok = true
          result.slot = slot
          return
        let unconfirmed = "record published, path set " &
          (if written.ok: "written but not confirmed: "
           else: "refused (HTTP 409): ")
        if confirm.state == ssUnreadable:
          result.reason = unconfirmed & unreadableSlotReason(slot, confirm)
          return
        # Free straight after our own accepted write (a cache whose reads lag
        # its writes, or that cached the 404), or evicted again already: going
        # on would write the next slot too, a duplicate or a path set after a
        # free slot.
        if confirm.state == ssMissing or
            (confirm.state == ssEvicted and written.ok):
          result.reason = unconfirmed & "path-set slot " & $slot &
            " still reads as " &
            (if confirm.state == ssMissing: "free" else: "evicted")
          return
    result.reason = "record published, but all " & $MaxPathSetSlots &
      " path-set slots for its weak fingerprint hold other path sets, or " &
      "are evicted ones this host may not replace: another producer's, or " &
      "not signed earlier than this one"
  except CatchableError as err:
    result.ok = false
    result.reason = "publish error: " & err.msg
