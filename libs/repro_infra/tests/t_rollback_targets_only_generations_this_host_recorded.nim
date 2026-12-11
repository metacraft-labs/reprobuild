## Rollback re-applies only generations this host recorded.
##
## `repro system rollback` re-applies the profile text a generation's
## envelope embeds. An envelope's BLAKE3 checksum detects damage but not
## where the file came from, so any `pointer.bin` that parsed used to be a
## generation -- and with no target named, rollback took
## the newest by the timestamp the envelope stated about itself. Each
## envelope `repro` writes now carries an HMAC-SHA256 tag under the state
## directory's generation key, and only one whose tag verifies, in the
## directory of the generation it names, is re-applied.

import std/[os, strutils, tempfiles, unittest]

import repro_test_support/reasoned_skip
import repro_infra

const
  Host = "host-recorded-test-host"
  Planted = "ffff0000ffff0000ffff0000ffff0000"

proc options(stateDir, tmp: string): ApplyOptions =
  result.stateDir = stateDir
  result.hostIdentity = Host
  result.reproExe = "/usr/bin/false"
  result.elevationMode = emNoElevate
  result.noPreview = true
  result.carriedStateDir = tmp / "no-carried-state"
  result.carriedStateRoot = tmp / "root"

proc rollbackOptions(stateDir, tmp, target: string): SystemRollbackOptions =
  SystemRollbackOptions(stateDir: stateDir, hostIdentity: Host,
    reproExe: "/usr/bin/false", targetGenerationId: target,
    carriedStateDir: tmp / "no-carried-state",
    carriedStateRoot: tmp / "root")

proc twoGenerations(tmp: string): tuple[state, first, active: string] =
  ## Two applies of the empty profile: the first generation and the active
  ## one.
  result.state = tmp / "state"
  createDir(tmp / "root")
  result.first = runInfraApply("", options(result.state, tmp)).generationId
  result.active = runInfraApply("", options(result.state, tmp)).generationId

proc plant(state, gid: string; bytes: openArray[byte]) =
  createDir(generationDir(state, gid))
  var s = newString(bytes.len)
  for i, b in bytes: s[i] = char(b)
  writeFile(pointerPath(state, gid), s)

proc envelopeNaming(gid: string): GenerationEnvelope =
  ## A well-formed envelope stating a time after every real generation.
  GenerationEnvelope(schemaVersion: GenSchemaVersion, generationId: gid,
    activationTimestamp: 4_000_000_000, hostIdentity: Host, planId: "p",
    profileDigestHex: "d", profileText: "")

suite "rollback re-applies only generations this host recorded":
  test "an envelope this host writes carries a tag that verifies":
    let tmp = createTempDir("host-recorded-", "")
    defer: removeDir(tmp)
    let g = twoGenerations(tmp)
    let env = readGenerationEnvelope(pointerPath(g.state, g.first))
    check env.schemaVersion == GenSchemaVersion
    check env.hostRecorded
    check readGenerationKey(g.state).len == GenerationKeySize
    # The control: with no target named, rollback re-applies the previous
    # generation, as it always has.
    let outcome = runSystemRollback(rollbackOptions(g.state, tmp, ""))
    check outcome.toGenerationId == g.first

  test "a planted generation stating a later time is not the default target":
    let tmp = createTempDir("host-recorded-", "")
    defer: removeDir(tmp)
    let g = twoGenerations(tmp)
    plant(g.state, Planted, encodeGeneration(envelopeNaming(Planted)))
    check resolveGenerationId(g.state, "") == g.first
    # The history still lists it, as a generation this host did not record.
    var listed = false
    for rec in enumerateSystemGenerations(g.state):
      if rec.generationId == Planted:
        listed = true
        check not rec.envelope.hostRecorded
    check listed
    let outcome = runSystemRollback(rollbackOptions(g.state, tmp, ""))
    check outcome.toGenerationId == g.first

  test "a planted generation named as the target is refused before anything is applied":
    let tmp = createTempDir("host-recorded-", "")
    defer: removeDir(tmp)
    let g = twoGenerations(tmp)
    plant(g.state, Planted, encodeGeneration(envelopeNaming(Planted)))
    var why = ""
    try:
      discard runSystemRollback(rollbackOptions(g.state, tmp, Planted))
    except ESystemStateDirInvalid as e:
      why = e.msg
    check "not recorded by this host" in why
    check readCurrentGenerationId(g.state) == g.active

  test "a recorded envelope copied under another generation's name is not that generation":
    let tmp = createTempDir("host-recorded-", "")
    defer: removeDir(tmp)
    let g = twoGenerations(tmp)
    let raw = readFile(pointerPath(g.state, g.first))
    createDir(generationDir(g.state, Planted))
    writeFile(pointerPath(g.state, Planted), raw)
    check readGenerationEnvelope(pointerPath(g.state, g.first)).hostRecorded
    check not readGenerationEnvelope(pointerPath(g.state, Planted)).hostRecorded
    expect ESystemStateDirInvalid:
      discard runSystemRollback(rollbackOptions(g.state, tmp, Planted))
    check readCurrentGenerationId(g.state) == g.active

  test "an envelope tagged under another key is not recorded":
    let tmp = createTempDir("host-recorded-", "")
    defer: removeDir(tmp)
    let g = twoGenerations(tmp)
    var otherKey = newSeq[byte](GenerationKeySize)
    for i in 0 ..< otherKey.len: otherKey[i] = byte(i)
    plant(g.state, Planted, encodeGeneration(envelopeNaming(Planted), otherKey))
    check readGenerationEnvelope(pointerPath(g.state, Planted)).schemaVersion ==
      GenSchemaVersion
    check not readGenerationEnvelope(pointerPath(g.state, Planted)).hostRecorded
    check resolveGenerationId(g.state, "") == g.first

  test "an envelope that does not parse leaves the history and the rollback target intact":
    let tmp = createTempDir("host-recorded-", "")
    defer: removeDir(tmp)
    let g = twoGenerations(tmp)
    plant(g.state, Planted, [byte 0x52, 0x42, 0x53, 0x47, 0xff])
    check enumerateSystemGenerations(g.state).len == 2
    check resolveGenerationId(g.state, "") == g.first

  test "a generation key other accounts can read is refused, never used":
    when defined(windows):
      skip("a Windows file has no mode bits; the key is created with a " &
        "DACL for SYSTEM and Administrators alone")
    else:
      let tmp = createTempDir("host-recorded-", "")
      defer: removeDir(tmp)
      let g = twoGenerations(tmp)
      setFilePermissions(generationKeyPath(g.state),
        {fpUserRead, fpUserWrite, fpGroupRead, fpOthersRead})
      check readGenerationKey(g.state).len == 0
      check not readGenerationEnvelope(pointerPath(g.state, g.first)).hostRecorded
      # Refused before the first write past the plan, not after the
      # apply's work.
      var reached = false
      var opts = options(g.state, tmp)
      opts.phases.beforePrivilegedSet = proc(planId: string) {.gcsafe.} =
        {.cast(gcsafe).}:
          reached = true
      var why = ""
      try:
        discard runInfraApply("", opts)
      except ESystemStateDirInvalid as e:
        why = e.msg
      check "other accounts can read or change it" in why
      check not reached
      check readCurrentGenerationId(g.state) == g.active
