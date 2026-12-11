## Edge behaviour of the workspace's small readers and writers: a state file
## that records only the single `project` still yields that project as the
## active set, writing a project set folds out duplicates, a per-tool override
## platform must name a known cpu and may not nest another platform table, and
## the root-checkout refusal text names `workspace sync` when the checkout is
## behind and caps the failure list at its limit.
import std/[os, strutils, tempfiles, unittest]
import repro_workspace_manifests

proc failureList(n: int): RootRoleManifests =
  result = RootRoleManifests(roles: @["mainline"], branch: "main")
  for i in 1 .. n:
    result.failures.add(RootRoleFailure(file: "projects/p" & $i & ".toml",
      message: "bad" & $i))

suite "project set, override tables and root refusal text":
  test "a state file recording only the single project yields that project":
    # Pins: with no `projects` array the set degrades to the `project` scalar.
    let dir = createTempDir("repro_project_scalar_", "")
    defer: removeDir(dir)
    writeWorkspaceBranch(dir, "alpha", "main")
    check fileExists(workspaceTomlPath(dir))
    check readWorkspaceProjects(dir) == @["alpha"]

  test "writing a project set drops repeated and empty names in first-seen order":
    # Pins: re-adding an already-active project is a no-op.
    let dir = createTempDir("repro_project_dedupe_", "")
    defer: removeDir(dir)
    writeWorkspaceProjects(dir, @["alpha", "beta", "alpha", "", "beta"])
    check readWorkspaceProjects(dir) == @["alpha", "beta"]

  test "an override platform must name a known cpu before its os":
    # Pins: only the declared cpus form a `<cpu>-<os>` platform key.
    check isToolProvisioningPlatform("x86_64-linux")
    check isToolProvisioningPlatform("windows")
    check not isToolProvisioningPlatform("riscv64-linux")
    check not isToolProvisioningPlatform("sparc-macos")

  test "a platform override table nested inside another platform table is refused":
    # Pins: a platform sub-table holds `<package> = "<mode>"` entries only.
    let content = "[tool-provisioning.overrides.linux.windows]\n" &
      "zstd-dev = \"nix\"\n"
    var raised = false
    try:
      discard toolProvisioningOverridesFromContent("overrides.toml", content,
        "reprobuild.config.v1")
    except WorkspaceManifestParseError as err:
      raised = true
      check err.keyPath == "tool-provisioning.overrides.linux.windows"
      check "is the table for linux" in err.innerMessage
    check raised

  test "a checkout behind the ref it follows is told to run workspace sync":
    # Pins: the sync command is the remedy whenever the checkout is not at tip.
    let behind = RootRefusalDiagnosis(currentBranch: "dev",
      followedRef: "origin/dev", atTip: false, resolvingBranch: "agents")
    check refusalRemedy(behind, "repro workspace sync") == "repro workspace sync"
    let atTip = RootRefusalDiagnosis(currentBranch: "dev",
      followedRef: "origin/dev", atTip: true, resolvingBranch: "agents")
    check "already at the tip of origin/dev" in
      refusalRemedy(atTip, "repro workspace sync")

  test "the root manifest failure summary lists exactly its limit then a count":
    # Pins: `limit` failures are spelt out and the rest are counted.
    check describeFailures(failureList(5), 2) ==
      "projects/p1.toml: bad1; projects/p2.toml: bad2; and 3 more"
    check describeFailures(failureList(2), 2) ==
      "projects/p1.toml: bad1; projects/p2.toml: bad2"
