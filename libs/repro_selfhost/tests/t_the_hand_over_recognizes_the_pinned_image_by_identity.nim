## The engine's hand-over decision (`repro_selfhost/handover`), beyond the
## branches `t_the_bootstrap_hands_over_only_to_a_different_pin` drives:
##
## * the exit codes are the documented ones (70 for a pin that cannot be
##   resolved, 72 for a hand-over that would loop), since a caller's script
##   reads the number, not the constant;
## * a bare definition identity pins nothing, so the bootstrap runs here;
## * a prefix is resident only when BOTH its thin client and its engine are
##   there;
## * the running image is recognized by FILE IDENTITY, so a symlink to the
##   pinned engine is the pinned engine, and a prefix that is not there is
##   never the running image;
## * `applyEnvEdits` sets, removes, and tolerates removing what is absent.

import std/[os, strutils, tables, tempfiles, unittest]

import repro_core/cli_images
import repro_lock
import repro_selfhost
import repro_selfhost/handover
import repro_selfhost/install

const
  Platform = "amd64-linux"
  Pinned = "0.1.4-pinned"
  Bootstrap = "0.2.2"

proc lockPinning(version: string; source = "store"): string =
  var sol = UnifiedSolution(
    variants: initTable[string, string](),
    packages: initTable[string, string](),
    optimal: true)
  sol.packages["reprobuild"] = version
  var ld = lockedDepsFromSolved(solutionToLock(sol, Platform, ""))
  for i in 0 ..< ld.packages.len:
    ld.packages[i].source = source
  ld.deps = lockedDepsFromPackages(ld.packages, Platform)
  serializeLockedDependencies(ld)

type Scenario = object
  root, store, project, bootstrapImage: string
  pin: SelfPin

proc newScenario(install = true): Scenario =
  result.root = createTempDir("repro-selfhost-identity-", "")
  result.store = result.root / "store"
  result.project = result.root / "proj"
  createDir(result.store)
  createDir(result.project)
  writeFile(result.project / "repro.lock", lockPinning(Pinned))
  if install:
    let tree = result.root / "img"
    createDir(tree / "bin")
    for name in [selfExecutableName(), reprobuildEngineExeName(),
                 reprobuildHelperExeName()]:
      writeFile(tree / "bin" / name, "image " & name & "\n")
    discard installSelfImage(result.store, Pinned, Platform, tree)
  createDir(result.root / "boot")
  result.bootstrapImage = result.root / "boot" / reprobuildEngineExeName()
  writeFile(result.bootstrapImage, "bootstrap\n")
  result.pin = selfPinForProject(result.project)

suite "the hand-over's exit codes are the documented ones":

  test "a pin that cannot be resolved exits 70, a loop exits 72":
    check HandOverExitResolutionFailed == 70
    check HandOverExitRecursion == 72

  test "a tampered pin is refused with exit 70":
    let s = newScenario()
    defer: removeDir(s.root)
    let honest = readFile(s.project / "repro.lock")
    writeFile(s.project / "repro.lock", honest.replace(
      "version = \"" & Pinned & "\"", "version = \"9.9.9\""))
    let d = decideHandOver(selfPinForProject(s.project), s.store,
      s.bootstrapImage, Bootstrap, "")
    check d.action == hoaRefuse
    check d.exitCode == 70

  test "a repeated hand-over to the same prefix is refused with exit 72":
    let s = newScenario()
    defer: removeDir(s.root)
    let d = decideHandOver(s.pin, s.store, s.bootstrapImage, Bootstrap,
      prefixIdHex(selfPrefixId(s.pin)))
    check d.action == hoaRefuse
    check d.exitCode == 72

suite "a pin with nothing to address hands over to nothing":

  test "a bare definition identity runs here":
    let s = newScenario()
    defer: removeDir(s.root)
    writeFile(s.project / "repro.lock", lockPinning(Pinned, "reprobuild"))
    let pin = selfPinForProject(s.project)
    check pin.state == spsNotAddressable
    let d = decideHandOver(pin, s.store, s.bootstrapImage, Bootstrap, "")
    check d.action == hoaRunHere
    check d.reason.contains("no reprobuild pin governs here")

suite "a prefix is resident only with both of its images":

  test "the thin client alone is not resident":
    let s = newScenario(install = false)
    defer: removeDir(s.root)
    let prefix = selfPrefixAbsolutePath(s.store, s.pin)
    createDir(prefix / "bin")
    writeFile(selfExecutableIn(prefix), "thin client\n")
    let d = decideHandOver(s.pin, s.store, s.bootstrapImage, Bootstrap, "")
    check d.action == hoaHandOver
    check fileExists(d.entryPoint)
    check not fileExists(d.engine)
    check not d.resident

  test "the engine alone is not resident":
    let s = newScenario(install = false)
    defer: removeDir(s.root)
    let prefix = selfPrefixAbsolutePath(s.store, s.pin)
    createDir(prefix / "bin")
    writeFile(prefix / "bin" / reprobuildEngineExeName(), "engine\n")
    let d = decideHandOver(s.pin, s.store, s.bootstrapImage, Bootstrap, "")
    check d.action == hoaHandOver
    check not fileExists(d.entryPoint)
    check fileExists(d.engine)
    check not d.resident

suite "the running image is recognized by file identity":

  test "a symlink to the pinned engine is the pinned engine":
    when not defined(windows):
      let s = newScenario()
      defer: removeDir(s.root)
      let engine = selfPrefixAbsolutePath(s.store, s.pin) / "bin" /
        reprobuildEngineExeName()
      check fileExists(engine)
      let link = s.root / "elsewhere" / reprobuildEngineExeName()
      createDir(s.root / "elsewhere")
      createSymlink(engine, link)
      let d = decideHandOver(s.pin, s.store, link, Bootstrap, "")
      checkpoint(d.reason)
      check d.action == hoaRunHere
      check d.reason.contains("running as the pinned image")

  test "a prefix that is not there is never the running image":
    let s = newScenario(install = false)
    defer: removeDir(s.root)
    let engine = selfPrefixAbsolutePath(s.store, s.pin) / "bin" /
      reprobuildEngineExeName()
    check not fileExists(engine)
    check not isSameImage(engine, engine)
    let d = decideHandOver(s.pin, s.store, engine, Bootstrap, "")
    check d.action == hoaHandOver
    check not d.resident

suite "applyEnvEdits applies exactly the edits it is given":

  test "a value is set, a present variable is removed, an absent one is fine":
    const SetVar = "REPRO_SELFHOST_T_APPLY_SET"
    const DropVar = "REPRO_SELFHOST_T_APPLY_DROP"
    const AbsentVar = "REPRO_SELFHOST_T_APPLY_ABSENT"
    delEnv(SetVar)
    putEnv(DropVar, "inherited")
    delEnv(AbsentVar)
    defer:
      delEnv(SetVar)
      delEnv(DropVar)
    applyEnvEdits([EnvEdit(name: SetVar, value: "the pinned engine"),
                   EnvEdit(name: DropVar, remove: true),
                   EnvEdit(name: AbsentVar, remove: true)])
    check getEnv(SetVar) == "the pinned engine"
    check not existsEnv(DropVar)
    check not existsEnv(AbsentVar)

  test "the hand-over's own edits, applied, leave the environment it names":
    let s = newScenario()
    defer: removeDir(s.root)
    var saved = initTable[string, (bool, string)]()
    for name in [ResolvedEnvVar, PublicCliEnvVar, FullCliEnvVar]:
      saved[name] = (existsEnv(name), getEnv(name))
    defer:
      for name, entry in saved:
        if entry[0]: putEnv(name, entry[1]) else: delEnv(name)
    putEnv(FullCliEnvVar, s.bootstrapImage)
    let d = decideHandOver(s.pin, s.store, s.bootstrapImage, Bootstrap, "")
    check d.action == hoaHandOver
    applyEnvEdits(handOverEnvironment(d, ""))
    check getEnv(ResolvedEnvVar) == d.prefixIdHex
    check getEnv(PublicCliEnvVar) == d.engine
    check not existsEnv(FullCliEnvVar)
