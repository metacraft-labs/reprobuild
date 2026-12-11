## The engine accepts what the standard-provider protocol describes.
##
## The protocol's constants are only worth sharing if the two sides they
## are shared between accept each other. This test plays both: run with
## the provider protocol's ``--repro-provider-request`` /
## ``--repro-provider-response`` arguments, the binary answers as
## ``repro-standard-provider`` does — a manifest with one project-root
## entry point named and hashed by the protocol, and a graph fragment that
## echoes the request's identity. Run without them, it drives the engine's
## real refresh (``refreshProviderGraph``) against itself with the
## ``RefreshConfig`` the engine's Tier 2b dispatch builds from the same
## constants, so every manifest and fragment check the engine applies to
## the real provider is applied here.
##
## What it holds the protocol to: the root entry point the engine asks for
## is one the provider advertises, the body hash the manifest publishes is
## the one the fragment is stored under, the fragment lands in the
## protocol's namespace, and the stored graph is attributed to the
## protocol's artifact namespace plus the binary's digest. A protocol value
## the engine refuses -- an empty entry point id or body hash -- fails the
## refresh here instead of on the first convention-only build.

import std/[os, strutils, unittest]

import repro_provider_runtime
import repro_standard_provider_protocol

const
  ProjectRootSchemaId = "reprobuild.project-root.v1"
  GraphFragmentSchemaId = "reprobuild.graph-fragment.v1"
  RecipePackage = "conventionOnlyPackage"
    ## The package whose graph is refreshed. The refresh keys it by the
    ## recipe's package, never by the shared provider's own name.

proc standardProviderManifest(providerArtifactId: string): ProviderManifest =
  ## The manifest ``repro-standard-provider`` advertises: one project-root
  ## entry point, named, labelled and hashed by the protocol.
  let artifactId =
    if providerArtifactId.len > 0: providerArtifactId
    else: StandardProviderArtifactId
  ProviderManifest(
    providerArtifactId: artifactId,
    protocolVersion: ProviderProtocolVersion,
    entryPoints: @[GraphEntryPointDescriptor(
      id: StandardProviderRootEntryPointId,
      kind: gpkProjectRoot,
      stableName: StandardProviderPackageName,
      bodyHash: StandardProviderRootBodyHash,
      argumentSchemaId: ProjectRootSchemaId,
      outputSchemaId: GraphFragmentSchemaId)])

proc serveOneRequest(args: seq[string]) =
  let paths = parseProviderProtocolArgs(args)
  let request = readProviderRequestFile(paths.requestPath)
  let manifest = standardProviderManifest(request.providerArtifactId)
  case request.kind
  of prkManifest:
    writeProviderResponseFile(paths.responsePath, manifestResponse(manifest))
  of prkGraphInvocation:
    var fragment = GraphFragment(
      entryPointId: request.entryPointId,
      entryPointBodyHash: request.entryPointBodyHash,
      arguments: request.arguments,
      namespace: request.namespace)
    fragment.fragmentDigest = computeGraphFragmentDigest(fragment)
    writeProviderResponseFile(paths.responsePath,
      graphResponse(manifest, fragment))
  of prkDevEnvIntrospection:
    quit("this provider has no dev-env entry point", 2)

let cliArgs = commandLineParams()
if "--repro-provider-request" in cliArgs:
  serveOneRequest(cliArgs)
  quit(0)

proc engineArtifactId(binaryPath: string): string =
  ## What ``standardProviderArtifactIdForBinary`` makes of a binary.
  StandardProviderArtifactId & "." & fileContentDigest(binaryPath)

proc engineRefreshConfig(storeRoot, projectRoot: string): RefreshConfig =
  ## The ``RefreshConfig`` the engine's Tier 2b dispatch builds.
  let binary = getAppFilename()
  RefreshConfig(
    storeRoot: storeRoot,
    projectId: RecipePackage,
    providerBinaryPath: binary,
    providerArtifactId: engineArtifactId(binary),
    rootEntryPointId: StandardProviderRootEntryPointId,
    rootArguments: projectRoot,
    namespace: StandardProviderNamespace,
    lockSliceId: "lock-slice",
    activity: "build",
    providerWorkingDir: projectRoot)

let scratchRoot = getTempDir() / ("repro-standard-provider-protocol-" &
  $getCurrentProcessId())

proc freshDir(name: string): string =
  result = scratchRoot / name
  removeDir(result)
  createDir(result)

suite "the engine accepts the standard-provider protocol":
  teardown:
    removeDir(scratchRoot)

  test "the root entry point the engine asks for is advertised, and refreshed":
    let projectRoot = freshDir("project")
    let config = engineRefreshConfig(freshDir("store"), projectRoot)
    let report = refreshProviderGraph(config)

    check report.invoked.len == 1
    check report.invoked[0].entryPointId == StandardProviderRootEntryPointId
    check report.invoked[0].arguments == projectRoot

    let snapshot = report.snapshot
    check snapshot.providerArtifactId == config.providerArtifactId
    check snapshot.manifest.entryPoints.len == 1
    check snapshot.fragments.len == 1
    let stored = snapshot.fragments[0]
    check stored.entryPointId == StandardProviderRootEntryPointId
    check stored.entryPointBodyHash == StandardProviderRootBodyHash
    check stored.namespace == StandardProviderNamespace
    check stored.providerArtifactId == config.providerArtifactId
    check stored.invocationKey == graphInvocationKey(RecipePackage,
      StandardProviderRootEntryPointId, projectRoot, "lock-slice", "build",
      StandardProviderNamespace)

  test "the stored graph is attributed to the protocol's artifact namespace":
    let config = engineRefreshConfig(freshDir("store-ns"), freshDir("project-ns"))
    let snapshot = refreshProviderGraph(config).snapshot
    check snapshot.providerArtifactId.startsWith(StandardProviderArtifactId & ".")
    check snapshot.providerArtifactId.len > StandardProviderArtifactId.len + 1

  test "a second refresh of the same binary reuses the stored graph":
    let storeRoot = freshDir("store-reuse")
    let projectRoot = freshDir("project-reuse")
    let config = engineRefreshConfig(storeRoot, projectRoot)
    discard refreshProviderGraph(config)
    let again = refreshProviderGraph(config)
    check again.invoked.len == 0
    check again.snapshot.fragments.len == 1
    check again.snapshot.fragments[0].entryPointBodyHash ==
      StandardProviderRootBodyHash

  test "the engine's manifest reader accepts the provider's manifest":
    let binary = getAppFilename()
    let artifactId = engineArtifactId(binary)
    let manifest = readProviderManifest(
      ProviderExecutionConfig(binaryPath: binary,
        tempRoot: freshDir("manifest")), artifactId)
    check manifest.providerArtifactId == artifactId
    check manifest.entryPoints.len == 1
    check manifest.entryPoints[0].id == StandardProviderRootEntryPointId
    check manifest.entryPoints[0].bodyHash == StandardProviderRootBodyHash
    check manifest.entryPoints[0].stableName == StandardProviderPackageName
    check manifest.entryPoints[0].kind == gpkProjectRoot

  test "the root entry point is not the package's dev-env entry point":
    # The engine derives a package's dev-env introspection entry point from
    # its name; the root must not collide with it in the manifest.
    check StandardProviderRootEntryPointId !=
      devEnvIntrospectionEntryPointId(StandardProviderPackageName)
