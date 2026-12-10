## ``repro watch --detach`` asks the user daemon to host a watch session and
## returns as soon as the daemon has it. The in-process (direct) watch cannot
## do that: it watches in the foreground until it is stopped. So a
## ``--detach`` that ran as a direct watch would hang whatever called it,
## for good when no ``--max-cycles`` bounds the watch.
##
## * With ``--daemon=off``, or ``REPRO_DAEMON=off`` and no ``--daemon``,
##   ``--detach`` is a command-line error (exit 2) whose message names both
##   flags, and no watch cycle starts.
## * With ``REPRO_DAEMON=auto`` and a daemon that cannot be started, the
##   command exits non-zero within seconds and says the daemon is
##   unavailable. It does not switch to a direct watch, which is what a
##   terminal-attached ``auto`` watch does in the same situation.
## * With ``REPRO_DAEMON=auto`` and ``--hcr``, which no daemon hosts, the
##   command exits non-zero at once, names HCR, and does not suggest
##   ``--daemon=off``, which ``--detach`` refuses.
##
## Control: the same project, watched with ``--daemon=off --max-cycles=1``,
## runs one cycle and exits 0, so the refusals are the routing's and not the
## project's.
##
## Every child runs under a timeout: before the fix, each ``--detach`` case
## below started a direct watch that never returns.

import std/[os, strutils, tempfiles, times, unittest]

import repro_test_support

const
  RefusalTimeoutMs = 10_000
    ## A refusal reads the command line and, under ``auto``, makes one
    ## attempt to start a daemon whose state directory cannot be created.
    ## Both answer in well under a second.
  ControlTimeoutMs = 600_000
    ## The control's one cycle is a cold build: the project's provider is
    ## compiled from scratch.

proc writeCopyProject(projectRoot: string) =
  ## A one-edge project that needs no tool on ``PATH``: the edge is the
  ## DSL's own file copy.
  createDir(projectRoot / "src")
  writeFile(projectRoot / "src" / "input.txt", "detach\n")
  writeFile(projectRoot / "reprobuild.nim",
    "import repro_project_dsl\n\n" &
    "package watchDetachProbe:\n" &
    "  build:\n" &
    "    let copied = fs.copyFile(actionId = \"watch-detach-copy\", " &
      "source = \"src/input.txt\", output = \"dist/copied.txt\")\n" &
    "    defaultBuildAction(copied)\n")

proc isolatedEnv(tempRoot, endpoint, stateDir: string;
                 extra: openArray[(string, string)] = []):
    seq[(string, string)] =
  ## The only daemon this test can reach is its own: an endpoint nothing
  ## listens on, and state, runtime and store directories under ``tempRoot``.
  result = @[
    ("REPRO_DAEMON_ENDPOINT", endpoint),
    ("REPRO_DAEMON_STATE_DIR", stateDir),
    ("REPRO_DAEMON_RUNTIME_DIR", tempRoot / "daemon-runtime"),
    ("REPROBUILD_STORE_ROOT", tempRoot / "store")
  ]
  for item in extra:
    result.add(item)

proc runWatch(reproBin, projectRoot, tempRoot, label: string;
              extra: openArray[string]; env: seq[(string, string)];
              timeoutMs: int): CmdResult =
  let started = epochTime()
  result = runShell(shellCommand(@[reproBin, "watch",
    "--tool-provisioning=path",
    "--work-root=" & tempRoot / "work",
    "--debounce-ms=50"] & @extra, env), projectRoot, timeoutMs)
  checkpoint(label & ": exit=" & $result.code & " after " &
    formatFloat(epochTime() - started, ffDecimal, 1) & " s\n" & result.output)

suite "t_repro_watch_detach_never_runs_in_the_foreground":

  test "t_repro_watch_detach_never_runs_in_the_foreground":
    let repoRoot = getCurrentDir()
    let reproBin = requireBinary(
      repoRoot / "build" / "bin" / addFileExt("repro", ExeExt),
      "reprobuild.apps.repro")
    let tempRoot = createTempDir("repro-watch-detach", "")
    defer: removeDir(tempRoot)
    let projectRoot = tempRoot / "project"
    writeCopyProject(projectRoot)

    let endpoint = daemonSocketEndpoint(
      "repro-watch-detach-" & $getCurrentProcessId())
    if fileExists(endpoint):
      removeFile(endpoint)
    let env = isolatedEnv(tempRoot, endpoint, tempRoot / "daemon-state")
    defer:
      # Best effort: nothing below should start a daemon, but one that did
      # must not outlive the test.
      discard runShell(shellCommand([reproBin, "daemon", "stop"], env),
        projectRoot, RefusalTimeoutMs)
      if fileExists(endpoint):
        try: removeFile(endpoint) except OSError: discard

    # Control: the project builds, and a direct watch of it runs one cycle.
    let control = runWatch(reproBin, projectRoot, tempRoot, "control",
      ["--daemon=off", "--max-cycles=1"], env, ControlTimeoutMs)
    require control.code == 0
    check control.output.contains("repro watch: cycle 1 start")
    check control.output.contains("repro watch: max cycles reached")

    # 1. `--detach` under `--daemon=off`: a usage error, before any cycle.
    let flagOff = runWatch(reproBin, projectRoot, tempRoot,
      "--daemon=off --detach", ["--daemon=off", "--detach"], env,
      RefusalTimeoutMs)
    check flagOff.code == 2
    check flagOff.output.contains("--detach")
    check flagOff.output.contains("--daemon=off")
    check not flagOff.output.contains("cycle 1 start")

    # The same refusal when `off` comes from the environment, and it names
    # the environment as the source.
    let envOff = runWatch(reproBin, projectRoot, tempRoot,
      "REPRO_DAEMON=off --detach", ["--detach"],
      isolatedEnv(tempRoot, endpoint, tempRoot / "daemon-state",
        [("REPRO_DAEMON", "off")]),
      RefusalTimeoutMs)
    check envOff.code == 2
    check envOff.output.contains("--detach")
    check envOff.output.contains("REPRO_DAEMON=off")
    check not envOff.output.contains("cycle 1 start")

    # 2. `--detach` under `auto` with a daemon that cannot be started (its
    # state directory is a regular file): the command fails promptly, naming
    # the daemon, instead of falling back to a foreground direct watch.
    let blockedState = tempRoot / "blocked-state"
    writeFile(blockedState, "not a directory\n")
    let unavailable = runWatch(reproBin, projectRoot, tempRoot,
      "REPRO_DAEMON=auto --detach, daemon unavailable", ["--detach"],
      isolatedEnv(tempRoot, endpoint, blockedState,
        [("REPRO_DAEMON", "auto")]),
      RefusalTimeoutMs)
    check unavailable.code != runShellTimedOutCode
    check unavailable.code != 0
    check unavailable.output.contains("repro-daemon")
    check not unavailable.output.contains("falling back to direct mode")
    check not unavailable.output.contains("cycle 1 start")

    # 3. `--detach` with `--hcr` under `auto`: an HCR watch runs only in
    # direct mode, so no daemon can host it. The command fails at once,
    # naming HCR, and does not point at `--daemon=off`, which `--detach`
    # refuses.
    let hcr = runWatch(reproBin, projectRoot, tempRoot,
      "REPRO_DAEMON=auto --detach --hcr", ["--detach", "--hcr"],
      isolatedEnv(tempRoot, endpoint, tempRoot / "daemon-state",
        [("REPRO_DAEMON", "auto")]),
      RefusalTimeoutMs)
    check hcr.code != runShellTimedOutCode
    check hcr.code != 0
    check hcr.output.contains("HCR")
    check not hcr.output.contains("--daemon=off")
    check not hcr.output.contains("falling back to direct mode")
    check not hcr.output.contains("cycle 1 start")
