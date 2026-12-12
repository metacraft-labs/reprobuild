## AR7's acceptance check for `arch`, from the command line: the wrapper of
## ``repro_addon/arch_acceptance`` that infra's root-pane runbook
## (``docs/runbooks/Arch-Add-On-Root-Pane.runbook.md`` step 9) runs on a
## build host against a copy of ``arch``'s state directory.
##
##   nim c -o:build/bin/addon_arch_acceptance tools/addon_arch_acceptance.nim
##   build/bin/addon_arch_acceptance --state <dir> --engine <E> \
##     --gate-record <Measurements/*.json> --profile-commit infra@<sha> \
##     --a14-record <file> [--reprobuild <checkout>] [--snapshots <dir>] \
##     [--decision110 "<date> <owner>, spec §13 decision N"] \
##     [--decision110-allows-agent] [--runbook-attested]
##
## ``--reprobuild`` names a checkout in which ``E`` must be an ancestor of
## ``origin/agents`` (§12.5 condition 1: a review branch does not count).
## ``--snapshots`` names a copy of ``/.snapshots`` (snapper's ``<n>/info.xml``
## files), whose ``<date>`` gives each snapshot's creation time.
##
## Exit 0 when all six conditions hold, 1 when any fails, 2 on a usage error.

import std/[os, osproc, parseopt, strutils, tables, times]
import repro_addon/arch_acceptance

proc snapperDates(dir: string): Table[int, int64] =
  ## snapper writes ``<date>YYYY-MM-DD HH:MM:SS</date>`` in UTC.
  for kind, p in walkDir(dir):
    if kind != pcDir: continue
    let n = try: parseInt(extractFilename(p)) except ValueError: continue
    let info = p / "info.xml"
    if not fileExists(info): continue
    let x = readFile(info)
    let a = x.find("<date>")
    let b = x.find("</date>")
    if a < 0 or b < a: continue
    try:
      result[n] = parse(x[a + 6 ..< b], "yyyy-MM-dd HH:mm:ss", utc()).toTime.toUnix
    except CatchableError: discard

proc main(): int =
  var inp = ArchAcceptanceInputs()
  var reprobuild, gateRecord, a14Record, snapshots = ""
  for kind, key, val in getopt():
    case key
    of "state": inp.stateDir = val
    of "engine": inp.engineCommit = val
    of "gate-record": gateRecord = val
    of "profile-commit": inp.profileCommit = val
    of "a14-record": a14Record = val
    of "reprobuild": reprobuild = val
    of "snapshots": snapshots = val
    of "decision110": inp.decision110 = val
    of "decision110-allows-agent": inp.decision110AllowsAgent = true
    of "runbook-attested": inp.runbookAttested = true
    else:
      stderr.writeLine("addon_arch_acceptance: unknown option " & key)
      return 2
  if inp.stateDir.len == 0 or not dirExists(inp.stateDir):
    stderr.writeLine("addon_arch_acceptance: --state <dir> is required")
    return 2
  if gateRecord.len > 0: inp.gateRecordJson = readFile(gateRecord)
  if a14Record.len > 0: inp.a14RecordText = readFile(a14Record)
  if snapshots.len > 0: inp.snapshotCreated = snapperDates(snapshots)
  if reprobuild.len > 0 and inp.engineCommit.len > 0:
    inp.engineOnAgents = execCmd("git -C " & quoteShell(reprobuild) &
      " merge-base --is-ancestor " & quoteShell(inp.engineCommit) &
      " origin/agents") == 0
  let report = checkArchAcceptance(inp)
  stdout.write(render(report))
  if report.passed: 0 else: 1

when isMainModule:
  quit(main())
