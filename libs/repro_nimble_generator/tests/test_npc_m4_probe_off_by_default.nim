## NPC-M4 verification `test_npc_m4_probe_off_by_default` (NPC-AREQ8 step 3,
## threat model G6): with the default source set, no `nimble` process is
## started on any input.
##
## A `nimble` that writes a canary when it runs is first on `PATH`. The
## origins include versions the static reader cannot read (computed
## requirements, a hook, a condition outside the closed set), which are
## what a probe would be run on. With the default source set the generation
## reads them as needs-probe or needs-override, records them `unreadable`,
## and starts no `nimble`. A `.nimble` in the old INI format is read as
## data (NPC-AREQ8 step 1, since NPC-M10), so it is no longer a probe's
## input; it too starts no `nimble`. A source set that turns the probe on
## without pinning the probe's `nim` and `nimble` (`[[probe_tool]]`,
## NPC-M20) is refused before anything runs.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, strutils, tempfiles, unittest]

import repro_domain_types/nimble_index
import repro_nimble_generator
import repro_nimble_index

import ./generator_fixtures

proc fakeNimble(dir, canary: string) =
  createDir(dir)
  writeFile(dir / "nimble", "#!/bin/sh\necho \"$@\" >> " & canary & "\n")
  setFilePermissions(dir / "nimble", {fpUserRead, fpUserWrite, fpUserExec})

suite "NPC-M4: the probe is off by default":

  test "the default source set starts no nimble process on any input":
    let f = newFixture("probe")
    let bin = f.dir / "bin"
    let canary = f.dir / "nimble-ran"
    fakeNimble(bin, canary)
    putEnv("PATH", bin & ":" & getEnv("PATH"))
    # Positive control: the canary works, so its absence below means
    # something.
    discard run(["nimble", "dump", "--json"])
    check fileExists(canary)
    removeFile(canary)

    let w = f.newRepo("nim/computed.git")
    discard w.commit(@[file("computed.nimble",
      "version = \"1.0\"\nconst deps = [\"a\", \"b\"]\nfor d in deps:\n" &
      "  requires d\n"), file("src/computed.nim", "discard\n")])
    w.tag("v1.0")
    discard w.commit(@[file("computed.nimble",
      "version = \"1.1\"\nrequires gorge(\"echo x\")\n" &
      "before install:\n  exec \"touch /tmp/never\"\n"),
      file("src/computed.nim", "discard\n")])
    w.tag("v1.1")
    discard w.commit(@[file("computed.nimble",
      "version = \"1.2\"\nwhen declared(foo):\n  requires \"a\"\n"),
      file("src/computed.nim", "discard\n")])
    w.tag("v1.2")
    discard w.commit(@[file("computed.nimble",
      "[Package]\nname = \"computed\"\nversion = \"1.3\"\n[Deps]\n" &
      "Requires: \"nim >= 1.0\"\n"), file("src/computed.nim", "discard\n")])
    w.tag("v1.3")
    w.publish()
    let reg = f.newRepo("nim-lang/packages.git")
    let regCommit = reg.commit(@[packagesJson(@[
      ("computed", f.url("nim/computed.git"))])])
    reg.publish()
    let regUrl = f.url("nim-lang/packages.git")
    let work = createTempDir("npc-m4-probe-run-", "")

    let ss = parseSourceSet(sourceSetText(regUrl, regCommit), "s.toml")
    check ss.policy.probe == ppOff
    let g = generate(f.genConfig(ss, 1_790_000_000, work / "state"))
    check not fileExists(canary)
    let e = g.built.envelopeOf("computed")
    check e.versions.len == 4
    for v in e.versions:
      check flUsesProbe notin v.flags
      if v.version.tag == "v1.3":
        # The INI file is read as data, by the static reader.
        check flUnreadable notin v.flags
        check v.readerClass == rrcPlain
      else:
        check flUnreadable in v.flags
        check v.readerClass in {rrcNeedsProbe, rrcNeedsOverride}

    # Turning the probe on without pinning its tools is refused before
    # anything runs (since NPC-M20 the probe runs only with the `nim` and
    # `nimble` the source set pins; NPC-M20's own tests run it).
    var refused = ""
    try:
      discard parseSourceSet(sourceSetText(regUrl, regCommit,
        "\n[policy]\nprobe = \"sandboxed\"\n"), "s.toml")
    except SourceSetError as err:
      refused = err.msg
    check "probe = \"sandboxed\" needs the probe's `nimble` pinned" in refused
    check "[[probe_tool]]" in refused
    check not fileExists(canary)
    check not dirExists(work / "state2")
