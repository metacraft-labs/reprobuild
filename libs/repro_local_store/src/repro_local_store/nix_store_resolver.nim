## The host's Nix store resolver: what a build is configured with
## (`BuildEngineConfig.portableNixStore` and `portableNixStorePrefetch`) so
## that a portable record names a store path it read by that path's NAR hash.
##
## `repro_core/nix_store_identity` asks the local store which NAR hash it
## registered for a path. `nix_store_binding` is the contract the record
## writer reads. This module turns one into the other, and builds the
## resolver and the prefetch over ONE `NixStoreIdentities` per build, so
## every question a build asks shares one batched store query and one set of
## answers (Edge-Derived-Identities.md §3.2, the amendment "the Nix store
## root").
##
## What the binding promises, and so what is refused:
##
## * `nsbBound` carries the basename asked about and a NAR hash in SRI form
##   (`sha256-<base64>`). An answer that would not (no hash, another
##   spelling) is refused rather than bound, so the record writer never
##   compares two spellings of one hash.
## * Only `/nix/store` is bound: store paths embed absolute references to
##   their store directory, so a path in another store directory is not the
##   same path. A host whose store directory is another answers
##   `nsbRefused` for every name, saying which directory it has.
## * An access outside the store, or to the store's own entries (`.links`),
##   is `nsbRefused` with the store's detail.
##
## THREADS. The engine asks both procs on its scheduler thread. They capture
## the `NixStoreIdentities` ref, which keeps it alive for as long as the
## configuration that holds them, and its own lock guards its tables.

import std/strutils

import repro_core/nix_store_identity
import repro_core/nix_store_roots
import ./nix_store_binding

type
  HostNixStoreResolution* = object
    ## One build's resolver and prefetch, and the identities they share
    ## (exposed for tests that count store queries).
    identities*: NixStoreIdentities
    resolver*: NixStoreResolver
    prefetch*: NixStorePrefetch
    binds*: bool
      ## Whether this host's store can bind anything: false when its store
      ## directory is not `DefaultNixStoreDir`, where every answer is
      ## `nsbRefused`. A configuration installs no resolver then
      ## (`wirePortableCache`), so nothing treats `/nix/store` as bound.

template isSriSha256(narHash: string): bool = isSha256Sri(narHash)

proc nixStoreBindingOf*(query: NixStoreQuery): NixStoreBinding =
  ## The binding a portable record writes for one store answer.
  result.basename = query.basename
  case query.kind
  of nsqBound:
    if not isSriSha256(query.narHash):
      result.kind = nsbRefused
      result.detail = "the store answered for " & query.basename &
        " with a NAR hash that is not in SRI form (" &
        (if query.narHash.len == 0: "none" else: query.narHash) &
        "), so it is not bound"
    else:
      result.kind = nsbBound
      result.narHash = query.narHash
  of nsqUnregistered:
    result.kind = nsbUnregistered
    result.detail = query.detail
  of nsqNotStorePath:
    result.kind = nsbNotStorePath
    result.detail = query.detail
  of nsqStoreUnqueryable:
    result.kind = nsbStoreUnqueryable
    result.detail = query.detail
  of nsqRefused, nsqOutsideStore:
    result.kind = nsbRefused
    result.detail = query.detail

proc refusingResolver(detail: string): NixStoreResolver =
  ## A resolver that refuses every name, saying why.
  result = proc(basename: string): NixStoreBinding {.gcsafe, raises: [].} =
    NixStoreBinding(kind: nsbRefused, basename: basename, detail: detail)

proc boundResolver(identities: NixStoreIdentities): NixStoreResolver =
  ## The resolver over `identities`.
  result = proc(basename: string): NixStoreBinding {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      result = nixStoreBindingOf(identities.identityOf(basename))

proc boundPrefetch(identities: NixStoreIdentities): NixStorePrefetch =
  ## The prefetch over `identities`.
  result = proc(basenames: seq[string]) {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      identities.prefetch(basenames)

proc hostNixStoreResolution*(storeDir = nixStoreDir(); nix = ""):
    HostNixStoreResolution =
  ## A fresh resolver and prefetch over this host's store, for one build.
  ## `nix` is the Nix to ask ("" is the host's, `hostNixExecutable`); only
  ## tests name another.
  ##
  ## Each closure is made by a proc of its own, so each has an environment
  ## of its own holding the shared `identities`. Written as two closures in
  ## this proc they shared one environment, and the Nim this was found with
  ## (the 2.3.1 codetracer fork) moved that environment into the resolver,
  ## the first closure built, and built the prefetch from the moved-from,
  ## nil variable: the prefetch's first call (the engine makes it whenever a
  ## portable record reads a store path) dereferenced the nil environment
  ## and crashed the build with SIGSEGV.
  let identities = newNixStoreIdentities(storeDir, nix)
  result.identities = identities
  if storeDir != DefaultNixStoreDir:
    result.resolver = refusingResolver("this host's Nix store directory " &
      "is " & storeDir & ", and only " & DefaultNixStoreDir & " is bound: " &
      "store paths embed their store directory, so a path elsewhere is " &
      "not the same path")
    result.prefetch = proc(basenames: seq[string]) {.gcsafe, raises: [].} =
      discard
    return
  result.binds = true
  result.resolver = boundResolver(identities)
  result.prefetch = boundPrefetch(identities)
