## C2 P1: ``repro-harvest-apt`` — Debian apt foreign-package harvester.
##
## Drives the four C2 deliverable phases for a single ``--source``
## invocation:
##
##   1. Fetch the snapshot's ``InRelease`` + ``Packages.xz``.
##   2. Verify the GPG signature against the vendored key bundle.
##   3. Parse the index, walk the transitive ``Depends:`` closure of
##      the requested package(s), gather every dep's ``.deb`` URL +
##      sha256 + version.
##   4. Emit one C1-format catalog file per package in the union
##      closure, with real per-dep ``CacheEntryKey`` hex via the
##      foreign_common composer + the harvester's own sha256 +
##      providerRevision (closes C1 risks 1 + 2).
##
## ## Command-line surface
##
##   repro-harvest-apt
##     --source apt:<pkgs>@<distro>/<suite>:<snapshot>
##     --output-dir <path>          (where catalog files land; required)
##     --cache-dir  <path>          (HTTP cache; default
##                                   ``$TMP/repro-harvest-apt-cache``)
##     --gpg-keys   <path>          (key-bundle dir; default
##                                   ``recipes/catalog/foreign/apt/keys/``)
##     --offline                    (refuse live HTTP; cache-only)
##     --insecure                   (skip signature verification; logs
##                                   a warning to stderr — intended for
##                                   local fixture-driven tests, not
##                                   production)
##     --component <name>           (apt component; default ``main``)
##     --arch      <name>           (Debian arch; default ``amd64``)
##     --rate-ms   <int>            (per-host min delay; default 1000)
##     --signature-backend external-gpg | fingerprint-allowlist
##                                  (preferred verification backend)
##     --archive   <url>            (archive base URL; required when the
##                                   source names no snapshot, e.g.
##                                   Raspbian)
##     --keyring   <file>           (verify InRelease against this one
##                                   keyring only — apt's Signed-By)
##     --components <a,b>           (components to read; default
##                                   --component)
##     --emit-lock <path>           (write a package(apt) closure lock for
##                                   an Add-On systemd unit instead of
##                                   catalogs; see apt_closure.nim)
##     --no-essential               (with --emit-lock: leave out the
##                                   archive's Essential set)
##     --publish-lock <path>        (copy every .deb a committed closure
##                                   lock names into the fleet's binary
##                                   cache; takes no --source. The cache is
##                                   REPRO_BINARY_CACHE_URL, signed with
##                                   REPRO_BINARY_CACHE_KEY_PATH and
##                                   _CERT_PATH; ReproOS-Add-On-Mode.md §8.3
##                                   item 1)
##     --pin-list <path>            (with --publish-lock: first add the
##                                   lock's copy keys to the cache's pin
##                                   list at <path>, keeping every line
##                                   already there)
##     --print-pin-keys <path>      (print the pin-list lines that keep
##                                   every .deb copy the lock names; may
##                                   repeat, the lines of all the locks
##                                   sorted and de-duplicated)
##     --verify-lock-copies <path>  (check every .deb copy the lock names
##                                   is obtainable from the configured
##                                   binary cache and matches the lock; may
##                                   repeat; prints each missing SHA-256)
##
## ## Exit codes
##
##   0  — success; catalog files written.
##   1  — argument parsing / spec validation failure.
##   2  — signature verification failure (anti-tamper).
##   3  — network / cache failure.
##   4  — index parsing / closure-walk failure.
##   5  — catalog emission failure (I/O error on write).
##
## ``--publish-lock`` and ``--verify-lock-copies`` exit 3 when a copy could
## not be made or is not obtainable; ``--print-pin-keys`` exits 4 on a lock
## it cannot parse.
##
## ## Why ``repro-harvest-apt`` instead of folding into ``repro``
##
## The harvester is rarely invoked by operators directly; the realize
## pipeline calls it once per snapshot. Keeping it standalone lets the
## binary be content-addressed independently of the much larger
## ``repro`` binary — its sha256 is the C2 ``harvesterRevision`` input
## the foreign_common composer feeds into the catalog identity.

import std/[options, os, sets, strutils, tables, times]

import blake3

import repro_dsl_stdlib/packages/foreign_apt
import repro_dsl_stdlib/packages/apt_index
import repro_dsl_stdlib/packages/apt_closure
import repro_dsl_stdlib/packages/apt_deb_copy
import repro_binary_cache_client/caches_config
import repro_binary_cache_client/engine_publisher
from repro_peer_cache/auth import loadOrGenerateKeypair
import repro_system_apply/types as sysTypes
import repro_binary_cache_server/types as bcsTypes

import repro_harvest_apt/fetch
import repro_harvest_apt/signature
import repro_harvest_apt/source_spec

# ---------------------------------------------------------------------------
# CLI argument parsing
# ---------------------------------------------------------------------------

type
  HarvesterArgs = object
    source: string
    outputDir: string
    cacheDir: string
    gpgKeys: string
    offline: bool
    insecure: bool
    component: string
    arch: string
    rateMs: int
    signatureBackend: SignatureBackend
    archive: string        ## --archive: base URL (no snapshot service)
    keyring: string        ## --keyring: the ONE keyring for this archive
    components: seq[string] ## --components a,b (default: --component)
    emitLock: string       ## --emit-lock: write a closure lock here
    noEssential: bool      ## --no-essential: omit the Essential set
    publishLock: string    ## --publish-lock: copy this lock's .debs
    pinList: string        ## --pin-list: add its copy keys here first
    printPinKeys: seq[string]     ## --print-pin-keys: these locks' pins
    verifyLockCopies: seq[string] ## --verify-lock-copies: these locks

  CliError = object of CatchableError

proc defaultCacheDir(): string =
  getTempDir() / "repro-harvest-apt-cache"

proc parseArgs(argv: seq[string] = commandLineParams()):
    HarvesterArgs =
  ## Parse the harvester's command-line into a typed record. Accepts
  ## both ``--key value`` and ``--key=value`` forms by walking the
  ## argument array manually (Nim's std/parseopt only supports the
  ## attached form, which is too restrictive for the apt-source spec
  ## whose value carries ``:`` and ``@`` punctuation).
  result.component = "main"
  result.arch = "amd64"
  result.rateMs = 1000
  result.signatureBackend = sbExternalGpg

  var i = 0
  proc nextValue(flag: string): string =
    inc i
    if i >= argv.len:
      raise newException(CliError,
        "--" & flag & " requires a value")
    argv[i]

  while i < argv.len:
    var a = argv[i]
    if a == "-h" or a == "--help":
      raise newException(CliError, "HELP")
    if not a.startsWith("--"):
      raise newException(CliError, "unexpected positional argument: " &
        a)
    a = a[2 .. ^1]
    var flag = a
    var val = ""
    var hasInline = false
    let eqIdx = a.find('=')
    if eqIdx >= 0:
      flag = a[0 ..< eqIdx]
      val = a[eqIdx + 1 .. ^1]
      hasInline = true
    case flag
    of "source":
      result.source = if hasInline: val else: nextValue(flag)
    of "output-dir":
      result.outputDir = if hasInline: val else: nextValue(flag)
    of "cache-dir":
      result.cacheDir = if hasInline: val else: nextValue(flag)
    of "gpg-keys":
      result.gpgKeys = if hasInline: val else: nextValue(flag)
    of "offline": result.offline = true
    of "insecure": result.insecure = true
    of "component":
      result.component = if hasInline: val else: nextValue(flag)
    of "components":
      let v = if hasInline: val else: nextValue(flag)
      for c in v.split(','):
        if c.strip().len > 0: result.components.add(c.strip())
    of "archive":
      result.archive = if hasInline: val else: nextValue(flag)
    of "keyring":
      result.keyring = if hasInline: val else: nextValue(flag)
    of "emit-lock":
      result.emitLock = if hasInline: val else: nextValue(flag)
    of "no-essential": result.noEssential = true
    of "publish-lock":
      result.publishLock = if hasInline: val else: nextValue(flag)
    of "pin-list":
      result.pinList = if hasInline: val else: nextValue(flag)
    of "print-pin-keys":
      result.printPinKeys.add(if hasInline: val else: nextValue(flag))
    of "verify-lock-copies":
      result.verifyLockCopies.add(if hasInline: val else: nextValue(flag))
    of "arch":
      result.arch = if hasInline: val else: nextValue(flag)
    of "rate-ms":
      let v = if hasInline: val else: nextValue(flag)
      try:
        result.rateMs = parseInt(v)
      except ValueError:
        raise newException(CliError, "--rate-ms expects an integer")
    of "signature-backend":
      let v = if hasInline: val else: nextValue(flag)
      case v
      of "external-gpg": result.signatureBackend = sbExternalGpg
      of "fingerprint-allowlist":
        result.signatureBackend = sbFingerprintAllowlist
      else:
        raise newException(CliError,
          "--signature-backend must be 'external-gpg' or " &
          "'fingerprint-allowlist'; got " & v)
    of "help":
      raise newException(CliError, "HELP")
    else:
      raise newException(CliError, "unknown option: --" & flag)
    inc i

  let lockModes = ord(result.publishLock.len > 0) +
    ord(result.printPinKeys.len > 0) + ord(result.verifyLockCopies.len > 0)
  if lockModes > 1:
    raise newException(CliError, "--publish-lock, --print-pin-keys and " &
      "--verify-lock-copies are separate runs; give one of them")
  if result.pinList.len > 0 and result.publishLock.len == 0:
    raise newException(CliError, "--pin-list is only taken with --publish-lock")
  if lockModes == 1:
    if result.source.len > 0 or result.outputDir.len > 0 or
        result.emitLock.len > 0:
      raise newException(CliError, "--publish-lock, --print-pin-keys and " &
        "--verify-lock-copies take committed locks and no --source, " &
        "--output-dir or --emit-lock")
    return
  if result.source.len == 0:
    raise newException(CliError, "--source is required")
  if result.outputDir.len == 0 and result.emitLock.len == 0:
    raise newException(CliError,
      "--output-dir (catalogs) or --emit-lock (closure lock) is required")
  if result.components.len == 0:
    result.components = @[result.component]
  if result.cacheDir.len == 0:
    result.cacheDir = defaultCacheDir()

# ---------------------------------------------------------------------------
# Harvester-binary fingerprint
# ---------------------------------------------------------------------------

proc harvesterBinaryRevision*(): string =
  ## SHA-256 of the harvester binary's own bytes — the C2 P5
  ## ``harvesterRevision`` input to the foreign_common composer.
  ## Implemented as ``sha256(getAppFilename())`` so identical binaries
  ## produce identical catalogs.
  ##
  ## Fallback: when the binary cannot be read (e.g. when running from
  ## ``nim r`` against a transient compiler output), we emit a
  ## deterministic placeholder derived from the BLAKE3 of the source
  ## path. This preserves byte-stable harvesting from a Nim test
  ## context.
  let path = try: getAppFilename() except: ""
  if path.len > 0 and fileExists(path):
    try:
      return sha256HexStr(readFile(path))
    except CatchableError:
      discard
  # Test/transient fallback.
  let raw = blake3.digest("repro-harvest-apt:dev:" & path)
  result = newStringOfCap(64)
  const Hex = "0123456789abcdef"
  for i in 0 ..< 32:
    let b = raw[i].uint8
    result.add(Hex[int(b shr 4)])
    result.add(Hex[int(b and 0x0f)])

# ---------------------------------------------------------------------------
# Resolver implementation for the foreign_common composer
# ---------------------------------------------------------------------------

proc mkOnDiskCatalogResolver*(catalogRoot: string): ForeignDepResolver =
  ## Returns a resolver that reads dep catalog files from disk under
  ## ``catalogRoot/<distro>/<name>.json``. Used by the harvester after
  ## it writes the closure's catalogs so the parent's identity is
  ## composed against the real per-dep identities.
  proc resolver(depRef: PackageRef): Option[ForeignCatalog] {.gcsafe.} =
    let path = catalogRoot / depRef.distro / (depRef.name & ".json")
    if not fileExists(path):
      return none(ForeignCatalog)
    try:
      return some(readForeignCatalog(path))
    except CatchableError:
      return none(ForeignCatalog)
  resolver

# ---------------------------------------------------------------------------
# Index fetch + signature verify
# ---------------------------------------------------------------------------

proc parseSha256ForFile(payload: string; relPath: string): string =
  ## Look up the InRelease's SHA256: line for ``relPath`` (relative to
  ## the suite root, e.g. ``main/binary-amd64/Packages.xz``).
  ## Returns "" if not found.
  var inSha = false
  for raw in payload.splitLines:
    let line = raw
    if line.startsWith("SHA256:"):
      inSha = true
      continue
    if inSha:
      if line.len == 0 or (line[0] != ' ' and line[0] != '\t'):
        inSha = false
        continue
      let parts = line.strip().splitWhitespace()
      if parts.len >= 3 and parts[2] == relPath:
        return parts[0].toLowerAscii()
  ""

type
  VerifiedIndexes* = object
    ## Everything read under one verified ``InRelease``.
    records*: seq[AptPackageRecord]
    inReleaseSha256*: string
    indexes*: seq[AptIndexDigest]

proc fetchAndVerifyIndexes(client: FetchClient; spec: AptSourceSpec;
                           keyBundleDir: string; keyring: string;
                           preferredBackend: SignatureBackend;
                           insecure: bool;
                           components: seq[string]; arch: string):
    VerifiedIndexes =
  ## Fetch ``InRelease``, verify it (against ``keyring`` alone when given,
  ## otherwise the key bundle), then fetch each component's ``Packages``
  ## index and check it against the SHA-256 the signed payload lists.
  stderr.writeLine "fetch: ", inReleaseUrl(spec)
  # A snapshot's InRelease never changes, so the cache may answer for it.
  # An archive with no snapshot service (Raspbian: `--archive`, no
  # snapshot) moves on, and a cached InRelease of it is a stale view: the
  # locks it gives name archives the pool no longer serves. Such an
  # InRelease is fetched afresh unless the run is `--offline`.
  let moving = spec.snapshot.len == 0
  let inRel = fetchUrl(client, inReleaseUrl(spec),
    forceRefetch = moving and not client.offline,
    maxBytes = MaxInReleaseBytes)
  if moving and inRel.fromCache:
    stderr.writeLine "WARNING: --offline: using the cached InRelease of " &
      "an archive with no snapshot service (" & inRel.cachePath &
      "); it may be stale"
  result.inReleaseSha256 = sha256HexStr(inRel.bytes)
  var payload = ""
  if insecure:
    stderr.writeLine "WARNING: --insecure was passed; skipping " &
      "InRelease GPG verification"
    payload = extractClearsignedPayload(inRel.bytes).payload
  else:
    let verification =
      if keyring.len > 0: verifyInReleaseWithKeyring(inRel.bytes, keyring)
      else: verifyInRelease(inRel.bytes, keyBundleDir,
                            preferredBackend = preferredBackend)
    payload = verification.payload
    stderr.writeLine "InRelease verified via " & $verification.backend &
      " (signer=" & verification.signerKeyId & ")"
    # Anti-replay: a correctly signed but stale InRelease (an archive that
    # has moved on, or a mirror frozen by an attacker) is refused once its
    # own Valid-Until has passed. Snapshot archives omit the field.
    enforceValidUntil(payload, now().utc)

  for component in components:
    # Try xz first, fall back to gz, then plain uncompressed Packages.
    # (Real archives carry xz + gz; the plain form is for the
    # fixture-driven test path.)
    var pkgRel = ""
    var expectedSha = ""
    for ext in ["Packages.xz", "Packages.gz", "Packages"]:
      let rel = component & "/binary-" & arch & "/" & ext
      let sha = parseSha256ForFile(payload, rel)
      if sha.len > 0:
        pkgRel = rel
        expectedSha = sha
        break
    if expectedSha.len == 0:
      if not insecure:
        raise newException(SignatureVerificationError,
          "InRelease has no SHA256 entry for " & component & "/binary-" &
          arch & "/Packages{.xz,.gz,}; cannot verify the Packages index")
      pkgRel = component & "/binary-" & arch & "/Packages.xz"
    let pkgUrl = spec.suiteBaseUrl & "/" & pkgRel
    stderr.writeLine "fetch: ", pkgUrl
    var pkgFetch = fetchUrl(client, pkgUrl, maxBytes = MaxPackagesIndexBytes)
    if expectedSha.len > 0 and pkgFetch.fromCache and not client.offline and
        sha256HexStr(pkgFetch.bytes) != expectedSha:
      # The cached index is an older one of the same URL: the InRelease
      # names the current one.
      pkgFetch = fetchUrl(client, pkgUrl, forceRefetch = true,
                          maxBytes = MaxPackagesIndexBytes)
    let actual = sha256HexStr(pkgFetch.bytes)
    if expectedSha.len > 0 and actual != expectedSha:
      raise newException(SignatureVerificationError,
        "Packages index sha256 mismatch: expected " & expectedSha &
        ", got " & actual & " (url=" & pkgUrl & ")")
    result.indexes.add(AptIndexDigest(path: pkgRel, sha256: actual))
    let decompressed = maybeDecompress(pkgFetch.bytes, pkgUrl)
    let recs = parsePackagesIndex(decompressed)
    stderr.writeLine "parsed ", recs.len, " package records from ", pkgRel
    result.records.add(recs)

proc fetchAndVerifyIndex(client: FetchClient; spec: AptSourceSpec;
                        keyBundleDir: string;
                        preferredBackend: SignatureBackend;
                        insecure: bool;
                        component: string; arch: string):
    seq[AptPackageRecord] =
  ## Single-component form used by catalog emission.
  fetchAndVerifyIndexes(client, spec, keyBundleDir, "", preferredBackend,
    insecure, @[component], arch).records

# ---------------------------------------------------------------------------
# Catalog emission
# ---------------------------------------------------------------------------

proc poolUrlFor(spec: AptSourceSpec; rec: AptPackageRecord): string =
  ## ``rec.filename`` is the relative path from the suite's pool root.
  spec.snapshotBaseUrl & "/" & rec.filename

proc mkCatalogForRecord(spec: AptSourceSpec;
                       rec: AptPackageRecord;
                       perRecordClosure: seq[AptPackageRecord]):
    ForeignCatalog =
  ## Build the in-memory ForeignCatalog for one harvested record. The
  ## ``perRecordClosure`` argument is the transitive closure of
  ## ``rec`` itself (NOT the union closure of the harvest request) —
  ## i.e. the deps the realize pipeline will need to bind-mount when
  ## the operator pulls THIS package into their FHS sandbox. Sharing
  ## the union across catalogs would (a) over-approximate the per-pkg
  ## bind set, and (b) cause the C2 recursive ``foreignPackageIdentity``
  ## composer to do combinatorial work on each parent's identity
  ## composition (every dep's catalog would carry every other package
  ## as its own dep, blowing the visited-set guard out from cycle
  ## protection to depth bounding).
  let snapPin = canonicalSnapshotPin(spec)
  result.formatVersion = ForeignCatalogFormatVersion
  result.package = mkForeignPackageRef("apt", rec.name, snapPin)
  result.version = rec.version
  result.provisioningMethods = @[
    ForeignProvisioningMethod(
      kind: fpkDirectSnapshotUrl,
      url: poolUrlFor(spec, rec),
      sha256: rec.sha256,
      sizeBytes: rec.sizeBytes,
    )
  ]
  for d in perRecordClosure:
    if d.name == rec.name: continue
    result.dependencyClosure.add(
      mkForeignPackageRef("apt", d.name, snapPin))

# ---------------------------------------------------------------------------
# Main harvester driver
# ---------------------------------------------------------------------------

proc runEmitLock(args: HarvesterArgs; spec: AptSourceSpec;
                 client: FetchClient; keyDir: string) =
  ## ``--emit-lock``: resolve the closure of the requested roots (plus the
  ## archive's Essential set unless ``--no-essential``) against the
  ## verified indexes of every ``--components`` entry and write a
  ## ``repro-apt-closure-lock v1`` (``apt_closure.nim``; spec
  ## ``ReproOS-Add-On-Mode.md`` §8.3 items 1-3). No catalog is written.
  if args.insecure:
    raise newException(CliError,
      "--emit-lock refuses --insecure: a lock is a trust anchor")
  let verified = fetchAndVerifyIndexes(client, spec, keyDir, args.keyring,
    args.signatureBackend, insecure = false, args.components, args.arch)
  let index = buildAptIndex(verified.records)
  let members = resolveAptClosureRecords(index, spec.packages,
    includeEssential = not args.noEssential)
  let lock = buildAptClosureLock(snapshotBaseUrl(spec), spec.suite,
    args.components, args.arch, spec.snapshot, verified.inReleaseSha256,
    verified.indexes, spec.packages, members)
  let parent = parentDir(args.emitLock)
  if parent.len > 0: createDir(parent)
  writeFile(args.emitLock, renderAptClosureLock(lock))
  var total: int64 = 0
  for d in lock.debs: total += d.size
  stderr.writeLine "wrote ", args.emitLock, ": ", lock.debs.len,
    " members, ", total, " bytes of .deb, closure ",
    aptClosurePrefixPath(AddOnSystemStoreRoot, lock)

proc runPublishLock(args: HarvesterArgs): int =
  ## ``--publish-lock``: copy every ``.deb`` the committed lock names into
  ## the fleet's binary cache (``apt_deb_copy.publishAptDebCopies``), so the
  ## lock stays obtainable after a live mirror drops a file. The publisher
  ## key is the operator's (``REPRO_BINARY_CACHE_KEY_PATH`` /
  ## ``_CERT_PATH``); none is ever generated. Exit 0 when the cache holds a
  ## matching copy of every member, 3 when one could not be copied.
  let env = readPublisherEnv()
  if env.keyPath.len == 0 or env.certPath.len == 0 or
      not fileExists(env.keyPath) or not fileExists(env.certPath):
    raise newException(CliError, "--publish-lock needs the publisher's " &
      "key: REPRO_BINARY_CACHE_KEY_PATH and REPRO_BINARY_CACHE_CERT_PATH " &
      "naming existing files")
  let lock = parseAptClosureLock(readFile(args.publishLock))
  if args.pinList.len > 0:
    # Pinned before any copy is published: a copy published first could be
    # evicted by the sweep its own publish (or another's) runs before its
    # key reached the list.
    let added = mergeAptDebCopyPins(args.pinList, [lock])
    stderr.writeLine args.pinList, ": ", added, " of ", lock.debs.len,
      " copy keys added"
  let keypair = loadOrGenerateKeypair(env.certPath, env.keyPath)
  let reps = publishAptDebCopies(lock, env.endpoint, keypair)
  var failed = 0
  for r in reps:
    stderr.writeLine r.name, " ", r.version, " (", r.sha256, "): ", $r.status,
      (if r.detail.len > 0: ": " & r.detail else: "")
    if r.status == adcFailed: inc failed
  stderr.writeLine args.publishLock, ": ", reps.len - failed, " of ",
    reps.len, " .deb copies in ", env.endpoint
  if failed > 0: 3 else: 0

proc renderPinKeys(args: HarvesterArgs): string =
  ## ``--print-pin-keys``: the pin-list lines that keep every ``.deb`` copy
  ## the given locks name (``aptDebCopyPinLines``), one per line. The
  ## output depends on the locks alone, so a generator that writes it to
  ## the cache's pin list (``REPRO_BINARY_CACHE_PIN_LIST``) for every
  ## committed lock and every lock a retained generation names keeps
  ## exactly the copies §8.3 item 1 keeps. Raises ``EAptClosureLock`` on a
  ## lock it cannot parse.
  var locks: seq[AptClosureLock]
  for path in args.printPinKeys:
    locks.add(parseAptClosureLock(readFile(path)))
  for line in aptDebCopyPinLines(locks):
    result.add(line & "\n")

type VerifyLockCopiesResult = object
  missing*: seq[string]  ## ``missing <sha256> <name> <version> <lock>: <why>``
  summary*: string      ## one line for stderr
  exitCode*: int        ## 0 every copy obtainable, 3 one is not

proc verifyLockCopies(args: HarvesterArgs): VerifyLockCopiesResult =
  ## ``--verify-lock-copies``: whether every ``.deb`` copy the given locks
  ## name is obtainable from the configured binary cache now, checked as
  ## the realiser checks it (``verifyAptDebCopies``; the caches and their
  ## trusted keys are ``caches.conf`` and ``REPRO_BINARY_CACHE_URL``, as for
  ## realisation). One ``missing`` line, printed on stdout, per copy that
  ## is not; exit 3 when any is, 0 when every copy is there.
  let cfg = resolveTrustedCacheConfig()
  if cfg.configError.len > 0:
    raise newException(CliError, "the binary-cache configuration cannot " &
      "be read: " & cfg.configError)
  if not cfg.configured:
    raise newException(CliError, "--verify-lock-copies needs a binary " &
      "cache: REPRO_BINARY_CACHE_URL or a caches.conf entry")
  var missing, total = 0
  var seen = initHashSet[string]()
  for path in args.verifyLockCopies:
    let lock = parseAptClosureLock(readFile(path))
    for r in verifyAptDebCopies(lock, cfg.endpoints):
      inc total
      if r.status == adcPresent: continue
      inc missing
      seen.incl(r.sha256)
      result.missing.add("missing " & r.sha256 & " " & r.name & " " &
        r.version & " " & path & ": " & r.detail)
  var urls: seq[string]
  for ep in cfg.endpoints: urls.add(ep.baseUrl)
  result.summary = $(total - missing) & " of " & $total &
    " .deb copies obtainable from " & urls.join(", ") &
    (if missing > 0: "; " & $seen.len & " distinct SHA-256 missing" else: "")
  result.exitCode = if missing > 0: 3 else: 0

proc runHarvest*(args: HarvesterArgs) =
  var spec = parseAptSourceSpec(args.source)
  spec.archive = args.archive
  if args.emitLock.len == 0 and spec.distro notin ["debian", "ubuntu"]:
    raise newException(CliError,
      "catalog emission supports the 'debian' (and 'ubuntu') " &
      "distros only; got '" & spec.distro & "' (--emit-lock takes any " &
      "archive given with --archive)")
  let keyDir = resolveKeyBundleDir(args.gpgKeys)

  let client = newFetchClient(args.cacheDir,
    minIntervalMs = args.rateMs, offline = args.offline)

  if args.emitLock.len > 0:
    runEmitLock(args, spec, client, keyDir)
    return

  let records = fetchAndVerifyIndex(client, spec, keyDir,
    args.signatureBackend, args.insecure, args.component, args.arch)
  let index = buildAptIndex(records)

  # Validate every requested package is in the index BEFORE walking.
  for pkg in spec.packages:
    if pkg notin index.byName:
      raise newException(AptClosureError,
        "requested root package '" & pkg & "' is not in the " &
        "snapshot's Packages index")

  let closure = resolveMultiClosure(spec.packages, index)
  stderr.writeLine "closure: ", closure.len, " packages (",
    spec.packages.len, " roots)"

  # Catalog tree: write under <output-dir>/apt/<name>.json
  let aptDir = args.outputDir / "apt"
  createDir(aptDir)

  # First pass: write every catalog with the leaf-identity composer
  # (resolver returns none → leaf BLAKE3 of each dep). Required because
  # the on-disk resolver needs the dep files to exist.
  let harvRev = harvesterBinaryRevision()
  let hostPlatform = PlatformTriple(
    cpu: "x86_64", os: "linux", abi: "gnu",
    libcVariant: "")  # left blank; the realize pipeline binds the
                     # platform's libc at apply time

  var emitted = 0
  for rec in closure:
    # Per-record transitive closure: every dep this specific package
    # needs to function. The union closure of the harvest is the
    # operator's TOP-LEVEL realize set; each catalog's own dep list is
    # the bind-mount manifest the sandbox-launcher (C3) will consume.
    let recOwn = resolveClosure(rec.name, index)
    var catalog = mkCatalogForRecord(spec, rec, recOwn)
    # providerRevision is BLAKE3 of the canonical bytes
    # (closes risk #2). Catalog write must use this revision so the
    # composer + the catalog file agree.
    let provRev = canonicalCatalogProviderRevision(catalog)
    # Compose the identity once with the leaf-only resolver to get the
    # full hex (used only for the run log; the catalog file itself
    # carries the inputs, not the derived key, so callers can re-derive
    # at realize time).
    discard foreignPackageIdentity(catalog, hostPlatform,
      harvesterRevision = harvRev,
      providerRevision = provRev,
      resolver = noopDepResolver)
    let outPath = aptDir / (rec.name & ".json")
    writeForeignCatalog(catalog, outPath)
    inc emitted

  stderr.writeLine "wrote ", emitted, " catalog files under ", aptDir

  # Second pass: now that every dep's catalog file is on disk, re-compose
  # each root's identity through the on-disk resolver so the
  # parent-dep-key relationship is the C2-required recursive
  # ``CacheEntryKey`` shape. We log the resulting digest for diagnostics
  # but do NOT rewrite the catalog files (the inputs are stable; only
  # the derived key changes). Operators wanting the derived key can
  # invoke ``foreignPackageIdentity`` themselves via the same resolver.
  let resolver = mkOnDiskCatalogResolver(args.outputDir)
  for rec in closure:
    if rec.name notin spec.packages: continue
    let catalogPath = aptDir / (rec.name & ".json")
    let catalog = readForeignCatalog(catalogPath)
    let provRev = canonicalCatalogProviderRevision(catalog)
    let idy = foreignPackageIdentity(catalog, hostPlatform,
      harvesterRevision = harvRev,
      providerRevision = provRev,
      resolver = resolver)
    let keyHex = deriveCacheEntryKeyHex(idy)
    stderr.writeLine "identity: ", rec.name, " key=", keyHex,
      " providerRev=", provRev

  stderr.writeLine "harvester complete: ", emitted, " catalogs in ",
    aptDir

proc printHelp() =
  echo """repro-harvest-apt — Debian apt foreign-package harvester (C2)

Usage:
  repro-harvest-apt
    --source apt:<pkgs>@<distro>/<suite>:<snapshot>
    --output-dir <path>
    [--cache-dir <path>]       default $TMP/repro-harvest-apt-cache
    [--gpg-keys <path>]        default recipes/catalog/foreign/apt/keys/
    [--offline]                cache-only; refuse live HTTP
    [--insecure]               skip InRelease signature verification
    [--component <name>]       default 'main'
    [--arch <name>]            default 'amd64'
    [--rate-ms <int>]          per-host min delay; default 1000
    [--signature-backend <external-gpg|fingerprint-allowlist>]
    [--archive <url>]          archive base URL (no snapshot service)
    [--keyring <file>]         verify against this keyring only
    [--components <a,b>]       components to read (default --component)
    [--emit-lock <path>]       write a package(apt) closure lock
    [--no-essential]           with --emit-lock: omit the Essential set
  repro-harvest-apt --publish-lock <path> [--pin-list <file>]
                               copy every .deb of a committed lock into the
                               fleet's binary cache (REPRO_BINARY_CACHE_URL,
                               _KEY_PATH, _CERT_PATH); with --pin-list, first
                               add the copies' keys to the cache's pin list
  repro-harvest-apt --print-pin-keys <lock> [--print-pin-keys <lock>...]
                               print the pin-list lines (entry key + comment)
                               that keep every .deb copy the locks name,
                               sorted and de-duplicated
  repro-harvest-apt --verify-lock-copies <lock> [--verify-lock-copies <lock>...]
                               check every .deb copy the locks name is
                               obtainable from the binary cache and matches
                               the lock; print each missing SHA-256, exit 3

Examples:
  repro-harvest-apt --source apt:git@debian/bookworm:20260601T000000Z \
                    --output-dir recipes/catalog/foreign
  repro-harvest-apt --source apt:{git,vim,curl}@debian/bookworm:20260601T000000Z \
                    --output-dir recipes/catalog/foreign \
                    --offline
  repro-harvest-apt --source apt:prometheus-node-exporter@raspbian/trixie \
                    --archive http://raspbian.raspberrypi.com/raspbian \
                    --keyring /usr/share/keyrings/raspbian-archive-keyring.gpg \
                    --arch armhf --components main \
                    --emit-lock apt-locks/prometheus-node-exporter.lock

Exit codes:
  0   success
  1   argument error
  2   signature verification failed
  3   network / cache error
  4   index parse / closure walk error
  5   catalog emission error
  --publish-lock and --verify-lock-copies exit 3 when a copy is missing.
"""

when isMainModule:
  let args = try:
    parseArgs()
  except CliError as ex:
    if ex.msg == "HELP":
      printHelp()
      quit(0)
    stderr.writeLine "error: ", ex.msg
    printHelp()
    quit(1)

  if args.publishLock.len > 0:
    try:
      quit(runPublishLock(args))
    except CliError as ex:
      stderr.writeLine "error: ", ex.msg
      quit(1)
    except CatchableError as ex:
      stderr.writeLine "error: ", ex.msg
      quit(3)

  if args.printPinKeys.len > 0:
    try:
      stdout.write(renderPinKeys(args))
      quit(0)
    except EAptClosureLock as ex:
      stderr.writeLine "closure lock error: ", ex.msg
      quit(4)
    except CatchableError as ex:
      stderr.writeLine "error: ", ex.msg
      quit(5)

  if args.verifyLockCopies.len > 0:
    try:
      let r = verifyLockCopies(args)
      for line in r.missing: echo line
      stderr.writeLine r.summary
      quit(r.exitCode)
    except CliError as ex:
      stderr.writeLine "error: ", ex.msg
      quit(1)
    except EAptClosureLock as ex:
      stderr.writeLine "closure lock error: ", ex.msg
      quit(4)
    except CatchableError as ex:
      stderr.writeLine "error: ", ex.msg
      quit(3)

  try:
    runHarvest(args)
  except CliError as ex:
    stderr.writeLine "error: ", ex.msg
    quit(1)
  except SignatureVerificationError as ex:
    stderr.writeLine "signature verification failed: ", ex.msg
    stderr.writeLine "(backend=", ex.backend, ", log=", ex.backendLog,
      ")"
    quit(2)
  except FetchError as ex:
    stderr.writeLine "fetch error: ", ex.msg, " (url=", ex.url, ")"
    quit(3)
  except AptIndexParseError as ex:
    stderr.writeLine "index parse error: ", ex.msg
    quit(4)
  except EAptClosureLock as ex:
    stderr.writeLine "closure lock error: ", ex.msg
    quit(4)
  except SourceSpecError as ex:
    stderr.writeLine "error: ", ex.msg
    quit(1)
  except AptClosureError as ex:
    stderr.writeLine "closure resolution error: ", ex.msg, " (root=",
      ex.rootPackage, " missing=", ex.missingDep, ")"
    quit(4)
  except IOError as ex:
    stderr.writeLine "I/O error: ", ex.msg
    quit(5)
  except CatchableError as ex:
    stderr.writeLine "unexpected error: ", ex.msg
    quit(5)
