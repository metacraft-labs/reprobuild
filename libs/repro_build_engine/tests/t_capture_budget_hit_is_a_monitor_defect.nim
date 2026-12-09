## A capture that hit its byte budget is reported as a monitor defect.
##
## WHY. The monitor bounds what one action's capture may write: past a byte
## budget (8 GiB unless the action raises it) it stops writing, records a named
## loss and the edge is incomplete. That bound exists because a single macOS
## test action once wrote 18 GB of capture and filled the host's disk; the
## cause was duplicates and the monitor recording its own transport, not the
## workload. So a budget hit is presumed to be a defect in the monitor, and the
## engine must say so loudly instead of filing it with the routine losses,
## which only surface in `repro why`.
##
## WHAT IS PINNED.
## * The fragment transport's loss (`capture-budget-exceeded used=… budget=…`)
##   and the dependency set's refused growth (`dep-set growth failed N
##   time(s)`) are unknown-scope losses: the action is not cached.
## * Each is recorded as a monitor defect on the evidence, verbatim.
## * Any other loss is not a monitor defect.
## * The report names the action and the loss, says the edge was not cached,
##   and asks for the defect to be reported.
## * An action that requires monitoring (`provisionMonitorRequired`, the
##   built-in Nix provisioning edges, whose capture is their only record of
##   what they read) FAILS on a saturation, with the report as its diagnostic
##   and a line saying why it failed. Every other action, and a required one
##   on any other loss, does not.
##
## MOCKS: none. Monitor records are built in the exact shape io-mon writes
## (io-mon's fragment writer for the budget loss, its Linux host for the
## dependency-set growth failure); the grading under test is the engine's, and
## io-mon's own suite covers producing them.

import std/[os, strutils, unittest]

import repro_build_engine
import io_mon/[capabilities, types]

proc loss(detail: string): MonitorRecord =
  MonitorRecord(kind: mrEventLoss, observationKind: moEventLoss,
    osPid: 4242, detail: detail)

proc grade(records: seq[MonitorRecord]):
    tuple[status: MonitorEvidenceStatus, evidence: PathSetEvidence] =
  var seen: EvidenceSeenSets
  # A real backend profile, so the capture-scope grade cannot be what decides
  # the status; only the loss records vary between cases.
  result.status = foldMonitorRecordsEvidence(
    profileRecords(defaultHooksMonitorProfile()) & records, getTempDir(),
    result.evidence, seen)

const
  BudgetLoss = "capture-budget-exceeded used=8589936640 budget=8589934592"
  GrowthLoss = "dep-set growth failed 3 time(s)"

suite "a capture budget hit is a monitor defect":
  test "the fragment transport's budget loss is unknown-scope and a defect":
    let g = grade(@[loss(BudgetLoss)])
    check g.status == mesUnknownScopeLoss
    check g.evidence.monitorDefects == @[BudgetLoss]

  test "the dependency set's refused growth is unknown-scope and a defect":
    let g = grade(@[loss(GrowthLoss)])
    check g.status == mesUnknownScopeLoss
    check g.evidence.monitorDefects == @[GrowthLoss]

  test "another loss is not a monitor defect":
    let g = grade(@[loss(
      "process killed with an un-flushed read batch (kill-before-flush)")])
    check g.status != mesComplete
    check g.evidence.monitorDefects.len == 0

  test "a complete capture carries no defect":
    let g = grade(@[])
    check g.status == mesComplete
    check g.evidence.monitorDefects.len == 0

  test "the report names the action and the loss and asks for a report":
    let text = monitorDefectReport("test#t_huge", BudgetLoss)
    checkpoint(text)
    check text.startsWith("repro: MONITOR DEFECT:")
    check "'test#t_huge'" in text
    check BudgetLoss in text
    check "not cached" in text
    check "report" in text

  # Which actions FAIL on a saturation (the operator's decision): only those
  # whose monitored capture is their only record of what they read, which the
  # engine already marks `provisionMonitorRequired`. No new notion is added.
  test "an action that requires monitoring fails on a saturated capture":
    let g = grade(@[loss(BudgetLoss)])
    let failure = requiredMonitorDefectFailure("nix#realise", true,
      g.evidence)
    checkpoint(failure.join("\n"))
    check failure.len == 2
    check failure[0] == monitorDefectReport("nix#realise", BudgetLoss)
    check "'nix#realise'" in failure[1]
    check "requires monitoring" in failure[1]
    check "fails" in failure[1]

  test "an action that does not require monitoring does not fail":
    let g = grade(@[loss(GrowthLoss)])
    check requiredMonitorDefectFailure("test#t_huge", false,
      g.evidence).len == 0

  test "a required action fails on no other loss":
    let g = grade(@[loss(
      "process killed with an un-flushed read batch (kill-before-flush)")])
    check requiredMonitorDefectFailure("nix#realise", true,
      g.evidence).len == 0
