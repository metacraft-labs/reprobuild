## NPC-M20 verification `test_npc_m20_probe_failure_stays_unreadable_with_its_reason`
## (NPC-AREQ8 step 3; spec § 4.3, the closed set of probe reasons).
##
## Three fixture packages whose `.nimble` the static reader cannot read and
## the probe cannot evaluate:
##
## * `raises`: its NimScript fails an assertion -> `probe_error`;
## * `loops`: it runs past the probe's time limit (in a shell it starts:
##   NimScript's VM ends a long loop by itself, with an error) ->
##   `probe_timeout`;
## * `peeks`: it reads the host user's `~/.nimble` (an absolute host path
##   outside the sandbox's view) -> `probe_refused_access`, named by the
##   monitor's record of the attempt.
##
## Each stays `unreadable` and carries its reason (a shard schema 6 record);
## a solve that needs it fails and its exclusion names the reason, and the
## lines `repro info nimble:<name>` prints for its versions
## (``versionReadNotes``) name it too. A probed record beside them
## (`fine`) shows the probe itself works on this host.
##
## Falsifying mutation (recorded in the plan): recording a failed probe as a
## record with empty requirements offers the version and fails the test.

import repro_test_support/binary_cache_route
import std/[os, strutils, tables, tempfiles, unittest]

import repro_domain_types/nimble_index
import repro_nimble_generator
import repro_nimble_index

import ./generator_fixtures
import ./probe_fixtures
import ../../repro_nimble_index/tests/resolution_fixtures

suite "NPC-M20: a version the probe cannot evaluate stays unreadable with its reason":
  let t = probeTools()

  test "an error, the time limit and a refused access: each named in the record, the solve and repro info":
    let f = newFixture("m20-fails")
    proc pkg(name, body: string) =
      let w = f.newRepo("nim/" & name & ".git")
      discard w.commit(@[file(name & ".nimble", "version = \"1.0\"\n" &
        NimbleHeader & body), file("src/" & name & ".nim", "discard\n")])
      w.tag("v1.0")
      w.publish()
    let home = getHomeDir()
    # Each computes its requirement, so the static reader leaves it to the
    # probe (a literal `requires` beside the failing code would be read).
    pkg("raises", "const ver = \"1\"\ndoAssert ver == \"2\", \"boom\"\n" &
      "requires \"fine >= \" & ver\n")
    # NimScript's VM stops a long loop by itself (an iteration limit, an
    # error), so the code that outlives the limit loops in a process it
    # starts: a shell the sandbox can run (a store path).
    let bash = expandFilename(findExe("bash"))
    pkg("loops", "const ver = \"1\"\nexec \"" & bash &
      " -c 'while :; do :; done'\"\nrequires \"fine >= \" & ver\n")
    pkg("peeks", "let seen = readFile(\"" & home / ".nimble" /
      "nimbledata2.json" & "\")\nrequires \"fine >= \" & $seen.len\n")
    pkg("fine", "const v = \"1.0\"\nrequires \"nim >= \" & v\n")
    let reg = f.newRepo("nim-lang/packages.git")
    var entries: seq[(string, string)]
    for n in ["fine", "loops", "peeks", "raises"]:
      entries.add (n, f.url("nim/" & n & ".git"))
    let regCommit = reg.commit(@[packagesJson(entries)])
    reg.publish()
    let regUrl = f.url("nim-lang/packages.git")
    let work = createTempDir("npc-m20-fails-", "")
    let ss = parseSourceSet(t.probeSourceSetText(regUrl, regCommit), "s.toml")
    let g = generate(f.probeConfig(t, ss, 1_790_000_000, work / "state",
      wallSeconds = 20))

    # The control: the probe reads a computed file on this host.
    let fine = g.built.envelopeOf("fine").versions[0]
    checkpoint g.evidenceOf("fine.nimble").detail
    check flUsesProbe in fine.flags
    check flUnreadable notin fine.flags

    let expected = {"raises": flProbeError, "loops": flProbeTimeout,
      "peeks": flProbeRefusedAccess}.toTable
    var pkgs = @[g.built.envelopeOf("fine")]
    for name, reason in expected:
      let e = g.built.envelopeOf(name)
      pkgs.add e
      let r = e.versions[0]
      checkpoint name & ": " & $r.flags & " / " &
        g.evidenceOf(name & ".nimble").detail
      check flUnreadable in r.flags
      check flUsesProbe notin r.flags
      check flPlatformLimited notin r.flags
      check r.flags * ProbeFailureFlags == {reason}
      check g.evidenceOf(name & ".nimble").outcome == $reason
      # The record is carried by a shard of the probe's schema.
      var idx = openIndex(memorySource(g.built.objectTable()),
        g.built.rootId)
      check idx.lookupPackage(name).found
      check shardSchemaOf(NimbleShard(packages: @[e])) ==
        NimbleShardProbeSchema
      # repro info's lines for the package's versions name the reason.
      let notes = versionReadNotes(e)
      checkpoint notes.join("\n")
      check notes.len == 1
      check "unreadable" in notes[0]
      check "the probe could not read it: " & $reason in notes[0]
      # A solve that needs it fails; its exclusion names the reason.
      let s = resolve(pkgs, @[(name, "")], platform = LinuxAmd64)
      checkpoint s.failure
      check ("nimble:" & name) notin s.chosen
      check s.failure.len > 0
      check "unreadable" in s.failure
      check "the probe could not read it: " & $reason in s.failure

    # The refused access is named by the monitor's record of it.
    let peeks = g.evidenceOf("peeks.nimble")
    checkpoint peeks.evidence.join("\n")
    var named = false
    for line in peeks.evidence:
      if (home / ".nimble") in line: named = true
    check named
