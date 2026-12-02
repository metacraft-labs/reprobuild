## Reprobuild-Binary-Cache-Fleet R1 — binary-cache CLIENT config.
##
## The A2/A2.5 client had NO runtime config: it read a single
## ``REPRO_BINARY_CACHE_URL`` env var and trusted whatever that URL
## served. R1 introduces a durable config MECHANISM plus the
## default-untrusted trust model: a cache is used for substitution
## ONLY when the config carries an explicit entry that lists the
## producer public key(s) we accept for it. A manifest signed by any
## other key (or unsigned) is a cache MISS, never a silent trust.
##
## ## File format (INI-style, parsed by ``std/parsecfg``)
##
## Chosen over TOML because reprobuild vendors no TOML parser and
## ``std/parsecfg`` ships with Nim (already on the recipe-import
## allowlist). One section per cache:
##
##   [fleet]
##   url = "https://repro-cache.example:7878"
##   trusted-public-keys = "04ab…, 04cd…"
##   priority = 20
##
##   [local]
##   url = "http://localhost:7878"
##   trusted-public-keys = "04ef…"
##   priority = 10
##
## The section header is the cache NAME. ``std/parsecfg`` section
## headers do not accept quotes inside the brackets, so an optional
## ``cache`` prefix word is allowed as sugar (``[cache fleet]`` ==
## ``[fleet]``). Keys:
##
##   * ``url``                 — HTTP(S) base URL of the cache.
##   * ``trusted-public-keys`` — comma- and/or whitespace-separated
##                               list of 65-byte (130-hex-char)
##                               uncompressed ECDSA-P256 public keys.
##                               An entry with NONE is never
##                               substituted from (default-untrusted).
##   * ``priority``            — integer; LOWER wins (Nix convention).
##                               Defaults to ``DefaultCachePriority``.
##   * ``scope``               — ``release`` (default) or
##                               ``intermediate``. L3 PUBLISH-SCOPE: a
##                               RELEASE cache carries only a package's
##                               public-interface binaries (declared
##                               ``executable``/``library`` members); an
##                               INTERMEDIATE cache carries every built
##                               store output. Governs what the PRODUCER
##                               uploads; substitution reads from either
##                               regardless.
##
## ## Paths + precedence
##
##   1. If ``REPRO_CACHES_CONFIG`` is set, ONLY that file is read (it
##      fully replaces the system + user files). Missing => no caches.
##   2. Otherwise the SYSTEM file (``/etc/repro/caches.conf`` on
##      POSIX) is read first, then the per-USER file
##      (``$XDG_CONFIG_HOME/repro/caches.conf`` ~
##      ``~/.config/repro/caches.conf``). The user file OVERRIDES /
##      EXTENDS the system file: a cache whose name repeats replaces
##      the system definition; new names are appended.
##   3. Back-compat: ``REPRO_BINARY_CACHE_URL`` (if set) is folded in
##      as an implicit cache named ``env`` at ``EnvCachePriority``
##      (lowest). Its trusted key comes from the producer cert at
##      ``REPRO_BINARY_CACHE_CERT_PATH`` when that file is present
##      (the single-producer legacy setup trusts its own producer key
##      — explicit, not "trust anything"). With no cert configured the
##      env cache carries NO trusted key and, under default-untrusted,
##      is never substituted from (a MISS).
##
## The loader returns endpoints sorted by ascending priority so
## ``substituteInProcess`` tries the most-preferred cache first and
## falls through to the next on a miss / trust-rejection.

import std/[os, parsecfg, streams, strutils, algorithm, tables]

import ./types
import ../../../repro_peer_cache/src/repro_peer_cache/key_types as peerKeys

const
  DefaultCachePriority* = 30'i32
    ## Priority used for a config cache that omits ``priority``.
    ## Matches the server's ``DefaultPriority`` so an unqualified
    ## client + server agree by default.
  EnvCachePriority* = 1000'i32
    ## Implicit ``REPRO_BINARY_CACHE_URL`` cache sits below every
    ## explicitly-configured cache (higher number = lower preference).

  SystemConfigPathPosix* = "/etc/repro/caches.conf"
  UserConfigRelPath* = "repro/caches.conf"
  ConfigPathEnvVar* = "REPRO_CACHES_CONFIG"
  EnvUrlVar* = "REPRO_BINARY_CACHE_URL"
  EnvCertVar* = "REPRO_BINARY_CACHE_CERT_PATH"
  EnvScopeVar* = "REPRO_BINARY_CACHE_SCOPE"
    ## L3 PUBLISH-SCOPE — scope override for the single-cache publish
    ## path (the ``REPRO_BINARY_CACHE_URL`` env cache the producer
    ## publishes to). ``release`` (default) or ``intermediate``.

type
  CacheConfigError* = object of CatchableError
    ## Raised on a malformed config file (bad hex key, unparsable
    ## priority, …). A MISSING file is not an error — it yields no
    ## caches.

  CacheScope* = enum
    ## L3 PUBLISH-SCOPE — what a cache is intended to carry.
    ##
    ##   * ``csRelease`` — a RELEASE cache: only a package's PUBLIC
    ##     INTERFACE binaries (the ``executable``/``library`` members
    ##     declared in its ``repro.nim``, tagged
    ##     ``publishToBinaryCache``) are uploaded. Intermediate build
    ##     files are NOT pushed. This is the SAFE DEFAULT — a cache
    ##     shared across a fleet or made public should not leak private
    ##     intermediate artefacts, and release binaries are the reusable
    ##     unit another project consumes.
    ##   * ``csIntermediate`` — an INTERMEDIATE cache: EVERY publishable
    ##     built store output is uploaded (public-interface artifacts
    ##     AND private/intermediate ones). Use for a private, high-churn
    ##     build cache where sharing intermediate objects across a
    ##     workspace/CI accelerates incremental rebuilds.
    ##
    ## Private/intermediate built files still participate in develop-mode
    ## invalidation regardless of scope — the scope only governs what is
    ## UPLOADED to a given remote cache, not the local dep model.
    csRelease
    csIntermediate

  CacheEntry* = object
    ## One parsed ``[cache "name"]`` section.
    name*: string
    url*: string
    trustedKeys*: seq[peerKeys.PublicKeyBytes]
    priority*: int32
    scope*: CacheScope

const
  DefaultCacheScope* = csRelease
    ## L3 PUBLISH-SCOPE — the safe default for a cache that omits
    ## ``scope``: RELEASE (only public-interface binaries upload).
    ## Declared after ``CacheScope`` so the enum value is in scope.

# ---------------------------------------------------------------------------
# Path resolution.
# ---------------------------------------------------------------------------

proc systemConfigPath*(): string =
  when defined(windows):
    let base = getEnv("PROGRAMDATA", "C:\\ProgramData")
    result = base / "repro" / "caches.conf"
  else:
    result = SystemConfigPathPosix

proc userConfigPath*(): string =
  let xdg = getEnv("XDG_CONFIG_HOME", "")
  if xdg.len > 0:
    result = xdg / UserConfigRelPath
  else:
    result = getHomeDir() / ".config" / UserConfigRelPath

# ---------------------------------------------------------------------------
# Hex → PublicKeyBytes (65-byte uncompressed ECDSA-P256).
# ---------------------------------------------------------------------------

proc parsePubKeyHex(hex: string): peerKeys.PublicKeyBytes =
  ## Parses a 130-char (65-byte) uncompressed ECDSA-P256 pubkey hex.
  ## Raises ``CacheConfigError`` on a wrong length / non-hex digit.
  let h = hex.strip()
  if h.len != peerKeys.P256PubLen * 2:
    raise newException(CacheConfigError,
      "trusted-public-keys entry must be " & $(peerKeys.P256PubLen * 2) &
      " hex chars (" & $peerKeys.P256PubLen & " bytes); got " & $h.len &
      ": '" & h & "'")
  for i in 0 ..< peerKeys.P256PubLen:
    let hi = h[2 * i]
    let lo = h[2 * i + 1]
    if hi notin HexDigits or lo notin HexDigits:
      raise newException(CacheConfigError,
        "trusted-public-keys entry has non-hex digit at position " &
        $(2 * i) & ": '" & h & "'")
    result[i] = byte((parseHexInt($hi) shl 4) or parseHexInt($lo))

proc parseCacheScope*(raw: string): CacheScope =
  ## Parse a ``scope`` value (case-insensitive). ``release`` / ``rel``
  ## → ``csRelease``; ``intermediate`` / ``inter`` / ``all`` /
  ## ``everything`` → ``csIntermediate``. Raises ``CacheConfigError``
  ## on an unrecognised token so a typo is loud, not silently
  ## release-defaulted.
  case raw.strip().toLowerAscii()
  of "release", "rel", "releases":
    csRelease
  of "intermediate", "inter", "all", "everything":
    csIntermediate
  of "":
    DefaultCacheScope
  else:
    raise newException(CacheConfigError,
      "scope must be 'release' or 'intermediate'; got '" & raw & "'")

proc splitKeyList(raw: string): seq[string] =
  ## Splits a trusted-public-keys value on commas and/or whitespace,
  ## dropping empties. Lets a config write either
  ## ``"04ab…, 04cd…"`` or ``"04ab… 04cd…"``.
  result = @[]
  for tok in raw.multiReplace((",", " ")).splitWhitespace():
    if tok.len > 0:
      result.add(tok)

# ---------------------------------------------------------------------------
# Parser.
# ---------------------------------------------------------------------------

proc sectionCacheName(section: string): string =
  ## Normalises a section header into a cache name. ``std/parsecfg``
  ## already stripped the brackets; a leading ``cache`` word is
  ## optional sugar (``[cache fleet]`` == ``[fleet]``). A quoted name
  ## (``["fleet"]`` / ``[cache "fleet"]``) is tolerated too in case a
  ## future parser preserves the quotes.
  var s = section.strip()
  if s.len > 6 and (s.startsWith("cache ") or s.startsWith("cache\t")):
    s = s[len("cache") .. ^1].strip()
  # Strip surrounding quotes if present.
  if s.len >= 2 and s[0] == '"' and s[^1] == '"':
    s = s[1 ..< ^1]
  result = s

proc parseCachesText*(text, sourceLabel: string): seq[CacheEntry] =
  ## Parses config TEXT into cache entries (order preserved). Raises
  ## ``CacheConfigError`` on a malformed key / value. ``sourceLabel``
  ## is only used in error messages.
  result = @[]
  var stream = newStringStream(text)
  var p: CfgParser
  open(p, stream, sourceLabel)
  defer: close(p)
  var cur = CacheEntry(priority: DefaultCachePriority, scope: DefaultCacheScope)
  var inSection = false
  while true:
    let e = next(p)
    case e.kind
    of cfgEof:
      if inSection:
        result.add(cur)
      break
    of cfgSectionStart:
      if inSection:
        result.add(cur)
      cur = CacheEntry(name: sectionCacheName(e.section),
                       priority: DefaultCachePriority,
                       scope: DefaultCacheScope)
      inSection = true
    of cfgKeyValuePair, cfgOption:
      if not inSection:
        raise newException(CacheConfigError,
          sourceLabel & ": key '" & e.key & "' appears before any " &
          "[cache \"…\"] section")
      case e.key.toLowerAscii()
      of "url":
        cur.url = e.value.strip()
      of "trusted-public-keys", "trusted_public_keys":
        for keyHex in splitKeyList(e.value):
          cur.trustedKeys.add(parsePubKeyHex(keyHex))
      of "priority":
        try:
          cur.priority = int32(parseInt(e.value.strip()))
        except ValueError:
          raise newException(CacheConfigError,
            sourceLabel & ": cache '" & cur.name &
            "' priority is not an integer: '" & e.value & "'")
      of "scope":
        cur.scope = parseCacheScope(e.value)
      else:
        # Unknown keys are ignored (forward-compat for future fields).
        discard
    of cfgError:
      raise newException(CacheConfigError,
        sourceLabel & ": " & e.msg)

proc parseCachesFile*(path: string): seq[CacheEntry] =
  ## Reads + parses one config file. A MISSING file yields ``@[]``
  ## (not an error). Propagates ``CacheConfigError`` on malformed
  ## content.
  if not fileExists(path):
    return @[]
  result = parseCachesText(readFile(path), path)

# ---------------------------------------------------------------------------
# Merge + env fold-in.
# ---------------------------------------------------------------------------

proc mergeByName(base, overlay: seq[CacheEntry]): seq[CacheEntry] =
  ## User file overrides / extends the system file: an overlay cache
  ## whose name repeats a base cache REPLACES it (keeping the base's
  ## slot position for determinism); a new name is appended.
  result = base
  var indexByName = initTable[string, int]()
  for i, c in result:
    indexByName[c.name] = i
  for c in overlay:
    if indexByName.hasKey(c.name):
      result[indexByName[c.name]] = c
    else:
      indexByName[c.name] = result.len
      result.add(c)

proc envCertPubKey(): seq[peerKeys.PublicKeyBytes] =
  ## Reads the producer public key from ``REPRO_BINARY_CACHE_CERT_PATH``
  ## (a bare 130-hex-char ECDSA-P256 pubkey line) if that env var is
  ## set and the file exists. This is the SINGLE-PRODUCER back-compat
  ## trust anchor: a legacy setup that configures its producer cert
  ## trusts THAT producer key for the env cache — explicit, not
  ## "trust anything". Returns ``@[]`` when unavailable (=> the env
  ## cache stays untrusted => a MISS, honouring default-untrusted).
  result = @[]
  let certPath = getEnv(EnvCertVar, "").strip()
  if certPath.len == 0 or not fileExists(certPath):
    return
  for line in readFile(certPath).splitLines():
    let h = line.strip()
    if h.len == 0 or h.startsWith("#"):
      continue
    try:
      result.add(parsePubKeyHex(h))
    except CacheConfigError:
      discard   # not a pubkey line (e.g. a private-key marker); skip.
    break

proc foldEnvUrl(entries: seq[CacheEntry]): seq[CacheEntry] =
  ## Back-compat: if ``REPRO_BINARY_CACHE_URL`` is set AND no
  ## configured cache already names that URL, append an implicit
  ## ``env`` cache. Its trusted key is taken from the producer cert at
  ## ``REPRO_BINARY_CACHE_CERT_PATH`` when present (single-producer
  ## back-compat); otherwise it carries NO trusted keys and — under
  ## default-untrusted — is therefore never substituted from. Kept so
  ## a legacy env-only setup keeps working when a producer cert is
  ## configured, while an env-URL with no producer key is a MISS.
  result = entries
  let envUrl = getEnv(EnvUrlVar, "").strip()
  if envUrl.len == 0:
    return
  for c in entries:
    if c.url == envUrl:
      return   # a configured cache already covers this URL.
  result.add(CacheEntry(
    name: "env",
    url: envUrl,
    trustedKeys: envCertPubKey(),
    priority: EnvCachePriority,
    scope: parseCacheScope(getEnv(EnvScopeVar, ""))))

# ---------------------------------------------------------------------------
# Public entry points.
# ---------------------------------------------------------------------------

proc loadCacheEntries*(): seq[CacheEntry] =
  ## Resolves the effective cache list per the documented precedence
  ## (``REPRO_CACHES_CONFIG`` override, else system+user merge), folds
  ## in the ``REPRO_BINARY_CACHE_URL`` back-compat cache, and returns
  ## the entries. NOT sorted (see ``loadEndpoints``).
  let overridePath = getEnv(ConfigPathEnvVar, "")
  var merged: seq[CacheEntry]
  if overridePath.len > 0:
    merged = parseCachesFile(overridePath)
  else:
    let sys = parseCachesFile(systemConfigPath())
    let usr = parseCachesFile(userConfigPath())
    merged = mergeByName(sys, usr)
  result = foldEnvUrl(merged)

proc publishTargetScope*(): CacheScope =
  ## L3 PUBLISH-SCOPE — resolve the effective scope of the cache the
  ## PRODUCER publishes to. The publish path targets a single endpoint
  ## (``REPRO_BINARY_CACHE_URL``); its scope is resolved with this
  ## precedence:
  ##
  ##   1. ``REPRO_BINARY_CACHE_SCOPE`` env override (``release`` /
  ##      ``intermediate``) — highest, so a one-off publish run can flip
  ##      scope without editing config.
  ##   2. The ``scope`` of a configured ``caches.conf`` cache whose
  ##      ``url`` matches ``REPRO_BINARY_CACHE_URL``.
  ##   3. ``DefaultCacheScope`` (``csRelease``) — the safe default.
  ##
  ## Kept here (next to the config parser) so both the CLI publish
  ## wiring and any diagnostic surface resolve scope identically.
  let envScope = getEnv(EnvScopeVar, "").strip()
  if envScope.len > 0:
    return parseCacheScope(envScope)
  let publishUrl = getEnv(EnvUrlVar, "").strip()
  if publishUrl.len > 0:
    for c in loadCacheEntries():
      if c.url == publishUrl:
        return c.scope
  DefaultCacheScope

proc toEndpoint*(c: CacheEntry): SubstituteEndpoint =
  ## Converts a parsed cache entry into a substitute endpoint with
  ## trust enforcement ENABLED — an endpoint with no trusted keys is
  ## therefore rejected at substitute time (default-untrusted).
  SubstituteEndpoint(
    baseUrl: c.url,
    trustedSigners: c.trustedKeys,
    priority: c.priority,
    enforceTrust: true)

proc loadEndpoints*(): seq[SubstituteEndpoint] =
  ## The CLI/substitute entry point: the effective cache list turned
  ## into trust-enforcing endpoints, sorted by ascending priority
  ## (lower wins). Caches with an empty URL are dropped.
  var entries = loadCacheEntries()
  entries.sort(proc (a, b: CacheEntry): int = cmp(a.priority, b.priority))
  result = @[]
  for c in entries:
    if c.url.len == 0:
      continue
    result.add(toEndpoint(c))

# ---------------------------------------------------------------------------
# Resolved substitute + publish configuration for in-process consumers.
# ---------------------------------------------------------------------------

type
  TrustedCacheConfig* = object
    ## The binary-cache configuration an in-process consumer (the
    ## provider-compile cache, the portable memo cache, and the apply-time
    ## build-action substitute of ``repro infra apply`` / ``repro
    ## deploy-agent``) resolves once and then acts on. Substitution and
    ## publishing are resolved INDEPENDENTLY, because they carry different
    ## trust:
    ##
    ##   * substituting is governed by the R1 trust anchors in
    ##     ``caches.conf`` — every endpoint here comes from
    ##     ``loadEndpoints`` and therefore has ``enforceTrust`` set, so a
    ##     cache with no ``trusted-public-keys`` is never substituted from;
    ##   * publishing needs a producer key the OPERATOR supplied
    ##     (``REPRO_BINARY_CACHE_KEY_PATH`` + ``REPRO_BINARY_CACHE_CERT_PATH``,
    ##     both present on disk). It is never auto-generated: a host that
    ##     was not given a key is a consumer, and a consumer never publishes.
    configured*: bool
      ## At least one cache endpoint is configured and the cache is not
      ## disabled. Required for BOTH substitute and publish.
    keypairOk*: bool
      ## An operator-supplied signing keypair is present. Required for
      ## publish only; substitution verifies signatures and needs no key.
    endpoints*: seq[SubstituteEndpoint]
      ## Trust-enforcing endpoints, ascending priority (``loadEndpoints``).
    publishEndpoint*: string
    keyPath*: string
    certPath*: string
    configError*: string
      ## Set when the config could not be loaded (a malformed
      ## ``caches.conf``). The result is then unconfigured: a config the
      ## loader cannot read grants no trust.

const
  ApplyPublishOptInVar* = "REPRO_APPLY_PUBLISH"
    ## The explicit opt-in that makes an APPLY (``repro infra apply``,
    ## ``repro deploy-agent``) publish the outputs it built. Distinct from the
    ## ``repro build`` publisher's environment on purpose: a developer's shell
    ## exports ``REPRO_BINARY_CACHE_KEY_PATH`` / ``_CERT_PATH`` for ordinary
    ## builds, and ``sudo -E repro infra apply`` from that shell would
    ## otherwise inherit the publisher role and push apply-time outputs that
    ## every fleet host trusts. A keypair says "this host CAN sign"; this
    ## variable says "this apply MAY publish". Both are required.

proc envFlagIsSet(name: string): bool =
  ## The reading shared by the boolean switches of this module: after
  ## surrounding whitespace is stripped and ASCII case is folded, ``1``,
  ## ``true`` and ``yes`` mean "set". Any other value, including ``0``,
  ## ``on`` and the empty string, and an unset variable mean "not set".
  getEnv(name, "").strip().toLowerAscii() in ["1", "true", "yes"]

proc applyPublishOptedIn*(): bool =
  ## ``REPRO_APPLY_PUBLISH=1`` (or ``true`` / ``yes``). Anything else,
  ## including unset, is no.
  envFlagIsSet(ApplyPublishOptInVar)

const BinaryCacheDisableVar* = "REPRO_CACHE_DISABLE"
  ## Turns every in-process substitute and publish path off. Read it only
  ## through ``binaryCacheDisabled``: every path must agree on which values
  ## disable. A second reading is how they once stopped agreeing: the
  ## ``repro build`` publisher took any non-empty value, ``0`` included, as
  ## "off" while every other path took ``0`` as "on".

proc binaryCacheDisabled*(): bool =
  ## ``REPRO_CACHE_DISABLE`` turns every in-process substitute and publish
  ## path off at once, so a wrapper that disables one disables the others.
  ## ``1``, ``true`` and ``yes`` (case and surrounding whitespace ignored)
  ## disable; any other value, including ``0``, leaves the paths on.
  envFlagIsSet(BinaryCacheDisableVar)

proc resolveTrustedCacheConfig*(): TrustedCacheConfig =
  ## Resolve substitution trust and publish credentials.
  ##
  ## Substitution is configured when ``loadEndpoints`` yields at least one
  ## endpoint: a ``caches.conf`` entry, or the back-compat
  ## ``REPRO_BINARY_CACHE_URL`` cache. Each endpoint enforces its own trust
  ## anchors, so an endpoint configured without a trusted key is attempted
  ## and always misses (fail closed), never trusted.
  ##
  ## Publishing targets ``REPRO_BINARY_CACHE_URL`` (else the most-preferred
  ## configured cache) and requires ``REPRO_BINARY_CACHE_KEY_PATH`` and
  ## ``REPRO_BINARY_CACHE_CERT_PATH`` to name files that exist. There is
  ## deliberately NO fallback to an auto-generated keypair (contrast the
  ## developer-side ``mkBinaryCachePublisher``): a generated key is not on a
  ## shared cache's allowed-signer list, and on a host that substitutes it
  ## would make every applying host a publisher whose key the others may be
  ## told to trust. No key means "this host does not publish".
  if binaryCacheDisabled():
    return
  try:
    result.endpoints = loadEndpoints()
  except CatchableError as err:
    result.endpoints = @[]
    result.configError = err.msg
    return
  if result.endpoints.len == 0:
    return
  result.configured = true
  result.publishEndpoint = getEnv(EnvUrlVar, "").strip()
  if result.publishEndpoint.len == 0:
    result.publishEndpoint = result.endpoints[0].baseUrl
  let keyPath = getEnv("REPRO_BINARY_CACHE_KEY_PATH", "")
  let certPath = getEnv(EnvCertVar, "")
  if keyPath.len > 0 and certPath.len > 0 and
      fileExists(keyPath) and fileExists(certPath):
    result.keyPath = keyPath
    result.certPath = certPath
    result.keypairOk = true
