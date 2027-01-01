## The report line of a `repro sync --force-sync` reset that did not succeed
## says what is known about the checkout: nothing was overwritten, the
## tracked files may have been overwritten, or they were reset and the clean
## did not finish.
##
## Each row is one way `executeForceReset` returns `failed`: its reason and a
## diagnostic shaped as the executor writes it. The row goes through the
## report's own path: `failedActionDiagnostic` makes the
## "action <id> status=... reason=... stderr=..." text a failed checkout
## action carries in the report, and `forceResetFailureMessage` makes the
## line from the reason and that text.
##
## The table must name every `failed(` in `executeForceReset`: a new way to
## fail that the table does not name turns this red. A reason the report does
## not know, also an empty one (an exception inside the executor comes back
## with no reason), is reported as "may have overwritten"; a refused row as
## "did NOT overwrite".

import std/[os, strutils, unittest]

import repro_build_engine
import git_actions
import repro_cli_support

type Known = enum
  notOverwritten = "force-sync did NOT overwrite '"
  mayHaveBeen = "force-sync may have overwritten '"
  inPart = "force-sync did not finish '"

const Rows: array[8, (string, string, Known)] = [
  (ForceResetTargetNotContainedReason,
    "the target contains the workspace root", notOverwritten),
  (ForceResetTargetMissingReason, "the target is not a git working tree",
    notOverwritten),
  (ForceResetNoRevisionReason, "no revision was declared", notOverwritten),
  (ForceResetNestedCheckoutsUnknownReason,
    "a directory inside could not be read", notOverwritten),
  (ForceResetFailedReason,
    "git reset --hard 0123abc exited 128: fatal: unable to write", mayHaveBeen),
  (ForceResetCleanNotRunReason,
    ForceResetInPart & "`git reset --hard` set its tracked files to 0123abc",
    inPart),
  (ForceResetCleanFailedReason,
    ForceResetInPart & "git clean -ffdx exited 1: permission denied", inPart),
  (ForceResetHeadProbeFailedReason, "git rev-parse HEAD exited 128",
    mayHaveBeen),
]

# Rows no `failed(` of the executor makes: (status, reason, stderr, line).
const OtherRows: array[3, (string, string, string, Known)] = [
  ("failed", "", "cannot write the receipt: No space left on device",
    mayHaveBeen),
  ("failed", "force-reset-a-reason-nobody-knows", "", mayHaveBeen),
  ("refused", "", "the checkout path goes through a symbolic link",
    notOverwritten),
]

proc executorFailureReasons(): seq[string] =
  ## The reasons `executeForceReset` passes to `failed(`, read from its
  ## source: a literal, or one of the exported reason constants.
  let source = readFile(currentSourcePath.parentDir.parentDir.parentDir /
    "libs" / "repro_workspace_vcs" / "src" / "git_actions.nim")
  let start = source.find("proc executeForceReset(")
  doAssert start >= 0, "executeForceReset is not in git_actions.nim"
  let stop = source.find("\nproc ", start + 1)
  let body = source[start ..< (if stop < 0: source.len else: stop)]
  const named = [
    ("ForceResetTargetNotContainedReason", ForceResetTargetNotContainedReason),
    ("ForceResetTargetMissingReason", ForceResetTargetMissingReason),
    ("ForceResetNoRevisionReason", ForceResetNoRevisionReason),
    ("ForceResetNestedCheckoutsUnknownReason",
      ForceResetNestedCheckoutsUnknownReason),
    ("ForceResetFailedReason", ForceResetFailedReason),
    ("ForceResetCleanNotRunReason", ForceResetCleanNotRunReason),
    ("ForceResetCleanFailedReason", ForceResetCleanFailedReason),
    ("ForceResetHeadProbeFailedReason", ForceResetHeadProbeFailedReason)]
  var at = body.find("failed(")
  while at >= 0:
    var arg = body[at + "failed(".len .. ^1].split({',', ')'})[0].strip()
    if arg.startsWith("\"") and arg.endsWith("\""):
      result.add(arg[1 .. ^2])
    else:
      var found = false
      for (name, value) in named:
        if arg == name:
          result.add(value)
          found = true
      doAssert found, "a reason this test cannot read: " & arg
    at = body.find("failed(", at + 1)

suite "a failed force reset is reported by what it did":

  test "the table names every way executeForceReset fails":
    let reasons = executorFailureReasons()
    check reasons.len == Rows.len
    for (reason, _, _) in Rows:
      check reason in reasons
    for reason in reasons:
      var named = false
      for (r, _, _) in Rows:
        if r == reason: named = true
      check named

  test "each outcome, through the report's own diagnostic":
    for (reason, stderrText, known) in Rows:
      let diagnostic = failedActionDiagnostic("force-reset-app-1", asFailed,
        reason, stderrText)
      check diagnostic.startsWith("action force-reset-app-1 status=")
      let line = forceResetFailureMessage("app", "failed", reason, diagnostic)
      checkpoint reason & " -> " & line
      check line.startsWith($known & "app': ")
      check line.endsWith(diagnostic)

  test "an empty, an unknown and a refused row":
    for (status, reason, stderrText, known) in OtherRows:
      let diagnostic = failedActionDiagnostic("force-reset-app-1", asFailed,
        reason, stderrText)
      let line = forceResetFailureMessage("app", status, reason, diagnostic)
      checkpoint status & " '" & reason & "' -> " & line
      check line.startsWith($known & "app': ")
      check line.endsWith(diagnostic)

  test "the marker of a reset done in part decides nothing by itself":
    # The marker in a diagnostic of another reason is text, not a fact about
    # the checkout: the reason decides.
    let diagnostic = failedActionDiagnostic("force-reset-app-1", asFailed,
      ForceResetTargetMissingReason, ForceResetInPart & "quoted")
    check forceResetFailureMessage("app", "failed",
      ForceResetTargetMissingReason, diagnostic).startsWith($notOverwritten)
