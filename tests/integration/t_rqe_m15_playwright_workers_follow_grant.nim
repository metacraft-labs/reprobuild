## `playwright test` gets its worker count from the grant.
##
## THE DEFECT. Playwright's test runner starts worker processes, each running
## one test file's tests at a time, and its default is half the logical CPUs.
## An edge that ran it as one ordinary one-slot action was admitted as one
## slot and then used that many workers.
##
## THE CONTRACT. The standard library's typed call (`playwright.test(...)`)
## records a width range and names `--workers` as the flag that takes the
## grant; the engine writes the granted width after it at launch, as it does
## for every sized typed call (`repro_project_dsl/sized_tools`).
##
## HOW IT IS OBSERVED. A real `repro build` of a recipe whose edge is the typed
## call, over eight browserless spec files whose one test each holds for 0.4 s
## and logs when it starts and ends, under a real `runquotad` whose whole
## budget is two slots: the peak number of tests that ran at once is exactly 2.
## The falsifying control is the same `playwright test` command recorded as an
## inline command: the one-slot default with no width flag, so the runner uses
## its own default (half the CPUs, here more than 2) and its peak is above 2.
## The same result was obtained by making `sizedWidthFor` return nothing for
## Playwright.
##
## The specs launch no browser: the worker count is what is under test, and a
## test that needs no `page` fixture never starts one. `playwright` is the
## dev shell's (nixpkgs `playwright-test`), which resolves
## `require("@playwright/test")` itself, so the fixture needs no
## `node_modules`.
##
## NO MOCKS: real repro, real runquotad, real Playwright and Node.

import std/[cpuinfo, os, strutils, tempfiles, unittest]

import repro_test_support
import rqe_m15_width_fixture

const
  SpecCount = 8
  BudgetMilli = 2000

proc writeSpecs(root: string) =
  createDir(root / "tests")
  # The config names the spec directory relative to itself, so the runner
  # finds the same files whatever directory the action starts in.
  writeFile(root / "playwright.config.js",
    "module.exports = { testDir: __dirname + \"/tests\" };\n")
  for i in 0 ..< SpecCount:
    # One file per test: the runner gives a worker one file at a time, so
    # eight files can occupy eight workers at once.
    writeFile(root / "tests" / ("t" & $i & ".spec.js"), """
const { test } = require("@playwright/test");
const fs = require("fs");
function mark(kind) {
  // One append of the whole line: with O_APPEND a single write is atomic,
  // and workers running side by side must not interleave their lines.
  fs.appendFileSync(process.env.PW_LOG,
    kind + " " + process.pid + " " + process.hrtime.bigint() + "\n");
}
test("t""" & $i & """", async () => {
  mark("S");
  await new Promise((resolve) => setTimeout(resolve, 400));
  mark("E");
});
""")

suite "a sized Playwright edge runs as many workers as it is granted":

  test "test_rqe_m15_playwright_workers_follow_grant: eight spec files " &
      "under a 2-slot host budget never show more than 2 running at once":
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let reproBin = requireBinary(reproBinaryPath(repoRoot),
      "reprobuild.apps.repro")
    let playwrightBin = findExe("playwright")
    require playwrightBin.len > 0 and findExe("node").len > 0
    # The control is only falsifying when the runner's own default exceeds
    # the budget: half the logical CPUs, capped by the number of files.
    require countProcessors() div 2 > BudgetMilli div 1000

    let scratch = createTempDir("rqe-m15-playwright-", "")
    defer: removeDir(scratch)
    let project = scratch / "recipe"
    createDir(project)
    writeSpecs(project)

    let sizedLog = scratch / "sized.log"
    let controlLog = scratch / "control.log"
    let config = project / "playwright.config.js"
    writeFile(project / "repro.nim", """
import repro_project_dsl

package m15_playwright:
  defaultToolProvisioning "path"

  uses:
    "playwright"
    "node"

  build:
    let sized = playwright.test(
      actionId = "m15.playwright.sized",
      config = "playwright.config.js",
      reporter = "line",
      outputDir = "out-sized",
      cacheable = false,
      extraEnv = @[("PW_LOG", """ & escape(sizedLog) & """)])
    # The control: the same command as an inline command. It carries no
    # width flag, so it is the one-slot default.
    let control = buildAction("m15.playwright.control",
      inlineExecCall(@[""" & escape(playwrightBin) & """, "test",
        "--config", """ & escape(config) & """, "--reporter", "line",
        "--output", "out-control"]),
      deps = @["m15.playwright.sized"],
      env = @[("PW_LOG", """ & escape(controlLog) & """)],
      cacheable = false)
    discard collect("default", @[sized, control])
""")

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

    let sized = peakConcurrency(sizedLog)
    checkpoint "sized edge: " & $sized
    echo "      measured, sized Playwright edge: ", sized
    check sized.started == SpecCount
    check sized.ended == SpecCount
    # The grant is the whole 2-slot budget: the runner used it (more than one
    # worker at a time) and stayed inside it.
    check sized.peak == 2

    let control = peakConcurrency(controlLog)
    checkpoint "control edge: " & $control
    echo "      measured, control Playwright edge: ", control
    check control.started == SpecCount
    # Falsifying control: with no width flag the runner is not bounded by the
    # 2-slot budget.
    check control.peak > 2
