## What a caller of the profile-compile library observes from its source
## layout helpers, the platform probe's command line and document, the
## compile helper's output check, and the merge of data-file rows:
##
## * a profile directory resolves to its `home.nim`, else its `system.nim`,
##   else to nothing;
## * the Windows state-directory budget admits a directory of exactly the
##   limit (counted in UTF-16 units) and refuses one character more;
## * pruning the profile cache removes the `.rbpi` envelopes the current
##   schema cannot read (and their manifests) and nothing else;
## * a platform probe runs `nim check` with the probe define, and a probe
##   document of another probe version, older or newer, is refused;
## * a data row joins the declared activity it names (the first one
##   included) and is wrapped in its `when` guard only when it has one;
## * the compile helper fails when the compiler exits 0 without writing the
##   binary it was asked for.
##
## In-process only: temporary directories, and for the helper a stand-in
## compiler script, so no real Nim compile runs.

import std/[json, os, strutils, tempfiles, unittest]

import repro_profile
import repro_home_intent
import repro_profile_compile
from repro_profile_intent/envelope import wrapEnvelope, RbpiSchemaVersion

const ProjectRoot = currentSourcePath().parentDir.parentDir.parentDir.
  parentDir
  ## This reprobuild checkout: the source root the helper compiles against.

proc bytesToString(bytes: openArray[byte]): string =
  result = newString(bytes.len)
  for i, b in bytes:
    result[i] = char(b)

template withEnv(name, value: string; body: untyped) =
  ## Run `body` with `name` set to `value` ("" unsets it), then restore it.
  let hadOld = existsEnv(name)
  let old = getEnv(name)
  if value.len > 0: putEnv(name, value) else: delEnv(name)
  try:
    body
  finally:
    if hadOld: putEnv(name, old) else: delEnv(name)

# ---------------------------------------------------------------------------
# Profile-root resolution.
# ---------------------------------------------------------------------------

suite "a profile directory resolves to its home.nim, then its system.nim":

  test "home.nim is chosen when present, even beside a system.nim":
    let dir = createTempDir("profile-root-home-", "")
    defer: removeDir(dir)
    writeFile(dir / "home.nim", "discard\n")
    check resolveProfileRoot(dir) == dir / "home.nim"
    writeFile(dir / "system.nim", "discard\n")
    check resolveProfileRoot(dir) == dir / "home.nim"

  test "system.nim is chosen when there is no home.nim":
    let dir = createTempDir("profile-root-system-", "")
    defer: removeDir(dir)
    writeFile(dir / "system.nim", "discard\n")
    check resolveProfileRoot(dir) == dir / "system.nim"

  test "a directory with neither resolves to nothing":
    let dir = createTempDir("profile-root-none-", "")
    defer: removeDir(dir)
    writeFile(dir / "other.nim", "discard\n")
    check resolveProfileRoot(dir) == ""

# ---------------------------------------------------------------------------
# The Windows state-directory budget.
# ---------------------------------------------------------------------------

suite "the state-directory budget is exactly maxProfileStateDirChars":

  test "a state directory of exactly the limit is accepted":
    let limit = maxProfileStateDirChars()
    let atLimit = $DirSep & repeat('s', limit - 1)
    require windowsPathChars(atLimit) == limit
    check profileStateDirBudgetProblem(atLimit) == ""

  test "the limit counts UTF-16 units, not UTF-8 bytes":
    let limit = maxProfileStateDirChars()
    # U+1F600 is four UTF-8 bytes and two UTF-16 units.
    let astral = $DirSep & repeat('s', limit - 3) & "\u{1F600}"
    require astral.len == limit + 2
    require windowsPathChars(astral) == limit
    check profileStateDirBudgetProblem(astral) == ""

  test "one character past the limit is refused, naming both lengths":
    let limit = maxProfileStateDirChars()
    let over = $DirSep & repeat('s', limit)
    require windowsPathChars(over) == limit + 1
    let problem = profileStateDirBudgetProblem(over)
    checkpoint(problem)
    check problem.len > 0
    check ($(limit + 1) & " characters long") in problem
    check ("at most " & $limit & " characters") in problem

# ---------------------------------------------------------------------------
# Pruning the profile cache.
# ---------------------------------------------------------------------------

suite "pruning the profile cache removes only unreadable envelopes":

  test "stale and corrupt .rbpi files go; current ones and other files stay":
    let stateDir = createTempDir("profile-cache-prune-", "")
    defer: removeDir(stateDir)
    let cache = profileCacheDir(stateDir)
    createDir(cache / "locks")
    let body = @[1'u8, 2, 3, 4]
    # An envelope of the current schema: readable, so kept.
    let current = cache / "current.rbpi"
    writeFile(current, bytesToString(wrapEnvelope(body)))
    # An envelope of the previous schema: stale, so removed.
    var older = wrapEnvelope(body)
    let olderVersion = RbpiSchemaVersion - 1
    older[4] = byte(olderVersion and 0xFF)
    older[5] = byte(olderVersion shr 8)
    let stale = cache / "stale.rbpi"
    writeFile(stale, bytesToString(older))
    # Not an envelope at all, with the manifest an older release wrote.
    let corrupt = cache / "corrupt.rbpi"
    writeFile(corrupt, "not an envelope")
    let corruptManifest = cache / "corrupt.source.txt"
    writeFile(corruptManifest, "home.nim\n")
    # Files that are not envelopes are not the prune's to judge.
    let notes = cache / "notes.txt"
    writeFile(notes, "not an envelope either")
    let intentDoc = cache / "current.intent.json"
    writeFile(intentDoc, "{}")
    let lock = cache / "locks" / "current.lock"
    writeFile(lock, "")

    check pruneStaleProfileCache(stateDir) == 2
    check not fileExists(stale)
    check not fileExists(corrupt)
    check not fileExists(corruptManifest)
    check fileExists(current)
    check fileExists(notes)
    check fileExists(intentDoc)
    check fileExists(lock)
    # Nothing left to prune.
    check pruneStaleProfileCache(stateDir) == 0

  test "a state directory without a profile cache prunes nothing":
    let stateDir = createTempDir("profile-cache-none-", "")
    defer: removeDir(stateDir)
    check pruneStaleProfileCache(stateDir) == 0

# ---------------------------------------------------------------------------
# The platform probe's command line and document.
# ---------------------------------------------------------------------------

suite "a platform probe checks the profile under the probe define":

  test "the probe argv is nim check with the target and the probe define":
    let t = ProfileTargetPlatforms[findTargetPlatform("aarch64-darwin")]
    let config = ProfileNimConfig(searchPaths: @["/srv/search-path"])
    let argv = profileProbeArgv("/opt/nim/bin/nim", "/p/home.nim",
      "/c/nimcache", config, t)
    checkpoint(argv.join(" "))
    check argv[0] == "/opt/nim/bin/nim"
    check argv[1] == "check"
    check ("-d:" & ProfilePlatformProbeDefine) in argv
    check "--os:macosx" in argv
    check "--cpu:arm64" in argv
    check "--nimcache:/c/nimcache" in argv
    check "--path:/srv/search-path" in argv
    check argv[^1] == "/p/home.nim"

suite "a probe document round-trips and refuses another probe version":

  proc sampleOutcomes(): seq[ProbeOutcome] =
    @[ProbeOutcome(system: "x86_64-linux", evaluated: true,
        intentJson: """{"name":"p"}"""),
      ProbeOutcome(system: "x86_64-windows", evaluated: false,
        diagnostic: "nim check exited 1: cannot open file")]

  test "decoding an encoded document gives back the outcomes":
    let decoded = decodeProbeOutcomes(encodeProbeOutcomes(sampleOutcomes()))
    check decoded.len == 2
    check decoded[0].system == "x86_64-linux"
    check decoded[0].evaluated
    check decoded[0].intentJson == """{"name":"p"}"""
    check decoded[0].diagnostic == ""
    check decoded[1].system == "x86_64-windows"
    check not decoded[1].evaluated
    check decoded[1].intentJson == ""
    check decoded[1].diagnostic == "nim check exited 1: cannot open file"

  test "a document from an older probe version is refused":
    let doc = parseJson(encodeProbeOutcomes(sampleOutcomes()))
    doc["probeVersion"] = %(ProfilePlatformProbeVersion - 1)
    expect ValueError:
      discard decodeProbeOutcomes($doc)

  test "a document from a newer probe version is refused":
    let doc = parseJson(encodeProbeOutcomes(sampleOutcomes()))
    doc["probeVersion"] = %(ProfilePlatformProbeVersion + 1)
    expect ValueError:
      discard decodeProbeOutcomes($doc)

# ---------------------------------------------------------------------------
# Data rows.
# ---------------------------------------------------------------------------

suite "a data row becomes a package reference in the activity it names":

  test "an unguarded row is a bare package reference":
    let element = dataRowElement(DataPackageRow(name: "ripgrep",
      activity: "default", version: "14.1.0", binaries: @["rg"]))
    require element.kind == aekPackageRef
    check element.pkgName == "ripgrep"
    check element.pkgVersion == "14.1.0"
    check element.pkgBinaries == @["rg"]

  test "a guarded row is the reference inside its canonical when guard":
    let element = dataRowElement(DataPackageRow(name: "ripgrep",
      activity: "default", whenPredicate: "windows and arm64"))
    require element.kind == aekWhenGuard
    check element.predicate.expr == "arm64 and windows"
    require element.guardedBody.len == 1
    require element.guardedBody[0].kind == aekPackageRef
    check element.guardedBody[0].pkgName == "ripgrep"

  test "a row naming the first declared activity joins it":
    var intent = ProfileIntent(name: "rows")
    intent.activities.add ActivityIntent(name: "default",
      body: @[ActivityElement(kind: aekPackageRef, pkgName: "git")])
    intent.activities.add ActivityIntent(name: "work")
    intent.dataFiles = @["packages.toml"]
    let file = DataFile(path: "packages.toml", rows: @[
      DataPackageRow(name: "ripgrep", activity: "default"),
      DataPackageRow(name: "jq", activity: "work"),
      DataPackageRow(name: "htop", activity: "extra")])
    mergeDataRows(intent, [file])
    var names: seq[string]
    for activity in intent.activities:
      names.add activity.name
    # The declared activities keep their places; only `extra`, which no
    # block declares, is created, after them.
    check names == @["default", "work", "extra"]
    require intent.activities.len == 3
    check intent.activities[0].body.len == 2
    check intent.activities[0].body[1].pkgName == "ripgrep"
    check intent.activities[1].body.len == 1
    check intent.activities[1].body[0].pkgName == "jq"
    check intent.activities[2].body.len == 1
    check intent.activities[2].body[0].pkgName == "htop"
    check intent.dataFiles.len == 0

# ---------------------------------------------------------------------------
# The compile helper's output check.
# ---------------------------------------------------------------------------

when defined(posix):
  const BootstrapCCompilerEnvVar = "REPRO_BOOTSTRAP_CC"
    ## Names the C compiler; set to the stand-in so `--version` is answered
    ## by it and no host compiler is probed.

  proc standInCompiler(dir: string; writesOutput: bool): string =
    ## A script standing in for both `nim` and the C compiler. It exits 0;
    ## with `writesOutput` it also creates the file `nim c --out:` names.
    result = dir / (if writesOutput: "nim-that-links" else: "nim-that-does-not")
    var script = "#!/bin/sh\n"
    if writesOutput:
      script.add "for arg in \"$@\"; do\n" &
        "  case \"$arg\" in --out:*) : > \"${arg#--out:}\" ;; esac\n" &
        "done\n"
    script.add "exit 0\n"
    writeFile(result, script)
    setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

  proc runHelperWith(compiler, dir: string): int =
    let profileDir = dir / "profile"
    createDir(profileDir)
    let profileRoot = profileDir / "home.nim"
    writeFile(profileRoot, "discard\n")
    withEnv(ProfileNimCompilerEnvVar, compiler):
      withEnv(BootstrapCCompilerEnvVar, compiler):
        result = runProfileCompileHelper(profileRoot,
          dir / "out" / "profile-build", dir / "nimcache", ProjectRoot)

  suite "the compile helper refuses a compile that wrote no binary":

    test "a compiler that exits 0 without the binary fails the helper":
      let dir = createTempDir("profile-helper-nobinary-", "")
      defer: removeDir(dir)
      let compiler = standInCompiler(dir, writesOutput = false)
      check runHelperWith(compiler, dir) == 1
      check not fileExists(dir / "out" / "profile-build")

    test "the same compile succeeds once the binary is written":
      let dir = createTempDir("profile-helper-binary-", "")
      defer: removeDir(dir)
      let compiler = standInCompiler(dir, writesOutput = true)
      check runHelperWith(compiler, dir) == 0
      check fileExists(dir / "out" / "profile-build")
