## M70 Step 7 in a sandbox: `repro home rollback` must give back every
## object the gate's steps wrote as the pre-flight before-images recorded
## it, and a rollback forced past drift must keep a copy of what it
## overwrites.
##
## A rollback used to delete a registry value it rolled away from even
## when the user had set that value before Reprobuild first wrote it, and
## the real-host gate never looked at the value after rolling back, so
## nothing noticed. The Windows real-host gate
## (`t_e2e_dotfiles_replacement_on_real_host`) runs the same Steps 6, 6a
## and 7 through the same helpers (`m70_before_images`), but only on the
## operator's own host; this case runs them on every host, so the check
## Step 7 rests on is exercised in every suite.
##
## What it holds rollback to: after `repro home rollback` to a generation
## that did not manage them, every object the later generations wrote is
## as it was before the first apply wrote it. A registry value that
## existed then has its type and data again; one that did not is deleted.
##
## Seams, each justified:
## * `REPRO_REGISTRY_ROOT` (`beginRegistryIsolation`): the registry
##   driver's own fake hive, required of every registry-applying test by
##   Test-Suite-Architecture-Guidelines.md §"Tests Do Not Change the
##   Invoking User's Home". The real driver code runs; only its storage
##   is a per-test directory, so the case also runs off Windows.
## * `REPRO_TEST_RESOURCES`: declares the gate's managed block and
##   registry values without a stdlib resource constructor, exactly as the
##   real-host gate does.
## * `REPRO_TEST_PACKAGE_SOURCE`: binds the profile's one package to a
##   local script so no package is realized from the network.
## The `repro` binary, its apply, drift and rollback pipelines, the
## generation store and the managed-block driver are all real.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
from repro_core/process_streams import drainStream
import std/[os, osproc, sequtils, strtabs, strutils, tempfiles, unittest]

import repro_home_generations
import repro_home_resources
import repro_test_support/registry_isolation

import ./m70_before_images

const ProjectRoot = currentSourcePath().parentDir().parentDir().parentDir()
  .parentDir()

proc reproBinary(): string =
  let exeName = when defined(windows): "repro.exe" else: "repro"
  result = getEnv("REPRO_TEST_M70_BINARY",
    ProjectRoot / "build" / "bin" / exeName)
  doAssert fileExists(result),
    "repro binary not found at " & result & "; build with `just build` first"

const
  ProfileText = """
import repro_profile

profile "m70-rollback-before-images":
  activity default:
    `pkg-x`
"""
  Subkey = "Software\\Reprobuild-Tests\\m70-sandbox"
  PreExistingName = "M70Value"   ## The value the gate's Step 6a changes.
  PreExistingData = 7'u32        ## What the user had there before.
  DesiredData = 305419896'u32    ## What the profile declares.
  FreshName = "M70Fresh"         ## A value that did not exist before.
  ManagedRel = ".repro-m70-drift"
  ManagedBlockId = "repro.m70.drift"
  ManagedBlockBody = "# m70 managed drift-test block"
  RegDword = 4'u32
  RegSz = 1'u32

type Sandbox = object
  root, stateDir, storeRoot, profileDir, homeDir, logDir, source: string

proc newSandbox(): Sandbox =
  result.root = createTempDir("repro-m70-before-images-", "")
  result.stateDir = result.root / "state"
  result.storeRoot = result.root / "store"
  result.profileDir = result.root / "profile"
  result.homeDir = result.root / "home"
  result.logDir = result.root / "recovery-log"
  for d in [result.stateDir, result.storeRoot, result.profileDir,
            result.homeDir, result.logDir]:
    createDir(d)
  writeFile(result.profileDir / "home.nim", ProfileText)
  result.source = result.root / (when defined(windows): "pkg-x.cmd" else: "pkg-x")
  when defined(windows):
    writeFile(result.source, "@echo off\r\nexit /b 0\r\n")
  else:
    writeFile(result.source, "#!/bin/sh\nexit 0\n")
    setFilePermissions(result.source, {fpUserExec, fpUserWrite, fpUserRead})

proc resources(): string =
  ## Step 6's managed block, Step 6a's value (which the user already
  ## had, with other data), and a value nobody had.
  "managedblock:m70.mb:~/" & ManagedRel & ";" & ManagedBlockId & ";" &
    ManagedBlockBody & "|" &
  "registry:m70.reg:" & Subkey & ";" & PreExistingName & ";dword;" &
    $DesiredData & "|" &
  "registry:m70.fresh:" & Subkey & ";" & FreshName & ";string;fresh"

proc run(sb: Sandbox; args: openArray[string]; withResources = false;
         reconcile = false): tuple[exitCode: int; output: string] =
  var env = newStringTable(modeCaseSensitive)
  for k, v in envPairs(): env[k] = v
  env["REPRO_HOME_ROLLBACK_ACCEPT_OVERWRITE"] = ""
  env["REPRO_HOME_PROFILE_DIR"] = sb.profileDir
  env["REPRO_HOME_STATE_DIR"] = sb.stateDir
  env["REPRO_STORE_ROOT"] = sb.storeRoot
  env["HOME"] = sb.homeDir
  env["USERPROFILE"] = sb.homeDir
  env["REPRO_HOST"] = "m70-before-images-host"
  env["REPRO_TEST_PACKAGE_SOURCE"] = "pkg-x=" & sb.source
  env["REPRO_HOME_PACKAGE_CATALOG"] = "pkg-x"
  env["REPRO_TEST_PACKAGE_GENERATES"] = ""
  env["REPRO_TEST_PACKAGE_MANAGED_BLOCKS"] = ""
  env["REPRO_TEST_RESOURCES"] = if withResources: resources() else: ""
  env["REPRO_HOME_APPLY_RECONCILE_DRIFT"] = if reconcile: "1" else: ""
  # The seam the whole case runs under (`beginRegistryIsolation`), passed
  # on explicitly so the child can never reach the real HKCU.
  doAssert existsEnv(registry_isolation.RegistryRootEnvVar)
  env[registry_isolation.RegistryRootEnvVar] =
    getEnv(registry_isolation.RegistryRootEnvVar)
  let p = startProcess(reproBinary(), args = @args, env = env,
    options = {poUsePath, poStdErrToStdOut})
  result.output = drainStream(p.outputStream)
  result.exitCode = p.waitForExit()
  p.close()

proc dwordAt(name: string): uint32 =
  ## The data of a REG_DWORD value, or 0xFFFFFFFF when absent/other.
  let r = readRegistryValue(Subkey, name)
  if not r.present or r.regType != RegDword or r.bytes.len != 4:
    return 0xFFFFFFFF'u32
  uint32(r.bytes[0]) or (uint32(r.bytes[1]) shl 8) or
    (uint32(r.bytes[2]) shl 16) or (uint32(r.bytes[3]) shl 24)

suite "M70 Step 7: rollback restores every before-image":
  test "rollback restores a changed value, deletes a created one, and a forced rollback keeps the overwritten edit":
    let registry = beginRegistryIsolation("repro-m70-hive-")
    defer: endRegistryIsolation(registry)
    let sb = newSandbox()
    defer: removeDir(sb.root)
    let managedFile = sb.homeDir / ManagedRel
    var recoveryLog: seq[string]

    # The user's own setting, there before Reprobuild is involved.
    writeRegistryValue(Subkey, PreExistingName, RegDword,
      encodeDword(PreExistingData))

    # Pre-flight: the baseline generation, then the before-images of the
    # whole write set, taken before the first apply that writes them.
    let baselineApply = sb.run(["home", "apply"])
    checkpoint baselineApply.output
    require baselineApply.exitCode == 0
    let baselineGen = readCurrentGenerationId(sb.stateDir)
    require baselineGen.len > 0
    let images = BeforeImages(
      registry: @[captureRegistry(Subkey, PreExistingName),
                  captureRegistry(Subkey, FreshName)],
      files: @[captureFile(managedFile)])
    recoveryLog.add(beforeImageLog(images))
    # Anti-vacuity: the write set holds a value that existed (so rollback
    # has a pre-write value to restore, not only a deletion to make), a
    # value that did not, and a file that did not.
    require images.registry[0].present
    require images.registry[0].regType == RegDword
    require images.registry[0].bytes == encodeDword(PreExistingData)
    require not images.registry[1].present
    require not images.files[0].present
    check mismatches(images).len == 0

    # Step 6a, first apply: the user's differing value is an object
    # Reprobuild does not own, so a plain apply refuses and writes nothing.
    let refusedApply = sb.run(["home", "apply"], withResources = true)
    checkpoint refusedApply.output
    check refusedApply.exitCode != 0
    check "drift" in refusedApply.output.toLowerAscii()
    check dwordAt(PreExistingName) == PreExistingData

    # `--reconcile-drift` authorizes replacing it.
    let applied = sb.run(["home", "apply"], withResources = true,
      reconcile = true)
    checkpoint applied.output
    require applied.exitCode == 0
    let appliedGen = readCurrentGenerationId(sb.stateDir)
    check appliedGen != baselineGen
    check dwordAt(PreExistingName) == DesiredData
    block:
      let fresh = readRegistryValue(Subkey, FreshName)
      check fresh.present
      check fresh.regType == RegSz
      check fresh.bytes == encodeString("fresh")
    require fileExists(managedFile)
    let managedContent = readFile(managedFile)
    check ManagedBlockBody in managedContent

    # Step 6a, drift: flip the value out of band; apply refuses, and
    # `--reconcile-drift` writes the declared data back. The generation
    # this makes still owes the user's 7 to a rollback, not the 0xDEADBEEF
    # it overwrote.
    writeRegistryValue(Subkey, PreExistingName, RegDword,
      encodeDword(0xDEADBEEF'u32))
    let driftApply = sb.run(["home", "apply"], withResources = true)
    checkpoint driftApply.output
    check driftApply.exitCode != 0
    check "drift" in driftApply.output.toLowerAscii()
    let reconciled = sb.run(["home", "apply"], withResources = true,
      reconcile = true)
    checkpoint reconciled.output
    require reconciled.exitCode == 0
    check dwordAt(PreExistingName) == DesiredData

    # Step 7 blocked by drift: the user edits the managed file after the
    # last apply. A plain rollback refuses and changes nothing.
    let drifted = managedContent.replace(ManagedBlockBody,
      ManagedBlockBody & " EDITED-OUT-OF-BAND")
    require drifted != managedContent
    writeFile(managedFile, drifted)
    let generationBeforeRollback = readCurrentGenerationId(sb.stateDir)
    let refusedRollback = sb.run(["home", "rollback", baselineGen])
    checkpoint refusedRollback.output
    check refusedRollback.exitCode != 0
    check "user edit detected" in refusedRollback.output
    check readCurrentGenerationId(sb.stateDir) == generationBeforeRollback
    check readFile(managedFile) == drifted
    check dwordAt(PreExistingName) == DesiredData

    # Failure Modes And Recovery: save every drifted object before the
    # forced rollback overwrites it, then force it.
    let rescued = rescueDriftedFile(managedFile, sb.logDir, recoveryLog)
    let forced = sb.run(["home", "rollback", baselineGen,
      "--accept-overwrite"])
    checkpoint forced.output
    require forced.exitCode == 0
    # The outcome lists each drifted object it overwrote, by its address.
    check "drift detected at resource:m70.mb" in forced.output
    check readCurrentGenerationId(sb.stateDir) == baselineGen

    # The edit the forced rollback overwrote is recoverable, byte for byte.
    check readFile(rescued) == drifted
    check readFile(sb.logDir / (ManagedRel & ".repro-rescued")) == drifted
    check recoveryLog.anyIt(managedFile in it and rescued in it)

    # Step 7: every object of the write set matches its before-image --
    # the user's value has type and data 7 again, the created value and
    # the managed file are gone.
    let diffs = mismatches(images)
    checkpoint "recovery log:\n" & recoveryLog.join("\n")
    checkpoint "mismatches:\n" & diffs.join("\n")
    check diffs.len == 0
    check dwordAt(PreExistingName) == PreExistingData
    check not readRegistryValue(Subkey, FreshName).present

  test "rollback keeps a value that already held the declared data":
    # A first apply over a value that already holds the declared data
    # records it as written (Home-Profile-Resource-Lifecycle.md §Lifecycle
    # Decision Algorithm). It existed before, so rollback leaves it.
    let registry = beginRegistryIsolation("repro-m70-hive-")
    defer: endRegistryIsolation(registry)
    let sb = newSandbox()
    defer: removeDir(sb.root)
    writeRegistryValue(Subkey, PreExistingName, RegDword,
      encodeDword(DesiredData))
    let baselineApply = sb.run(["home", "apply"])
    checkpoint baselineApply.output
    require baselineApply.exitCode == 0
    let baselineGen = readCurrentGenerationId(sb.stateDir)
    let images = BeforeImages(
      registry: @[captureRegistry(Subkey, PreExistingName),
                  captureRegistry(Subkey, FreshName)],
      files: @[captureFile(sb.homeDir / ManagedRel)])
    require images.registry[0].present
    let applied = sb.run(["home", "apply"], withResources = true)
    checkpoint applied.output
    require applied.exitCode == 0
    check readCurrentGenerationId(sb.stateDir) != baselineGen
    check readRegistryValue(Subkey, FreshName).present
    let rolledBack = sb.run(["home", "rollback", baselineGen])
    checkpoint rolledBack.output
    require rolledBack.exitCode == 0
    let diffs = mismatches(images)
    checkpoint "mismatches:\n" & diffs.join("\n")
    check diffs.len == 0
    check dwordAt(PreExistingName) == DesiredData
