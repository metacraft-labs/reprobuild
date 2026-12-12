## repro_workspace_manifests/compose.nim
##
## M8 — Manifest-layer composition. Walks the `manifest` array of a
## `.repo/workspace.toml` (M5 surface), acquires each manifest repo
## (clone-on-first-use via the M2 `bakWorkspaceVcs` adapter for
## `url`-backed layers, in-tree for `local_path`-backed layers),
## resolves each layer's project file through the M6 single-project
## resolver, and merges the per-layer `ResolvedProject` values into one
## flat `ResolvedProject` with per-repo provenance attached.
##
## Layer order
## -----------
##
## Layers are processed in the order they appear in the workspace TOML.
## The four visibility tiers from
## ``Workspace-And-Develop-Mode.md`` §"Workspace Composition and Manifest
## Layers" are `public`, `org`, `team`, and `private` / `personal`. The
## composer does NOT enforce a particular tier ordering — the milestone
## treats source order as the merge order ("later layers shadow earlier
## ones"). A workspace that lists a private layer first and a public
## layer second therefore gets a public-shadows-private result, and the
## TOML reader is the right place to enforce a per-tier ordering rule if
## a future milestone introduces one. M8 only encodes the merge rule.
##
## Shadowing vs. appending
## -----------------------
##
## For each layer's repos:
##
## - If a repo's `(name, path, projectRemote)` triple matches a triple
##   already present from an EARLIER layer, the later layer's
##   `ResolvedRepo` REPLACES the earlier one in place (the position in
##   `repos` is preserved so source order across the whole composition
##   stays stable). This is how a private manifest overrides a public
##   manifest entry for the same repo — typically with a different
##   `revision`.
## - Otherwise the repo is APPENDED to the flat list. A repo that a
##   later layer declares with a different path or remote is treated as
##   a NEW repo, not a shadow.
##
## After every layer has been merged the M6 duplicate-detection rule is
## re-run against the final flattened triples. This guards against a
## single layer that introduces an actual ambiguity (two distinct
## fragments with the same triple) — the M6 resolver already catches
## intra-layer duplicates while building each per-layer
## `ResolvedProject`, but the post-composition rerun catches any
## edge-case duplicate the per-layer pass could not have seen.
##
## Engine seam
## -----------
##
## `url`-backed layers schedule a `bakWorkspaceVcs.clone` build action
## via M2's `gitCloneAction`. The caller MUST ensure a
## `WorkspaceVcsExecutor` is registered before invoking
## `composeManifestLayers`; in practice that means
## `installGitVcsExecutor()` from `git_actions`. The composer treats a
## pre-existing target directory as a no-op (idempotent on second-call
## semantics): it skips the action and reads the manifest contents
## directly from disk. Fresh clones execute through `runBuild` so the
## action cache and engine-level diagnostics participate uniformly.
##
## Error policy
## ------------
##
## Reuses M5's `WorkspaceManifestParseError` (same rationale as M6 and
## M7): every failure either originates inside an M5 reader or M6
## resolver, or it is a shape rule on top of those — "manifest layer
## could not be acquired", "layer is missing a `projects/<p>.toml` for
## the named project", "post-composition duplicate triple". The
## diagnostic carries the manifest URL or local path in `path` so the
## user can tell WHICH layer failed.

import std/[options, os, strutils, tables]
import types
import diagnostics
import reader
import resolver
import provenance
import settings
import workspace_branch
import repro_build_engine
import git_tool
import git_actions
import repro_core/url_redaction

# ---- M25 public surface ---------------------------------------------------
#
# M25 ("private manifest layering integrated end-to-end") layers a small
# options surface on top of the M8 composer:
#
# - The diagnostic for an unreachable URL-backed manifest layer carries a
#   stable ``manifest-layer-unreachable:`` prefix and explicitly names the
#   visibility tier ("public" / "org" / "team" / "private" / "personal").
#   This is the "structured diagnostic naming the private layer" the M25
#   spec requires when a public-only user runs ``repro workspace init`` on
#   a workspace that lists a layer they cannot fetch.
#
# - ``ComposeOptions.skipInaccessibleLayers = true`` flips the failure
#   mode: instead of raising, the offending layer is captured as a
#   ``SkippedLayer`` entry and composition continues with the remaining
#   layers. M9's ``runWorkspaceInitCommand`` surfaces this through the
#   ``--allow-missing-layers`` CLI flag, so the public-only user can still
#   ``init`` the public subset of a mixed workspace. The list of dropped
#   layers is returned alongside the composed project so callers can
#   record them in their structured reports.

type
  ComposeOptions* = object
    ## Optional composer behavior toggles. The zero value reproduces the
    ## strict M8 semantics: any layer failure is a fatal
    ## ``WorkspaceManifestParseError``.
    ##
    ## ``skipInaccessibleLayers`` — when ``true``, an unreachable
    ## URL-backed layer (clone failure) is downgraded to a structured
    ## ``SkippedLayer`` entry in the result. The composer continues with
    ## the remaining layers. A failed ``local_path`` layer is still
    ## fatal — those are operator-controlled and a missing local path is
    ## almost certainly a typo, not an access-control event.
    skipInaccessibleLayers*: bool
    layersMayOmitProject*: bool
      ## When ``true``, a layer that does not declare the requested project
      ## (no ``projects/<p>.toml``) contributes nothing instead of failing
      ## the composition — the additive reading of "manifests compose
      ## additively" (Workspace-And-Develop-Mode.md §"Layering Rules") that a
      ## caller LOOKING A NAME UP needs: the RA-27 sync scope asks "which
      ## repos does project <p> have across this workspace's layers", and a
      ## layer that does not know <p> simply has none. Off by default, and
      ## then the rule is per layer (``ManifestLayer.from_settings``):
      ## settings-file layers are additive per project
      ## (Workspace-Settings-Files.md §4), layers listed in the legacy state
      ## file keep the M8 contract (Workspace-Management.milestones.org M8,
      ## ``test_m8_layer_missing_project_raises``) that a layer lacking the
      ## project fails the composition, naming the layer. Either way a name NO
      ## layer declares raises with ``noLayerDeclaresProjectTag``.

  SkippedLayer* = object
    ## One per layer dropped because of an unreachable remote when
    ## ``ComposeOptions.skipInaccessibleLayers`` is set. Carries enough
    ## structured detail for ``runWorkspaceInitCommand`` to emit it in
    ## the init-report JSON without losing the diagnostic.
    index*: int
    provenance*: string
    visibility*: WorkspaceVisibility
    diagnostic*: string

  ComposeResult* = object
    ## Extended composer outcome. Mirrors
    ## ``composeManifestLayers`` for the ``project`` payload and adds the
    ## skipped-layer list. ``composeManifestLayers`` keeps returning
    ## ``ResolvedProject`` directly so existing callers don't change
    ## shape; new callers (M25 init flow) use ``ComposeResult`` to access
    ## ``skippedLayers``.
    project*: ResolvedProject
    skippedLayers*: seq[SkippedLayer]

const
  noLayerDeclaresProjectTag* = "no-manifest-layer-declares-project:"
    ## Stable marker prepended to the ``innerMessage`` of the diagnostic the
    ## composer raises when NO layer declares the requested project. Callers
    ## that look a name up (the sync scope filter) tell "unknown name" from a
    ## genuine composition failure by it, rather than by message wording.
  manifestLayerUnreachableTag* = "manifest-layer-unreachable:"
    ## Stable marker prepended to the ``innerMessage`` of every
    ## structured diagnostic raised when a URL-backed manifest layer
    ## fails to fetch. JSON-mode consumers grep on this tag to tell an
    ## access-denied event apart from a generic resolver error.

# ---- helpers --------------------------------------------------------------

proc visibilityFromString(layerLabel, raw: string): WorkspaceVisibility =
  ## Map the TOML `visibility` string to the canonical enum tier. The
  ## workspace schema accepts both "private" and "personal" for the
  ## per-developer tier (they are used interchangeably in
  ## Workspace-And-Develop-Mode.md §"Workspace Composition"); the enum
  ## carries one canonical name (`wvPersonal`).
  case raw
  of "public": wvPublic
  of "org": wvOrg
  of "team": wvTeam
  of "private", "personal": wvPersonal
  else:
    raiseManifestError(layerLabel, "manifest[].visibility",
      schemaWorkspaceStateV1, schemaWorkspaceStateV1,
      "unknown visibility tier '" & raw &
        "' (expected one of: public, org, team, private, personal)")

proc sanitizeForPath(raw: string): string =
  ## Turn a manifest URL or local-path string into a filesystem-safe
  ## suffix for the per-layer clone directory under `.repo/`. Any
  ## character that isn't alphanumeric, dash, dot, or underscore is
  ## replaced with `-`. The result is folded down to a bounded length so
  ## a pathological URL can't blow up the directory name.
  var raw1 = newStringOfCap(raw.len)
  for ch in raw:
    case ch
    of 'A'..'Z', 'a'..'z', '0'..'9', '-', '.', '_': raw1.add(ch)
    else: raw1.add('-')
  # Collapse runs of `-` so we don't end up with absurd dashes.
  var collapsed = newStringOfCap(raw1.len)
  var prevDash = false
  for ch in raw1:
    if ch == '-':
      if not prevDash: collapsed.add(ch)
      prevDash = true
    else:
      collapsed.add(ch)
      prevDash = false
  if collapsed.len > 80:
    collapsed.setLen(80)
  result = collapsed.strip(chars = {'-'}, leading = true, trailing = true)
  if result.len == 0:
    result = "layer"

proc layerDirName(index: int; entry: ManifestLayer): string =
  ## Filesystem name used for `url`-backed layer checkouts under
  ## `<workspaceRoot>/.repo/`. The index makes the directory unique even
  ## if two layers share the same sanitized URL suffix.
  let urlOrLocal =
    if entry.url.isSome and entry.url.get().len > 0: entry.url.get()
    elif entry.local_path.isSome and entry.local_path.get().len > 0:
      entry.local_path.get()
    else: "layer"
  "manifests-" & $index & "-" & sanitizeForPath(urlOrLocal)

proc layerLabel(entry: ManifestLayer): string =
  ## Human-facing identifier for a manifest layer (used as the `path`
  ## field on diagnostics and as the `manifestLayer` provenance string
  ## on each composed `ResolvedRepo`). Prefers `url` when present (the
  ## remote source of record), falling back to `local_path` when the
  ## layer is in-tree.
  if entry.url.isSome and entry.url.get().len > 0:
    entry.url.get()
  elif entry.local_path.isSome and entry.local_path.get().len > 0:
    entry.local_path.get()
  else:
    "<unknown manifest layer>"

proc visibilityTierLabel(v: WorkspaceVisibility): string =
  ## Canonical lowercase label used in diagnostics. ``wvPersonal`` maps
  ## back to ``"private"`` because the M25 spec language is "public /
  ## private" (the schema-side "personal" synonym is for the
  ## per-developer overlay; in diagnostics the broader "private" word is
  ## what the operator expects to see).
  case v
  of wvPublic: "public"
  of wvOrg: "org"
  of wvTeam: "team"
  of wvPersonal: "private"

proc acquireUrlLayer(
    workspaceRoot, workspaceTomlPath: string;
    layerIdx: int;
    entry: ManifestLayer;
    visibility: WorkspaceVisibility): string =
  ## Acquire a `url`-backed manifest layer. Returns the absolute path of
  ## the on-disk checkout (a `manifests-<i>-<sanitized>` directory
  ## under `<workspaceRoot>/.repo/`).
  ##
  ## On first invocation the M2 `gitCloneAction` is scheduled through
  ## the build engine; the engine's registered `WorkspaceVcsExecutor`
  ## (typically `git_actions.executeWorkspaceVcsAction`, installed via
  ## `installGitVcsExecutor()`) performs the clone. On subsequent calls
  ## the target directory already exists and the composer treats the
  ## layer as available without re-running the clone — the action cache
  ## otherwise restores only the receipt, not the working tree, so we
  ## cannot rely on a cache hit to re-materialize the manifest checkout.
  ##
  ## On fetch failure the raised diagnostic carries the stable
  ## ``manifest-layer-unreachable:`` prefix and explicitly names the
  ## visibility tier ("public" / "org" / "team" / "private") so a
  ## public-only user reading the M9 init report can tell which layer
  ## the access-control failure originated in (M25 contract).
  let dotRepo = workspaceRoot / ".repro"
  createDir(dotRepo)
  let target = dotRepo / layerDirName(layerIdx, entry)
  if dirExists(target):
    return target

  let url = entry.url.get()
  let tier = visibilityTierLabel(visibility)
  # A settings-file layer may pin `revision` (Workspace-Settings-Files.md §3):
  # it is cloned AT the pin (`git clone --branch` takes a tag or a branch) and
  # `verifyLayerPin` then requires HEAD to resolve to it.
  let revision =
    if entry.revision.isSome and entry.revision.get().len > 0:
      entry.revision.get()
    elif entry.branch.isSome and entry.branch.get().len > 0:
      entry.branch.get()
    else: ""

  let identity =
    try:
      ensureGitToolResolvable(tpmPathOnly, getEnv("PATH"))
    except CatchableError as err:
      raiseManifestError(workspaceTomlPath,
        "manifest[" & $layerIdx & "].url",
        schemaWorkspaceStateV1, schemaWorkspaceStateV1,
        manifestLayerUnreachableTag &
          " cannot resolve git tool to acquire manifest layer (visibility=" &
          tier & ") '" & redactUrlUserinfo(url) & "': " & redactUrlUserinfo(err.msg))
  let receiptPath = dotRepo / (layerDirName(layerIdx, entry) & ".receipt")
  var action = gitCloneAction(
    "m8-manifest-clone-" & $layerIdx,
    identity,
    remoteUrl = url,
    repoPath = target,
    receiptPath = receiptPath,
    revision = revision)
  action.cwd = workspaceRoot
  let cacheRoot = workspaceRoot / ".repro" / "engine-cache"
  var config = defaultBuildEngineConfig(cacheRoot)
  config.suppressTrace = true
  let res = runBuild(graph([action]), config)
  if res.results.len != 1 or
      res.results[0].status notin {asSucceeded, asCacheHit, asUpToDate}:
    let outcome =
      if res.results.len > 0: res.results[0]
      else: ActionResult(status: asFailed, reason: "no-result")
    raiseManifestError(workspaceTomlPath,
      "manifest[" & $layerIdx & "].url",
      schemaWorkspaceStateV1, schemaWorkspaceStateV1,
      manifestLayerUnreachableTag &
        " failed to clone manifest layer (visibility=" & tier &
        ") '" & redactUrlUserinfo(url) &
        "' (status=" & $outcome.status &
        ", reason=" & outcome.reason &
        ", stderr=" & outcome.stderr & ")")
  if not dirExists(target):
    raiseManifestError(workspaceTomlPath,
      "manifest[" & $layerIdx & "].url",
      schemaWorkspaceStateV1, schemaWorkspaceStateV1,
      manifestLayerUnreachableTag &
        " manifest layer (visibility=" & tier & ") '" & redactUrlUserinfo(url) &
        "' clone reported success but the working tree does not exist at " &
        target)
  target

proc verifyLayerPin(workspaceTomlPath: string; layerIdx: int;
                    entry: ManifestLayer; layerRoot: string) =
  ## Fail closed when a pinned layer's checkout is not at its pin — the RA-17
  ## pinned-revision check (`provenance.nim`), applied per layer. A no-op for
  ## an unpinned layer.
  if entry.revision.isNone or entry.revision.get().len == 0:
    return
  let identity =
    try:
      ensureGitToolResolvable(tpmPathOnly, getEnv("PATH"))
    except CatchableError as err:
      raiseManifestError(workspaceTomlPath,
        "manifest[" & $layerIdx & "].revision",
        schemaWorkspaceStateV1, schemaWorkspaceStateV1,
        "cannot resolve git to verify the pin of manifest layer '" &
          redactUrlUserinfo(layerLabel(entry)) & "': " & redactUrlUserinfo(err.msg))
  try:
    verifyManifestProvenance(identity.binaryPath, layerRoot,
      pinnedRevisionSpec(entry.revision.get()))
  except ManifestProvenanceError as err:
    raiseManifestError(workspaceTomlPath,
      "manifest[" & $layerIdx & "].revision",
      schemaWorkspaceStateV1, schemaWorkspaceStateV1,
      "manifest layer '" & redactUrlUserinfo(layerLabel(entry)) & "' is not at its pinned " &
        "revision: " & err.msg)

proc acquireLocalPathLayer(
    workspaceRoot, workspaceTomlPath: string;
    layerIdx: int;
    entry: ManifestLayer): string =
  ## Resolve a `local_path`-backed manifest layer to its on-disk path.
  ## The path is interpreted relative to `workspaceRoot` when not
  ## absolute; the directory MUST already exist (a local-path layer
  ## describes an in-tree manifest checkout the user has prepared, NOT
  ## a target the composer creates).
  let raw = entry.local_path.get()
  let resolved =
    if isAbsolute(raw): raw
    else: workspaceRoot / raw
  if not dirExists(resolved):
    raiseManifestError(workspaceTomlPath,
      "manifest[" & $layerIdx & "].local_path",
      schemaWorkspaceStateV1, schemaWorkspaceStateV1,
      "manifest layer local_path '" & raw &
        "' does not exist on disk (resolved to '" & resolved & "')")
  resolved

# ---- merge rule -----------------------------------------------------------

proc mergeLayerIntoResult(
    workspaceTomlPath, layerProvenance: string;
    visibility: WorkspaceVisibility;
    layerResolved: ResolvedProject;
    composed: var ResolvedProject;
    seen: var Table[string, int]) =
  ## Merge one layer's `ResolvedProject` into the accumulating composed
  ## project. The triple `(name, path, projectRemote)` is the identity used
  ## to detect a shadow: when a later layer's triple matches an earlier
  ## layer's, the later entry REPLACES the earlier one in place. A new
  ## triple is APPENDED.
  for repo in layerResolved.repos:
    var stamped = repo
    stamped.manifestLayer = layerProvenance
    stamped.visibility = visibility
    let triple = stamped.name & "\t" & stamped.path & "\t" & stamped.projectRemote
    if triple in seen:
      composed.repos[seen[triple]] = stamped
    else:
      seen[triple] = composed.repos.len
      composed.repos.add(stamped)

# ---- public entry points --------------------------------------------------

proc composeManifestLayersWithOptions*(
    workspaceLocal: WorkspaceLocal;
    workspaceRoot: string;
    workspaceTomlPath: string = "";
    options: ComposeOptions = ComposeOptions()): ComposeResult =
  ## M25 extended composer entry point. Same semantics as
  ## ``composeManifestLayers`` for the strict-default case (the zero
  ## ``ComposeOptions`` value). When
  ## ``options.skipInaccessibleLayers`` is set, a URL-backed layer whose
  ## clone fails is downgraded to a ``SkippedLayer`` entry in the
  ## result and composition continues with the remaining layers — the
  ## public-only ``repro workspace init`` path required by M25.
  ##
  ## A failed ``local_path`` layer is still fatal even with the skip
  ## flag set: those are operator-controlled and a missing local path
  ## almost certainly means a typo, not an access-control event.
  ##
  ## A composition that drops every layer raises the original
  ## diagnostic — there is no useful project to return.
  if not isAbsolute(workspaceRoot):
    raiseManifestError(workspaceTomlPath, "workspaceRoot",
      schemaWorkspaceStateV1, schemaWorkspaceStateV1,
      "composeManifestLayers requires an absolute workspaceRoot, got '" &
        workspaceRoot & "'")

  let projectName = workspaceLocal.workspace.project
  if projectName.len == 0:
    raiseManifestError(workspaceTomlPath, "workspace.project",
      schemaWorkspaceStateV1, schemaWorkspaceStateV1,
      "workspace.project is empty; composeManifestLayers cannot select a project")
  if workspaceLocal.manifest.len == 0:
    raiseManifestError(workspaceTomlPath, "manifest",
      schemaWorkspaceStateV1, schemaWorkspaceStateV1,
      "workspace declares no manifest layers")

  # Every layer's fragments resolve their branch roles against the ONE
  # settings file that governs the workspace (Workspace-Branch-Roles.md §3):
  # profiles and custom roles are workspace policy, so a layer — including a
  # `local_path` layer that lives outside the root — never brings its own.
  let roleSettings = workspaceRoleSettings(workspaceRoot)
  var composed: ResolvedProject
  var seen = initTable[string, int]()
  var skipped: seq[SkippedLayer]
  var lastSkipDiagnostic = ""
  var firstLayerSeen = false
  var mergedAnyLayer = false
  var lookedFor: seq[string]

  for layerIdx, entry in workspaceLocal.manifest:
    let hasUrl = entry.url.isSome and entry.url.get().len > 0
    let hasLocal = entry.local_path.isSome and entry.local_path.get().len > 0
    if not hasUrl and not hasLocal:
      raiseManifestError(workspaceTomlPath,
        "manifest[" & $layerIdx & "]",
        schemaWorkspaceStateV1, schemaWorkspaceStateV1,
        "manifest layer needs either `url` or `local_path` (both empty)")
    if hasUrl and hasLocal:
      raiseManifestError(workspaceTomlPath,
        "manifest[" & $layerIdx & "]",
        schemaWorkspaceStateV1, schemaWorkspaceStateV1,
        "manifest layer declares BOTH `url` and `local_path`; choose one")

    let provenance = layerLabel(entry)
    let visibility = visibilityFromString(
      if workspaceTomlPath.len > 0: workspaceTomlPath else: provenance,
      entry.visibility)

    var layerRoot: string
    if hasUrl:
      if options.skipInaccessibleLayers:
        try:
          layerRoot = acquireUrlLayer(workspaceRoot, workspaceTomlPath,
            layerIdx, entry, visibility)
        except WorkspaceManifestParseError as err:
          # Only the "manifest-layer-unreachable" diagnostics are
          # eligible for the skip path. Other shape errors (e.g.
          # malformed URL caught by another reader) still propagate.
          if manifestLayerUnreachableTag in err.innerMessage:
            skipped.add(SkippedLayer(
              index: layerIdx,
              provenance: provenance,
              visibility: visibility,
              diagnostic: err.msg))
            lastSkipDiagnostic = err.msg
            continue
          else:
            raise
      else:
        layerRoot = acquireUrlLayer(workspaceRoot, workspaceTomlPath,
          layerIdx, entry, visibility)
      verifyLayerPin(workspaceTomlPath, layerIdx, entry, layerRoot)
    else:
      layerRoot = acquireLocalPathLayer(workspaceRoot, workspaceTomlPath,
        layerIdx, entry)

    # A layer lacking the project, decided PER LAYER by its origin:
    #   * a settings-file layer (``from_settings``: built from
    #     ``repro-workspace.toml`` / ``repro-workspace.local.toml``, and the
    #     implicit root base layer ``withSettingsLayers`` adds) contributes
    #     nothing to the project — Workspace-Settings-Files.md §4 "Layers are
    #     additive per project": such a layer applies to the whole workspace
    #     and typically extends only some projects;
    #   * a layer listed in the legacy state file must declare it (M8,
    #     ``test_m8_layer_missing_project_raises``) until those are retired —
    #     unless the caller composes additively throughout
    #     (``layersMayOmitProject``, the sync scope's name lookup).
    # A name NO layer declares is an error either way (below, after the loop).
    let projectFile = layerRoot / "projects" / (projectName & ".toml")
    if not fileExists(projectFile):
      if options.layersMayOmitProject or entry.from_settings.get(false):
        lookedFor.add(projectFile)
        continue
      raiseManifestError(workspaceTomlPath,
        "manifest[" & $layerIdx & "]",
        schemaWorkspaceStateV1, schemaWorkspaceStateV1,
        "manifest layer '" & provenance &
          "' does not declare project '" & projectName &
          "' (expected file '" & projectFile & "' to exist)")

    var layerResolved: ResolvedProject
    try:
      layerResolved = resolveProject(projectFile, roleSettings)
    except WorkspaceManifestParseError as err:
      # Re-raise with the layer's provenance added so the user can tell
      # WHICH layer's project resolution failed — but still ABOUT the file
      # that failed. The failure is in the layer's project manifest or one
      # of its fragments, and the state file that lists the layer is
      # usually fine (and, for a settings-file layer or the implicit root
      # layer, is not even where the layer is declared): framing it as
      # ``[<state file>] at key 'manifest[N]'`` named the wrong file and
      # hid the key.
      let failedFile = if err.path.len > 0: err.path else: workspaceTomlPath
      raiseManifestError(failedFile, err.keyPath,
        err.expectedSchema, err.observedSchema,
        "manifest layer '" & provenance &
          "' failed to resolve project '" & projectName & "': " &
          err.innerMessage)

    # First successfully-acquired layer establishes the project-level
    # fields. With ``skipInaccessibleLayers`` the first layer in source
    # order may have been dropped; we then carry the FIRST layer that
    # actually contributed repos as the project-level source of truth.
    if not firstLayerSeen:
      composed.projectName = layerResolved.projectName
      composed.workspaceMainline = layerResolved.workspaceMainline
      composed.projectFile = layerResolved.projectFile
      firstLayerSeen = true

    mergeLayerIntoResult(
      workspaceTomlPath, provenance, visibility,
      layerResolved, composed, seen)
    mergedAnyLayer = true

  if not mergedAnyLayer and lookedFor.len > 0:
    # Every layer that could be read lacks the project: the name is unknown
    # to this workspace (whether or not other layers were unreachable — a
    # skipped layer is reported in its own entry, and no reachable layer
    # declared the name either).
    raiseManifestError(workspaceTomlPath, "manifest",
      schemaWorkspaceStateV1, schemaWorkspaceStateV1,
      noLayerDeclaresProjectTag & " no manifest layer declares project '" &
        projectName & "' (looked for " & lookedFor.join(", ") & ")")
  if not mergedAnyLayer:
    # Every layer was skipped — that means access-control denied the
    # entire workspace, not "the public subset still resolves". Raise
    # the most recent skip diagnostic so the operator sees something
    # actionable rather than a silent empty composition.
    raiseManifestError(workspaceTomlPath, "manifest",
      schemaWorkspaceStateV1, schemaWorkspaceStateV1,
      "every manifest layer was inaccessible; composition produced no " &
        "project (last diagnostic: " & lastSkipDiagnostic & ")")

  # Post-composition duplicate detection. The per-layer M6 resolver
  # already catches intra-layer duplicates; this pass guards against an
  # edge case where two layers introduce the same triple via the
  # shadow path AND the appended path (impossible in the current rule
  # but cheap to assert). It also surfaces a clear diagnostic if some
  # future change in the merge rule ever loses uniqueness.
  var finalSeen = initTable[string, int]()
  for i, repo in composed.repos:
    let triple = repo.name & "\t" & repo.path & "\t" & repo.projectRemote
    if triple in finalSeen:
      raiseManifestError(workspaceTomlPath,
        "manifest",
        schemaWorkspaceStateV1, schemaWorkspaceStateV1,
        "composed repo set has duplicate (name='" & repo.name &
          "', path='" & repo.path & "', remote='" & repo.projectRemote &
          "') at indices " & $finalSeen[triple] & " and " & $i)
    finalSeen[triple] = i

  result.project = composed
  result.skippedLayers = skipped

proc composeManifestLayers*(
    workspaceLocal: WorkspaceLocal;
    workspaceRoot: string;
    workspaceTomlPath: string = ""): ResolvedProject =
  ## Compose the manifest layers declared in `workspaceLocal` into a
  ## single `ResolvedProject`. `workspaceRoot` is the absolute path of
  ## the directory containing `.repo/` and is used to:
  ##
  ## - Anchor `url`-backed layer checkouts under
  ##   `<workspaceRoot>/.repo/manifests-<i>-<sanitized>/`.
  ## - Resolve `local_path` entries when their value is relative.
  ##
  ## `workspaceTomlPath` is the absolute path of the `workspace.toml`
  ## that produced `workspaceLocal`; it is carried on every structured
  ## diagnostic as the `path` field so the user can tell which workspace
  ## file led to the failure. When the caller has only the parsed
  ## `WorkspaceLocal` and not the source path the empty string is
  ## acceptable; in that case the diagnostic's `path` falls back to the
  ## URL or local path of the offending layer.
  ##
  ## Strict-default wrapper around ``composeManifestLayersWithOptions``;
  ## fails on any layer fetch failure (the M8 contract). Callers that
  ## need the M25 ``--allow-missing-layers`` skip semantics use
  ## ``composeManifestLayersWithOptions`` directly.
  composeManifestLayersWithOptions(
    workspaceLocal, workspaceRoot, workspaceTomlPath,
    ComposeOptions()).project

proc composeWorkspaceLayersWithOptions*(
    workspaceRoot: string; projectName = "";
    options: ComposeOptions = ComposeOptions()): ComposeResult =
  ## Compose the WORKSPACE at `workspaceRoot`: its state (or none yet) and its
  ## settings files' layers, through the one seam that joins them
  ## (`effectiveWorkspaceLocalWithNotes`). `projectName` selects the project
  ## when the state records none — the case of a workspace root whose settings
  ## declare layers before `repro workspace init` / `enable` wrote any state
  ## (Workspace-Settings-Files.md §4). Settings layers skipped for want of a
  ## url are carried in `skippedLayers` (index -1: they never reached a layer
  ## position) and reported on stderr, once per process.
  let absRoot = absolutePath(workspaceRoot)
  let absToml = absolutePath(workspaceTomlPath(absRoot))
  let eff = effectiveWorkspaceLocalWithNotes(absRoot, projectName)
  reportSkippedSettingsLayers(eff.skipped)
  result = composeManifestLayersWithOptions(eff.local, absRoot, absToml,
    options)
  for note in eff.skipped:
    result.skippedLayers.add(SkippedLayer(index: -1, provenance: note.name,
      visibility: visibilityFromString(absToml, note.visibility),
      diagnostic: note.message))

proc composeWorkspaceLayers*(workspaceRoot: string;
                             projectName = ""): ResolvedProject =
  ## Strict-default `composeWorkspaceLayersWithOptions`.
  composeWorkspaceLayersWithOptions(workspaceRoot, projectName).project

proc composeManifestLayersFromFile*(
    workspaceTomlPath: string): ResolvedProject =
  ## Convenience wrapper that reads the state file at `workspaceTomlPath`
  ## via M5's `readWorkspaceLocal`, adds the settings files' layers
  ## (`withSettingsLayers`), and invokes `composeManifestLayers`. The
  ## `workspaceRoot` is the parent of the file's directory (the directory
  ## holding `.repro/`). Settings layers skipped for want of a url are
  ## reported on stderr.
  let absToml = absolutePath(workspaceTomlPath)
  let workspaceRoot = parentDir(parentDir(absToml))
  let eff = withSettingsLayers(readWorkspaceLocal(absToml), workspaceRoot)
  reportSkippedSettingsLayers(eff.skipped)
  composeManifestLayers(eff.local, workspaceRoot, absToml)

proc composeManifestLayersFromFileWithOptions*(
    workspaceTomlPath: string;
    options: ComposeOptions = ComposeOptions()): ComposeResult =
  ## ``composeManifestLayersFromFile`` sibling that takes the M25
  ## ``ComposeOptions`` and returns the extended ``ComposeResult`` so
  ## the caller can record any skipped layers in its structured report —
  ## including settings layers skipped because neither settings file
  ## supplies their url (index -1: they never reached a layer position).
  let absToml = absolutePath(workspaceTomlPath)
  let workspaceRoot = parentDir(parentDir(absToml))
  let eff = withSettingsLayers(readWorkspaceLocal(absToml), workspaceRoot)
  result = composeManifestLayersWithOptions(
    eff.local, workspaceRoot, absToml, options)
  for note in eff.skipped:
    result.skippedLayers.add(SkippedLayer(index: -1, provenance: note.name,
      visibility: visibilityFromString(absToml, note.visibility),
      diagnostic: note.message))
