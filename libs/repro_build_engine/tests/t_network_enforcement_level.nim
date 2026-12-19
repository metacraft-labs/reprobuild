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

import std/[strutils, unittest]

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

suite "publication by network level (SRE-M3 step 5b)":
  # Sandbox-And-Monitoring.md, "Where M3-b and M3-w1 apply": binary-cache
  # publish, the release paths and the remote portable memo refuse a result
  # whose network was only lossily enforced or observed, and fail closed on
  # a covered action's record that states no level.
  #
  # Falsifying mutations: refusing nothing for `nelObserved` (the observed
  # case fails); not failing closed on `nelUnstated` (the unstated case
  # fails); refusing `nelHatched` (the hatched case fails).
  test "enforced-lossy, observed and unenforced are refused":
    let a = processAction(netDenied)
    for level in [nelEnforcedLossy, nelObserved, nelUnenforced]:
      checkpoint $level
      let refusal = networkPublicationRefusal(a, level)
      check refusal.len > 0
      check $level in refusal

  test "enforced, hatched and not-applicable publish":
    let a = processAction(netDenied)
    for level in [nelEnforced, nelHatched, nelNotApplicable]:
      checkpoint $level
      check networkPublicationRefusal(a, level) == ""

  test "an unstated level fails closed for an action the rule covers":
    check networkPublicationRefusal(processAction(netDenied),
      nelUnstated).len > 0

  test "an unstated level publishes for an action the rule does not cover":
    check networkPublicationRefusal(processAction(netFetch), nelUnstated) == ""
    check networkPublicationRefusal(processAction(netDenied,
      hatch = "the test's fixture server is the edge's subject"),
      nelUnstated) == ""

suite "a macOS report never claims full enforcement (SRE-M3)":
  # The macOS supervisor writes `enforced-lossy` or `unenforced`; a report
  # claiming `enforced` there was written by something else (the confined
  # step can reach the report), so it is believed as `unenforced` and its
  # result is neither cached nor published.
  #
  # Falsifying mutation: `platformReportKind` passing `ndrEnforced` through
  # on macOS (the first case fails).
  test "a plain enforced report on macOS is believed as unenforced":
    let (kind, cause) = platformReportKind(ndrEnforced, "", onMacos = true)
    check kind == ndrUnenforced
    check cause == MacosEnforcedReportCause
    check networkLevelOfReport(kind) == nelUnenforced

  test "an enforced-lossy or unenforced report on macOS is kept":
    check platformReportKind(ndrEnforcedLossy, "", onMacos = true) ==
      (ndrEnforcedLossy, "")
    check platformReportKind(ndrUnenforced, "why", onMacos = true) ==
      (ndrUnenforced, "why")

  test "an enforced report elsewhere is kept":
    check platformReportKind(ndrEnforced, "", onMacos = false) ==
      (ndrEnforced, "")
