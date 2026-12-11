## `--accept-booting` outside an add-on host (ReproOS Add-On Mode §7.1,
## §13 decision 201): the flag is an add-on host's switch while it is
## still booting and is "refused on any other host". Every full-engine
## command that accepts it -- `repro infra plan|apply`, `repro system
## plan|apply` and `repro system rollback` -- refuses it with exit 2 on a
## host whose state directory is not an add-on host's, before reading a
## profile or a generation.
##
## Falsifying build, red here: ``system-rollback-accept-booting-not-refused``
## (the rollback takes the flag and goes on to the whole-system rollback).
##
## The add-on host leg (the flag reaching the add-on switch) needs root and
## systemd: ``t_addon_base_state_while_booting`` tests what the switch does
## with it.
##
## *Mocking.* None: the real dispatchers in a child process, against a
## temporary state directory with no add-on ledger.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
from repro_core/process_streams import drainStream
import std/[os, osproc, streams, strtabs, strutils, tempfiles, unittest]

import repro_cli_support/infra

type DispatchResult = object
  code: int
  output: string

proc dispatch(namespace: string; args: seq[string];
              stateDir: string): DispatchResult =
  var childEnv = newStringTable(modeCaseSensitive)
  for key, value in envPairs(): childEnv[key] = value
  childEnv["REPRO_INFRA_STATE_DIR"] = stateDir
  let child = startProcess(getAppFilename(),
    args = @["--dispatch-" & namespace] & args, env = childEnv,
    options = {poStdErrToStdOut})
  try:
    result.code = child.waitForExit(60_000)
    if result.code == -1:
      child.terminate()
      discard child.waitForExit()
      raise newException(IOError, "dispatcher did not return")
    result.output = drainStream(child.outputStream)
  finally:
    child.close()

when isMainModule:
  let args = commandLineParams()
  if args.len > 0 and args[0] == "--dispatch-infra":
    quit(runInfraCommand(if args.len > 1: args[1 .. ^1] else: @[]))
  if args.len > 0 and args[0] == "--dispatch-system":
    quit(runSystemCommand(if args.len > 1: args[1 .. ^1] else: @[]))

const Refusal = "--accept-booting is an add-on host's switch while it is " &
  "still booting; this host is not an add-on host"

proc commonArgs(dir: string): seq[string] =
  let profile = dir / "system.profile"
  writeFile(profile, "")
  @["--state-dir", dir / "state", "--profile", profile,
    "--host", "accept-booting-test"]

suite "--accept-booting on a host that is not an add-on host":
  test "repro system rollback refuses it":
    let dir = createTempDir("repro-rollback-booting-", "")
    defer: removeDir(dir)
    let r = dispatch("system", @["rollback", "--accept-booting"] &
                     commonArgs(dir), dir / "state")
    check r.code == 2
    check ("repro system rollback: " & Refusal) in r.output
  test "without the flag the rollback is not refused for it":
    # Control: the same rollback without the flag goes on to the
    # whole-system rollback (which finds no generation to return to).
    let dir = createTempDir("repro-rollback-booting-", "")
    defer: removeDir(dir)
    let r = dispatch("system", @["rollback"] & commonArgs(dir), dir / "state")
    check Refusal notin r.output
  test "plan and apply refuse it, under either name":
    for namespace in ["infra", "system"]:
      for verb in ["plan", "apply"]:
        let dir = createTempDir("repro-plan-booting-", "")
        defer: removeDir(dir)
        let extra = if verb == "apply": @["--no-preview", "--no-elevate"]
                    else: @[]
        let r = dispatch(namespace, @[verb, "--accept-booting"] & extra &
                         commonArgs(dir), dir / "state")
        checkpoint(namespace & " " & verb & ": " & r.output)
        check r.code == 2
        check ("repro " & namespace & " " & verb & ": " & Refusal) in r.output
