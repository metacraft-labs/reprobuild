## A dependency-set derivation that RunQuota could not serve is reported as
## RunQuota's failure, not the recipe's: the pre-push gate refuses with its
## own property, `gate_runquota_unavailable`, and `repro lock refresh` leads
## with the same explanation instead of "could not read the solve of
## <recipe>".
##
## Spec: Unified-Locking-And-Hooks.md §13.5, "A solve RunQuota could not
## serve" (amended 2026-12-04).
##
## ## The defect this pins
##
## The derivation compiles the recipe's provider and runs its interface
## extraction as leased edges. Under a provisioning mode that may not run an
## edge unleased (`fallbackToRunQuotaBypass` false), an engine that cannot
## open a RunQuota session refuses with "runquota daemon unreachable and
## bypass is disabled" (`runQuotaSessionUnreachableMessage`). The gate
## reported that as `committed_lock_dependency_set_unverified` with "make the
## recipe readable — `repro lock refresh <dir>` reports the same error", and
## the refresh said "could not read the solve of <recipe>". The recipe was
## readable; the daemon did not serve the connection, and no edit to the
## recipe can change that.
##
## ## What this runs
##
## The real `repro` (`REPROBUILD_REPRO`, default `build/bin/repro`) on a
## one-repo workspace (`app`, shaped as in
## `t_a_recipe_sdk_older_than_the_gate_engine_says_so`) whose recipe is the
## tiny package `t_runquota_session_survives_an_exiting_per_user_daemon`'s
## second case builds, with a token unique to the run so no action cache can
## answer the leased extraction edge and skip the lease. A real `runquotad`
## is present (`RUNQUOTAD_BIN`), but the per-user endpoint is a scratch
## directory where no daemon runs and `REPROBUILD_AUTO_RUNQUOTA=0` forbids
## starting one: the session cannot be opened, which is the condition the
## rule is about, produced with real sockets and no stand-in. Caches,
## `TMPDIR` and the repro daemon are isolated as in that test.
##
## Asserted:
##   1. the gate (`repro check --mode=pre-push --json`) exits 2 with
##      `gate_runquota_unavailable`, not
##      `committed_lock_dependency_set_unverified`; its evidence says RunQuota
##      could not serve the solve and the recipe is not at fault, names
##      `endpoint=<the scratch socket> underlying=`, and carries the engine's
##      own error (which names the `runquotad` it found); its remedy makes
##      RunQuota serve this process (the explicit bypass among the ways) and
##      names neither "make the recipe readable" nor `repro lock refresh`;
##   2. `repro lock refresh <app>` fails, leads with the same sentence, never
##      says "could not read the solve of", carries the endpoint and the
##      engine's record line, and writes no lock;
##   3. nothing was started at the scratch endpoint (auto-start was off);
##   4. control: the same refresh with `REPROBUILD_NO_RUNQUOTA=1` (the bypass
##      the remedy names) succeeds -- so the refusal above is about RunQuota
##      and nothing else in the fixture.
##
## FALSIFIABILITY. Against reprobuild `077256076` the gate's property is
## `committed_lock_dependency_set_unverified` with "make the recipe
## readable", and the refresh says "could not read the solve of
## <app>/repro.nim" and carries no endpoint field or record.
##
## Test-double policy: NO mocks. Real git and a real origin, the real
## provider compile and engine, the real gate, a real `runquotad` binary
## that the configuration forbids starting.
##
## Skip rule: `git` missing on PATH. Linux only, like the runquota fixtures
## this uses (`per_user_runquota` reads daemon identity from `/proc/locks`).

import std/[json, os, osproc, strtabs, strutils, tempfiles, times, unittest]

import repro_test_support
import repro_test_support/per_user_runquota
import repro_test_support/reasoned_skip
import runquota_ipc

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

const
  RecordPrefix = "[runquota-session-unavailable v1 "
    ## The record line the engine's refusal ends with (§13.5). Spelled here
    ## rather than imported so this test compiles against a tree that
    ## predates the record, and fails there on its assertions.
  EngineRefusal = "runquota daemon unreachable and bypass is disabled."
    ## The engine's own first sentence (release smoke checks look for it).

proc runGit(gitBin, cwd: string; args: varargs[string]): string =
  var argv = @[gitBin, "-c", "user.email=tester@example.invalid", "-c",
    "user.name=Gate Tester", "-c", "commit.gpgsign=false"]
  for a in args: argv.add(a)
  let res = runShell(shellCommand(argv), cwd = cwd)
  if res.code != 0:
    raise newException(OSError, argv.join(" ") & " (in " & cwd &
      ") exited " & $res.code & ":\n" & res.output)
  res.output.strip()

const projectToml = """
schema = "reprobuild.workspace.project.v1"

[project]
name = "app"

[[remote]]
name = "app-origin"
fetch = "$1"

includes = [
  "repos/app.toml",
]
"""

const workspaceLocalToml = """
schema = "reprobuild.workspace.state.v1"

[workspace]
project = "app"
branch = "main"
"""

const appFragment = """
schema = "reprobuild.workspace.repo.v2"

[repo]
name = "app"
path = "app"
remote = "app-origin"
mainline = "main"
"""

type Fixture = object
  scratch, ws, app, reproBin, gitBin, runquotad, socket: string
  env: StringTableRef

proc appRecipe(): string =
  ## No `defaultToolProvisioning`: the derivation then runs under a mode
  ## that may not bypass RunQuota, which is the condition under test.
  "import repro_project_dsl\n\n" &
    "const solveToken {.used.} = \"" & $getCurrentProcessId() & "-" &
    $epochTime() & "\"\n\n" &
    "package app:\n  build:\n" &
    "    let outDir = fs.ensureDir(path = \"out\", actionId = \"out-dir\")\n" &
    "    defaultTarget(outDir)\n"

proc isolatedEnv(scratch, runquotad, endpointDir, socket: string):
    StringTableRef =
  ## The caller's environment with the caches, `TMPDIR` and the repro daemon
  ## made the test's own, and a RunQuota endpoint no daemon serves while a
  ## real `runquotad` is present and may not be started.
  result = newStringTable(modeCaseSensitive)
  for name, value in envPairs():
    if not name.startsWith("__REPRO_"):
      result[name] = value
  result["REPROBUILD_ACTION_CACHE_ROOT"] = scratch / "action-cache"
  result["XDG_CACHE_HOME"] = scratch / "user-cache"
  createDir(scratch / "tmp")
  result["TMPDIR"] = scratch / "tmp"
  result["REPRO_ACTION_CACHE_SHM"] = "0"
  result["REPRO_DAEMON"] = "off"
  result["RUNQUOTAD_BIN"] = runquotad
  result["REPROBUILD_AUTO_RUNQUOTA"] = "0"
  result["REPROBUILD_NO_RUNQUOTA"] = ""
  result["RUNQUOTA_USER_ENDPOINT_DIR"] = endpointDir
  result["RUNQUOTA_SOCKET"] = socket
  result["RUNQUOTA_ENDPOINT_SCOPE"] = "private"
  result.del("RUNQUOTA_CLASS")
  if not result.hasKey("REPRO_NIM_COMPILER") or
      result["REPRO_NIM_COMPILER"].len == 0:
    result["REPRO_NIM_COMPILER"] = findExe("nim", followSymlinks = false)
  if not result.hasKey("REPRO_BOOTSTRAP_CC") or
      result["REPRO_BOOTSTRAP_CC"].len == 0:
    result["REPRO_BOOTSTRAP_CC"] = findExe("cc", followSymlinks = false)

proc buildFixture(): Fixture =
  result.gitBin = findExe("git")
  result.reproBin = getEnv("REPROBUILD_REPRO", reproBinaryPath())
  requireHostBinary(result.reproBin)
  result.runquotad = requireRunQuotaDaemonBin(repoRoot())
  result.scratch = createTempDir("repro-rq-solve-", "")
  result.ws = result.scratch / "workspace"
  result.app = result.ws / "app"
  createDir(result.ws / "projects")
  createDir(result.ws / "repos")
  createDir(result.ws / ".repro")
  writeFile(result.ws / ".repro" / "workspace-state.toml", workspaceLocalToml)
  let origin = result.scratch / "origin-app.git"
  discard runGit(result.gitBin, result.scratch, "init", "-q", "--bare", "-b",
    "main", origin)
  discard runGit(result.gitBin, result.scratch, "clone", "-q",
    fileUrl(origin), result.app)
  discard runGit(result.gitBin, result.app, "symbolic-ref", "HEAD",
    "refs/heads/main")
  writeFile(result.app / "repro.nim", appRecipe())
  writeFile(result.app / ".gitignore", ".repro/\n")
  discard runGit(result.gitBin, result.app, "add", "-A")
  discard runGit(result.gitBin, result.app, "commit", "-q", "-m", "seed app")
  discard runGit(result.gitBin, result.app, "push", "-q", "origin",
    "HEAD:main")
  writeFile(result.ws / "projects" / "app.toml",
    projectToml % [fileUrl(origin)])
  writeFile(result.ws / "repos" / "app.toml", appFragment)
  # A short, owner-only endpoint directory removed at process exit; no
  # daemon is ever started there.
  let endpointDir = scratchUserEndpointDir()
  ensureUserEndpointDir(endpointDir)
  result.socket = userSocketIn(endpointDir)
  result.env = isolatedEnv(result.scratch, result.runquotad, endpointDir,
    result.socket)

proc runRepro(fx: Fixture; args: openArray[string]; cwd: string;
              env: StringTableRef): tuple[code: int; output: string] =
  ## `repro <args>` with stdout and stderr in one file (no pipe to drain),
  ## stdin closed, bounded at 15 minutes.
  let outFile = fx.scratch / "repro.out"
  var argv = @["-c", "out=\"$1\"; shift; exec \"$@\" > \"$out\" 2>&1 " &
    "< /dev/null", "sh", outFile, fx.reproBin]
  for a in args: argv.add(a)
  let process = startProcess("/bin/sh", workingDir = cwd, args = argv,
    env = env, options = {})
  result.code = process.waitForExit(900_000)
  if process.running:
    process.terminate()
    discard process.waitForExit()
  process.close()
  result.output = if fileExists(outFile): readFile(outFile) else: ""

proc failureOf(report: JsonNode; property: string): JsonNode =
  if report.hasKey("failures"):
    for f in report["failures"]:
      if f["property"].getStr() == property: return f
  newJNull()

proc properties(report: JsonNode): seq[string] =
  if report.hasKey("failures"):
    for f in report["failures"]: result.add(f["property"].getStr())

when defined(linux):
  suite "a solve RunQuota could not serve does not blame the recipe":

    test "the gate and the refresh say RunQuota could not serve the solve":
      if findExe("git").len == 0:
        skip("git is not on PATH")
      else:
        let fx = buildFixture()
        defer: removeDir(fx.scratch)

        # ---- (1) the gate -------------------------------------------------
        let refsFile = fx.scratch / "pushed-refs.txt"
        writeFile(refsFile, "refs/heads/main " &
          runGit(fx.gitBin, fx.app, "rev-parse", "HEAD") &
          " refs/heads/main 0000000000000000000000000000000000000000\n")
        let gate = fx.runRepro(["check", "--mode=pre-push",
          "--workspace-root=" & fx.ws, "--current-repo=" & fx.app,
          "--pushed-refs=" & refsFile, "--json"], fx.ws, fx.env)
        checkpoint("gate exit " & $gate.code & ":\n" & gate.output)
        let start = gate.output.find('{')
        let report =
          if start < 0: newJObject()
          else: parseJson(gate.output[start .. ^1])
        check gate.code == 2
        checkpoint("properties: " & $report.properties)
        check "committed_lock_dependency_set_unverified" notin
          report.properties
        let refusal = report.failureOf("gate_runquota_unavailable")
        # Not `require`: the refresh below is checked even when the gate
        # misclassifies, so one run shows every half of the defect.
        check refusal.kind == JObject
        let evidence =
          if refusal.kind == JObject: refusal["evidence"].getStr() else: ""
        let remedy =
          if refusal.kind == JObject: refusal["remediation"].getStr() else: ""
        checkpoint("evidence: " & evidence)
        checkpoint("remediation: " & remedy)
        check "RunQuota could not serve" in evidence
        check "the recipe is not at fault" in evidence
        check ("endpoint=" & fx.socket & " underlying=") in evidence
        # The derivation's error follows: the engine's refusal, naming the
        # runquotad it found rather than asking for one to be built.
        check EngineRefusal in evidence
        check fx.runquotad in evidence
        check "make the recipe readable" notin evidence
        check "could not read the solve of" notin evidence
        check "re-push" in remedy
        # The bypass a push can take: the variable (the gate has no flag).
        check "REPROBUILD_NO_RUNQUOTA=1" in remedy
        check "--no-runquota" notin remedy
        # The explanation is given once, not once per layer that reports it.
        check evidence.count("RunQuota could not serve") == 1
        check "make the recipe readable" notin remedy
        check "lock refresh" notin remedy

        # ---- (2) the refresh ----------------------------------------------
        let refresh = fx.runRepro(["lock", "refresh", fx.app], fx.ws, fx.env)
        checkpoint("refresh exit " & $refresh.code & ":\n" & refresh.output)
        check refresh.code != 0
        check EngineRefusal in refresh.output
        let lead = refresh.output.find("RunQuota could not serve")
        check lead >= 0
        check "the recipe is not at fault" in refresh.output
        check "could not read the solve of" notin refresh.output
        check ("endpoint=" & fx.socket & " underlying=") in refresh.output
        # The engine's record reached the refresh intact.
        check RecordPrefix in refresh.output
        # It LEADS: the explanation comes before the engine's own text.
        check lead >= 0 and lead < refresh.output.find(EngineRefusal)
        check not fileExists(fx.app / "repro.lock")

        # ---- (3) nothing was started ---------------------------------------
        check not lifetimeLockHeld(fx.socket)

        # ---- (4) control: the bypass the remedy names ----------------------
        let bypassEnv = newStringTable(modeCaseSensitive)
        for key, value in fx.env.pairs:
          bypassEnv[key] = value
        bypassEnv["REPROBUILD_NO_RUNQUOTA"] = "1"
        let control = fx.runRepro(["lock", "refresh", fx.app], fx.ws,
          bypassEnv)
        checkpoint("control refresh exit " & $control.code & ":\n" &
          control.output)
        check control.code == 0
else:
  suite "a solve RunQuota could not serve does not blame the recipe":
    test "the gate and the refresh say RunQuota could not serve the solve":
      skip("Linux only: the RunQuota endpoint fixtures read /proc/locks")
