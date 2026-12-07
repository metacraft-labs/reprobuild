## A private `runquotad` whose whole budget a lease already holds.
##
## The fixture for the dev-env tests that need RunQuota to grant nothing: a
## real daemon on an endpoint the test owns, with one CPU of budget, and a
## real `runquota acquire` lease holding all of it. A provider compile that
## asks this daemon for a lease queues for as long as the holder runs, which
## is the state another workspace's build (or the step's own enclosing lease)
## puts the host's daemon in.
##
## Mocking: none. Real `runquotad`, real `runquota acquire`.
##
## THE HOLDER IS THE TEST BINARY ITSELF, re-executed with `holdFlag`, so it is
## the same program on every platform and needs no shell. Every test that uses
## `startSaturatedRunQuota` must call `runSaturatedRunQuotaHolderRole` before
## anything else at module scope. The holder does not rely on being killed:
## terminating `runquota acquire` does not terminate ITS child on Windows, so
## the holder also leaves as soon as the release file it was handed appears
## (or after ten minutes, whichever is first).

import std/[os, osproc, strtabs, strutils]

import repro_test_support
import ./dev_env_export_helper

const
  holdFlag = "--repro-test-hold-until"
  HolderLabel* = "another workspace's build (holds the whole budget)"
    ## The holder lease's label, which a queued activation names as the lease
    ## that holds the budget.

type
  PrivateRunQuota* = object
    daemon: Process
    holder: Process
    socket*: string
    releaseFile: string

proc runSaturatedRunQuotaHolderRole*() =
  ## When this process was started as the holder's command, wait for the
  ## release file and exit; otherwise return at once.
  let params = commandLineParams()
  if params.len == 2 and params[0] == holdFlag:
    let releaseFile = params[1]
    for _ in 0 ..< 600 * 10:
      if fileExists(releaseFile):
        break
      sleep(100)
    quit(0)

proc overlayOf*(env: StringTableRef): seq[tuple[name, value: string]] =
  for key, value in env:
    result.add((name: key, value: value))

proc waitForDaemon(socket, cli: string; env: StringTableRef) =
  ## The daemon is ready once a status round trip on its endpoint answers.
  for _ in 0 ..< 200:
    let probe = startProcess(cli, args = ["status"], env = env,
      options = {poStdErrToStdOut})
    let code = probe.waitForExit()
    probe.close()
    if code == 0:
      return
    sleep(50)
  raise newException(OSError, "private runquotad did not answer on " & socket)

proc holderLeaseVisible(cli: string; env: StringTableRef): bool =
  let res = runShell(shellCommand(@[cli, "leases", "--json"], overlayOf(env)),
    timeoutMs = 30_000)
  res.code == 0 and HolderLabel in res.output and
    "\"running\"" in res.output

proc startSaturatedRunQuota*(c: M74Case; env: StringTableRef):
    PrivateRunQuota =
  ## A private daemon with one CPU of budget, and a lease holding all of it.
  ## Points `env`'s `RUNQUOTA_SOCKET` at the daemon.
  let daemonBin = requireRunQuotaDaemonBin(c.repoRoot)
  let cli = requireRunQuotaCliBin(c.repoRoot)
  result.socket = runquotaSocketEndpoint("repro-queue-" &
    $getCurrentProcessId())
  result.releaseFile = c.tempRoot / "release-holder"
  env["RUNQUOTA_SOCKET"] = result.socket
  # `env` was copied from the process environment before the call above
  # selected the private scope there, so the daemon and the CLI it is
  # handed would otherwise run under the host scope and be refused on a
  # host with a `runquota` account.
  # Only when set: the call selects it on POSIX only, and an empty value is
  # refused by the endpoint policy rather than read as "unset".
  if existsEnv("RUNQUOTA_ENDPOINT_SCOPE"):
    env["RUNQUOTA_ENDPOINT_SCOPE"] = getEnv("RUNQUOTA_ENDPOINT_SCOPE")
  # The daemon's own host file, so the budget is exactly the flags below.
  # Without `--host-config` the daemon reads the host's configuration, and a
  # host that sets `admission.oversubscription` lets CPU grants exceed the
  # budget: with `"1"` (measured on nixos-ci-bare-003, 2026-12-07) a second
  # whole-budget lease was granted beside the holder at once, and an
  # activation that should have queued ran.
  let hostConfig = c.tempRoot / "runquotad-host.toml"
  writeFile(hostConfig, "schema = \"runquota.host-config.v1\"\n\n" &
    "[admission]\noversubscription = \"0\"\n")
  result.daemon = startProcess(daemonBin, args = [
    "--socket", result.socket,
    "--host-config", hostConfig,
    "--cpu-milli", "1000",
    "--memory-bytes", $(4'i64 * 1024 * 1024 * 1024),
    "--no-write-stats",
    "--estimate-db", c.tempRoot / "runquota-estimates.db"],
    env = env, options = {})
  waitForDaemon(result.socket, cli, env)
  result.holder = startProcess(cli, args = [
    "acquire", "--cpu", "1000", "--mem", $(64 * 1024 * 1024),
    "--label", HolderLabel,
    "--", getAppFilename(), holdFlag, result.releaseFile],
    env = env, options = {})
  for _ in 0 ..< 200:
    if holderLeaseVisible(cli, env):
      return
    sleep(50)
  raise newException(OSError, "the holder lease never appeared")

proc stop*(rq: var PrivateRunQuota) =
  ## Release the holder and stop both processes. Best effort.
  try:
    writeFile(rq.releaseFile, "release\n")
    sleep(500)
  except CatchableError, OSError:
    discard
  for p in [rq.holder, rq.daemon]:
    if p != nil:
      try:
        p.terminate()
        discard p.waitForExit(5_000)
        p.close()
      except CatchableError, OSError:
        discard

proc removeScratch*(dir: string) =
  ## Best-effort: a background writer the activation started (the action
  ## cache's hot-record flush) can still be finishing when the case ends, and
  ## a scratch directory that outlives its test is not a test failure.
  for _ in 0 ..< 20:
    try:
      removeDir(dir)
      return
    except OSError:
      sleep(250)
