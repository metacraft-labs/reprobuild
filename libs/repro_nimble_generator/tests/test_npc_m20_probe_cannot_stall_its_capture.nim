## NPC-M20 review regression `test_npc_m20_probe_cannot_stall_its_capture`
## (threat model G6, the monitor half; spec § 4.3, the NPC-M20 amendment).
##
## The monitor's capture directory is writable inside the probe's sandbox
## (its shim writes its records there), and the monitor driver reads every
## `*.iomon-frag` entry of it after the edge's process exits. Package code
## that leaves a FIFO there under a fragment's name would stall that read
## for ever, and with it the generation. The probe's helper therefore takes
## every entry of the capture directory that is neither a regular file nor
## a directory out of it once the sandbox has ended, and the version stays
## `unreadable` (`probe_refused_access`), the entry named in its evidence.
##
## Positive control: a clean `.nimble` beside it is probed with no evidence.
##
## Falsifying mutation: removing the helper's sweep of the capture directory
## leaves the FIFO for the monitor driver, whose read never returns: the
## generation stalls and the test's alarm fails it.

import repro_test_support/binary_cache_route
import std/[os, posix, strutils, tempfiles, unittest]

import repro_domain_types/nimble_index
import repro_nimble_generator

import ./generator_fixtures
import ./probe_fixtures

const StallSeconds = 600
  ## far above what the two probes take; a stalled generation ends the test

suite "NPC-M20: package code cannot stall the probe's capture":
  let t = probeTools()

  test "a FIFO left in the capture directory is swept and named; the generation ends":
    let f = newFixture("m20-stall")
    let work = createTempDir("npc-m20-stall-", "")
    let bash = expandFilename(findExe("bash"))
    let mkfifo = findExe("mkfifo", followSymlinks = false)
      ## by its own name: coreutils may be one program that reads its name
    check bash.len > 0
    check mkfifo.len > 0
    proc pkg(name, body: string) =
      let w = f.newRepo("nim/" & name & ".git")
      discard w.commit(@[file(name & ".nimble", "version = \"1.0\"\n" &
        NimbleHeader & body), file("src/" & name & ".nim", "discard\n")])
      w.tag("v1.0")
      w.publish()
    # The FIFO is named like a fragment, so the monitor driver reads it.
    pkg("stall", "const sh = \"" & bash & "\"\n" &
      "discard gorgeEx(sh & \" -c '" & mkfifo &
      " \\\"$REPRO_MONITOR_FRAGMENT_DIR/zz-stall.iomon-frag\\\"'\")\n" &
      "const v = \"1.0\"\nrequires \"nim >= \" & v\n")
    pkg("clean", "const v = \"1.0\"\nrequires \"nim >= \" & v\n")
    let reg = f.newRepo("nim-lang/packages.git")
    let regCommit = reg.commit(@[packagesJson(@[
      ("clean", f.url("nim/clean.git")), ("stall", f.url("nim/stall.git"))])])
    reg.publish()
    let regUrl = f.url("nim-lang/packages.git")
    let ss = parseSourceSet(t.probeSourceSetText(regUrl, regCommit), "s.toml")
    discard alarm(cint(StallSeconds))
    let g = generate(f.probeConfig(t, ss, 1_790_000_000, work / "state"))
    discard alarm(0)

    let s = g.evidenceOf("stall.nimble")
    checkpoint s.evidence.join("\n")
    checkpoint s.detail
    check s.outcome == $flProbeRefusedAccess
    var named = false
    for line in s.evidence:
      if "zz-stall.iomon-frag" in line: named = true
    check named
    let r = g.built.envelopeOf("stall").versions[0]
    check flUnreadable in r.flags
    check flProbeRefusedAccess in r.flags
    check flUsesProbe notin r.flags

    let c = g.evidenceOf("clean.nimble")
    checkpoint c.detail
    check c.outcome == "uses_probe"
    check c.evidence.len == 0
