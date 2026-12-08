## NPC-M20 verification `test_npc_m20_probe_toolchain_is_pinned_by_the_source_set`
## (spec § 5.1, `[[probe_tool]]`).
##
## * The probe uses exactly the `nim` and `nimble` the source set pins, by
##   their store paths: a `PATH` canary -- a `nimble` and a `nim` first on
##   the test's `PATH`, which leave a mark in the probe's scratch and then
##   run the real tool -- is never run, and the monitor's capture of the
##   probe edge records the pinned `nimble` and `nim` executing and nothing
##   from the canary's directory.
## * Changing the pinned `nimble` version changes the source set's identity
##   and the probe edge's key: a second generation with the same pins
##   reuses the probe's result, one with the changed version runs it again.
## * The probe edge's key also names the static reader's identity (a
##   review fix): another reader is another key.
## * A tool whose realized tree is not the pinned digest is refused before
##   anything runs, naming the `[[probe_tool]]` it does not match.
## * `probe = "sandboxed"` without the pins is refused by the source-set
##   reader, naming the missing `[[probe_tool]]`.
##
## Falsifying mutation (recorded in the plan): resolving `nimble` from the
## host `PATH` keeps the probe working with an unpinned tool, and the
## test's `PATH` canary detects it.

import repro_test_support/binary_cache_route
import std/[os, strutils, tempfiles, unittest]

import io_mon

import repro_domain_types/nimble_index
import repro_nimble_generator

import ./generator_fixtures
import ./probe_fixtures

proc canary(dir, name, real: string) =
  ## A `name` that marks the probe's home (scratch) and runs the real tool.
  createDir(dir)
  writeFile(dir / name, "#!/bin/sh\n: > \"$HOME/path-canary-" & name &
    "\" 2>/dev/null\nexec " & real & " \"$@\"\n")
  setFilePermissions(dir / name, {fpUserRead, fpUserWrite, fpUserExec})

proc marks(stateDir: string): seq[string] =
  for f in walkDirRec(stateDir):
    if f.extractFilename.startsWith("path-canary-"): result.add f

suite "NPC-M20: the probe's toolchain is the one the source set pins":
  let t = probeTools()

  test "pinned tools by their store paths, never PATH's; the pins key the probe; a wrong or missing pin is refused":
    let f = newFixture("m20-pins")
    let w = f.newRepo("nim/computed.git")
    discard w.commit(@[file("computed.nimble", "version = \"1.0\"\n" &
      NimbleHeader & "const v = \"1.0\"\nrequires \"nim >= \" & v\n"),
      file("src/computed.nim", "discard\n")])
    w.tag("v1.0")
    w.publish()
    let reg = f.newRepo("nim-lang/packages.git")
    let regCommit = reg.commit(@[packagesJson(@[
      ("computed", f.url("nim/computed.git"))])])
    reg.publish()
    let regUrl = f.url("nim-lang/packages.git")
    let work = createTempDir("npc-m20-pins-", "")

    # The canary is first on PATH for the whole generation.
    let bin = work / "canary-bin"
    canary(bin, "nimble", t.nimblePrefix / "bin" / "nimble")
    canary(bin, "nim", t.nimPrefix / "bin" / "nim")
    let savedPath = getEnv("PATH")
    putEnv("PATH", bin & ":" & savedPath)
    # Control: the canary runs and marks when it is what PATH finds.
    let probeHome = work / "control-home"
    createDir(probeHome)
    let savedHome = getEnv("HOME")
    putEnv("HOME", probeHome)
    discard execShellCmd("nimble --version > /dev/null 2>&1")
    putEnv("HOME", savedHome)
    check fileExists(probeHome / "path-canary-nimble")

    let ss = parseSourceSet(t.probeSourceSetText(regUrl, regCommit), "s.toml")
    let state = work / "state"
    let g = generate(f.probeConfig(t, ss, 1_790_000_000, state))
    putEnv("PATH", savedPath)
    let r = g.built.envelopeOf("computed").versions[0]
    checkpoint g.evidenceOf("computed.nimble").detail
    check flUsesProbe in r.flags
    check marks(state).len == 0
    let captures = probeCaptures(state)
    check captures.len == 1
    var nimbleRan, nimRan, canaryRan = false
    for path in captures:
      for rec in readMonitorDepFile(path).records:
        if rec.kind notin {mrProcessExec, mrProcessStart}: continue
        if rec.path.startsWith(bin): canaryRan = true
        if rec.path.startsWith(t.nimblePrefix & "/"): nimbleRan = true
        if rec.path.startsWith(t.nimPrefix & "/"): nimRan = true
    check nimbleRan
    check nimRan
    check not canaryRan

    # The edge's key names the static reader's identity besides the probe's
    # (review fix): the record it keeps is the static reading of the file
    # with the dump's fields read through the reader's grammar, so a new
    # reader must not reuse a record an older reader made.
    let ev = g.evidenceOf("computed.nimble")
    let identity = probeIdentityOf(ss, t.toolchain())
    let key = probeEdgeKey(ev.tree, ev.nimbleFile, ReaderIdentity, identity)
    check key != probeEdgeKey(ev.tree, ev.nimbleFile,
      ReaderIdentity & "+next", identity)
    var keyed = false
    for a in g.actions:
      if a.id == "npc-probe-" & key: keyed = true
    check keyed

    # The pins are the probe's identity: the same pins reuse the result,
    # another pinned nimble version is another source set and another key.
    let again = generate(f.probeConfig(t, ss, 1_790_000_100, state))
    var reran = false
    for e in again.executed:
      if e.family == efProbe: reran = true
    check not reran
    check again.evidenceOf("computed.nimble").outcome == "uses_probe"
    check not again.evidenceOf("computed.nimble").ran
    let other = parseSourceSet(t.probeSourceSetText(regUrl, regCommit,
      nimbleVersion = "0.20.2"), "s.toml")
    check sourceSetIdentity(other) != sourceSetIdentity(ss)
    let moved = generate(f.probeConfig(t, other, 1_790_000_200, state))
    var ranAgain = false
    for e in moved.executed:
      if e.family == efProbe: ranAgain = true
    check ranAgain
    check probeCaptures(state).len == 2

    # A tool that is not the pinned one is refused before anything runs.
    var wrong = t
    wrong.nimbleDigest = "blake3:" & repeat('0', 64)
    let wrongSet = parseSourceSet(wrong.probeSourceSetText(regUrl, regCommit),
      "s.toml")
    var refused = ""
    try:
      discard generate(f.probeConfig(t, wrongSet, 1_790_000_300,
        work / "state-wrong"))
    except GeneratorError as e:
      refused = e.msg
    checkpoint refused
    check "[[probe_tool]] package = \"nimble\"" in refused
    check t.nimbleDigest in refused
    check not dirExists(work / "state-wrong")

    # Without the pins the source set itself is refused, naming the key.
    var unpinned = ""
    try:
      discard parseSourceSet(sourceSetText(regUrl, regCommit,
        "\n[policy]\nprobe = \"sandboxed\"\n"), "s.toml")
    except SourceSetError as e:
      unpinned = e.msg
    checkpoint unpinned
    check "probe = \"sandboxed\" needs the probe's `nim` pinned" in unpinned
    check "probe = \"sandboxed\" needs the probe's `nimble` pinned" in unpinned
    check "[[probe_tool]]" in unpinned
