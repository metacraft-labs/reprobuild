## ReproOS-Generations-And-Foreign-Packages A2.5 — closure walk.
##
## From a single manifest's ``depReferences`` we recursively enqueue
## substitute requests for the closure. The build engine's existing
## topological-sort + pool-capacity handles parallelism — we just
## walk the dep graph and emit ``substitute(K)`` requests in dep
## order.
##
## ## Algorithm
##
## 1. Push the root entry-key on the work queue.
## 2. Pop entry-key K.
## 3. Fetch K's manifest, or use this endpoint's verified in-memory copy.
## 4. Check its entry identity and the endpoint's current signer policy.
## 5. For each ``dep`` in the manifest's ``depReferences`` →
##    push the dep onto the queue (skip if visited).
## 6. Record (K, manifest) in the visit set.
## 7. After the BFS completes, return the topologically-sorted plan:
##    leaves first.
##
## The plan is a ``seq[SubstitutePlan]`` the scheduler-executor
## consumes; each element is one ``bakBinaryCacheSubstitute`` action.
##
## ## Why BFS, not DFS?
##
## BFS over the manifest dep refs lets the closure walker overlap
## **all** manifest fetches at one level — the work queue keeps the
## HTTP pool saturated with manifest GETs while the per-payload
## sinks consume bandwidth. Nix uses the same shape in its
## substitution-goal.cc.

import std/[strutils, tables]

import ./types
import ./http_pool
import ./manifest_codec
import ../../../repro_binary_cache_server/src/repro_binary_cache_server/types as bcsTypes
import ../../../repro_binary_cache_server/src/repro_binary_cache_server/key as bcsKey

type
  SubstitutePlan* = object
    entryKeyHex*: string
    manifest*: BinaryCacheManifest
    sourceEndpoint*: SubstituteEndpoint

  ClosureWalkError* = object of CatchableError

  ClosureWalkTrustError* = object of ClosureWalkError
    ## The walk refused a manifest on TRUST: it verified, but its producer
    ## key is not one this endpoint anchors (or the endpoint anchors none).
    ## A distinct type so a caller can tell "refused" from "absent" without
    ## reading the message; `substituteInProcess` folds it into
    ## `InProcessOutcome.trustRejected` across every endpoint it tried.

  ClosureWalkAbsentError* = object of ClosureWalkError
    ## The endpoint answered that the ROOT's key does not exist (HTTP 404 for
    ## its manifest). Only this means "nothing is published there": a
    ## transport failure, a refusal, a manifest that does not verify, or a
    ## missing closure member raise another `ClosureWalkError`, so a caller
    ## that treats a key as free (a path-set slot) can tell the two apart.
    evictedManifestHex*: string
      ## Set when the endpoint said it evicted the entry
      ## (``EvictedManifestHeader``): the BLAKE3 hex of the manifest it still
      ## stores, which says whose the key is and which that producer names to
      ## replace it. Empty for a key nothing was published under.

proc hexOfDigest(d: Blake3Hash): string =
  bcsKey.digestToHex(d)

proc evictedManifestDigest*(value: string): string =
  ## The digest a cache's ``EvictedManifestHeader`` carries, or "" when the
  ## header is absent or is not 64 hex characters.
  let hex = value.strip().toLowerAscii()
  if hex.len == 64 and hex.allCharsInSet(HexDigits): hex else: ""

proc evictedManifestName*(digestHex: string): string =
  ## How a publish names the manifest of an evicted entry it replaces. The
  ## cache refuses the name once the entry is served again.
  EvictedManifestPrefix & digestHex

proc fetchManifestRaw(pool: HttpPool;
                      endpoint: SubstituteEndpoint;
                      entryKeyHex: string): seq[byte] =
  let url = endpoint.baseUrl & "/manifests/" & entryKeyHex
  let (statusCode, body, headers) = pool.getEntireResponse(url)
  if statusCode == 404:
    let evicted = evictedManifestDigest(
      headerValue(headers, EvictedManifestHeader))
    let absent = newException(ClosureWalkAbsentError, "GET " & url &
      (if evicted.len > 0: ": the cache evicted this entry (HTTP 404)"
       else: ": no such entry (HTTP 404)"))
    absent.evictedManifestHex = evicted
    raise absent
  if statusCode != 200:
    raise newException(ClosureWalkError,
      "GET " & url & " failed: HTTP " & $statusCode)
  return body

proc raiseIfEvicted*(pool: HttpPool; endpoint: SubstituteEndpoint;
                     entryKeyHex: string) =
  ## Asks again for a manifest the endpoint served before one of its payloads
  ## answered 404. Raises ``ClosureWalkAbsentError`` when the endpoint now says
  ## it evicted the entry: the sweep ran between the two requests. Any other
  ## answer, and a failure to get one, returns: the payload's own failure is
  ## then what the caller reports.
  try:
    discard fetchManifestRaw(pool, endpoint, entryKeyHex)
  except ClosureWalkAbsentError as e:
    if e.evictedManifestHex.len > 0:
      raise e
  except CatchableError:
    discard

proc isTrustedSigner(endpoint: SubstituteEndpoint;
                     m: BinaryCacheManifest): bool =
  ## Reprobuild-Binary-Cache-Fleet R1 — per-cache trust anchor check.
  ## The cryptographic signature has ALREADY been verified by
  ## ``decodeAndVerify``; this asserts the signing producer key is one
  ## the config trusts FOR THIS cache. Default-untrusted: when
  ## ``enforceTrust`` is set, an empty trusted-signer list trusts
  ## NOBODY (a MISS). Pre-R1 callers leave ``enforceTrust = false`` so
  ## an empty list keeps the legacy "trust the verified producer"
  ## behaviour.
  if endpoint.trustedSigners.len == 0:
    return not endpoint.enforceTrust
  for ts in endpoint.trustedSigners:
    if ts == m.producerPubKey:
      return true
  return false

proc fetchAndVerifyManifest*(ctx: ClientContext;
                             pool: HttpPool;
                             endpoint: SubstituteEndpoint;
                             entryKeyHex: string): BinaryCacheManifest =
  let cacheKey = (endpointUrl: endpoint.baseUrl, entryKeyHex: entryKeyHex)
  let m =
    if ctx.manifestCache.hasKey(cacheKey):
      ctx.manifestCache[cacheKey]
    else:
      let bytes = fetchManifestRaw(pool, endpoint, entryKeyHex)
      try:
        manifest_codec.decodeAndVerify(bytes)
      except ClientManifestError as e:
        raise newException(ClosureWalkError,
          "manifest " & entryKeyHex & " from " & endpoint.baseUrl &
          ": " & e.msg)
  if bcsKey.cacheEntryKeyHex(m.entryKey) != entryKeyHex.toLowerAscii():
    raise newException(ClosureWalkError,
      "manifest entry key does not match requested entry key " & entryKeyHex)
  # Default-untrusted trust-anchor gate: reject a manifest whose
  # (signature-verified) producer key is not trusted for this cache.
  # This fires BEFORE the closure is walked so an untrusted root never
  # even enumerates its dep graph, and the endpoint falls through to
  # the next configured cache. Recheck even a cached manifest: the current
  # endpoint's trust configuration can differ from the preceding request.
  if not isTrustedSigner(endpoint, m):
    raise newException(ClosureWalkTrustError,
      "manifest " & entryKeyHex & " from " & endpoint.baseUrl &
      ": producer key not trusted for this cache " &
      "(default-untrusted): rejected")
  ctx.manifestCache[cacheKey] = m
  return m

proc planClosure*(ctx: ClientContext;
                  pool: HttpPool;
                  endpoint: SubstituteEndpoint;
                  rootEntryKeyHex: string): seq[SubstitutePlan] =
  ## BFS over manifest dep refs; returns a topologically-sorted plan
  ## (leaves first). Each ``SubstitutePlan`` is one
  ## ``bakBinaryCacheSubstitute`` action the engine schedules.
  var visited = initTable[string, BinaryCacheManifest]()
  var workQueue: seq[string] = @[rootEntryKeyHex]
  var depEdges = initTable[string, seq[string]]()

  while workQueue.len > 0:
    let key = workQueue[0]
    workQueue.delete(0)
    if visited.hasKey(key):
      continue
    let manifest =
      try:
        fetchAndVerifyManifest(ctx, pool, endpoint, key)
      except ClosureWalkAbsentError as e:
        # Only the root's absence is "not published"; a member missing
        # under a published root is a broken closure.
        if key == rootEntryKeyHex:
          raise
        raise newException(ClosureWalkError,
          "closure member " & key & " of " & rootEntryKeyHex &
          " is missing: " & e.msg)
    visited[key] = manifest
    var children: seq[string] = @[]
    for depRef in manifest.depReferences:
      let depHex = hexOfDigest(depRef)
      children.add(depHex)
      if not visited.hasKey(depHex):
        workQueue.add(depHex)
    depEdges[key] = children

  # Topological sort: Kahn's algorithm in reverse so dependencies come
  # before dependents. Equivalent to a post-order DFS over depEdges.
  var indegree = initTable[string, int]()
  for key in visited.keys:
    indegree[key] = 0
  for key, children in depEdges:
    for child in children:
      if indegree.hasKey(child):
        indegree[child] = indegree[child] + 1
  # Reverse direction for "deps first": treat each (key -> child) as
  # an edge "child must come before key". So a dep with indegree=0
  # (no parents) becomes the LAST item, and a leaf with no children
  # becomes the FIRST. We invert the typical Kahn shape.
  # Simpler: emit a post-order DFS visit.
  var emitted = initTable[string, bool]()
  var plan: seq[SubstitutePlan] = @[]
  proc visit(key: string) =
    if emitted.getOrDefault(key, false):
      return
    emitted[key] = true
    if depEdges.hasKey(key):
      for child in depEdges[key]:
        if visited.hasKey(child):
          visit(child)
    plan.add(SubstitutePlan(
      entryKeyHex: key,
      manifest: visited[key],
      sourceEndpoint: endpoint))
  visit(rootEntryKeyHex)
  return plan
