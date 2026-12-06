## Edge cases of the manifest editor (`repro_workspace_manifests/manifest_editor`).
##
## The two named properties — unrelated text survives, member edits hit the
## named array — have their own tests. This file covers the shapes those tests
## do not: empty and missing arrays, inline versus one-per-line arrays, a key
## of the same name in another table, idempotence, arrays of tables in both
## TOML spellings, files without a final newline, the end of an EDITED file
## (exactly one final terminator, because the manifest repo's
## `end-of-file-fixer` pre-commit hook rewrites anything else and that rewrite
## aborts the commit a `repro ws` verb then makes), malformed input, and the
## typed renderers (each round-trips through the strict reader, and the ones
## that replaced string-built stubs produce the bytes those stubs produced),
## and the state file's empty active project set (Workspace-Manifests.md
## §"Active Project Set": `projects = []` with no `project`), which the writer,
## the renderer and the editor record and the strict reader tells apart from
## the shapes it rejects.
##
## No mocks: real files where the reader is involved, the real reader.

import std/[options, os, strutils, tempfiles, unittest]

import repro_workspace_manifests

proc edited(text: string; op: proc (doc: var ManifestDoc)): string =
  var doc = manifestDocFromText(text)
  op(doc)
  doc.manifestDocText

suite "manifest editor edge cases":

  test "an empty multi-line array gains its first member on its own line":
    let src = "member_repos = [\n]\n\n[repo-set]\nname = \"s\"\n"
    check edited(src, proc (d: var ManifestDoc) =
      check d.addArrayMember("", "member_repos", "a")) ==
      "member_repos = [\n  \"a\",\n]\n\n[repo-set]\nname = \"s\"\n"

  test "an empty inline array stays inline":
    let src = "member_repos = []\n\n[repo-set]\nname = \"s\"\n"
    check edited(src, proc (d: var ManifestDoc) =
      check d.addArrayMember("", "member_repos", "a")) ==
      "member_repos = [\"a\"]\n\n[repo-set]\nname = \"s\"\n"

  test "a missing top-level array is created above the first header":
    # ...and above the comment block that introduces that header, which
    # belongs to the header rather than to whatever precedes it.
    let src = "# Project header comment\n[project]\nname = \"p\"\n"
    check edited(src, proc (d: var ManifestDoc) =
      check d.addArrayMember("", "member_repos", "a")) ==
      "member_repos = [\n  \"a\",\n]\n\n# Project header comment\n" &
      "[project]\nname = \"p\"\n"

  test "a missing top-level array follows the last top-level key":
    let src = "schema = \"reprobuild.workspace.project.v1\"\n\n" &
      "[project]\nname = \"p\"\n"
    let got = edited(src, proc (d: var ManifestDoc) =
      check d.addArrayMember("", "member_repos", "a"))
    check got == "schema = \"reprobuild.workspace.project.v1\"\n\n" &
      "member_repos = [\n  \"a\",\n]\n\n[project]\nname = \"p\"\n"

  test "the key-order rule holds for a scalar top-level key too":
    let src = "[project]\nname = \"p\"\n"
    let got = edited(src, proc (d: var ManifestDoc) =
      check d.setKey("", "schema", tomlStr("reprobuild.workspace.project.v1")))
    check got.startsWith("schema = ")
    check got.find("schema") < got.find("[project]")

  test "a key of the same name in a later table is not the top-level key":
    let src = "schema = \"reprobuild.workspace.repo.v2\"\n\n" &
      "[repo]\nmainline = \"main\"\nname = \"r\"\npath = \"r\"\ndepends = [\"x\"]\n"
    var doc = manifestDocFromText(src)
    check not doc.hasKey("", "name")
    check not doc.hasKey("", "depends")
    check doc.hasKey("repo", "depends")
    check doc.arrayMembers("", "depends").len == 0
    check not doc.removeArrayMember("", "depends", "x")
    check doc.manifestDocText == src
    check doc.addArrayMember("repo", "depends", "y", alInline)
    check doc.manifestDocText == src.replace("[\"x\"]", "[\"x\", \"y\"]")

  test "includes written after the last [[remote]] is extended where it is":
    # Hand-written projects put `includes` below the remotes; the pinned
    # reader reads it as top-level, so the editor must not declare a second
    # `includes` above `[project]`.
    let dir = createTempDir("repro-editor-stray-", "")
    defer: removeDir(dir)
    let path = dir / "p.toml"
    let src = "schema = \"reprobuild.workspace.project.v1\"\n\n" &
      "[project]\nname = \"p\"\n\n[[remote]]\nname = \"o\"\n" &
      "fetch = \"https://x\"\n\nincludes = [\n  \"repos/a.toml\",\n]\n"
    writeFile(path, src)
    var doc = loadManifestDoc(path)
    check doc.hasKey("", "includes")
    check doc.appendInclude("repos/b.toml")
    doc.saveManifestDoc()
    check readFile(path) == src.replace("\"repos/a.toml\",\n",
      "\"repos/a.toml\",\n  \"repos/b.toml\",\n")
    check readProjectManifest(path).includes == @["repos/a.toml", "repos/b.toml"]

  test "add and remove are idempotent":
    let src = "member_repos = [\n  \"a\",\n]\n"
    var doc = manifestDocFromText(src)
    check not doc.addArrayMember("", "member_repos", "a")
    check not doc.changed
    check not doc.removeArrayMember("", "member_repos", "b")
    check not doc.changed
    check doc.removeArrayMember("", "member_repos", "a")
    check not doc.removeArrayMember("", "member_repos", "a")
    check doc.manifestDocText == "member_repos = [\n]\n"

  test "the last element without a trailing comma gets one":
    let src = "member_repos = [\n  \"a\",\n  \"b\"\n]\n"
    check edited(src, proc (d: var ManifestDoc) =
      check d.addArrayMember("", "member_repos", "c")) ==
      "member_repos = [\n  \"a\",\n  \"b\",\n  \"c\",\n]\n"

  test "comments inside a one-per-line array survive an edit":
    let src = "member_repos = [\n  # tools\n  \"a\",  # first\n" &
      "  \"b\",\n]\n"
    check edited(src, proc (d: var ManifestDoc) =
      check d.removeArrayMember("", "member_repos", "b")
      check d.addArrayMember("", "member_repos", "c")) ==
      "member_repos = [\n  # tools\n  \"a\",  # first\n  \"c\",\n]\n"

  test "a mixed-layout array is rewritten one element per line":
    let src = "member_repos = [ \"a\", \"b\",\n  \"c\" ]\n"
    check edited(src, proc (d: var ManifestDoc) =
      check d.removeArrayMember("", "member_repos", "b")) ==
      "member_repos = [\n  \"a\",\n  \"c\",\n]\n"

  test "a non-string array is refused as a member list":
    var doc = manifestDocFromText("depth = [1, 2]\n")
    expect ManifestEditError:
      discard doc.addArrayMember("", "depth", "x")

  test "malformed text raises ManifestEditError naming the line":
    var doc = manifestDocFromText("schema = \"x\"\nthis is not toml\n", "f.toml")
    try:
      discard doc.addArrayMember("", "member_repos", "a")
      check false
    except ManifestEditError as e:
      check "f.toml" in e.msg
      check "line 2" in e.msg

  test "a file with no final newline is extended cleanly":
    let src = "member_repos = [\"a\"]"
    check edited(src, proc (d: var ManifestDoc) =
      check d.setKey("", "member_sets", tomlStrings(["s"]))) ==
      "member_repos = [\"a\"]\nmember_sets = [\"s\"]\n"

  test "an edit that replaces an unterminated last line terminates it":
    # The array closes the file, so the edit rewrites the very line that had
    # no terminator. Keeping "its" terminator would keep the defect.
    let src = "member_repos = [\"a\"]"
    check edited(src, proc (d: var ManifestDoc) =
      check d.addArrayMember("", "member_repos", "b")) ==
      "member_repos = [\"a\", \"b\"]\n"

  test "an edited file ending in blank lines ends in exactly one newline":
    for tail in ["\n\n", "\n\n\n"]:
      let src = "member_repos = [\n  \"a\",\n]" & tail
      check edited(src, proc (d: var ManifestDoc) =
        check d.addArrayMember("", "member_repos", "b")) ==
        "member_repos = [\n  \"a\",\n  \"b\",\n]\n"

  test "a [[remote]] added to a file ending in a blank line ends it once":
    # The shape `repos add` met in a real `projects/agent-harbor.toml`: the
    # last remote block closes the file with "\n\n" and the new block goes
    # after it.
    let src = "member_repos = [\n]\n\n[project]\nname = \"p\"\n\n" &
      "[[remote]]\nname = \"origin\"\nfetch = \"https://a\"\n\n"
    var doc = manifestDocFromText(src)
    check doc.ensureArrayTableEntry("remote",
      @[tomlField("name", tomlStr("upstream")),
        tomlField("fetch", tomlStr("https://b"))])
    check doc.manifestDocText == "member_repos = [\n]\n\n[project]\n" &
      "name = \"p\"\n\n[[remote]]\nname = \"origin\"\n" &
      "fetch = \"https://a\"\n\n[[remote]]\nname = \"upstream\"\n" &
      "fetch = \"https://b\"\n"

  test "a CRLF file keeps CRLF at its end after an edit":
    check edited("member_repos = [\r\n  \"a\",\r\n]\r\n\r\n",
      proc (d: var ManifestDoc) =
        check d.addArrayMember("", "member_repos", "b")) ==
      "member_repos = [\r\n  \"a\",\r\n  \"b\",\r\n]\r\n"
    check edited("member_repos = [\"a\"]\r\nx = 1",
      proc (d: var ManifestDoc) =
        check d.addArrayMember("", "member_repos", "b")) ==
      "member_repos = [\"a\", \"b\"]\r\nx = 1\r\n"

  test "an unchanged document keeps its end byte for byte":
    # The end is normalised only in text an edit changed: a file a verb read
    # but did not edit is reproduced as it was, and an empty one stays empty.
    for src in ["member_repos = [\"a\"]", "member_repos = [\"a\"]\n\n\n", ""]:
      var doc = manifestDocFromText(src)
      if src.len > 0:
        check not doc.addArrayMember("", "member_repos", "a")
      check not doc.changed
      check doc.manifestDocText == src

  test "a trailing line of spaces is content, not a blank line to strip":
    # `end-of-file-fixer` removes only EMPTY trailing lines; a line holding
    # whitespace ends in a newline and satisfies it.
    check edited("member_repos = [\"a\"]\n  \n", proc (d: var ManifestDoc) =
      check d.addArrayMember("", "member_repos", "b")) ==
      "member_repos = [\"a\", \"b\"]\n  \n"

  test "a file-level edit writes a file ending in exactly one newline":
    let dir = createTempDir("repro-editor-eof-", "")
    defer: removeDir(dir)
    for (name, src) in [("unterminated.toml", "member_repos = [\"a\"]"),
        ("blank-tail.toml", "member_repos = [\n  \"a\",\n]\n\n")]:
      let path = dir / name
      writeFile(path, src)
      check addArrayMemberInFile(path, "", "member_repos", "b")
      let got = readFile(path)
      checkpoint(name & ": " & got.escape)
      check got.endsWith("\n")
      check not got.endsWith("\n\n")

  test "replacing a value keeps a trailing comment and the key spelling":
    let src = "[repo]\n\"name\"   =   'r'   # literal string\n"
    check edited(src, proc (d: var ManifestDoc) =
      check d.setKey("repo", "name", tomlStr("s"))) ==
      "[repo]\n\"name\"   =   \"s\"   # literal string\n"

  test "a missing table is appended under its own header":
    let src = "schema = \"x\"\n\n[repo]\nname = \"r\"\n"
    check edited(src, proc (d: var ManifestDoc) =
      check d.setKey("repo.branch-roles", "staging-partner",
        tomlStr("staging-partner"))) ==
      src & "\n[repo.branch-roles]\nstaging-partner = \"staging-partner\"\n"

  test "a [[remote]] entry is added once, after the last remote block":
    let src = "member_repos = [\n]\n\n[project]\nname = \"p\"\n\n" &
      "[[remote]]\nname = \"origin\"\nfetch = \"https://a\"\n\n" &
      "[extensions]\nnote = \"after the remotes\"\n"
    var doc = manifestDocFromText(src)
    let fields = @[tomlField("name", tomlStr("upstream")),
                   tomlField("fetch", tomlStr("https://b"))]
    check doc.ensureArrayTableEntry("remote", fields)
    check not doc.ensureArrayTableEntry("remote", fields)
    check not doc.ensureArrayTableEntry("remote",
      @[tomlField("name", tomlStr("origin")), tomlField("fetch", tomlStr("x"))])
    check doc.manifestDocText == src.replace("fetch = \"https://a\"\n",
      "fetch = \"https://a\"\n\n[[remote]]\nname = \"upstream\"\n" &
      "fetch = \"https://b\"\n")

  test "an inline-table array keeps its spelling when an entry is added":
    let src = "binary_dependency = [\n  { name = \"zlib\", remote = \"https://z\" },\n]\n\n" &
      "[project]\nname = \"p\"\n"
    var doc = manifestDocFromText(src)
    check not doc.ensureArrayTableEntry("binary_dependency",
      @[tomlField("name", tomlStr("zlib")), tomlField("remote", tomlStr("y"))])
    check doc.ensureArrayTableEntry("binary_dependency",
      @[tomlField("name", tomlStr("bz2")), tomlField("remote", tomlStr("https://b"))])
    check doc.manifestDocText == src.replace("\"https://z\" },\n",
      "\"https://z\" },\n  { name = \"bz2\", remote = \"https://b\" },\n")

  test "typed renderers round-trip through the strict reader":
    let dir = createTempDir("repro-editor-render-", "")
    defer: removeDir(dir)

    let fragment = RepoFragment(repo: RepoBody(
      name: "llvm-project", path: "refs/llvm-project",
      url_prefix: some("github"), url_suffix: some("llvm/llvm-project"),
      mainline: some("main"), tags: @["refs"], depends: @["mold"],
      copyfile: @[CopyLinkFileEntry(src: "a", dest: "b")]))
    writeWorkspaceManifestFile(dir / "repos" / "llvm-project.toml",
      repoFragmentText(fragment))
    let f = readRepoFragment(dir / "repos" / "llvm-project.toml")
    check f.repo.name == "llvm-project"
    check f.repo.url_suffix == some("llvm/llvm-project")
    # The writer emits the one fragment schema, the mainline as `mainline`.
    check f.schema == schemaRepoFragmentV2
    check f.repo.mainline == some("main")
    check "\nbranch = " notin readFile(dir / "repos" / "llvm-project.toml")
    check f.repo.tags == @["refs"]
    check f.repo.depends == @["mold"]
    check f.repo.copyfile.len == 1 and f.repo.copyfile[0].dest == "b"

    let project = ProjectManifest(schema: schemaProjectManifestV1,
      project: ProjectBody(name: "p"),
      member_repos: @["a"],
      remote: @[RemoteEntry(name: "origin", fetch: "https://x")],
      binary_dependency: @[BinaryDependencyEntry(name: "zlib",
        remote: "https://z", revision: some("v1"))])
    writeWorkspaceManifestFile(dir / "p.toml", projectManifestText(project))
    let p = readProjectManifest(dir / "p.toml")
    check p.member_repos == @["a"]
    check p.member_sets.len == 0
    check p.remote.len == 1 and p.remote[0].fetch == "https://x"
    check p.binary_dependency.len == 1
    check p.binary_dependency[0].revision == some("v1")
    # A project names no branch: the renderer emits no retired key.
    check "trunk" notin readFile(dir / "p.toml")

    # The settings file is written only as settings.v1 (repro-workspace.toml);
    # the old bootstrap.v1 renderer is gone.
    var cfg = WorkspaceSettings()
    cfg.records.url = some("https://github.com/example/repro-workspace.git")
    cfg.records.publish_locks = some(true)
    cfg.projects.default = @["reprobuild"]
    cfg.develop.org_urls = @["https://github.com/example/"]
    cfg.locking.route = @[LockingRouteEntry(visibility: "team",
      backend: "git-checkout", path: some(".repro/manifests"),
      repos: @["a", "b"])]
    writeWorkspaceManifestFile(dir / "repro-workspace.toml",
      workspaceSettingsText(cfg))
    let b = readWorkspaceSettings(dir / "repro-workspace.toml")
    check b.schema == schemaWorkspaceSettingsV1
    check b.records.url == cfg.records.url
    check b.records.publish_locks == some(true)
    check b.projects.default == @["reprobuild"]
    check b.develop.org_urls == cfg.develop.org_urls
    check b.locking.route.len == 1
    check b.locking.route[0].repos == @["a", "b"]

    # The record's own schema is ignored: the state file is always written as
    # state.v1.
    var local = WorkspaceLocal(schema: "reprobuild.workspace.local.v1")
    local.workspace.project = "a"
    local.workspace.projects = @["a", "b"]
    local.workspace.branch = some("feature/x")
    writeWorkspaceManifestFile(dir / "state.toml", workspaceStateText(local))
    let st = readWorkspaceLocal(dir / "state.toml")
    check st.schema == schemaWorkspaceStateV1
    check st.workspace.projects == @["a", "b"]
    check st.workspace.branch == some("feature/x")
    check st.manifest.len == 0
    # The state file carries no layers (Workspace-Settings-Files.md §5): the
    # renderer refuses to write one rather than produce a file the strict
    # reader rejects.
    local.manifest = @[ManifestLayer(url: some("https://m"), visibility: "public")]
    expect ManifestEditError:
      discard workspaceStateText(local)

  test "the renderers reproduce the layouts the CLI stubs used to write":
    check repoFragmentText(RepoFragment(repo: RepoBody(name: "r", path: "r",
      remote: some("origin"), mainline: some("main")))) ==
      "schema = \"reprobuild.workspace.repo.v2\"\n\n[repo]\nname = \"r\"\n" &
      "path = \"r\"\nremote = \"origin\"\nmainline = \"main\"\n"
    check urlPrefixText(UrlPrefixManifest(`url-prefix`: UrlPrefixBody(
      name: "gh", url: "https://github.com/o"))) ==
      "schema = \"reprobuild.workspace.url-prefix.v1\"\n\n[url-prefix]\n" &
      "name = \"gh\"\nurl = \"https://github.com/o\"\n"
    check projectManifestText(ProjectManifest(project: ProjectBody(name: "p"))) ==
      "schema = \"reprobuild.workspace.project.v1\"\n\n[project]\n" &
      "name = \"p\"\n"
    check projectManifestText(ProjectManifest(project: ProjectBody(name: "p"),
      member_sets: @["s"])) ==
      "schema = \"reprobuild.workspace.project.v1\"\n\n" &
      "member_sets = [\n  \"s\",\n]\n\nmember_repos = [\n]\n\n" &
      "[project]\nname = \"p\"\n"
    # A new repo-set's arrays now sit ABOVE its identity table, as the
    # key-order rule asks and as every repo-set in the metacraft manifest
    # repo is laid out.
    check repoSetText(RepoSetManifest(`repo-set`: RepoSetBody(name: "s"))) ==
      "schema = \"reprobuild.workspace.repo-set.v1\"\n\n" &
      "member_sets = [\n]\n\nmember_repos = [\n]\n\n[repo-set]\nname = \"s\"\n"

  test "the state file keeps a hand comment across a project-set update":
    let dir = createTempDir("repro-editor-state-", "")
    defer: removeDir(dir)
    createDir(dir / ".repro")
    let path = workspaceTomlPath(dir)
    let src = "schema = \"reprobuild.workspace.state.v1\"\n\n" &
      "# managed by repro; this comment is mine\n[workspace]\n" &
      "project = \"a\"\nbranch = \"main\"\n"
    writeFile(path, src)
    writeWorkspaceProjects(dir, @["a", "b"])
    check readFile(path) == src.replace("project = \"a\"\n",
      "project = \"a\"\nprojects = [\"a\", \"b\"]\n")
    writeWorkspaceProjects(dir, @["a"])
    check readFile(path) == src
    writeWorkspaceBranchWithStarted(dir, "a", "feature/y", featureStarted = true)
    check readFile(path) == src.replace("branch = \"main\"\n",
      "branch = \"feature/y\"\nfeature_started = true\n")
    writeWorkspaceBranchWithStarted(dir, "a", "main", featureStarted = false)
    check readFile(path) == src

  test "the empty active set is written as projects = [] with no project":
    let dir = createTempDir("repro-editor-empty-set-", "")
    defer: removeDir(dir)
    createDir(dir / ".repro")
    let path = workspaceTomlPath(dir)
    let src = "schema = \"reprobuild.workspace.state.v1\"\n\n" &
      "# managed by repro; this comment is mine\n[workspace]\n" &
      "project = \"a\"\nbranch = \"main\"\n"
    writeFile(path, src)
    # The editor path: the `project` key gives way to `projects = []`, and
    # every other key and the hand comment stay.
    writeWorkspaceProjects(dir, @[])
    check readFile(path) == src.replace("project = \"a\"\n",
      "projects = []\n")
    let st = readWorkspaceLocal(path)
    check st.workspace.project == ""
    check st.workspace.projects.len == 0
    check st.workspace.branch == some("main")
    check readWorkspaceProjects(dir).len == 0
    # Idempotent, and an all-empty-names set is the empty set too.
    writeWorkspaceProjects(dir, @["", ""])
    check readFile(path) == src.replace("project = \"a\"\n",
      "projects = []\n")
    # A branch write keeps the empty set: it is never replaced by a project.
    writeWorkspaceBranchWithStarted(dir, "b", "feature/y", featureStarted = true)
    check readWorkspaceLocal(path).workspace.project == ""
    check readFile(path).contains("projects = []\n")
    writeWorkspaceBranchWithStarted(dir, "b", "main", featureStarted = false)
    # Enabling a project again writes the single-project form back.
    writeWorkspaceProjects(dir, @["a"])
    check readFile(path) == src

  test "the renderer writes the empty set and it round-trips":
    let dir = createTempDir("repro-editor-empty-render-", "")
    defer: removeDir(dir)
    var local = WorkspaceLocal(schema: schemaWorkspaceStateV1)
    local.workspace.branch = some("main")
    let text = workspaceStateText(local)
    check text == "schema = \"reprobuild.workspace.state.v1\"\n\n" &
      "[workspace]\nprojects = []\nbranch = \"main\"\n"
    writeWorkspaceManifestFile(dir / "state.toml", text)
    let st = readWorkspaceLocal(dir / "state.toml")
    check st.workspace.project == ""
    check st.workspace.projects.len == 0
    check st.workspace.branch == some("main")
    # The renderer refuses a non-empty set without its primary: that shape
    # has no serialization the reader accepts.
    local.workspace.projects = @["a"]
    expect ManifestEditError:
      discard workspaceStateText(local)
    # writeWorkspaceProjects with no state file creates the empty-set file.
    createDir(dir / "ws")
    writeWorkspaceProjects(dir / "ws", @[])
    check readFile(workspaceTomlPath(dir / "ws")) ==
      "schema = \"reprobuild.workspace.state.v1\"\n\n[workspace]\n" &
      "projects = []\n"

  test "the state reader tells the empty set from the shapes it rejects":
    let dir = createTempDir("repro-editor-empty-reader-", "")
    defer: removeDir(dir)
    let head = "schema = \"reprobuild.workspace.state.v1\"\n\n[workspace]\n"
    proc readsAs(body: string): WorkspaceLocal =
      writeFile(dir / "state.toml", head & body)
      readWorkspaceLocal(dir / "state.toml")
    proc rejectedAt(body: string): string =
      writeFile(dir / "state.toml", head & body)
      try:
        discard readWorkspaceLocal(dir / "state.toml")
        "accepted"
      except WorkspaceManifestParseError as e:
        e.keyPath
    # Accepted: the empty set, alone or beside the other fields.
    check readsAs("projects = []\n").workspace.project == ""
    check readsAs("projects = []\nbranch = \"main\"\n").workspace.branch ==
      some("main")
    # Accepted: a lone `project` (the single-project set) and both keys.
    check readsAs("project = \"a\"\n").workspace.project == "a"
    check readsAs("project = \"a\"\nprojects = [\"a\", \"b\"]\n"
      ).workspace.projects == @["a", "b"]
    # Rejected: neither key, so the file records no set at all.
    check rejectedAt("branch = \"main\"\n") == "workspace.project"
    check rejectedAt("") == "workspace.project"
    # Rejected: the empty set beside a primary project contradicts itself.
    check rejectedAt("project = \"a\"\nprojects = []\n") ==
      "workspace.projects"
    # Rejected: an empty primary name, and a non-empty set with no primary.
    check rejectedAt("project = \"\"\nprojects = []\n") == "workspace.project"
    check rejectedAt("projects = [\"a\"]\n") == "workspace.project"
