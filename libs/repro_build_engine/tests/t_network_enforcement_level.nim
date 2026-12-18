## The `netDenied` enforcement level an action's result records
## (Sandbox-And-Monitoring.md, "Run-time `netDenied` on macOS and Windows
## (SRE-M3)", "Where M3-b and M3-w1 apply"): what the action alone decides,
## and what its supervisor's report decides for an enforced one.
##
## The level is written beside the action's record (the input-access sidecar,
## v5) and onto its result, so a later local hit's publishers can refuse an
## `enforced-lossy` or `observed` result.
##
## Falsifying mutation: `networkLevelOfReport` mapping `ndrEnforcedLossy` to
## `nelEnforced` (the lossy case fails), and `networkLevelBase` ignoring the
## escape hatch (the hatched case fails).
##
## NO MOCKS: pure functions over real `BuildAction` values.

import std/unittest

import repro_build_engine
import repro_local_store
import repro_lock/identity

proc processAction(mode: NetworkMode; hatch = ""): BuildAction =
  BuildAction(id: "a", kind: bakProcess, argv: @["/bin/true"],
    networkMode: mode, networkEscapeHatch: hatch,
    governingLockIdentity: lockIdentityOutsideSolvedGraph())

suite "the netDenied enforcement level":
  test "a netDenied process action's level is decided by its platform's mechanism":
    let level = networkLevelBase(processAction(netDenied))
    when defined(linux) or defined(macosx):
      # Enforced here: the run's report decides between enforced,
      # enforced-lossy and unenforced.
      check level == nelUnstated
    else:
      # No mechanism (Windows, M3-w1): observed.
      check level == nelObserved

  test "a hatched action is hatched on every platform":
    check networkLevelBase(processAction(netDenied,
      hatch = "the test's fixture server is the edge's subject")) == nelHatched

  test "an action the rule does not cover is not applicable":
    check networkLevelBase(processAction(netFetch)) == nelNotApplicable
    var builtin = processAction(netDenied)
    builtin.kind = bakWriteText
    check networkLevelBase(builtin) == nelNotApplicable

  test "the report decides an enforced action's level":
    check networkLevelOfReport(ndrEnforced) == nelEnforced
    check networkLevelOfReport(ndrEnforcedLossy) == nelEnforcedLossy
    for kind in [ndrMissing, ndrUnenforced, ndrIncomplete]:
      checkpoint $kind
      check networkLevelOfReport(kind) == nelUnenforced

  test "every level has the name the report and the sidecar use":
    check $nelEnforcedLossy == "enforced-lossy"
    check $nelObserved == "observed"
    check $nelHatched == "hatched"
