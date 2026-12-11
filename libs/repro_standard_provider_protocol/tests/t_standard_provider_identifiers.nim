## The identifiers the engine and ``repro-standard-provider`` agree on.
##
## ``repro_standard_provider_protocol`` is nothing but these constants, and
## the README says why it exists: the engine and the provider binary are
## built separately, so the artifact id, the root entry point id, the
## root body hash, the package name and the namespace must come from ONE
## place or the two sides drift on a single side's edit. What a test can
## hold it to is therefore the shape those identifiers promise and the
## values they publish:
##
## * the root entry point is named the way the engine names every
##   per-project provider's root, ``<packageName>.root``, and its body hash
##   is a versioned hash of that entry point;
## * the artifact id is the binary's name plus a protocol version, the
##   stable namespace the engine appends the binary's content digest to;
## * the graph lands in the ``project`` namespace, as every project
##   provider's does;
## * each identifier is a non-empty token the length-prefixed invocation
##   key and the ``<namespace>:`` node prefix can carry unambiguously.
##
## The last case pins the published values. They are wire and on-disk
## identities: a provider binary from another build, a persisted graph
## snapshot and the convention tests' requests all carry them verbatim.
## Changing one is a protocol bump, and this file is where the bump is
## recorded, the way ``repro_cmake_trycompile``'s envelope test pins its
## current version.

import std/[strutils, unittest]

import repro_standard_provider_protocol

const
  StandardProviderBinaryName = "repro-standard-provider"
    ## The file name the engine looks for beside ``repro``
    ## (``siblingStandardProviderPath``) and the provider's own name.

proc versionAfter(id, stem: string): string =
  ## The version digits that follow ``stem`` in ``id``, or "" when ``id``
  ## does not start with ``stem`` or has anything but digits after it.
  if not id.startsWith(stem):
    return ""
  let rest = id[stem.len .. ^1]
  if rest.len == 0 or not rest.allCharsInSet(Digits):
    return ""
  rest

proc isToken(id: string): bool =
  ## Non-empty printable ASCII with no whitespace: survives every
  ## string-keyed slot the protocol puts it in without quoting.
  if id.len == 0:
    return false
  for ch in id:
    if ch notin {'!' .. '~'}:
      return false
  true

suite "standard-provider protocol identifiers":
  test "the root entry point is the package's root, as a project provider's is":
    # The engine names a per-project provider's root entry point
    # `<packageName>.root`; the standard provider stands in for that
    # provider and names its own the same way.
    check StandardProviderRootEntryPointId ==
      StandardProviderPackageName & ".root"

  test "the root body hash is a versioned hash of the root entry point":
    let version = versionAfter(StandardProviderRootBodyHash,
      StandardProviderRootEntryPointId & ".v")
    check version.len > 0
    check StandardProviderRootBodyHash != StandardProviderRootEntryPointId

  test "the artifact id is the provider binary's name and a protocol version":
    let version = versionAfter(StandardProviderArtifactId,
      StandardProviderBinaryName & ".v")
    check version.len > 0

  test "the artifact id keeps its namespace once the engine appends a digest":
    # `standardProviderArtifactIdForBinary` appends "." & digest. The
    # namespace must still be the exact prefix of the result, and the
    # digest the exact remainder, so ids of two binaries differ only there.
    const digest = "0123456789abcdef"
    let full = StandardProviderArtifactId & "." & digest
    check full.startsWith(StandardProviderArtifactId & ".")
    check full.rsplit('.', maxsplit = 1) == @[StandardProviderArtifactId, digest]

  test "graphs land in the project namespace, as every project provider's do":
    check StandardProviderNamespace == "project"

  test "every identifier is a token the wire can carry unquoted":
    for id in [StandardProviderArtifactId, StandardProviderRootEntryPointId,
               StandardProviderRootBodyHash, StandardProviderPackageName,
               StandardProviderNamespace]:
      checkpoint "identifier: '" & id & "'"
      check isToken(id)
    # Node and edge ids are authorized by the `<namespace>:` prefix; a
    # namespace that itself contains the separator makes that prefix
    # ambiguous.
    check ':' notin StandardProviderNamespace

  test "the five identifiers are pairwise distinct":
    let ids = [StandardProviderArtifactId, StandardProviderRootEntryPointId,
               StandardProviderRootBodyHash, StandardProviderPackageName,
               StandardProviderNamespace]
    for i in 0 ..< ids.len:
      for j in i + 1 ..< ids.len:
        checkpoint "'" & ids[i] & "' vs '" & ids[j] & "'"
        check ids[i] != ids[j]

  test "the published values":
    check StandardProviderArtifactId == "repro-standard-provider.v1"
    check StandardProviderRootEntryPointId == "standardProvider.root"
    check StandardProviderRootBodyHash == "standardProvider.root.v0"
    check StandardProviderPackageName == "standardProvider"
    check StandardProviderNamespace == "project"
