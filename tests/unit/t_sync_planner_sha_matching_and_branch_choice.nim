## The sync planners' decision edges: an abbreviated commit id still matches
## the full locked revision, a seven-character hex revision counts as a commit
## (not a branch name) when choosing a branch to re-attach to, the fallback
## attach branch is the lowest name, a failed fetch is refused instead of
## classified, a force-push rebase is never scheduled without a recorded
## superseded base, and a role sync with the rebase flavor plans a rebase.
import std/[strutils, unittest]
import repro_workspace_manifests/[resolver, sync_planner]

const fullTip = "abcdef1234567890abcdef1234567890abcdef12"

suite "sync planner sha matching and branch choice":
  test "an abbreviated head commit matches the full locked revision":
    # Pins: a short head SHA that prefixes the full locked tip is "at the lock".
    let repo = ResolvedRepo(name: "lib", path: "lib", revision: fullTip)
    let obs = RepoSyncObservation(exists: true, isClean: true,
      headSha: "abcdef1", currentBranch: "main", lockedRevisionTip: fullTip)
    let decision = classifyRepoState(repo, obs)
    check syncCaseTag(decision.syncCase) == "clean_at_locked_revision"
    check decision.action == saNone

  test "a seven character hex revision is a commit, not a branch to attach to":
    # Pins: the manifest revision `abcdef1` is a SHA, so a branch literally
    # named after it is not preferred over a well-known integration branch.
    let repo = ResolvedRepo(name: "lib", path: "lib", revision: "abcdef1")
    let obs = RepoSyncObservation(exists: true, isClean: true,
      attachableBranches: @["abcdef1", "main"])
    check chooseAttachBranch(repo, obs) == "main"
    # Contrast: a branch-named revision IS preferred.
    let named = ResolvedRepo(name: "lib", path: "lib", revision: "release")
    let obs2 = RepoSyncObservation(exists: true, isClean: true,
      attachableBranches: @["main", "release"])
    check chooseAttachBranch(named, obs2) == "release"

  test "without a preferred or well-known branch the lowest branch name is attached":
    # Pins: the deterministic fallback picks the lexicographically lowest name.
    let repo = ResolvedRepo(name: "lib", path: "lib", revision: fullTip)
    let obs = RepoSyncObservation(exists: true, isClean: true,
      attachableBranches: @["mid", "zeta", "alpha"])
    check chooseAttachBranch(repo, obs) == "alpha"

  test "a failed fetch is refused even when the stale refs look current":
    # Pins: fetch_failed outranks clean_at_locked_revision.
    let repo = ResolvedRepo(name: "lib", path: "lib", revision: "main",
      fetchUrl: "https://example.invalid/lib.git")
    let obs = RepoSyncObservation(exists: true, isClean: true,
      headSha: fullTip, currentBranch: "main", remoteBranchTip: fullTip,
      lockedRevisionTip: fullTip, fetchFailed: true,
      fetchDiagnostic: "could not resolve host")
    let decision = classifyRepoState(repo, obs)
    check syncCaseTag(decision.syncCase) == "fetch_failed"
    check decision.action == saNone
    check "could not resolve host" in decision.refusalReason

  test "an opted-in force-push rebase without a recorded base is refused":
    # Pins: the rebase needs a recorded superseded base, not only the flag.
    let repo = ResolvedRepo(name: "lib", path: "lib", branch: "main")
    let obs = RepoSyncObservation(exists: true, isClean: true,
      headSha: "1111111", currentBranch: "main", remoteBranchTip: "2222222",
      hasForcePushedCommits: true, forcePushedBaseSha: "")
    let decision = classifyRepoState(repo, obs, rebaseOnForcePush = true)
    check syncCaseTag(decision.syncCase) == "force_push_rebase"
    check decision.action == saNone
    check "no superseded base commit was recorded" in decision.refusalReason
    # Contrast: with the base recorded, the rebase is scheduled.
    var recorded = obs
    recorded.forcePushedBaseSha = "3333333"
    let scheduled = classifyRepoState(repo, recorded, rebaseOnForcePush = true)
    check scheduled.action == saForcePushRebase
    check scheduled.forcePushedBaseSha == "3333333"

  test "a diverged clean branch synced with the rebase flavor plans a rebase":
    # Pins: msfRebase yields msaRebase, msfMerge yields msaMerge.
    let repo = ResolvedRepo(name: "lib", path: "lib", branch: "main")
    let obs = MainlineSyncObservation(exists: true, isClean: true,
      currentBranch: "feature", headSha: "1111111", roleBranch: "main",
      roleTip: "2222222", roleInHead: false, headInRole: false,
      integrationConflicts: false)
    let rebased = classifyMainlineSync(repo, obs, msfRebase)
    check mainlineSyncCaseTag(rebased.syncCase) == "integrated"
    check rebased.action == msaRebase
    check mainlineSyncActionTag(rebased.action) == "rebase"
    let merged = classifyMainlineSync(repo, obs, msfMerge)
    check merged.action == msaMerge
