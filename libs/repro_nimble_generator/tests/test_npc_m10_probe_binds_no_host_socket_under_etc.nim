## NPC-M10 verification `test_npc_m10_probe_binds_no_host_socket_under_etc`
## (NPC-AREQ8 step 3, threat model G6).
##
## On an Arch Linux host pacman's keyring agent keeps its Unix sockets in
## `/etc/pacman.d/gnupg`. A probe sandbox that binds the host's `/etc`
## shows them to package code, read-only or not: a read-only bind does not
## stop `connect()`. This test makes those conditions on any Linux host. It
## re-runs its own binary under an outer bubblewrap that lays a throw-away
## overlay over `/etc` (`--overlay-src /etc --tmp-overlay /etc`, the rest
## of the host bound as it is), and that inner run plants the socket,
## world-connectable (`0666`, so the host's file mode is not what keeps the
## probe out) and listening, then probes:
##
## * a benign `.nimble` whose NimScript searches the sandbox for sockets
##   (as the view case of
##   `test_npc_m10_probe_cannot_reach_network_or_write_outside_scratch`
##   does) and tests for the planted socket by name (`test -S`): the probe
##   succeeds, and sees the control socket in its scratch and nothing else;
## * with a socket planted in an entry of `/etc` the probe does bind
##   (`/etc/nim`, Nim's system configuration directory): the probe is
##   refused (`ProbeError`, naming the socket), and no sandbox is started;
## * with a directory there that is searchable but cannot be listed (a
##   socket in it could be reached by a guessed name): refused, naming it.
##
## Positive controls: each planted socket is connected to from the inner
## run before the probe; the sandbox binary is a wrapper that leaves a
## canary when it is started, and the benign probe leaves it, so its
## absence after a refusal means no sandbox ran; the benign probe finds
## the control socket in scratch, by its search and by name, so both can
## see a socket.
##
## And on the host itself: the sandbox's command line binds no `/etc` as a
## whole.
##
## No mocks: the sandbox is the real bubblewrap and the probe the real
## `nimble`. The overlay is not a stand-in for a service: it is the host's
## own `/etc`, with a real listening socket added, which is the condition
## the issue observed. The wrapper around bubblewrap only records that it
## was started and then runs it.
##
## `nimble` is `REPRO_TEST_NIMBLE` when set, else the one on `PATH`; the
## test fails, it does not skip, without it, `nim`, `bwrap` (with overlay
## support) and `find`.
##
## Falsifying mutations: binding `/etc` whole again (adding it back to
## `SystemDirs`) lets the probe see the planted socket and run with a
## socket under `/etc/nim`; dropping the socket walk from `probeArgs` lets
## the probe run with a socket under `/etc/nim`. Each fails the test.

import std/[nativesockets, net, os, strutils, tables, tempfiles, unittest]

import repro_core/ambient_execution
import repro_nimble_generator

const
  ScenarioVar = "NPC_M10_ETC_SCENARIO"
  ReportVar = "NPC_M10_ETC_REPORT"
  GpgSocket = "/etc/pacman.d/gnupg/S.gpg-agent"
  NimConfSocket = "/etc/nim/S.trap"
  UnlistableDir = "/etc/nim/unlistable"
  Header = "version = \"1.0\"\nauthor = \"x\"\ndescription = \"x\"\n" &
    "license = \"MIT\"\n"

proc tool(name: string; env = ""): string =
  result = if env.len > 0: getEnv(env, findExe(name)) else: findExe(name)
  doAssert result.len > 0, name & " is needed by this test" &
    (if env.len > 0: " (set " & env & ")" else: "")
  result = expandFilename(result)

proc onPath(name: string): string =
  ## A tool as `PATH` names it, its link not resolved: a coreutils program
  ## is a link to one binary that reads its name from the link.
  result = findExe(name, followSymlinks = false)
  doAssert result.len > 0, name & " is needed by this test"
  result = absolutePath(result)

proc listening(path: string): Socket =
  ## A Unix socket at ``path``, listening, that anyone may connect to.
  createDir(parentDir(path))
  result = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_IP)
  result.bindUnix(path)
  result.listen()
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpGroupRead,
    fpGroupWrite, fpOthersRead, fpOthersWrite})

proc connectable(path: string): bool =
  let c = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_IP)
  try:
    c.connectUnix(path)
    result = true
  except OSError:
    result = false
  finally:
    c.close()

proc probeConfig(work: string; canary: string): ProbeConfig =
  ## The probe's configuration, its sandbox binary a wrapper that leaves
  ## ``canary`` when it is started.
  let wrapper = work / "bwrap-wrapper"
  writeFile(wrapper, "#!" & tool("sh") & "\n: > " & quoteShell(canary) &
    "\nexec " & quoteShell(tool("bwrap")) & " \"$@\"\n")
  setFilePermissions(wrapper, {fpUserRead, fpUserWrite, fpUserExec})
  ProbeConfig(sandboxBin: wrapper,
    nimbleBin: tool("nimble", "REPRO_TEST_NIMBLE"), nimBin: tool("nim"),
    wallSeconds: 60)

proc inner(scenario: string): Table[string, string] =
  ## The run under the outer overlay: plant, control, probe, and report.
  let work = createTempDir("npc-m10-etc-" & scenario & "-", "")
  let canary = work / "sandbox-started"
  let cfg = probeConfig(work, canary)
  var keep: seq[Socket]
  defer:
    for s in keep: s.close()
  case scenario
  of "reach":
    keep.add listening(GpgSocket)
    result["planted-connectable"] = $connectable(GpgSocket)
    let scratch = work / "scratch"
    createDir(scratch)
    keep.add listening(scratch / "control.sock")
    result["control"] = scratch / "control.sock"
    proc isSocket(path, note: string): string =
      # NimScript that records whether ``path`` is a socket, in HOME/note.
      let to = " > \" & getEnv(\"HOME\") & \"/" & note
      "exec \"" & onPath("test") & " -S " & path & " && echo true" & to &
        " || echo false" & to & "\"\n"
    let view = runProbe(cfg, Header & isSocket(GpgSocket, "planted") &
      isSocket(scratch / "control.sock", "control") &
      "exec \"" & onPath("find") & " / -path /proc -prune -o -path /dev " &
        "-prune -o -path /nix/store -prune -o -type s -print > \" & " &
        "getEnv(\"HOME\") & \"/sockets 2>/dev/null; echo end >> \" & " &
        "getEnv(\"HOME\") & \"/sockets\"\n",
      "view.nimble", scratch)
    result["ok"] = $view.ok
    result["diagnostics"] = view.diagnostics
    let home = scratch / "home"
    for note in ["planted", "control"]:
      result[note & "-seen"] = try: readFile(home / note).strip()
                               except IOError: "unread"
    result["sockets"] = try: readFile(home / "sockets").strip()
                        except IOError: "unread"
  of "refuse-socket", "refuse-unlistable":
    let named =
      if scenario == "refuse-socket":
        keep.add listening(NimConfSocket)
        result["planted-connectable"] = $connectable(NimConfSocket)
        NimConfSocket
      else:
        createDir(UnlistableDir)
        setFilePermissions(UnlistableDir, {fpUserWrite, fpUserExec})
        result["planted-connectable"] = "n/a"
        UnlistableDir
    result["named"] = named
    try:
      let o = runProbe(cfg, Header, "plain.nimble", work / "scratch")
      result["raised"] = "false"
      result["ok"] = $o.ok
      result["diagnostics"] = o.diagnostics
    except ProbeError as e:
      result["raised"] = "true"
      result["message"] = e.msg
  else:
    result["error"] = "unknown scenario " & scenario
  result["sandbox-started"] = $fileExists(canary)

if getEnv(ScenarioVar).len > 0:
  # The inner run: report every outcome as data for the outer test, which
  # is where the checks are.
  var report: Table[string, string]
  try:
    report = inner(getEnv(ScenarioVar))
  except CatchableError as e:
    report["error"] = $e.name & ": " & e.msg
  var text = ""
  for k, v in report: text.add k & "=" & v.escape() & "\n"
  writeFile(getEnv(ReportVar), text)
  quit(0)

proc overlaid(scenario: string): Table[string, string] =
  ## Run ``scenario`` in this binary under an outer bubblewrap that lays a
  ## throw-away overlay over the host's `/etc`, and read its report.
  let dir = createTempDir("npc-m10-etc-report-", "")
  let report = dir / "report"
  let (output, code) = uncontrolledExecArgvEx([tool("bwrap"),
    "--dev-bind", "/", "/", "--overlay-src", "/etc", "--tmp-overlay", "/etc",
    "--setenv", ScenarioVar, scenario, "--setenv", ReportVar, report, "--",
    getAppFilename()])
  checkpoint output
  doAssert code == 0, "the overlay run failed (exit " & $code & "): " & output
  for line in readFile(report).splitLines():
    let eq = line.find('=')
    if eq > 0: result[line[0 ..< eq]] = line[eq + 1 .. ^1].unescape()
  checkpoint $result
  doAssert "error" notin result, result.getOrDefault("error")

suite "NPC-M10: the probe binds no host socket under /etc":

  test "a service socket under the host's /etc is not in the probe's view":
    let r = overlaid("reach")
    check r["planted-connectable"] == "true"
    check r["sandbox-started"] == "true"
    check r["ok"] == "true"
    check r["control-seen"] == "true"
    check r["planted-seen"] == "false"
    check r["sockets"].splitLines() == @[r["control"], "end"]

  test "a socket in a bound /etc entry refuses the probe before any sandbox":
    let r = overlaid("refuse-socket")
    check r["planted-connectable"] == "true"
    check r["raised"] == "true"
    check NimConfSocket in r.getOrDefault("message")
    check "refuses to start" in r.getOrDefault("message")
    check r["sandbox-started"] == "false"

  test "a searchable directory that cannot be listed refuses the probe":
    let r = overlaid("refuse-unlistable")
    check r["raised"] == "true"
    check UnlistableDir in r.getOrDefault("message")
    check r["sandbox-started"] == "false"

  test "the sandbox's command line never binds /etc whole":
    let work = createTempDir("npc-m10-etc-args-", "")
    let args = probeArgs(probeConfig(work, work / "unused"), work / "scratch")
    checkpoint args.join(" ")
    for i in 0 ..< args.len - 1:
      if args[i] in ["--ro-bind", "--bind", "--dev-bind"]:
        check args[i + 1] != "/etc"
