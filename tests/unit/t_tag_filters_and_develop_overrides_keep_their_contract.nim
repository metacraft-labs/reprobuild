## Tag subset selection and develop-mode override bookkeeping.
##
## A repo that declares tags carries exactly those tags (even a single one),
## and is outside the implicit `default` tag unless it names it; an excluded
## tag removes a repo from the selection whatever else is requested.
##
## Re-adding a develop-mode override for a package that already has one
## replaces the old entry, and the identity an override contributes to an
## action's cache key changes with the override's state, while the record's
## creation time does not move it.
##
## No mocks: the real exported helpers on plain values.

import std/[options, unittest]

import repro_workspace_manifests

proc tagged(tags: seq[string]): ResolvedRepo =
  ResolvedRepo(name: "widget", path: "widget", tags: tags)

proc overrideEntry(state, localPath, createdAt: string): DevelopOverrideEntry =
  DevelopOverrideEntry(package: "cairo", local_path: localPath, state: state,
    created_at: createdAt)

suite "tag subset selection":

  test "a repo declaring a single tag carries only that tag":
    # Pins: one declared tag replaces the implicit `default` membership.
    let repo = tagged(@["tools"])
    check effectiveTags(repo) == @["tools"]
    check not repoSelectedByTags(repo, @["default"], @[])
    check repoSelectedByTags(repo, @["tools"], @[])
    # Control: an untagged repo is in `default`.
    check effectiveTags(tagged(@[])) == @["default"]

  test "an excluded tag removes a repo even when nothing is requested":
    # Pins: exclusion wins, with and without an include filter.
    let repo = tagged(@["tools", "slow"])
    check repoSelectedByTags(repo, @[], @[])
    check not repoSelectedByTags(repo, @[], @["slow"])
    check not repoSelectedByTags(repo, @["tools"], @["slow"])
    check repoSelectedByTags(repo, @[], @["other"])

suite "develop-mode override bookkeeping":

  test "re-adding an override for the same package replaces the old entry":
    # Pins: addOverride replaces, it does not keep the stale entry.
    let first = addOverride(DevelopOverrides(),
      overrideEntry("editable", "../cairo", "2026-01-01T00:00:00Z"))
    let second = addOverride(first,
      overrideEntry("pinned", "../cairo-fork", "2026-02-01T00:00:00Z"))
    check listOverrides(second).len == 1
    let found = findOverride(second, "cairo")
    check found.isSome
    check found.get().local_path == "../cairo-fork"
    check found.get().state == "pinned"
    # The original value is untouched.
    check findOverride(first, "cairo").get().local_path == "../cairo"

  test "the override identity changes with the override's state":
    # Pins: state is part of the override identity; created_at is not.
    let root = "/workspace/root"
    let editable = computeOverrideContentIdentity(
      overrideEntry("editable", "../cairo", "2026-01-01T00:00:00Z"), root)
    let editableLater = computeOverrideContentIdentity(
      overrideEntry("editable", "../cairo", "2026-03-01T00:00:00Z"), root)
    let pinned = computeOverrideContentIdentity(
      overrideEntry("pinned", "../cairo", "2026-01-01T00:00:00Z"), root)
    check editable.len > 0
    check editable == editableLater
    check editable != pinned
