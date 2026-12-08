## NPC-M20 verification `test_npc_m20_probe_runs_under_the_monitor`
## (threat model G6: the probe runs under the monitor).
##
## A fixture `.nimble` whose NimScript, through a shell, reads a file of the
## host outside the sandbox's view and opens a TCP connection. The probe
## edge runs as a monitored process edge (`monitoredAction`), and the
## monitor's records of the probe -- inside the sandbox -- name both
## attempts. The evidence is kept with the generation: in its result
## (``GenerationResult.probes``) and in its capture records
## (`probe-violation`, ``capturesOfGeneration``). The version stays
## `unreadable` (`probe_refused_access`) although its `nimble dump`
## succeeded.
##
## Positive control: a clean `.nimble` that also needs the probe is probed
## with no such record, and the monitor's capture of its edge does record
## the pinned `nimble` running inside the sandbox, so the absence of
## evidence there is the monitor seeing nothing wrong, not seeing nothing.
##
## Falsifying mutation (recorded in the plan): running the probe outside
## `monitoredAction` leaves no record of the attempts and fails the test.

import repro_test_support/binary_cache_route
import std/[os, strutils, tempfiles, unittest]

import io_mon

import repro_domain_types/nimble_index
import repro_nimble_generator

import ./generator_fixtures
import ./probe_fixtures

suite "NPC-M20: the probe runs under the monitor":
  let t = probeTools()

  test "an outside read and a connection are recorded; a clean probe has no such record":
    let f = newFixture("m20-monitor")
    let work = createTempDir("npc-m20-monitor-", "")
    # A host file outside the sandbox's view: in a directory of its own, so
    # neither it nor its directory is an ancestor of anything the sandbox
    # binds.
    let secretDir = createTempDir("npc-m20-secret-", "")
    let secret = secretDir / "secret.txt"
    writeFile(secret, "not for the probe\n")
    let bash = expandFilename(findExe("bash"))
    check bash.len > 0
    proc pkg(name, body: string) =
      let w = f.newRepo("nim/" & name & ".git")
      discard w.commit(@[file(name & ".nimble", "version = \"1.0\"\n" &
        NimbleHeader & body), file("src/" & name & ".nim", "discard\n")])
      w.tag("v1.0")
      w.publish()
    # Both attempts through a shell the probe can run (a store path), with
    # gorgeEx so that neither failure stops the dump.
    pkg("hostile", "const sh = \"" & bash & "\"\n" &
      "discard gorgeEx(sh & \" -c 'exec 4<" & secret & "'\")\n" &
      "discard gorgeEx(sh & \" -c 'exec 3<>/dev/tcp/127.0.0.1/9'\")\n" &
      "const v = \"1.0\"\nrequires \"nim >= \" & v\n")
    pkg("clean", "const v = \"1.0\"\nrequires \"nim >= \" & v\n")
    let reg = f.newRepo("nim-lang/packages.git")
    let regCommit = reg.commit(@[packagesJson(@[
      ("clean", f.url("nim/clean.git")), ("hostile", f.url("nim/hostile.git"))])])
    reg.publish()
    let regUrl = f.url("nim-lang/packages.git")
    let ss = parseSourceSet(t.probeSourceSetText(regUrl, regCommit), "s.toml")
    let state = work / "state"
    let g = generate(f.probeConfig(t, ss, 1_790_000_000, state))

    # The hostile probe: both attempts named by the monitor's records.
    let h = g.evidenceOf("hostile.nimble")
    checkpoint h.evidence.join("\n")
    checkpoint h.detail
    var readNamed, connectNamed = false
    for line in h.evidence:
      if secret in line: readNamed = true
      if line.startsWith("connect ") and "127.0.0.1" in line:
        connectNamed = true
    check readNamed
    check connectNamed
    check h.outcome == $flProbeRefusedAccess
    let hr = g.built.envelopeOf("hostile").versions[0]
    check flUnreadable in hr.flags
    check flProbeRefusedAccess in hr.flags
    check flUsesProbe notin hr.flags
    # ... and kept with the generation's records.
    var captured = false
    for c in capturesOfGeneration(g, 1_790_000_000):
      if c.class == ccProbeViolation and c.package == "hostile" and
          secret in c.detail and "connect" in c.detail:
        captured = true
    check captured

    # Positive control: the clean probe reads its file, with no evidence,
    # and its capture records the pinned nimble inside the sandbox.
    let c = g.evidenceOf("clean.nimble")
    checkpoint c.detail
    check c.outcome == "uses_probe"
    check c.evidence.len == 0
    check flUsesProbe in g.built.envelopeOf("clean").versions[0].flags
    let captures = probeCaptures(state)
    check captures.len == 2
    var nimbleSeen = 0
    for path in captures:
      let cap = readMonitorDepFile(path)
      for r in cap.records:
        if r.kind in {mrProcessExec, mrProcessStart} and
            r.path.startsWith(t.nimblePrefix):
          inc nimbleSeen
    check nimbleSeen >= 2
