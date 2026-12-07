## An action the engine launches never receives a source root the engine
## withheld as an EMPTY value: the variable is unset in the action, so a Nim
## `getEnv(name, default)` there answers the default.
##
## WHY. The engine keeps the source roots it seeded for its own nested
## compiles (`STACKABLE_HOOKS_SRC`, `SHM_GSET_SRC`, `IO_MON_SRC`, ...) out of
## the projects it builds. It used to do that by naming each with an empty
## value in the action's environment, because the launcher layers the
## action's entries over the inherited environment, on the theory that empty
## reads as unset. NimScript's `getEnv(name, default)` answers the default
## only for an UNSET name, so io-mon's `config.nims`
## (`switch("path", getEnv("STACKABLE_HOOKS_SRC", "../nim-stackable-hooks/src"))`)
## put an empty `--path` where the sibling belonged, and codetracer's
## `ct-io-mon` edge failed (measured 2026-12-07, engine built from reprobuild
## d525c28bd5).
##
## WHAT IS CHECKED, through the real scheduler (`runBuild`) and the real
## launcher (RunQuota's process backend, on the bypass path):
##   1. A root this process seeded (recorded in `REPRO_BOOTSTRAP_SOURCE_ENV`,
##      as `seedSourcePackageEnvironment` records it) is unset in the action:
##      a shell sees `${NAME+x}` empty, and a NimScript probe's
##      `getEnv(name, "DEFAULT")` answers `DEFAULT`.
##   2. A root inherited EMPTY (an older engine above this one withheld it)
##      is unset in the action too.
##   3. A root the action DECLARES reaches it with the declared value, and a
##      caller's own value (not a seed) reaches it unchanged.
##   4. The monitor's command line carries the same removals
##      (`--payload-unset-env`), and the monitor takes them off before
##      io-mon's parser; the RunQuota helper's command line carries them as
##      `--unset-env`.
##
## Unfixed (reprobuild `agents` 3656759f1a): cases 1 and 2 see the variable
## SET and empty, and the probe answers "".
##
## MOCK POLICY: no mocks. Real `sh`, real `nim e`.

import std/[os, osproc, strutils, unittest]

import repro_build_engine
import repro_core/source_root
import repro_runquota
from repro_test_support import testCaseScratchSlug

let tmpDir = absolutePath("build" / "test-tmp" /
  "t_withheld_source_roots_reach_no_action_empty" / testCaseScratchSlug())

const
  SeededRoot = "STACKABLE_HOOKS_SRC"
  InheritedEmptyRoot = "CLI_SPEC_SRC"
  CallerRoot = "SHM_GSET_SRC"
  Touched = [SeededRoot, InheritedEmptyRoot, CallerRoot,
    SeededSourceEnvironmentVar]

proc probeScript(): string =
  ## A NimScript that writes what `getEnv(name, default)` answers for each
  ## root, one `NAME=VALUE` per line.
  result = "var lines = \"\"\n"
  for name in [SeededRoot, InheritedEmptyRoot, CallerRoot]:
    result.add("lines.add(\"" & name & "=\" & getEnv(\"" & name &
      "\", \"DEFAULT\") & \"\\n\")\n")
  result.add("writeFile(\"probe.txt\", lines)\n")

proc shellScript(): string =
  for name in [SeededRoot, InheritedEmptyRoot, CallerRoot,
               SeededSourceEnvironmentVar]:
    result.add("if [ \"${" & name & "+x}\" = x ]; then echo \"" & name &
      " set:${" & name & "}\"; else echo \"" & name & " unset\"; fi; ")
  result = "{ " & result & "} > shell.txt"

proc lineMap(path: string): seq[(string, string)] =
  for line in readFile(path).splitLines():
    let eq = line.find('=')
    if eq > 0: result.add((line[0 ..< eq], line[eq + 1 .. ^1]))

proc valueOf(entries: seq[(string, string)]; name: string): string =
  for (n, v) in entries:
    if n == name: return v
  "<missing>"

suite "an action never receives a withheld source root as an empty value":
  var saved: seq[(string, string, bool)]

  setup:
    saved = @[]
    for name in Touched:
      saved.add((name, getEnv(name), existsEnv(name)))
    if dirExists(tmpDir): removeDir(tmpDir)
    createDir(tmpDir)
    let engineRoot = tmpDir / "engine-stackable-hooks"
    createDir(engineRoot)
    # Seeded as `seedSourcePackageEnvironment` seeds: the value, and its
    # record in `REPRO_BOOTSTRAP_SOURCE_ENV`.
    putEnv(SeededRoot, engineRoot)
    putEnv(SeededSourceEnvironmentVar, SeededRoot & "=" & toHex(engineRoot))
    putEnv(InheritedEmptyRoot, "")
    putEnv(CallerRoot, "/caller/nim-shm-gset/src")

  teardown:
    for (name, value, present) in saved:
      if present: putEnv(name, value) else: delEnv(name)

  test "the positive control: the roots are seeded, inherited and set":
    check SeededRoot in seededSourceRootNames()
    check CallerRoot notin seededSourceRootNames()
    check existsEnv(InheritedEmptyRoot) and getEnv(InheritedEmptyRoot) == ""

  test "a seeded or empty root is unset in the action; a caller's is kept":
    let nim = findExe("nim")
    check nim.len > 0
    let workDir = tmpDir / "work"
    let cacheRoot = tmpDir / "cache"
    createDir(workDir)
    createDir(cacheRoot)
    writeFile(workDir / "probe.nims", probeScript())
    let probe = action("probe", @[nim, "e", "--hints:off", "probe.nims"],
      cwd = workDir, outputs = @[workDir / "probe.txt"], cacheable = false,
      governingLockIdentity = lockIdentityOutsideSolvedGraph())
    let shell = action("shell", @["sh", "-c", shellScript()],
      cwd = workDir, outputs = @[workDir / "shell.txt"], cacheable = false,
      governingLockIdentity = lockIdentityOutsideSolvedGraph())
    var config = defaultBuildEngineConfig(cacheRoot)
    config.bypassRunQuota = true
    config.maxParallelism = 1
    let built = runBuild(graph([probe, shell]), config)
    for r in built.results:
      checkpoint(r.id & ": " & $r.status & " " & r.stderr)
      check r.status == asSucceeded
    let probed = lineMap(workDir / "probe.txt")
    checkpoint("probe: " & readFile(workDir / "probe.txt"))
    check probed.valueOf(SeededRoot) == "DEFAULT"
    check probed.valueOf(InheritedEmptyRoot) == "DEFAULT"
    check probed.valueOf(CallerRoot) == "/caller/nim-shm-gset/src"
    let shellOut = readFile(workDir / "shell.txt")
    checkpoint("shell: " & shellOut)
    check (SeededRoot & " unset") in shellOut
    check (InheritedEmptyRoot & " unset") in shellOut
    check (SeededSourceEnvironmentVar & " unset") in shellOut
    check (CallerRoot & " set:/caller/nim-shm-gset/src") in shellOut

  test "a root the action declares reaches it, declared empty it does not":
    let nim = findExe("nim")
    let workDir = tmpDir / "declared"
    let cacheRoot = tmpDir / "declared-cache"
    createDir(workDir)
    createDir(cacheRoot)
    writeFile(workDir / "probe.nims", probeScript())
    let probe = action("probe-declared",
      @[nim, "e", "--hints:off", "probe.nims"], cwd = workDir,
      outputs = @[workDir / "probe.txt"], cacheable = false,
      env = @[SeededRoot & "=/declared/hooks", InheritedEmptyRoot & "="],
      governingLockIdentity = lockIdentityOutsideSolvedGraph())
    var config = defaultBuildEngineConfig(cacheRoot)
    config.bypassRunQuota = true
    config.maxParallelism = 1
    let built = runBuild(graph([probe]), config)
    check built.results.len == 1
    check built.results[0].status == asSucceeded
    let probed = lineMap(workDir / "probe.txt")
    checkpoint("probe: " & readFile(workDir / "probe.txt"))
    check probed.valueOf(SeededRoot) == "/declared/hooks"
    check probed.valueOf(InheritedEmptyRoot) == "DEFAULT"

  test "the monitor and the RunQuota helper carry the removals":
    let names = withheldSourceRootNames()
    check SeededRoot in names
    check InheritedEmptyRoot in names
    check SeededSourceEnvironmentVar in names
    check CallerRoot notin names
    check SeededRoot notin withheldSourceRootNames([SeededRoot & "=/x"])
    let taken = takeMonitorPayloadEnv(@["--depfile", "d",
      MonitorPayloadUnsetEnvFlag & SeededRoot, "--", "cmd",
      MonitorPayloadUnsetEnvFlag & "AFTER"])
    check taken.unset == @[SeededRoot]
    check taken.rest == @["--depfile", "d", "--", "cmd",
      MonitorPayloadUnsetEnvFlag & "AFTER"]
    let helperArgs = helperCliArgs(ReproResourceRequest(label: "x"),
      ReproCommandSpec(argv: @["true"], unsetEnv: @[SeededRoot]), "r.json")
    check ("--unset-env=" & SeededRoot) in helperArgs
