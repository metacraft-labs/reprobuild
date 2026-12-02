## The host's Nix store resolver for portable records: how a store query's
## answer becomes the binding a portable record writes, and the resolver and
## prefetch a build is configured with.
##
## `repro_core/nix_store_identity` asks the store; `nix_store_binding` is the
## contract the record writer reads. This module joins them, and is what the
## CLI hands the engine (`BuildEngineConfig.portableNixStore`,
## `portableNixStorePrefetch`). Edge-Derived-Identities.md §3.2, the
## amendment "the Nix store root": a store path is bound by the NAR hash the
## local store registered, and every other answer keeps the record on this
## host, saying why.
##
## MOCK POLICY -- NO MOCKS. The mapping cases build query answers directly
## (they are plain values). The resolver cases ask this host's real store,
## and the oracle is two Nix commands the module does not run:
## `nix-store --query --hash` and `nix hash convert`.

import std/[os, osproc, strutils, unittest]

import repro_core/nix_store_identity
import repro_core/nix_store_roots
import repro_local_store/nix_store_binding
import repro_local_store/nix_store_resolver
import repro_test_support/reasoned_skip

const NoNixReason = "[host N/A] no nix-store on PATH; the resolver asks " &
  "this host's real store"

proc oracleNarHash(storePath: string): string =
  let (b32, c1) = execCmdEx("nix-store --query --hash " &
    quoteShell(storePath))
  doAssert c1 == 0, b32
  let (sri, c2) = execCmdEx("nix hash convert --hash-algo sha256 --to sri " &
    quoteShell(b32.strip()))
  doAssert c2 == 0, sri
  sri.strip()

proc realStorePath(): string =
  ## A path this host's store certainly holds: the one Nix runs from.
  var nix = hostNixExecutable()
  while nix.len > 0 and parentDir(nix) != "/nix/store":
    nix = parentDir(nix)
  nix

suite "a store answer becomes a binding":

  test "each answer maps to its binding, with the detail kept":
    let cases = [
      (nsqBound, nsbBound),
      (nsqUnregistered, nsbUnregistered),
      (nsqNotStorePath, nsbNotStorePath),
      (nsqStoreUnqueryable, nsbStoreUnqueryable),
      (nsqRefused, nsbRefused),
      (nsqOutsideStore, nsbRefused)]
    const Sri = "sha256-hM20uyap1a0M9d344I692r+ik4gTMyj60cQWO+hAYP8="
    for (query, binding) in cases:
      let narHash = if query == nsqBound: Sri else: ""
      let got = nixStoreBindingOf(NixStoreQuery(kind: query,
        basename: "b", narHash: narHash, detail: "why " & $query))
      check got.kind == binding
      check got.basename == "b"
      if binding == nsbBound:
        check got.narHash == Sri
        check got.detail == ""
      else:
        check got.narHash == ""
        check got.detail == "why " & $query

  test "a bound answer without an SRI hash is refused, not bound":
    for narHash in ["", "sha256:0abc", "md5-xyz", "sha256-AAAA"]:
      let got = nixStoreBindingOf(NixStoreQuery(kind: nsqBound,
        basename: "b", narHash: narHash))
      check got.kind == nsbRefused
      check got.narHash == ""
      check "NAR hash" in got.detail

suite "the host's resolver":

  test "a path this host's store holds is bound by its registered hash":
    if findExe("nix-store").len == 0:
      skip(NoNixReason)
    else:
      let path = realStorePath()
      let basename = lastPathPart(path)
      let host = hostNixStoreResolution()
      let got = host.resolver(basename)
      check got.kind == nsbBound
      check got.basename == basename
      check got.narHash == oracleNarHash(path)

  test "an unregistered name, a malformed one and an internal one say why":
    if findExe("nix-store").len == 0:
      skip(NoNixReason)
    else:
      let host = hostNixStoreResolution()
      let unknown = host.resolver(
        "0000000000000000000000000000000a-reprobuild-not-in-any-store")
      check unknown.kind == nsbUnregistered
      check host.resolver("not-a-store-path").kind == nsbNotStorePath
      let links = host.resolver(".links")
      check links.kind == nsbRefused
      check links.detail.len > 0

  test "a prefetch answers the later questions without asking again":
    if findExe("nix-store").len == 0:
      skip(NoNixReason)
    else:
      let basename = lastPathPart(realStorePath())
      let host = hostNixStoreResolution()
      host.prefetch(@[basename])
      let afterPrefetch = host.identities.nixStarts
      check afterPrefetch >= 1
      check host.resolver(basename).kind == nsbBound
      check host.identities.nixStarts == afterPrefetch

  test "a store directory other than /nix/store binds nothing":
    let host = hostNixStoreResolution(storeDir = "/tmp/elsewhere/nix/store")
    check not host.binds
    check hostNixStoreResolution().binds
    let got = host.resolver(
      "0000000000000000000000000000000a-anything")
    check got.kind == nsbRefused
    check "/tmp/elsewhere/nix/store" in got.detail
    check DefaultNixStoreDir in got.detail
