## A width range a recipe declares on ``buildAction`` reaches the grant
## (docs/runquota-policy.md, "Actions that run a parallel tool").
##
## THE CONTRACT. ``buildAction(..., sizedBy = "--workers", width = 2..3)``
## asks RunQuota for 2 to 3 slots, and the engine writes the slots granted
## after ``--workers``. The daemon here has a 5-slot budget and the edges
## run one at a time, so each one could be given all 5. What each one gets
## is therefore set by its declared range alone:
##
## * ``m9.ranged`` (``width = 2..3``) runs with ``--workers 3`` and
##   ``RUNQUOTA_RUN_WIDTH=3``. Its declared ``--workers 99`` is above the
##   grant, so the grant replaces it.
## * ``m9.exact`` (``width = 2..2``) runs with 2.
## * ``m9.control`` names ``sizedBy`` alone. Its default range, 1..64, is
##   above the budget, so it runs with all 5. That is the falsifying
##   control: the 3 and the 2 above come from the declared ranges, not from
##   the budget or from the flag.
##
## Mutation: ``declaredWidth`` returning ``base`` (the declaration ignored)
## makes the ranged and exact edges run with 5, as the control does.
##
## NOT COVERED HERE: the minimum. Each edge runs alone on a budget above its
## preferred width, so every grant is the preferred width. The minimum is
## checked where it is set (tests/unit/t_dsl_declared_width.nim), and how
## RunQuota grants between minimum and preferred is RunQuota's own test.
##
## NO MOCKS: a real ``repro build`` of a real recipe under a real
## ``runquotad``. Each edge's command is a small shell script. It records the
## argv and ``RUNQUOTA_RUN_WIDTH`` it was started with, which is what any
## tool that takes the flag would receive.

import std/[os, strutils, tempfiles, unittest]

import repro_test_support
import rqe_m15_width_fixture

const BudgetMilli = 5000

proc writeRecorder(path: string) =
  writeFile(path, "#!/bin/sh\n" &
    "out=\"$1\"; shift\n" &
    "mkdir -p \"$(dirname \"$out\")\"\n" &
    "{ echo \"width=$RUNQUOTA_RUN_WIDTH\"; for a in \"$@\"; do " &
    "echo \"$a\"; done; } > \"$out\"\n")
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

suite "a recipe's declared width reaches the grant":

  test "test_rqe_m9_dsl_width_reaches_grant: width = 2..3 is granted 3 " &
      "on a 5-slot budget, 2..2 is granted 2, sizedBy alone is granted 5":
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let reproBin = requireBinary(reproBinaryPath(repoRoot),
      "reprobuild.apps.repro")

    let scratch = createTempDir("rqe-m9-dsl-width-", "")
    defer: removeDir(scratch)
    let project = scratch / "recipe"
    createDir(project)
    let recorder = scratch / "record-width"
    writeRecorder(recorder)

    proc edge(id, file, extra: string; deps: string): string =
      "    let " & id & " = buildAction(\"m9." & id & "\",\n" &
      "      inlineExecCall(@[" & escape(recorder) & ", \"out/" & file &
      "\", \"--workers\", \"99\"]),\n" &
      "      outputs = @[\"out/" & file & "\"],\n" &
      (if deps.len > 0: "      deps = @[" & deps & "],\n" else: "") &
      "      sizedBy = \"--workers\"" & extra & ",\n" &
      "      cacheable = false)\n"

    writeFile(project / "repro.nim",
      "import repro_project_dsl\n\n" &
      "package m9_dsl_width:\n" &
      "  defaultToolProvisioning \"path\"\n\n" &
      "  build:\n" &
      # One at a time, so each could be granted the whole budget.
      edge("ranged", "ranged.txt", ", width = 2 .. 3", "") &
      edge("exact", "exact.txt", ", width = 2 .. 2", "\"m9.ranged\"") &
      edge("control", "control.txt", "", "\"m9.exact\"") &
      "    discard collect(\"default\", @[ranged, exact, control])\n")

    var daemon = startPrivateDaemon(repoRoot, BudgetMilli)
    defer: daemon.stop()

    let args = @[reproBin, "build", project,
      "--daemon=off", "--tool-provisioning=path",
      "--work-root=" & (scratch / "work"),
      "--action-cache-root=" & (scratch / "cache"),
      "--progress=quiet"]
    let build = runShell(shellCommand(args), repoRoot, timeoutMs = 900_000)
    checkpoint build.output
    require build.code == 0

    proc recorded(file: string): seq[string] =
      readFile(project / "out" / file).strip().splitLines()
    check recorded("ranged.txt") == @["width=3", "--workers", "3"]
    check recorded("exact.txt") == @["width=2", "--workers", "2"]
    # The control: the default range is wider than the budget.
    check recorded("control.txt") == @["width=5", "--workers", "5"]
