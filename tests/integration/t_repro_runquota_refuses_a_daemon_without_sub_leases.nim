## A build under a parent lease stops, naming the upgrade, against a RunQuota
## daemon that predates sub-leases; inside a jobserver bridge it only loses
## its report.
##
## WHY. A build started with `RUNQUOTA_PARENT_LEASE` takes its actions'
## leases as sub-leases of that parent. A daemon below the protocol minor
## that carries sub-leases cannot grant one. Taking host leases instead
## would queue them behind the reservation the build's own ancestor holds,
## for ever when the ancestor holds the whole budget. So the session the
## engine opens refuses: `openRunQuotaSession` raises
## `ReproRunQuotaUpgradeRequired`, naming the daemon's minor and the
## upgrade, the way every supervising RunQuota client exits 1 there. The
## engine lets that error stop the build; it is never the unleased fallback,
## which is for a daemon that is not there at all. A build that joined a
## jobserver bridge needs no sub-lease to run (its width is the bridge's
## tokens), so the same daemon costs it only the per-action report.
##
## WHAT IS GUARDED, with the mutation that breaks it:
##
## * a_parent_lease_against_an_old_daemon_is_refused: the session refuses,
##   and the message names the upgrade. Mutation: taking host leases
##   instead (the session opens).
## * a_parent_the_daemon_does_not_know_is_not_refused: the control. The
##   same parent against the same daemon without the knob opens a session
##   whose leases are sub-leases; the daemon decides later whether that
##   parent is usable (it falls back to host leases when it is not).
## * inside_a_bridge_only_the_report_is_lost: with no parent and a bridge
##   lease, the old daemon gives the build no reporter and refuses nothing;
##   the same daemon without the knob gives it one. This also shows the
##   knob was applied, so the first case cannot pass vacuously.
##
## THE OLD DAEMON IS A TEST KNOB. The daemon is the real `runquotad`, on a
## private endpoint; this binary is compiled with `-d:runquotaTestKnobs`,
## which makes RunQuota's client library read `RUNQUOTA_TEST_DAEMON_MINOR`
## after `Hello` and record that lower minor for the daemon, exactly as an
## older daemon's answer would have set it. RunQuota's own nested-client
## tests make an old daemon the same way, for the same reason: what is under
## test is the client's decision, which reads only its record of the
## daemon's minor, and the last daemon below that minor predates every
## fixture that starts a private daemon.
##
## No other mocks: real `runquotad`, real client library, real sessions.

import std/[os, strutils, unittest]

import repro_runquota
import nested_engine_fixture

when not defined(runquotaTestKnobs):
  {.error: "compile this test with -d:runquotaTestKnobs: its old daemon " &
    "is RunQuota's RUNQUOTA_TEST_DAEMON_MINOR knob".}

const
  OldMinor = "4"
    ## The minor before sub-leases (RunQuota's `SubLeaseMinor` is 5).
  UnknownParent = "999999"
    ## A parent lease no daemon run granted.

proc withKnob(on: bool) =
  if on: putEnv("RUNQUOTA_TEST_DAEMON_MINOR", OldMinor)
  else: delEnv("RUNQUOTA_TEST_DAEMON_MINOR")

suite "a build against a daemon without sub-leases":

  test "a_parent_lease_against_an_old_daemon_is_refused":
    scrubInheritedSupervisor()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let daemon = startLoggedDaemon(repoRoot, 1000)
    defer: daemon.stop()
    defer: withKnob(false)
    putEnv("RUNQUOTA_PARENT_LEASE", UnknownParent)
    defer: delEnv("RUNQUOTA_PARENT_LEASE")
    withKnob(true)
    # Caught as the base RunQuota error and told apart by name, so the case
    # also compiles, and fails, against an engine that does not refuse.
    var message = ""
    var refused = false
    var errorName = ""
    try:
      let session = openRunQuotaSession()
      session.close()
    except ReproRunQuotaError as err:
      refused = true
      errorName = $err.name
      message = err.msg
    checkpoint errorName & ": " & message
    check refused
    # Not a connection failure, which a caller may answer by running
    # unleased: the daemon is there, only too old.
    check errorName == "ReproRunQuotaUpgradeRequired"
    check "predates sub-leases" in message
    check "RUNQUOTA_PARENT_LEASE=" & UnknownParent in message
    check "upgrade runquotad to protocol minor" in message

  test "a_parent_the_daemon_does_not_know_is_not_refused":
    scrubInheritedSupervisor()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let daemon = startLoggedDaemon(repoRoot, 1000)
    defer: daemon.stop()
    putEnv("RUNQUOTA_PARENT_LEASE", UnknownParent)
    defer: delEnv("RUNQUOTA_PARENT_LEASE")
    withKnob(false)
    let session = openRunQuotaSession()
    defer: session.close()
    check session.subLeasing()

  test "inside_a_bridge_only_the_report_is_lost":
    scrubInheritedSupervisor()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let daemon = startLoggedDaemon(repoRoot, 1000)
    defer: daemon.stop()
    defer: withKnob(false)
    # Inside a bridge there is no parent lease, only the bridge's.
    putEnv("RUNQUOTA_BRIDGE_LEASE", UnknownParent)
    defer: delEnv("RUNQUOTA_BRIDGE_LEASE")

    withKnob(true)
    let oldReporter = openBridgeReporter()
    check oldReporter.isNil
    oldReporter.close()
    # Nothing refuses the build: its session opens, and takes host leases
    # only if it ever asks for one (a joined build asks for none).
    let session = openRunQuotaSession()
    check not session.subLeasing()
    session.close()

    withKnob(false)
    let reporter = openBridgeReporter()
    check not reporter.isNil
    reporter.close()
