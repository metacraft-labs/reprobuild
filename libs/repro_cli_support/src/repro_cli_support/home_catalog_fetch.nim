## Fetching a home profile's pinned catalog commit into the shared clone.
##
## Federated-Catalog-Imports.md § Home profiles, "Fetching the pin" (owner
## decision 2026-11-29, "repro fetches the pin", with the manager rulings
## recorded there): a home profile's `repro-catalogs.toml` names each
## import's `remote` and `commit`, so when the shared clone lacks the commit
## `repro home` obtains it itself instead of refusing and leaving every
## caller to populate the clone first.
##
## What this module does, and what it leaves to discovery:
##
##   * it runs ONE graph edge per import, the engine's shared-clone refresh
##     action that `repro ws sync` uses (`gitRefreshBareAction`) with the pin
##     as its revision. The edge creates the full bare clone (never shallow)
##     or refreshes it, under the same per-clone lock as `ws sync`, then
##     fetches the one commit by id if no advertised branch brought it. It is
##     not cacheable: whether the remote serves a commit is live remote state
##     (Edge-Derived-Identities.md § 6.1);
##   * it does NOT decide that a fetch is needed, and it reads nothing.
##     Discovery (`catalog_discovery`) decides by raising
##     `CatalogRevisionAbsent`, and after the fetch discovery reads the commit
##     again with every check of § Discovery and § Trust and identity. The
##     fetch adds no trust: whatever the remote served is bound by the commit
##     id. A commit that is already present never reaches this module, so an
##     offline host with the commit present uses no network.
##
## The clones root is the one discovery reads: `REPRO_WORKSPACE_CLONES` when
## set (ruling 3: the override root is fetched into), otherwise the default
## shared-clone root for the profile directory's location.

import std/[os, strutils, tempfiles]

import repro_build_engine
import git_tool
import git_actions

import ./catalog_discovery
import ./self_spawn_image

type HomeCatalogFetchError* = object of CatalogDiscoveryError
  ## The pin could not be fetched. The message names the import, the clone
  ## path and git's own diagnostic; nothing falls back.

proc fetchFailure(repo, remote, commit, bare, cause: string) {.noreturn.} =
  raise newException(HomeCatalogFetchError, catalogName(repo, remote) &
    ": the pinned commit " & commit & " is not in the shared clone " & bare &
    " and fetching it failed: " & cause & ". Nothing else is read in its " &
    "place; check the network and the remote, or correct the `commit` of " &
    "the [[import]] (Federated-Catalog-Imports.md § Home profiles, " &
    "\"Fetching the pin\")")

proc receiptStem(repo: string): string =
  ## ``repo`` as a single file-name component. A workspace name may contain
  ## `/` (and the declaration check admits `x/../y`), so it is never used as
  ## a path: every byte outside ``[A-Za-z0-9._-]`` becomes `_`.
  for ch in repo:
    result.add(if ch in {'A'..'Z', 'a'..'z', '0'..'9', '.', '_', '-'}: ch
               else: '_')

proc fetchPinThroughEdge(repo, remote, commit, bare: string): string

proc fetchHomeCatalogPin*(repo, remote, commit, profileDir: string): string =
  ## Bring ``commit`` of ``remote`` into the shared clone discovery reads for
  ## a profile at ``profileDir``, through the refresh edge. Returns the
  ## edge's outcome (``cloned``, ``fetched``, ``present``, with
  ## ``+pin-by-id`` when the commit had to be fetched by id). Raises
  ## ``HomeCatalogFetchError`` naming the import when the edge fails, for
  ## example offline, an unreachable remote, failed authentication (git never
  ## prompts), a clone of another repository at the path, or a remote that
  ## does not serve the commit. Every failure, including one of the local
  ## machinery (a temporary directory, the engine), is raised as
  ## ``HomeCatalogFetchError``, so the refusal always names the import.
  ##
  ## ssh is not a concern here: discovery admits only an https origin, with
  ## no `insteadOf` rewrite, before this runs, so `GIT_TERMINAL_PROMPT=0` is
  ## what keeps the fetch from prompting.
  let bare = catalogObjectStore(remote, profileDir)
  try:
    result = fetchPinThroughEdge(repo, remote, commit, bare)
  except HomeCatalogFetchError:
    raise
  except CatchableError as err:
    fetchFailure(repo, remote, commit, bare, "the fetch could not run (" &
      $err.name & ": " & err.msg & ")")

proc fetchPinThroughEdge(repo, remote, commit, bare: string): string =
  ## The body of ``fetchHomeCatalogPin``: one refresh edge, run by the engine.
  ## The edge's own origin check reads ``remote.origin.url`` only; the
  ## ``insteadOf``-applied URL is discovery's check, made before this runs
  ## and again on the read after it (see ``pinOriginDefect``).
  var identity: GitToolIdentity
  try:
    identity = resolveGitTool(tpmPathOnly, getEnv("PATH"))
  except CatchableError as err:
    fetchFailure(repo, remote, commit, bare,
      "git is needed to fetch it and cannot be resolved (" & err.msg &
        "); put git on PATH and re-run")
  # The edge's receipt and the engine's own state are scratch: the action is
  # not cacheable, so nothing in them is ever read back. A per-run directory
  # keeps a `repro home` verb from writing into the profile's checkout or
  # into the clones root, which other workspaces share.
  let scratch = createTempDir("repro-home-catalog-fetch-", "")
  defer:
    try: removeDir(scratch)
    except OSError: discard
  installGitVcsExecutor()
  let id = "home-catalog-fetch-" & receiptStem(repo)
  var action = gitRefreshBareAction(id, identity,
    remoteUrl = remote, barePath = bare,
    receiptPath = "receipts" / (id & ".receipt"),
    pinnedRevision = commit)
  action.cwd = scratch
  var config = defaultBuildEngineConfig(scratch / "engine-cache")
  config.suppressTrace = true
  # As `repro ws sync` configures its fetch graph: the runquota helper is the
  # running `repro` image, and an unreachable daemon is bypassed rather than
  # turned into a refusal of the fetch.
  config.fallbackToRunQuotaBypass = true
  config.runQuotaCliPath = selfSpawnIoMonitorPath()
  let res = runBuild(graph([action]), config)
  var outcome: ActionResult
  var found = false
  for r in res.results:
    if r.id == id:
      outcome = r
      found = true
  if not found:
    fetchFailure(repo, remote, commit, bare,
      "the fetch edge did not run (the engine returned no result for it)")
  if outcome.status notin {asSucceeded, asUpToDate}:
    var cause = "status=" & $outcome.status
    if outcome.reason.len > 0: cause.add(" reason=" & outcome.reason)
    if outcome.stderr.strip().len > 0:
      cause.add(": " & outcome.stderr.strip())
    fetchFailure(repo, remote, commit, bare, cause)
  let receipt = scratch / "receipts" / (id & ".receipt")
  result = "fetched"
  if fileExists(receipt):
    for line in readFile(receipt).splitLines():
      if line.startsWith("outcome\t"):
        result = line["outcome\t".len .. ^1]
