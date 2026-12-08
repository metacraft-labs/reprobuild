## A RunQuota endpoint that REFUSES this process (`EACCES`) is reported by
## the pre-push gate and `repro lock refresh` as RunQuota's failure, with the
## endpoint, the classified error and its cause, never as an unreadable
## recipe or a lock to commit.
##
## Spec: Unified-Locking-And-Hooks.md §13.5, "A solve RunQuota could not
## serve" (amended 2026-12-04, and 2026-12-07 for the auto-start's refusal).
##
## ## The defect this pins
##
## A session started before its user joined the `runquota` group does not
## carry the group, so the host endpoint (`/run/runquota`, 0750) refuses it.
## The refusal comes from `repro`'s AUTO-START, which every dependency-set
## derivation runs before it compiles the recipe's provider, not from the
## engine's session open: the auto-start meets an endpoint that exists and
## cannot be used and refuses to replace it. That refusal carried no
## `[runquota-session-unavailable v1 ...]` record, so the gate refused with
## `committed_lock_dependency_set_unverified` and "make the recipe readable
## ... then commit repro.lock", and the refresh said "could not read the
## solve of <recipe>". The recipe was readable; the same push passed under
## `sg runquota`.
##
## `t_a_solve_runquota_could_not_serve_does_not_blame_the_recipe` covers the
## ENGINE's refusal (auto-start off, nothing at the endpoint); this covers
## the auto-start's, with the auto-start on, as it is by default.
##
## ## What this runs
##
## The real `repro` (`REPROBUILD_REPRO`, default `build/bin/repro`) on the
## one-repo workspace of that test, with a real `runquotad` present
## (`RUNQUOTAD_BIN`) and auto-start left on, against three endpoints that
## refuse this process for real:
##
##   * `stat`: the socket's directory is the test's own at mode 0000, so a
##     `stat(2)` of the socket fails with `EACCES` -- the issue's failing
##     call, a process that may not search `/run/runquota`;
##   * `connect`: a live listener whose socket is mode 0000, so `connect(2)`
##     fails with `EACCES`, under the host endpoint policy naming this
##     test's uid and gid (`t_refused_runquota_endpoint_names_the_group_and_remedy`'s
##     arrangement);
##   * `group`: the issue's exact condition, a directory of this host that
##     only a group this process lacks may search. A non-root test cannot
##     make one, so this case is skipped with that reason on a host that has
##     none.
##
## Asserted for each:
##   1. the gate (`repro check --mode=pre-push --json`) exits 2 with
##      `gate_runquota_unavailable`, not
##      `committed_lock_dependency_set_unverified`; its evidence says RunQuota
##      could not serve the solve and the recipe is not at fault, names
##      `endpoint=<the socket>`, the classified `EACCES (Permission denied)`
##      and its hint; and neither evidence nor remedy says "make the recipe
##      readable", "could not read the solve of" or "commit repro.lock".
##      In the `group` case the hint names the group;
##   2. `repro lock refresh` fails, leads with "RunQuota could not serve",
##      never says "could not read the solve of", never prints the bare
##      `Additional info:` form, carries the record, and writes no lock;
##   3. control: the same refresh with `REPROBUILD_NO_RUNQUOTA=1` (the
##      bypass the remedy names) succeeds, so the refusal is about RunQuota
##      and nothing else in the fixture.
##
## FALSIFIABILITY. Against reprobuild `84fe27afca` (agents, 2026-12-07) the
## gate's property is `committed_lock_dependency_set_unverified` with "make
## the recipe readable", and the refresh says "could not read the solve of".
##
## Test-double policy: NO mocks. Real git and a real origin, the real
## provider compile and engine, the real gate, real sockets and directories
## refusing with real `EACCES`, a real `runquotad` binary.
##
## Skip rule: `git` missing on PATH; the `group` case on a host without a
## suitable directory. Linux only, like the runquota fixtures this uses.

import std/[json, os, osproc, posix, strtabs, strutils, tempfiles, times,
  unittest]

import repro_test_support
import repro_test_support/reasoned_skip

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

const
  RecordPrefix = "[runquota-session-unavailable v1 "
    ## Spelled here rather than imported, so this test compiles against a
    ## tree whose auto-start writes no record, and fails there on its
    ## assertions.
  Classified = "EACCES (Permission denied)"
  BareAdditionalInfo = "Additional info:"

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
  scratch, ws, app, reproBin, gitBin, runquotad: string

proc appRecipe(): string =
  ## A token unique to the run, so no cache can answer the derivation.
  "import repro_project_dsl\n\n" &
    "const solveToken {.used.} = \"" & $getCurrentProcessId() & "-" &
    $epochTime() & "\"\n\n" &
    "package app:\n  build:\n" &
    "    let outDir = fs.ensureDir(path = \"out\", actionId = \"out-dir\")\n" &
    "    defaultTarget(outDir)\n"

proc isolatedEnv(fx: Fixture; socket: string): StringTableRef =
  ## The caller's environment with caches, `TMPDIR` and the repro daemon
  ## made the test's own; `RUNQUOTA_SOCKET` names the refusing endpoint, a
  ## real `runquotad` is present and auto-start stays ON (the default), so
  ## the auto-start is what meets the refusal.
  result = newStringTable(modeCaseSensitive)
  for name, value in envPairs():
    if not name.startsWith("__REPRO_"):
      result[name] = value
  result["REPROBUILD_ACTION_CACHE_ROOT"] = fx.scratch / "action-cache"
  result["XDG_CACHE_HOME"] = fx.scratch / "user-cache"
  createDir(fx.scratch / "tmp")
  result["TMPDIR"] = fx.scratch / "tmp"
  result["REPRO_ACTION_CACHE_SHM"] = "0"
  result["REPRO_DAEMON"] = "off"
  result["RUNQUOTAD_BIN"] = fx.runquotad
  result["REPROBUILD_AUTO_RUNQUOTA"] = "1"
  result["REPROBUILD_NO_RUNQUOTA"] = ""
  result["RUNQUOTA_SOCKET"] = socket
  result["RUNQUOTA_ENDPOINT_OWNER_UID"] = $geteuid()
  result["RUNQUOTA_ENDPOINT_GROUP"] = $getegid()
  for key in ["RUNQUOTA_ENDPOINT_SCOPE", "RUNQUOTA_CLASS", "RUNQUOTA_STRICT",
              "RUNQUOTA_USER_ENDPOINT_DIR"]:
    result.del(key)
  if not result.hasKey("REPRO_NIM_COMPILER") or
      result["REPRO_NIM_COMPILER"].len == 0:
    result["REPRO_NIM_COMPILER"] = findExe("nim", followSymlinks = false)
  if not result.hasKey("REPRO_BOOTSTRAP_CC") or
      result["REPRO_BOOTSTRAP_CC"].len == 0:
    result["REPRO_BOOTSTRAP_CC"] = findExe("cc", followSymlinks = false)

proc buildFixture(label: string): Fixture =
  result.gitBin = findExe("git")
  result.reproBin = getEnv("REPROBUILD_REPRO", reproBinaryPath())
  requireHostBinary(result.reproBin)
  result.runquotad = requireRunQuotaDaemonBin(repoRoot())
  # A short base: the socket path must fit `sun_path` (108 bytes).
  result.scratch = createTempDir("rqref-" & label & "-", "", "/tmp")
  result.ws = result.scratch / "ws"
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

proc runRepro(fx: Fixture; args: openArray[string]; cwd: string;
              env: StringTableRef): tuple[code: int; output: string] =
  ## `repro <args>` with stdout and stderr in one file, stdin closed,
  ## bounded at 15 minutes.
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

proc carriesGid(gid: Gid): bool =
  if getegid() == gid: return true
  let count = getgroups(0, nil)
  if count <= 0: return false
  var groups = newSeq[Gid](int(count))
  let got = getgroups(count, cast[ptr array[0..255, Gid]](addr groups[0]))
  for i in 0 ..< max(int(got), 0):
    if groups[i] == gid: return true

proc groupOnlyDirectoryNotMine(): tuple[path, group: string] =
  ## A directory of this host that only its group may search, owned by
  ## another user, whose group this process does not carry; ("", "") when
  ## the host has none. (`t_refused_runquota_endpoint_names_the_group_and_remedy`
  ## finds its directory the same way.)
  for root in ["/run", "/var/lib", "/var", "/etc"]:
    if not dirExists(root): continue
    for kind, path in walkDir(root):
      if kind != pcDir: continue
      var info: Stat
      if lstat(path.cstring, info) != 0: continue
      let mode = int(info.st_mode) and 0o777
      if (mode and 0o010) == 0 or (mode and 0o001) != 0: continue
      if info.st_uid == geteuid() or carriesGid(info.st_gid): continue
      let entry = getgrgid(info.st_gid)
      if entry == nil or entry.gr_name == nil: continue
      var inner: Stat
      if lstat(cstring(path / "runquotad.sock"), inner) == 0 or
          errno != EACCES:
        continue
      return (path, $entry.gr_name)

proc unsearchableDirSocket(fx: Fixture): string =
  ## A socket path inside a directory of this test's at mode 0000: `stat(2)`
  ## of it fails with `EACCES`, as `/run/runquota/runquotad.sock` does for a
  ## process without the directory's group.
  let dir = fx.scratch / "rq"
  createDir(dir)
  doAssert chmod(dir.cstring, Mode(0)) == 0
  dir / "d.sock"

proc refusingSocket(fx: Fixture): string =
  ## A listening socket at mode 0000 in a 0750 directory of this uid and
  ## gid: `connect(2)` fails with `EACCES` while the listener is alive.
  let dir = fx.scratch / "rq"
  createDir(dir)
  doAssert chmod(dir.cstring, Mode(0o750)) == 0
  result = dir / "d.sock"
  let listener = posix.socket(AF_UNIX, SOCK_STREAM, 0)
  doAssert cint(listener) >= 0
  var address: Sockaddr_un
  address.sun_family = TSa_Family(AF_UNIX)
  doAssert result.len < address.sun_path.len, "socket path too long"
  copyMem(addr address.sun_path[0], result.cstring, result.len)
  doAssert bindSocket(listener, cast[ptr SockAddr](addr address),
    SockLen(sizeof(address))) == 0
  doAssert listen(listener, 16) == 0
  doAssert chmod(result.cstring, Mode(0)) == 0

proc checkRefusalIsRunQuotas(fx: Fixture; socket: string; group = "") =
  let env = fx.isolatedEnv(socket)

  # ---- (1) the gate ---------------------------------------------------
  let refsFile = fx.scratch / "pushed-refs.txt"
  writeFile(refsFile, "refs/heads/main " &
    runGit(fx.gitBin, fx.app, "rev-parse", "HEAD") &
    " refs/heads/main 0000000000000000000000000000000000000000\n")
  let gate = fx.runRepro(["check", "--mode=pre-push",
    "--workspace-root=" & fx.ws, "--current-repo=" & fx.app,
    "--pushed-refs=" & refsFile, "--json"], fx.ws, env)
  checkpoint("gate exit " & $gate.code & ":\n" & gate.output)
  let start = gate.output.find('{')
  let report =
    if start < 0: newJObject()
    else: parseJson(gate.output[start .. ^1])
  check gate.code == 2
  checkpoint("properties: " & $report.properties)
  check "committed_lock_dependency_set_unverified" notin report.properties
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
  check ("endpoint=" & socket & " underlying=") in evidence
  check Classified in evidence
  # The cause: the process lacks what the endpoint admits.
  check "does not carry the group" in evidence
  if group.len > 0:
    check ("does not carry the group `" & group & "`") in evidence
  check BareAdditionalInfo notin evidence
  for text in [evidence, remedy]:
    check "make the recipe readable" notin text
    check "could not read the solve of" notin text
    check "commit repro.lock" notin text
  check "re-push" in remedy
  check "lock refresh" notin remedy
  # The bypass a push can take: the variable (the gate has no flag).
  check "REPROBUILD_NO_RUNQUOTA=1" in remedy
  check "--no-runquota" notin remedy
  # The explanation is given once, not once per layer that reports it.
  check evidence.count("RunQuota could not serve") == 1

  # ---- (2) the refresh ------------------------------------------------
  let refresh = fx.runRepro(["lock", "refresh", fx.app], fx.ws, env)
  checkpoint("refresh exit " & $refresh.code & ":\n" & refresh.output)
  check refresh.code != 0
  check "RunQuota could not serve" in refresh.output
  check "the recipe is not at fault" in refresh.output
  check "could not read the solve of" notin refresh.output
  check BareAdditionalInfo notin refresh.output
  check socket in refresh.output
  check Classified in refresh.output
  check RecordPrefix in refresh.output
  # The bypass a refresh can take: its variable (it has no flag).
  check "REPROBUILD_NO_RUNQUOTA=1" in refresh.output
  check not fileExists(fx.app / "repro.lock")

  # ---- (3) control: the bypass the remedy names ------------------------
  let bypassEnv = newStringTable(modeCaseSensitive)
  for key, value in env.pairs:
    bypassEnv[key] = value
  bypassEnv["REPROBUILD_NO_RUNQUOTA"] = "1"
  let control = fx.runRepro(["lock", "refresh", fx.app], fx.ws, bypassEnv)
  checkpoint("control refresh exit " & $control.code & ":\n" &
    control.output)
  check control.code == 0

proc releaseScratch(fx: Fixture) =
  ## Give the owner its mode back so the scratch tree can be removed.
  discard chmod(cstring(fx.scratch / "rq"), Mode(0o700))
  removeDir(fx.scratch)

when defined(linux):
  suite "a refused RunQuota endpoint does not blame the recipe":

    test "stat: the endpoint's directory refuses a search":
      if findExe("git").len == 0:
        skip("git is not on PATH")
      else:
        let fx = buildFixture("stat")
        defer: fx.releaseScratch()
        fx.checkRefusalIsRunQuotas(fx.unsearchableDirSocket())

    test "connect: the endpoint's socket refuses a connection":
      if findExe("git").len == 0:
        skip("git is not on PATH")
      else:
        let fx = buildFixture("conn")
        defer: fx.releaseScratch()
        fx.checkRefusalIsRunQuotas(fx.refusingSocket())

    test "group: a directory only a group this process lacks may search":
      let found = groupOnlyDirectoryNotMine()
      if findExe("git").len == 0:
        skip("git is not on PATH")
      elif found.path.len == 0:
        skip("this host has no group-only directory owned by another user " &
          "with a group this process lacks, and a non-root test cannot " &
          "make one")
      else:
        let fx = buildFixture("grp")
        defer: removeDir(fx.scratch)
        fx.checkRefusalIsRunQuotas(found.path / "runquotad.sock",
          group = found.group)
else:
  suite "a refused RunQuota endpoint does not blame the recipe":
    test "stat: the endpoint's directory refuses a search":
      skip("Linux only: the RunQuota endpoint fixtures are POSIX sockets")
    test "connect: the endpoint's socket refuses a connection":
      skip("Linux only: the RunQuota endpoint fixtures are POSIX sockets")
    test "group: a directory only a group this process lacks may search":
      skip("Linux only: the RunQuota endpoint fixtures are POSIX sockets")
