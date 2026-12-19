## Workspace-Membership-Model.md — the authoring surface: `repro ws sets` and
## `repro ws repos add --set=`.
##
## "Repo set" is the user-facing term, not only the schema's, so the CLI has to
## have the verb before the manifest repo can be converted to use it. The
## retained `repro ws projects` spelling is asserted here too, because the
## manifest repo is NOT converted yet and a verb that names the files an
## operator is looking at cannot fail as unknown while that is true.
##
## Fixture (hermetic): a workspace root that is itself the manifest repo — a
## real `git init` checkout, matching the native `<org>/repro-workspace`
## layout — carrying one pre-existing project `alpha`, so every assertion is
## made in the half-converted state the migration actually passes through.
##
## Asserted:
##   1. `sets add` defines a `repo-sets/<name>.toml` that the real strict
##      reader accepts, and does NOT enable it.
##   2. `repos add --set=` writes a fragment carrying `url_prefix` (not
##      `remote`), mints ONE org-named `url-prefixes/<org>.toml`, and names the
##      repo in the set's `member_repos` — the key chosen from what the name
##      actually resolves to in the manifest repo, never from the verb.
##   3. A second repo from the SAME org reuses that prefix and mints nothing —
##      the property that stops the prefix table growing one entry per repo.
##   4. A repo whose path under the org differs from its name gets a
##      `url_suffix`, and one whose path matches does NOT: identity stops
##      carrying URL structure, so restating it would put the coupling back.
##   5. What the CLI authored RESOLVES — driven through `resolveRepoSet`, so
##      the authoring and resolution halves cannot drift apart silently.
##   6. `sets` and `projects` are ONE namespace: `sets add` refuses a name an
##      existing project already defines, `sets list` shows both, and
##      `sets remove` removes either. Only `add` differs, in which directory it
##      scaffolds into — which is what keeps the alias from converting a
##      manifest repo one file at a time.
##   7. Mixing `--set` and `--project` in one `repos add` is refused: a
##      fragment carries one spelling of where it comes from, and a fragment
##      that half-resolves for one of two targets is worse than a refusal.
##   8. `sets remove --prune-orphan-repos` finds the removed definition's
##      fragments under EITHER project spelling — `includes` paths and
##      `member_repos` names — because a converted project carries only the
##      latter and reading `includes` alone reported it as referencing nothing.
##   9. The `--json` surfaces name what the model HAS. "Project" was a ROLE a
##      set plays when enabled, not a kind, so a schema keyed on it described a
##      distinction that does not exist. Both the schema STRING and the payload
##      key move together, so a consumer keyed on the schema breaks loudly on
##      the shape change rather than reading a `sets` payload as the old
##      `projects` one.
##  10. A definition verb's commit contains ONLY the manifest paths the verb
##      wrote or deleted. Whatever else the operator had staged in the
##      manifest repo stays staged and out of that commit, for `add` and
##      `remove` alike, so it is never published under the verb's message.
##
## No mocks: the manifest edits are read back through the real strict readers
## and the real resolver, and the commits land in a real git repo.

import std/[algorithm, json, options, os, osproc, strutils, tables,
  tempfiles, unittest]

import repro_test_support
import repro_test_support/reasoned_skip
import repro_workspace_manifests

proc q(value: string): string = quoteShell(value)

proc requireGit(command: string): string =
  let res = execCmdEx(command)
  if res.exitCode != 0:
    checkpoint("command failed: " & command & "\nexit=" & $res.exitCode &
      "\n" & res.output)
    quit 1
  res.output

proc repoRoot(): string =
  result = currentSourcePath().parentDir.parentDir.parentDir

proc reproBinary(): string =
  requireBinary(repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt),
    "reprobuild.apps.repro")

type
  Fixture = object
    scratch: string
    reproBin: string
    workspaceRoot: string

proc setupFixture(gitBin, slug: string): Fixture =
  result.scratch = createTempDir("repro-mm-cli-" & slug & "-", "")
  result.reproBin = reproBinary()
  let workspaceRoot = result.scratch / "workspace"
  createDir(workspaceRoot / "projects")
  createDir(workspaceRoot / "repos")
  # A pre-existing PROJECT, so every assertion below is made in the
  # half-converted state rather than in a greenfield repo that would never
  # exercise the alias.
  writeFile(workspaceRoot / "projects" / "alpha.toml",
    "schema = \"reprobuild.workspace.project.v1\"\n\n" &
    "[project]\nname = \"alpha\"\n" &
    "\n" &
    "[[remote]]\nname = \"acme\"\n" &
    "fetch = \"https://git.example.invalid/acme\"\n")
  discard requireGit(q(gitBin) & " init -b main " & q(workspaceRoot))
  discard requireGit(q(gitBin) & " -C " & q(workspaceRoot) &
    " config user.email tester@example.invalid")
  discard requireGit(q(gitBin) & " -C " & q(workspaceRoot) &
    " config user.name \"MM Tester\"")
  discard requireGit(q(gitBin) & " -C " & q(workspaceRoot) & " add -A")
  discard requireGit(q(gitBin) & " -C " & q(workspaceRoot) &
    " commit -m fixture")
  result.workspaceRoot = workspaceRoot

proc runRepro(fx: Fixture; args: openArray[string]): CmdResult =
  var argv = @[fx.reproBin]
  for a in args: argv.add(a)
  argv.add("--workspace-root=" & fx.workspaceRoot)
  runShell(shellCommand(argv))

suite "membership model — `repro ws sets` authoring":

  test "t_sets_add_and_repos_add_author_the_new_shape":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "author")
      defer: removeDir(fx.scratch)

      let added = runRepro(fx, ["ws", "sets", "add", "shared-infrastructure",
        "-m", "Repos every set pulls in."])
      if added.code != 0:
        checkpoint("output: " & added.output)
      check added.code == 0
      let setFile = fx.workspaceRoot / "repo-sets" / "shared-infrastructure.toml"
      check fileExists(setFile)
      # Defined, not enabled — the two axes stay separate.
      check readWorkspaceProjects(fx.workspaceRoot).len == 0
      check readRepoSet(setFile).`repo-set`.name == "shared-infrastructure"

      # ---- first repo: mints ONE org-named prefix -------------------------
      let infra = runRepro(fx, ["ws", "repos", "add", "infra",
        "--set=shared-infrastructure",
        "--remote=https://git.example.invalid/acme/infra",
        "--branch=dev", "-m", "Infrastructure."])
      if infra.code != 0:
        checkpoint("output: " & infra.output)
      check infra.code == 0
      let infraFragment = readRepoFragment(
        fx.workspaceRoot / "repos" / "infra.toml")
      check infraFragment.repo.url_prefix.get("") == "acme"
      # `--branch` is the mainline, written as `[repo] mainline` in the one
      # fragment schema (Workspace-Branch-Roles.md §3.1).
      check infraFragment.schema == schemaRepoFragmentV2
      check infraFragment.repo.mainline == some("dev")
      check "\nbranch = " notin
        readFile(fx.workspaceRoot / "repos" / "infra.toml")
      # The NEW spelling only. A fragment naming a project's `[[remote]]` key
      # is not shareable without every consumer learning that key.
      check infraFragment.repo.remote.isNone
      # `url_suffix` is omitted when it would merely restate `name`.
      check infraFragment.repo.url_suffix.get("") == ""
      let prefixFile = fx.workspaceRoot / "url-prefixes" / "acme.toml"
      check fileExists(prefixFile)
      check readUrlPrefix(prefixFile).`url-prefix`.url ==
        "https://git.example.invalid/acme"
      check "infra" in readRepoSet(setFile).member_repos

      # ---- second repo, same org: reuses the prefix -----------------------
      # ...and pinned: "tracks `dev`, sits at <commit>" writes BOTH keys on
      # the repo-set path, exactly as the project path does — the pin sits
      # beside the mainline, it does not replace it.
      let garmPin = "0123456789abcdef0123456789abcdef01234567"
      check runRepro(fx, ["ws", "repos", "add", "garm",
        "--set=shared-infrastructure",
        "--remote=https://git.example.invalid/acme/garm",
        "--branch=dev", "--revision=" & garmPin]).code == 0
      let garmFragment = readRepoFragment(
        fx.workspaceRoot / "repos" / "garm.toml")
      check garmFragment.repo.mainline == some("dev")
      check garmFragment.repo.revision == some(garmPin)
      var prefixCount = 0
      for kind, path in walkDir(fx.workspaceRoot / "url-prefixes"):
        if kind in {pcFile, pcLinkToFile} and path.splitFile.ext == ".toml":
          inc prefixCount
      check prefixCount == 1

      # ---- a fork: its path under the org is NOT its name -----------------
      check runRepro(fx, ["ws", "repos", "add", "reprobuild-cmake",
        "--set=shared-infrastructure",
        "--remote=https://git.example.invalid/kitware/CMake",
        "--branch=reprobuild"]).code == 0
      let forkFragment = readRepoFragment(
        fx.workspaceRoot / "repos" / "reprobuild-cmake.toml")
      check forkFragment.repo.name == "reprobuild-cmake"
      check forkFragment.repo.url_prefix.get("") == "kitware"
      check forkFragment.repo.url_suffix.get("") == "CMake"

      # ---- and it all RESOLVES --------------------------------------------
      let resolved = resolveRepoSet(setFile)
      check resolved.projectName == "shared-infrastructure"
      var byPath: seq[string]
      for repo in resolved.repos:
        byPath.add(repo.path)
      check byPath == @["infra", "garm", "reprobuild-cmake"]
      for repo in resolved.repos:
        check repo.remotes.len >= 1
        check repo.remotes[0].localName == "origin"
        if repo.name == "infra":
          check repo.fetchUrl == "https://git.example.invalid/acme/infra"
          check repo.branch == "dev"
        elif repo.name == "garm":
          check repo.branch == "dev"
          check repo.revision == garmPin
        elif repo.name == "reprobuild-cmake":
          check repo.fetchUrl == "https://git.example.invalid/kitware/CMake"

  test "t_sets_and_projects_are_one_namespace":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "namespace")
      defer: removeDir(fx.scratch)

      # `sets add` will not define a second `alpha` beside the project of that
      # name: to every reader they are one namespace, so two definitions have
      # no answer.
      let clash = runRepro(fx, ["ws", "sets", "add", "alpha"])
      check clash.code == 1
      check clash.output.contains("already exists")
      check clash.output.contains("repro ws enable alpha")
      check not fileExists(fx.workspaceRoot / "repo-sets" / "alpha.toml")

      check runRepro(fx, ["ws", "sets", "add", "beta"]).code == 0
      # The retained spelling still scaffolds a PROJECT, so the alias cannot
      # convert a manifest repo one file at a time behind the operator's back.
      check runRepro(fx, ["ws", "projects", "add", "gamma"]).code == 0
      check fileExists(fx.workspaceRoot / "repo-sets" / "beta.toml")
      check fileExists(fx.workspaceRoot / "projects" / "gamma.toml")

      # ...and one listing covers all three, whichever verb asks.
      let listed = runRepro(fx, ["ws", "sets", "list"])
      check listed.code == 0
      for name in ["alpha", "beta", "gamma"]:
        check listed.output.contains(name & "\tdisabled")
      let aliasListed = runRepro(fx, ["ws", "projects", "list"])
      for name in ["alpha", "beta", "gamma"]:
        check aliasListed.output.contains(name & "\tdisabled")

      # `sets remove` removes either kind.
      check runRepro(fx, ["ws", "sets", "remove", "gamma"]).code == 0
      check not fileExists(fx.workspaceRoot / "projects" / "gamma.toml")

      # ...but not one this workspace is standing on.
      writeWorkspaceProjects(fx.workspaceRoot, @["beta"])
      let refused = runRepro(fx, ["ws", "sets", "remove", "beta"])
      check refused.code == 2
      check refused.output.contains("repro ws disable beta")
      check fileExists(fx.workspaceRoot / "repo-sets" / "beta.toml")

  test "t_repos_add_refuses_mixing_a_set_and_a_project":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "mixed")
      defer: removeDir(fx.scratch)

      check runRepro(fx, ["ws", "sets", "add", "beta"]).code == 0
      let refused = runRepro(fx, ["ws", "repos", "add", "lib-x",
        "--set=beta", "--project=alpha",
        "--remote=https://git.example.invalid/acme/lib-x"])
      check refused.code == 2
      check refused.output.contains("mix")
      # Nothing was written: a refusal that half-applied would be worse than
      # the mixed request it refused.
      check not fileExists(fx.workspaceRoot / "repos" / "lib-x.toml")

  test "t_repos_remove_drops_the_member_and_keeps_the_fragment":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "remove")
      defer: removeDir(fx.scratch)

      check runRepro(fx, ["ws", "sets", "add", "beta"]).code == 0
      check runRepro(fx, ["ws", "sets", "add", "delta"]).code == 0
      check runRepro(fx, ["ws", "repos", "add", "lib-y",
        "--set=beta", "--set=delta",
        "--remote=https://git.example.invalid/acme/lib-y",
        "--branch=dev"]).code == 0
      check "lib-y" in readRepoSet(
        fx.workspaceRoot / "repo-sets" / "beta.toml").member_repos
      check "lib-y" in readRepoSet(
        fx.workspaceRoot / "repo-sets" / "delta.toml").member_repos

      # --delete-fragment is refused while another set still names it.
      let refused = runRepro(fx, ["ws", "repos", "remove", "lib-y",
        "--set=beta", "--delete-fragment"])
      check refused.code == 2
      check fileExists(fx.workspaceRoot / "repos" / "lib-y.toml")
      check "lib-y" notin readRepoSet(
        fx.workspaceRoot / "repo-sets" / "beta.toml").member_repos
      check "lib-y" in readRepoSet(
        fx.workspaceRoot / "repo-sets" / "delta.toml").member_repos

      # With no target it stops declaring the repo everywhere, and the
      # fragment survives as a reusable declaration.
      check runRepro(fx, ["ws", "repos", "remove", "lib-y"]).code == 0
      check "lib-y" notin readRepoSet(
        fx.workspaceRoot / "repo-sets" / "delta.toml").member_repos
      check fileExists(fx.workspaceRoot / "repos" / "lib-y.toml")

      # Now that nothing declares it, deleting it is allowed.
      check runRepro(fx, ["ws", "repos", "remove", "lib-y",
        "--delete-fragment"]).code == 0
      check not fileExists(fx.workspaceRoot / "repos" / "lib-y.toml")

      # ...and with the fragment gone the name resolves to NEITHER namespace,
      # so a later `remove` has no key to edit. It says so and exits 2 rather
      # than stripping whichever array happens to mention the name — a set of
      # that name could legitimately sit in `member_sets`.
      let unguessable = runRepro(fx, ["ws", "repos", "remove", "lib-y",
        "--set=delta"])
      check unguessable.code == 2
      check unguessable.output.contains("resolves to neither")

  test "t_sets_remove_prunes_orphans_declared_by_either_spelling":
    ## `sets remove --prune-orphan-repos` deletes the fragments the removed
    ## definition ALONE declared. Which fragments those are has to be read from
    ## BOTH spellings a project can use.
    ##
    ## Regression: the collection read `.includes` only. A project on the
    ## membership model — which every project manifest in the metacraft
    ## manifest repo now is, and which `repos add` now authors from scratch —
    ## declares its repos as NAMES under `member_repos` and carries no
    ## `includes` at all, so it was reported as referencing NOTHING. The
    ## command then pruned nothing, printed no orphan notice, and left the
    ## fragments behind while telling the operator the removal was complete.
    ##
    ## Both spellings are asserted in one test on purpose: the `includes` arm
    ## is what already worked, and a fix that quietly traded one for the other
    ## would pass a test that only checked the new arm.
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "prune")
      defer: removeDir(fx.scratch)

      # `alpha` is the fixture's project and declares NEITHER membership array,
      # so this is also the freshly-scaffolded shape: the edge must land in
      # `member_repos`, not in a new `includes` array.
      check runRepro(fx, ["ws", "repos", "add", "lib-m", "--project=alpha",
        "--remote=https://git.example.invalid/acme/lib-m",
        "--branch=dev"]).code == 0
      check runRepro(fx, ["ws", "repos", "add", "lib-i", "--project=alpha",
        "--remote=https://git.example.invalid/acme/lib-i",
        "--branch=dev"]).code == 0
      let alphaFile = fx.workspaceRoot / "projects" / "alpha.toml"
      block:
        let m = readProjectManifest(alphaFile)
        check m.member_repos == @["lib-m", "lib-i"]
        check m.includes.len == 0

      # Hand `lib-i` over to a project written in the OLD spelling, so the two
      # arms are exercised against fragments of identical provenance. The
      # membership array goes BEFORE `[project]`: a bare key after a table
      # header is TOML-bound to that table and would not parse back.
      check runRepro(fx, ["ws", "repos", "remove", "lib-i",
        "--project=alpha"]).code == 0
      check readProjectManifest(alphaFile).member_repos == @["lib-m"]
      writeFile(fx.workspaceRoot / "projects" / "legacy.toml",
        "schema = \"reprobuild.workspace.project.v1\"\n\n" &
        "includes = [\n  \"repos/lib-i.toml\",\n]\n\n" &
        "[project]\nname = \"legacy\"\n")
      # Committed, not merely written: `sets remove` stages the files it
      # deletes, and `git add` on a path git never tracked fails the whole
      # command — which would make this arm fail for a reason that has nothing
      # to do with orphan collection.
      discard requireGit(q(gitBin) & " -C " & q(fx.workspaceRoot) & " add -A")
      discard requireGit(q(gitBin) & " -C " & q(fx.workspaceRoot) &
        " commit -m legacy-project")
      check readProjectManifest(
        fx.workspaceRoot / "projects" / "legacy.toml").includes ==
        @["repos/lib-i.toml"]

      # ---- the `includes` arm (this already worked) ------------------------
      let legacyGone = runRepro(fx, ["ws", "sets", "remove", "legacy",
        "--prune-orphan-repos"])
      if legacyGone.code != 0:
        checkpoint("output: " & legacyGone.output)
      check legacyGone.code == 0
      check legacyGone.output.contains("repos/lib-i.toml")
      check not fileExists(fx.workspaceRoot / "repos" / "lib-i.toml")

      # ---- the `member_repos` arm (the regression) -------------------------
      let alphaGone = runRepro(fx, ["ws", "sets", "remove", "alpha",
        "--prune-orphan-repos"])
      if alphaGone.code != 0:
        checkpoint("output: " & alphaGone.output)
      check alphaGone.code == 0
      check alphaGone.output.contains("pruned")
      check alphaGone.output.contains("repos/lib-m.toml")
      check not fileExists(fx.workspaceRoot / "repos" / "lib-m.toml")
      check not fileExists(alphaFile)

  test "t_json_surfaces_are_set_based":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "json")
      defer: removeDir(fx.scratch)

      check runRepro(fx, ["ws", "sets", "add", "beta"]).code == 0
      check runRepro(fx, ["ws", "repos", "add", "lib-j",
        "--set=beta",
        "--remote=https://git.example.invalid/acme/lib-j",
        "--branch=dev"]).code == 0

      # ---- sets list --json --------------------------------------------
      let setsJson = runRepro(fx, ["ws", "sets", "list", "--json"])
      check setsJson.code == 0
      let setsDoc = parseJson(setsJson.output)
      check setsDoc["schema"].getStr() == "reprobuild.workspace-sets-list.v1"
      check setsDoc.hasKey("sets")
      # The retired spellings are ABSENT, not merely joined by the new ones:
      # emitting both would leave a consumer free to keep reading the old key
      # and never learn the model changed.
      check not setsDoc.hasKey("projects")
      var names: seq[string]
      for row in setsDoc["sets"]:
        names.add(row["name"].getStr())
      check "alpha" in names   # a project…
      check "beta" in names    # …and a repo-set, in ONE listing.

      # ---- repos list --json -------------------------------------------
      let reposJson = runRepro(fx, ["ws", "repos", "list", "--json",
        "--set=beta"])
      check reposJson.code == 0
      let reposDoc = parseJson(reposJson.output)
      check reposDoc["schema"].getStr() ==
        "reprobuild.workspace-set-repos-list.v1"
      check reposDoc["set"].getStr() == "beta"
      check not reposDoc.hasKey("project")
      var repoNames: seq[string]
      for row in reposDoc["repos"]:
        repoNames.add(row["repo"].getStr())
      check repoNames == @["lib-j"]

      # The retained `--project=` flag names the SAME namespace, so it reports
      # under the same key — the scope word is the model's, not the flag's.
      let aliasJson = runRepro(fx, ["ws", "repos", "list", "--json",
        "--project=beta"])
      check aliasJson.code == 0
      check parseJson(aliasJson.output)["set"].getStr() == "beta"

  test "repos_list_marks_first_party_by_owner_only":
    ## Workspace-Settings-Files.md §9: `first_party` comes from the explicit
    ## `[provenance] first_party_owners` list and the repository's fetch URL,
    ## never from its checkout path or a built-in owner. A look-alike owner,
    ## an unresolved prefix and a workspace without the table are not
    ## first-party; a malformed entry, and the table in the local file, are
    ## refused naming the file and the key.
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("no `git` on PATH: the fixture is a real git manifest repo")
    else:
      let fx = setupFixture(gitBin, "first-party")
      defer: removeDir(fx.scratch)
      let root = fx.workspaceRoot
      createDir(root / "url-prefixes")
      for (name, url) in [("acme", "https://github.com/acme"),
                          ("acme-scp", "git@GitHub.com:Acme"),
                          ("acme-evil", "https://github.com/acme-evil"),
                          ("other", "https://github.com/other")]:
        writeFile(root / "url-prefixes" / (name & ".toml"),
          "schema = \"reprobuild.workspace.url-prefix.v1\"\n\n" &
          "[url-prefix]\nname = \"" & name & "\"\nurl = \"" & url & "\"\n")
      for (repo, path, prefix) in [
          ("lib-a", "lib-a", "acme"),
          ("lib-scp", "lib-scp", "acme-scp"),
          ("lib-vendored", "third-party/lib-vendored", "acme"),
          ("lib-evil", "lib-evil", "acme-evil"),
          ("lib-other", "tools/lib-other", "other"),
          ("lib-unresolved", "lib-unresolved", "nowhere")]:
        writeFile(root / "repos" / (repo & ".toml"),
          "schema = \"reprobuild.workspace.repo.v2\"\n\n" &
          "[repo]\nname = \"" & repo & "\"\npath = \"" & path &
          "\"\nurl_prefix = \"" & prefix & "\"\nmainline = \"dev\"\n")
      let settingsFile = root / "repro-workspace.toml"
      let settingsHead = "schema = \"reprobuild.workspace.settings.v1\"\n"

      proc marks(): Table[string, bool] =
        let listed = runRepro(fx, ["ws", "repos", "list", "--json", "--all"])
        if listed.code != 0:
          checkpoint("output: " & listed.output)
        check listed.code == 0
        for row in parseJson(listed.output)["repos"]:
          result[row["repo"].getStr()] = row["first_party"].getBool()

      writeFile(settingsFile, settingsHead &
        "\n[provenance]\nfirst_party_owners = [\"github.com/acme\"]\n")
      let withOwners = marks()
      check withOwners["lib-a"]
      check withOwners["lib-scp"]           # scp-like, other case
      check withOwners["lib-vendored"]      # the path does not count
      check not withOwners["lib-evil"]      # a look-alike owner
      check not withOwners["lib-other"]     # third-party, outside third-party/
      check not withOwners["lib-unresolved"]

      # Negative control: no table, nothing first-party.
      writeFile(settingsFile, settingsHead)
      for repo, firstParty in marks():
        checkpoint(repo)
        check not firstParty

      for bad in ["https://github.com/acme", "github.com/acme/lib-a",
                  "github.com", "git@github.com/acme"]:
        writeFile(settingsFile, settingsHead &
          "\n[provenance]\nfirst_party_owners = [\"" & bad & "\"]\n")
        let refused = runRepro(fx, ["ws", "repos", "list", "--json"])
        checkpoint(bad & ": " & refused.output)
        check refused.code != 0
        check refused.output.contains("provenance.first_party_owners")
        check refused.output.contains("repro-workspace.toml")

      writeFile(settingsFile, settingsHead)
      writeFile(root / "repro-workspace.local.toml",
        "schema = \"reprobuild.workspace.settings-local.v1\"\n\n" &
        "[provenance]\nfirst_party_owners = [\"github.com/acme\"]\n")
      let local = runRepro(fx, ["ws", "repos", "list", "--json"])
      checkpoint(local.output)
      check local.code != 0
      check local.output.contains("repro-workspace.local.toml")
      check local.output.contains("provenance")

  test "t_definition_verbs_commit_only_their_own_paths":
    ## Regression: `commitAndPushManifest` staged its own paths and then ran
    ## `git commit` with no pathspec, which commits the WHOLE index. An
    ## unrelated edit the operator had staged went into "Add repo-set b" and
    ## was pushed under that message.
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("no `git` on PATH: the fixture is a real git manifest repo")
    else:
      let fx = setupFixture(gitBin, "only-own-paths")
      defer: removeDir(fx.scratch)
      let git = q(gitBin) & " -C " & q(fx.workspaceRoot)

      proc lines(text: string): seq[string] =
        for line in text.splitLines():
          if line.strip().len > 0: result.add(line.strip())

      proc headPaths(): seq[string] =
        lines(requireGit(git & " show --name-only --format= HEAD"))

      proc stagedPaths(): seq[string] =
        lines(requireGit(git & " diff --cached --name-only"))

      # An operator's half-finished edit, staged but not committed.
      let alphaFile = fx.workspaceRoot / "projects" / "alpha.toml"
      writeFile(alphaFile, readFile(alphaFile) &
        "\n# half-finished operator edit\n")
      discard requireGit(git & " add -- projects/alpha.toml")
      let stagedBefore = requireGit(git & " diff --cached")
      check stagedPaths() == @["projects/alpha.toml"]

      # ---- add ---------------------------------------------------------
      let added = runRepro(fx, ["ws", "sets", "add", "b",
        "-m", "A set with a description."])
      if added.code != 0:
        checkpoint("output: " & added.output)
      check added.code == 0
      check requireGit(git & " log -1 --format=%s").strip()
        .startsWith("Add repo-set b")
      check headPaths() == @["repo-sets/b.md", "repo-sets/b.toml"]
      # The unrelated edit is still staged, byte for byte, and still on disk.
      check stagedPaths() == @["projects/alpha.toml"]
      check requireGit(git & " diff --cached") == stagedBefore
      check readFile(alphaFile).contains("half-finished operator edit")

      # ---- remove: the verb's paths are DELETIONS here, which a
      # pathspec-limited commit has to carry as well. -------------------
      let removed = runRepro(fx, ["ws", "sets", "remove", "b"])
      if removed.code != 0:
        checkpoint("output: " & removed.output)
      check removed.code == 0
      check requireGit(git & " log -1 --format=%s").strip()
        .startsWith("Remove repo-set b")
      check headPaths() == @["repo-sets/b.md", "repo-sets/b.toml"]
      check requireGit(git & " ls-tree -r --name-only HEAD").find("repo-sets/") < 0
      check stagedPaths() == @["projects/alpha.toml"]
      check requireGit(git & " diff --cached") == stagedBefore

      # ---- repos add: edits a TRACKED set file and writes new ones -----
      check runRepro(fx, ["ws", "sets", "add", "c"]).code == 0
      let repoAdded = runRepro(fx, ["ws", "repos", "add", "lib-o",
        "--set=c", "--remote=https://git.example.invalid/acme/lib-o",
        "--branch=dev", "-m", "Lib O."])
      if repoAdded.code != 0:
        checkpoint("output: " & repoAdded.output)
      check repoAdded.code == 0
      let repoCommit = headPaths()
      check "projects/alpha.toml" notin repoCommit
      check "repo-sets/c.toml" in repoCommit
      check "repos/lib-o.toml" in repoCommit
      check stagedPaths() == @["projects/alpha.toml"]
      check requireGit(git & " diff --cached") == stagedBefore

proc treeSnapshot(root: string): string =
  ## Every file under ``root`` with its bytes, and every directory, in a
  ## stable order, so "nothing was written" is checked against the whole tree
  ## rather than against the one path a verb is expected to touch; a verb that
  ## got as far as creating an empty directory (`url-prefixes/`) shows up
  ## too. `.git` is left out: it is what the test itself moves to take the
  ## checkout away.
  var entries: seq[string]
  for path in walkDirRec(root, yieldFilter = {pcFile, pcLinkToFile, pcDir,
                                              pcLinkToDir}, relative = true):
    if path == ".git" or path.startsWith(".git" & DirSep):
      continue
    if dirExists(root / path):
      entries.add(path & DirSep)
    else:
      entries.add(path & "\n" & readFile(root / path))
  entries.sort()
  entries.join("\n--\n")

proc assertRefusedUntouched(fx: Fixture; label: string; nested: bool;
                            args: openArray[string]) =
  ## The refusal, its wording, and an unchanged tree, for one invocation.
  ## ``nested`` pins WHICH refusal: the enclosing-checkout one names the
  ## enclosing worktree, the plain one does not, so the two shapes cannot
  ## collapse into one (e.g. a TMPDIR that is itself inside a checkout).
  let before = treeSnapshot(fx.workspaceRoot)
  let res = runRepro(fx, args)
  checkpoint(label & " output: " & res.output)
  check res.code == 1
  check res.output.contains("is not a git checkout")
  check res.output.contains("inside the Git worktree") == nested
  check res.output.contains("nothing was written")
  check not res.output.contains("defined, not enabled")
  check treeSnapshot(fx.workspaceRoot) == before

suite "membership model — definition verbs without a manifest checkout":

  test "t_definition_verbs_refuse_before_writing_without_a_manifest_checkout":
    ## A definition verb writes, commits and pushes. When the manifest repo
    ## root is not a git checkout there is nothing to commit to, and the verb
    ## must refuse with the tree exactly as it was — no scaffolded manifest,
    ## no deleted one, no regenerated `workspace-projects.md` — and must not
    ## print the "defined, not enabled" success line.
    ##
    ## Regression: `sets add` wrote `repo-sets/<name>.toml` and `workspace-projects.md`,
    ## then refused to commit, exited 1, and still reported the set
    ## "defined". `remove` and `repos add` / `remove` had the same order —
    ## edit first, ask about the checkout at commit time.
    ##
    ## Both shapes of "not a checkout" are driven: a plain directory with no
    ## repository anywhere above it, and a plain directory NESTED inside an
    ## enclosing checkout, where git's upward discovery would otherwise have
    ## committed the edit into the wrong repository.
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; this case needs a repository to take away")
    else:
      let fx = setupFixture(gitBin, "no-checkout")
      defer: removeDir(fx.scratch)

      # Real state for `remove` to find, authored while it WAS a checkout.
      check runRepro(fx, ["ws", "sets", "add", "beta"]).code == 0
      check runRepro(fx, ["ws", "repos", "add", "lib-z", "--project=alpha",
        "--remote=https://git.example.invalid/acme/lib-z",
        "--branch=dev"]).code == 0

      # Take the checkout away.
      moveDir(fx.workspaceRoot / ".git", fx.scratch / "detached.git")

      for shape in ["plain directory", "nested in an enclosing checkout"]:
        let nested = shape == "nested in an enclosing checkout"
        if nested:
          discard requireGit(q(gitBin) & " init -q -b main " & q(fx.scratch))
        assertRefusedUntouched(fx, shape & ": sets add", nested,
          ["ws", "sets", "add", "gamma"])
        assertRefusedUntouched(fx, shape & ": projects add", nested,
          ["ws", "projects", "add", "delta", "-m", "A project."])
        assertRefusedUntouched(fx, shape & ": sets remove", nested,
          ["ws", "sets", "remove", "beta"])
        assertRefusedUntouched(fx, shape & ": repos add", nested,
          ["ws", "repos", "add", "lib-n", "--project=alpha",
           "--remote=https://git.example.invalid/acme/lib-n", "--branch=dev"])
        # Into a repo-set, from an org no `url-prefixes/` entry serves: the
        # first write this path would make is a minted prefix file.
        assertRefusedUntouched(fx, shape & ": repos add --set", nested,
          ["ws", "repos", "add", "lib-m", "--set=beta",
           "--remote=https://git.example.invalid/other-org/lib-m",
           "--branch=dev"])
        assertRefusedUntouched(fx, shape & ": repos remove", nested,
          ["ws", "repos", "remove", "lib-z"])
      check not fileExists(fx.workspaceRoot / "repo-sets" / "gamma.toml")
      check not dirExists(fx.workspaceRoot / "url-prefixes")
      check fileExists(fx.workspaceRoot / "repo-sets" / "beta.toml")
      check "lib-z" in readProjectManifest(
        fx.workspaceRoot / "projects" / "alpha.toml").member_repos
