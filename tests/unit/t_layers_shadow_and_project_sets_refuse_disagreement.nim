## How the same repo declared twice is reconciled, and how a name is found.
##
## Within ONE project, manifest layers compose in order and a later layer that
## declares the same repo (same name, path and remote) REPLACES the earlier
## declaration in place — that is how a private layer re-pins a public repo.
## A caller that composes additively lets a layer without the project
## contribute nothing, and a name that no layer declares is reported with the
## stable "no manifest layer declares project" marker, not as an unreachable
## workspace.
##
## ACROSS the projects of a set nothing shadows: two members that declare one
## checkout path with different facts — even a single differing revision —
## are refused, and the refusal names the differing fact.
##
## A name resolves through `projects/`, then `variants/`, then `repo-sets/`,
## and listing the names a manifest tree defines names each one once.
##
## No mocks: real manifest files in a temporary directory, the real reader,
## resolver and composer (local-path layers only, so nothing is cloned).

import std/[options, os, strutils, tempfiles, unittest]

import repro_workspace_manifests

proc projectToml(name: string; fragments: openArray[string]): string =
  result = "schema = \"reprobuild.workspace.project.v1\"\n\nincludes = [\n"
  for f in fragments:
    result.add("  \"" & f & "\",\n")
  result.add("]\n\n[project]\nname = \"" & name & "\"\n\n" &
    "[[remote]]\nname = \"acme\"\n" &
    "fetch = \"https://git.example.invalid/acme\"\n")

proc fragmentToml(name, path, mainline: string): string =
  "schema = \"reprobuild.workspace.repo.v2\"\n\n[repo]\nname = \"" & name &
    "\"\npath = \"" & path & "\"\nremote = \"acme\"\nmainline = \"" &
    mainline & "\"\n"

proc writeLayer(root, project: string; mainline: string) =
  ## A manifest tree declaring `project` with one repo `widget` at `widget`.
  createDir(root / "projects")
  createDir(root / "repos")
  writeFile(root / "projects" / (project & ".toml"),
    projectToml(project, ["repos/widget.toml"]))
  writeFile(root / "repos" / "widget.toml",
    fragmentToml("widget", "widget", mainline))

suite "same repo declared twice: layers shadow, project sets refuse":

  test "a later layer re-declaring a repo replaces the earlier declaration in place":
    # Pins: same (name, path, remote) in a later layer shadows, not appends.
    let root = createTempDir("repro-layer-shadow-", "")
    defer: removeDir(root)
    let publicLayer = root / "public"
    let privateLayer = root / "private"
    writeLayer(publicLayer, "demo", "main")
    writeLayer(privateLayer, "demo", "private-pin")
    let local = WorkspaceLocal(workspace: WorkspaceBody(project: "demo"),
      manifest: @[
        ManifestLayer(local_path: some(publicLayer), visibility: "public"),
        ManifestLayer(local_path: some(privateLayer), visibility: "private")])
    let composed = composeManifestLayersWithOptions(local, root).project
    check composed.repos.len == 1
    check composed.repos[0].name == "widget"
    check composed.repos[0].revision == "private-pin"
    check composed.repos[0].manifestLayer == privateLayer
    check composed.repos[0].visibility == wvPersonal

  test "an additive composition skips a state-file layer that lacks the project":
    # Pins: layersMayOmitProject lets a non-settings layer contribute nothing.
    let root = createTempDir("repro-layer-omit-", "")
    defer: removeDir(root)
    let bare = root / "bare"
    createDir(bare / "projects")
    let full = root / "full"
    writeLayer(full, "demo", "main")
    let local = WorkspaceLocal(workspace: WorkspaceBody(project: "demo"),
      manifest: @[
        ManifestLayer(local_path: some(bare), visibility: "public"),
        ManifestLayer(local_path: some(full), visibility: "public")])
    let composed = composeManifestLayersWithOptions(local, root,
      options = ComposeOptions(layersMayOmitProject: true)).project
    check composed.projectName == "demo"
    check composed.repos.len == 1
    check composed.repos[0].manifestLayer == full

    # Control: without the option the same layer stack is refused, naming the
    # layer that lacks the project.
    var refused = false
    try:
      discard composeManifestLayersWithOptions(local, root)
    except WorkspaceManifestParseError as e:
      refused = true
      check "does not declare project 'demo'" in e.innerMessage
      check bare in e.innerMessage
    check refused

  test "a single layer lacking the project reports an unknown name, not an inaccessible workspace":
    # Pins: one omittable layer without the project raises the stable
    # no-layer-declares-project marker and names the file looked for.
    let root = createTempDir("repro-layer-unknown-", "")
    defer: removeDir(root)
    let bare = root / "bare"
    createDir(bare / "projects")
    let local = WorkspaceLocal(workspace: WorkspaceBody(project: "ghost"),
      manifest: @[ManifestLayer(local_path: some(bare), visibility: "public")])
    var raised = false
    try:
      discard composeManifestLayersWithOptions(local, root,
        options = ComposeOptions(layersMayOmitProject: true))
    except WorkspaceManifestParseError as e:
      raised = true
      check e.innerMessage.startsWith(noLayerDeclaresProjectTag)
      check (bare / "projects" / "ghost.toml") in e.innerMessage
      check "inaccessible" notin e.innerMessage
    check raised

  test "two set members that differ only in revision on one path are refused":
    # Pins: a single differing fact on a shared path is a set conflict, and
    # the conflict names `revision` as the differing field.
    let root = createTempDir("repro-set-revision-conflict-", "")
    defer: removeDir(root)
    createDir(root / "projects")
    createDir(root / "repos")
    writeFile(root / "projects" / "alpha.toml",
      projectToml("alpha", ["repos/widget-alpha.toml"]))
    writeFile(root / "projects" / "beta.toml",
      projectToml("beta", ["repos/widget-beta.toml"]))
    writeFile(root / "repos" / "widget-alpha.toml",
      fragmentToml("widget", "widget", "main"))

    # Positive control: an identical declaration merges into one checkout.
    writeFile(root / "repos" / "widget-beta.toml",
      fragmentToml("widget", "widget", "main"))
    let source = newDirectorySource(root)
    let merged = resolveProjectSetAt(source, ["alpha", "beta"])
    check merged.repos.len == 1
    check merged.projectName == "alpha"

    writeFile(root / "repos" / "widget-beta.toml",
      fragmentToml("widget", "widget", "release"))
    var refused = false
    try:
      discard resolveProjectSetAt(newDirectorySource(root), ["alpha", "beta"])
    except WorkspaceProjectSetConflictError as e:
      refused = true
      check e.checkoutPath == "widget"
      check e.sources == @["alpha", "beta"]
      check e.fields == @["revision"]
      check "revision (main vs release)" in e.innerMessage
    check refused

  test "a revision-only difference between two resolved repos is reported as the revision field":
    # Pins: conflictingFieldIds names `revision` (and nothing else) when only
    # the revision differs.
    let a = ResolvedRepo(name: "widget", path: "widget",
      fetchUrl: "https://git.example.invalid/acme/widget", revision: "main",
      vcs: "git")
    var b = a
    b.revision = "v2"
    check conflictingFieldIds(a, a).len == 0
    check conflictingFieldIds(a, b) == @["revision"]
    check conflictingFields(a, b) == @["revision (main vs v2)"]

suite "the manifest name ladder":

  test "a name defined only under projects resolves through the projects rung":
    # Pins: `projects/<name>.toml` is the first rung of the name ladder.
    let root = createTempDir("repro-ladder-project-", "")
    defer: removeDir(root)
    writeLayer(root, "demo", "main")
    let resolved = resolveManifestNameAt(newDirectorySource(root), "demo")
    check resolved.projectName == "demo"
    check resolved.repos.len == 1
    check resolved.repos[0].path == "widget"

  test "a name defined in several ladder directories is listed once":
    # Pins: definedSetNamesAt lists each defined name exactly once, sorted.
    let root = createTempDir("repro-ladder-names-", "")
    defer: removeDir(root)
    for dir in ["projects", "variants", "repo-sets"]:
      createDir(root / dir)
    writeFile(root / "projects" / "shared.toml", "")
    writeFile(root / "variants" / "shared.toml", "")
    writeFile(root / "repo-sets" / "shared.toml", "")
    writeFile(root / "repo-sets" / "infra.toml", "")
    writeFile(root / "variants" / "zeta.toml", "")
    check definedSetNamesAt(newDirectorySource(root)) ==
      @["infra", "shared", "zeta"]
