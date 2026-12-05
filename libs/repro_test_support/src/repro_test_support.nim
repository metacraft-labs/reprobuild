## Shared, portable test helpers used by repository-level Nim tests.
##
## Many tests need to invoke ``repro``/``repro-daemon`` etc. with a
## specific working directory, a specific subprocess environment, and
## then assert against the merged stdout+stderr output. Each test had
## historically grown its own copy of:
##
##   proc shellCommand(args, env): string =
##     for (n,v) in env: parts.add(n & "=" & q(v))
##     for arg in args: parts.add(q(arg))
##     parts.join(" ")
##   proc runShell(command): (code, output) =
##     execCmdEx(command)
##
## That shape works under ``/bin/sh`` on POSIX (which honours the
## ``VAR=value cmd`` prefix syntax) but FAILS under Windows
## ``cmd.exe /c``: ``set`` cannot chain via ``&&`` through
## ``execCmdEx`` because Nim doesn't actually wrap the command in
## ``cmd.exe`` — it hands the whole string to ``CreateProcessW`` as
## the literal program name. The fix is structural: use
## ``startProcess(args = ..., env = ...)`` which sets per-child env
## vars through the OS env block directly, no shell required.
##
## All exported procs are deliberately tiny — they exist so each test
## file can do
##
##   import repro_test_support
##
## without duplicating the boilerplate; the behaviour is identical
## across Linux, macOS, and Windows.

import std/[os, osproc, streams, strtabs, strutils, times, unittest]

from repro_core/paths import extendedPath, runquotaEndpointPath
from repro_core/git_separated import gitRunSeparated
import repro_core/process_env

# A test binary refuses to start under a foreign dynamic-loader preload: one
# beside the monitor shim turns every monitored edge into a monitor loss, and
# every cache assertion then fails without naming it
# (`foreign_preload_guard`). Imported before the other test-support modules,
# so the refusal comes before their initialisation.
import repro_test_support/foreign_preload_guard
export foreign_preload_guard

# A test chooses its own binary-cache route: importing this module removes
# the caller's cache variables from the process environment and sets
# `REPRO_CACHE_DISABLE=1`, so every child a fixture starts inherits that
# route rather than a publisher shell's (`binary_cache_route`).
import repro_test_support/binary_cache_route
export binary_cache_route

# The fake-registry-hive seam (`registryRootEnv`), kept in its own module so
# `home_apply_guard` shares it without importing this one.
import repro_test_support/registry_isolation
export registry_isolation

# Reading a child's output while the test waits on something else.
import repro_test_support/output_drain
export output_drain

# Narrow, named import: ``runquota_ipc`` is RunQuota's own endpoint-trust
# module, and ``runquotaRendezvousDir`` below delegates the "where may a
# socket live" rule to it rather than keeping a second copy of the mode.
# Named symbols only — a wildcard import would drag ``connect``/``close``
# over ``std/net`` spellings a test file may also be using.
from runquota_ipc import ensureEndpointDir, unixEndpoint

when defined(windows):
  import std/winlean
else:
  import std/posix
  # Short, collision-free fallback rendezvous names for over-long scratch
  # roots; see ``runquotaRendezvousDir``.
  import std/sha1
  from repro_test_support/process_fixtures import releaseDirAtProcessExit

type
  LoopbackSshLogin = object
    ## Outcome of the loopback-SSH login-shell capability probe.
    ## Deliberately NOT exported: the only supported way to consult it is
    ## ``requireLoopbackSshLogin``, which fails closed. An exported
    ## boolean predicate invites the ``if not available(): skip()`` shape
    ## that started this — and ``skip()`` does not return (the stdlib
    ## docstring says verbatim "The test code is still executed"), so the
    ## guarded body ran anyway and hard-failed with sshd's opaque
    ## "This account is currently not available".
    available: bool
    user: string
    shell: string

proc loopbackSshLogin(): LoopbackSshLogin =
  ## OpenSSH executes remote commands through the account's passwd shell.
  ## Self-hosted service accounts commonly use nologin/false, which makes a
  ## loopback sshd accept authentication but reject every command.
  result = LoopbackSshLogin(available: true, user: "", shell: "")
  when defined(posix):
    result.user = getEnv("USER")
    if result.user.len == 0:
      return
    let probe = execCmdEx("getent passwd " & quoteShell(result.user))
    if probe.exitCode != 0:
      return
    let fields = probe.output.strip().split(':')
    if fields.len < 7:
      return
    result.shell = fields[^1].strip()
    result.available = not (result.shell.endsWith("/nologin") or
      result.shell.endsWith("/false"))

proc requireLoopbackSshLogin*(gate: string) =
  ## Fail-closed preflight for the gates that drive a REAL user-owned
  ## loopback ``sshd`` (M71 phases C/D/E).
  ##
  ## A usable login shell is a HARD PREREQUISITE of these gates, in the
  ## same class as ``ssh`` / ``sshd`` / ``ssh-keygen`` being installed —
  ## which the same tests already treat as ``doAssert false`` blockers.
  ## The subject under test IS the SSH transport (bundle streaming,
  ## remote activation, ``enable --host --now``); there is no residual
  ## assertion worth making once the transport cannot run, so degrading
  ## to a partial run would be a green light over an unexercised gate.
  ##
  ## It therefore reports a deterministic FAILURE, never a skip: M0's
  ## exit gate requires a full-suite run with zero skips, so a
  ## ``[SKIPPED]`` is itself a gate failure. The message names the
  ## account, its shell, and the remedy, so the failure is actionable
  ## from the CI log alone instead of surfacing as sshd's opaque
  ## "This account is currently not available" 6 seconds into a probe
  ## loop.
  let probe = loopbackSshLogin()
  if probe.available:
    return
  doAssert false,
    gate & " blocker: this gate drives a real user-owned loopback sshd, " &
    "and OpenSSH runs every remote command through the account's passwd " &
    "login shell. Account '" & probe.user & "' has login shell '" &
    probe.shell & "', so sshd authenticates the connection and then " &
    "rejects every command with \"This account is currently not " &
    "available\".\n" &
    "  This is an environment defect, and it is deliberately NOT " &
    "skippable: M0's exit gate requires a full-suite run with zero " &
    "skips, so the gate fails hard rather than reporting a green or " &
    "skipped result over an SSH transport that never ran.\n" &
    "  Remedy: run the suite as an account with a real login shell, or " &
    "give this one a shell (e.g. `usermod -s /bin/sh " & probe.user &
    "`). Note the probe keys off $USER, so $USER must name the account " &
    "the suite actually runs as."

const
  isNixSupported* = defined(linux) or defined(macosx)
    ## True on platforms where `nix` / `nix build` is a realistic
    ## option for hermetic tool provisioning. The constant exists so
    ## tests can gate Nix-dependent fixtures at COMPILE time, e.g.
    ##   when isNixSupported:
    ##     proc requireFish(): string = ...
    ##     test "e2e_fish_hook":
    ##       discard requireFish()
    ## On Windows the test body is excluded from the binary entirely;
    ## the suite still compiles and the unrelated tests run. The
    ## previous pattern (`findExe("nix")` runtime probe) was both
    ## brittle (a stale `nix` shim on PATH hung the test) and led to
    ## test bodies that pretended to be portable when their
    ## production code was not. A single named constant lets the
    ## intent stay visible at every gate site and makes it
    ## trivial to grep for "everything that needs Nix".

  isIoMonitorSupported* = defined(linux) or defined(macosx) or defined(windows)
    ## True on platforms where the dev-env tests can wire in
    ## ``repro internal io monitor`` and the monitor shim end-to-end.
    ##
    ## Windows uses an IAT-patching DLL injected via
    ## ``CreateProcess(CREATE_SUSPENDED)`` + ``CreateRemoteThread``
    ## (see ``io-mon: io_mon/shim/windows_interpose.nim``).
    ## The shim depends on ct_interpose's ``hook_registry`` —
    ## The shim is graph-built by ``scripts/build_apps.sh`` / ``repro build
    ## test``; tests assert that artifact exists instead of compiling monitor
    ## components at runtime.

  ioMonitorCliArgs* = @["internal", "io", "monitor"]
    ## Subcommand selector used when tests invoke the consolidated ``repro``
    ## binary as the io-monitor driver.


type
  CmdSpec* = object
    ## Bundle of the program path, its argv, and any per-invocation
    ## env-var overrides. ``shellCommand`` returns this so call sites
    ## like ``requireSuccess(shellCommand(args, env), cwd)`` keep
    ## reading the same way they used to; only the underlying type
    ## changes from ``string`` (a shell command line) to ``CmdSpec``
    ## (a structured argv+env record).
    args*: seq[string]
    env*: seq[tuple[name, value: string]]

  CmdResult* = tuple[code: int; output: string]

proc shellCommand*(args: openArray[string];
                   env: openArray[tuple[name, value: string]] = []): CmdSpec =
  ## Bundle argv + env-var overrides into a ``CmdSpec``. The legacy
  ## name is retained so callers don't have to rename — the type
  ## change does the heavy lifting.
  result.args = @args
  result.env = @env

proc cmdEnvTable*(cmd: CmdSpec; inherited: openArray[(string, string)];
                  caseInsensitive = HostEnvNamesAreCaseInsensitive):
    StringTableRef =
  ## ``inherited`` overlaid with ``cmd.env``: the environment ``runShell`` and
  ## ``runShellSplit`` start the child with. Built with the host's name
  ## semantics (``repro_core/process_env``): on Windows an override of
  ## ``PATH`` must replace the inherited ``Path``, not sit beside it, or the
  ## child gets both and may resolve programs through the inherited one.
  result = envTableFrom(inherited, caseInsensitive)
  for entry in cmd.env:
    result[entry.name] = entry.value

proc cmdEnvTable*(cmd: CmdSpec): StringTableRef =
  ## ``cmdEnvTable`` over this process's environment.
  var inherited: seq[(string, string)]
  for k, v in envPairs():
    inherited.add((k, v))
  cmdEnvTable(cmd, inherited)

const runShellTimedOutCode* = -2
  ## ``runShell``'s exit code when ``timeoutMs`` expired and the child was
  ## terminated. Distinct from ``-1`` (``peekExitCode``'s "still running").

proc runShell*(cmd: CmdSpec; cwd = getCurrentDir();
               timeoutMs = 0): CmdResult =
  ## Invoke ``cmd.args[0]`` with ``cmd.args[1..^1]`` under ``cwd``,
  ## merging stderr into stdout (the pre-refactor behaviour of
  ## ``execCmdEx`` with ``poStdErrToStdOut``).
  ##
  ## The subprocess inherits the parent environment, overlaid with
  ## ``cmd.env`` — matching the per-invocation override semantics
  ## the old ``VAR=value cmd`` shell prefix provided.
  ##
  ## ``timeoutMs > 0`` bounds the wait: past it the child is terminated and
  ## the result carries ``runShellTimedOutCode`` plus whatever output had
  ## arrived. For a test whose regression IS a hang, so that the regression
  ## fails the case instead of wedging the suite.
  if cmd.args.len == 0:
    raise newException(ValueError, "shellCommand returned an empty argv")
  let envTable = cmdEnvTable(cmd)
  # ``poUsePath`` makes ``startProcess`` resolve ``cmd.args[0]`` against
  # the inherited (and overlay-modified) ``PATH``. Without it the
  # subprocess receives the unresolved command name as ``argv[0]``,
  # ``execv`` fails with ``ENOENT``, and the OSError shows up as
  # ``Could not find command: 'git'`` etc. — exactly the regression the
  # post-test-support-sweep suite exhibited on Linux.
  let process = startProcess(cmd.args[0],
    workingDir = cwd,
    args = cmd.args[1..^1],
    env = envTable,
    options = {poStdErrToStdOut, poUsePath})
  defer: process.close()
  let deadline =
    if timeoutMs > 0: epochTime() + float(timeoutMs) / 1000.0
    else: 0.0
  proc timedOut(): bool =
    deadline > 0.0 and epochTime() >= deadline
  proc giveUp(res: var CmdResult) =
    try: process.terminate()
    except CatchableError, OSError: discard
    discard process.waitForExit(5_000)
    res.code = runShellTimedOutCode
    res.output.add("\n[runShell: timed out after " & $timeoutMs &
      "ms; child terminated]\n")
  # Three interacting Nim 2.2.x pitfalls force this hand-rolled loop:
  #
  # (a) ``stream.readAll`` breaks the read loop the FIRST time
  #     ``readData`` returns fewer than the 1 KiB buffer's worth — fine
  #     for seekable file streams, catastrophic for pipes. On Windows
  #     each child write arrives as its own ReadFile completion, so the
  #     first short read aborts and everything after the child's first
  #     stdout line is dropped.
  #
  # (b) Tests that invoke ``repro build --daemon=require`` (or
  #     ``--daemon=auto`` with no running daemon) trigger
  #     ``startUserDaemon`` inside the child. Even with ``poDaemon`` the
  #     daemon grandchild inherits the child's stdout pipe handle on
  #     Windows (CreateProcess with bInheritHandles=TRUE inherits ALL
  #     inheritable handles in the calling process, including the
  #     child's stdout WRITE end). A naive drain loop that waits for
  #     the pipe to close hangs forever because the daemon stays alive
  #     after the test child exits.
  #
  # (c) ``ReadFile`` on a Windows pipe is blocking. ``readLine`` /
  #     ``readAll`` therefore wait indefinitely once the pipe has no
  #     data but its handle is still held by the daemon grandchild.
  #     ``execCmdEx`` itself hangs in this exact scenario.
  #
  # Cut through all three with the classic ``PeekNamedPipe`` poll:
  # only ``ReadFile`` when ``PeekNamedPipe`` reports bytes available,
  # otherwise check whether the IMMEDIATE child has exited and bail.
  # The pipe-handle-still-open-via-grandchild becomes a non-issue —
  # once the child's exit code materialises we walk away, leaving the
  # daemon to its independent lifecycle.
  when defined(windows):
    const PollSleepMs = 25
    let outHandle = Handle(process.outputHandle)
    var buf {.noinit.}: array[4096, char]
    while true:
      var bytesAvail: int32 = 0
      let peeked = peekNamedPipe(outHandle, lpTotalBytesAvail = addr bytesAvail)
      if not peeked:
        result.code = process.peekExitCode()
        if result.code != -1:
          break
        if timedOut():
          giveUp(result)
          break
        sleep(PollSleepMs)
        continue
      if bytesAvail == 0:
        result.code = process.peekExitCode()
        if result.code != -1:
          break
        if timedOut():
          giveUp(result)
          break
        sleep(PollSleepMs)
        continue
      var bytesRead: int32 = 0
      let toRead = min(int(bytesAvail), buf.len).int32
      let ok = readFile(outHandle, addr buf[0], toRead, addr bytesRead, nil)
      if ok == 0 or bytesRead == 0:
        result.code = process.peekExitCode()
        if result.code != -1:
          break
        sleep(PollSleepMs)
        continue
      let prev = result.output.len
      result.output.setLen(prev + bytesRead)
      copyMem(addr result.output[prev], addr buf[0], bytesRead)
  else:
    # POSIX mirror of the Windows ``PeekNamedPipe`` strategy documented in
    # (b)/(c) above, and for the SAME reason. A daemon grandchild — spawned
    # by ``repro build`` / ``repro watch`` in default daemon mode via
    # ``startUserDaemon`` — inherits the immediate child's stdout WRITE end
    # (``fork`` duplicates every open fd; the daemon's own ``poDaemon``-style
    # detach redirects its logging to a file but the inherited pipe fd stays
    # open). A blocking ``readLine``/``readAll`` then waits for an EOF that
    # never arrives, because the build child has long exited while the daemon
    # keeps the pipe's write end alive — hanging the test forever. This was
    # latent until the daemon control-plane suite first ran on macOS.
    #
    # Read NON-BLOCKING instead: drain whatever the child wrote, and once the
    # IMMEDIATE child has exited and the pipe yields no more buffered bytes,
    # stop — leaving the daemon to its independent lifecycle exactly as the
    # Windows branch does. The test's own ``stopDaemon`` defer reaps it.
    const PollSleepMs = 25
    let fd = cint(process.outputHandle)
    let prevFlags = fcntl(fd, F_GETFL)
    if prevFlags != -1:
      discard fcntl(fd, F_SETFL, prevFlags or O_NONBLOCK)
    # Drain every byte currently readable without blocking, appending to
    # ``sink``; returns true on a genuine EOF (all write ends closed), false
    # once the pipe would block. ``sink`` is an explicit ``var`` parameter so
    # the nested proc's own (bool) ``result`` does not shadow ``CmdResult``.
    proc drainAvailable(fd: cint; sink: var string): bool =
      var buf {.noinit.}: array[4096, char]
      while true:
        let n = read(fd, addr buf[0], buf.len)
        if n > 0:
          let prev = sink.len
          sink.setLen(prev + n)
          copyMem(addr sink[prev], addr buf[0], n)
        elif n == 0:
          return true
        else:
          if errno == EINTR:
            continue
          # EAGAIN/EWOULDBLOCK (no data right now) or an unexpected error:
          # either way there is nothing more to read this pass.
          return false
    result.code = -1
    while true:
      if drainAvailable(fd, result.output):
        # Genuine EOF: every write end (including any grandchild's) closed.
        result.code = process.peekExitCode()
        if result.code == -1:
          result.code = process.waitForExit()
        break
      # Pipe would block. If the immediate child is gone, do one final drain
      # to collect bytes that raced in just before it exited, then walk away
      # without waiting for the grandchild-held write end to close.
      result.code = process.peekExitCode()
      if result.code != -1:
        discard drainAvailable(fd, result.output)
        break
      if timedOut():
        giveUp(result)
        break
      sleep(PollSleepMs)

type
  CmdSplitResult* = tuple[code: int; stdout, stderr: string]
    ## ``runShellSplit``'s result: the child's two streams, kept apart.

proc runProgramSplit*(program: string; args: openArray[string];
                      cwd = getCurrentDir(); env: StringTableRef = nil;
                      timeoutMs = 0): CmdSplitResult =
  ## Run ``program`` with stdout and stderr captured SEPARATELY. ``env`` is
  ## the child's COMPLETE environment (``nil`` inherits this process's), so
  ## a caller can also remove variables — which ``runShellSplit``'s overlay
  ## cannot.
  ##
  ## Use it whenever the command's stdout is a machine-read artifact — a
  ## script a shell ``eval``s (``repro dev-env export``, the direnv hook
  ## helpers, ``repro shell --print-env``), JSON, or a value a test compares
  ## byte for byte — and stderr is the command's human channel (progress,
  ## warnings, the activation announcement). Merging the two, as
  ## ``runShell`` does, makes every diagnostic the CLI is ENTITLED to write
  ## on stderr look like a corrupted script.
  ##
  ## Both pipes are drained concurrently by the same non-blocking poll
  ## ``runShell`` uses (see the notes there for why it is a poll and why it
  ## walks away once the immediate child has exited), so neither stream can
  ## fill its pipe buffer and wedge the child while the other is read.
  let process = startProcess(program,
    workingDir = cwd,
    args = @args,
    env = env,
    options = {poUsePath})
  defer: process.close()
  let deadline =
    if timeoutMs > 0: epochTime() + float(timeoutMs) / 1000.0
    else: 0.0
  const PollSleepMs = 25
  var sinks: array[2, string]
  when defined(windows):
    let handles = [Handle(process.outputHandle), Handle(process.errorHandle)]
    proc drainAvailable(h: Handle; sink: var string): bool =
      ## Read what is buffered right now; true if any byte arrived.
      var buf {.noinit.}: array[4096, char]
      while true:
        var bytesAvail: int32 = 0
        if not peekNamedPipe(h, lpTotalBytesAvail = addr bytesAvail) or
            bytesAvail == 0:
          return
        var bytesRead: int32 = 0
        let toRead = min(int(bytesAvail), buf.len).int32
        if readFile(h, addr buf[0], toRead, addr bytesRead, nil) == 0 or
            bytesRead == 0:
          return
        let prev = sink.len
        sink.setLen(prev + bytesRead)
        copyMem(addr sink[prev], addr buf[0], bytesRead)
        result = true
    result.code = -1
    while true:
      var progressed = false
      for i in 0 .. 1:
        if drainAvailable(handles[i], sinks[i]):
          progressed = true
      if progressed:
        continue
      result.code = process.peekExitCode()
      if result.code != -1:
        for i in 0 .. 1:
          discard drainAvailable(handles[i], sinks[i])
        break
      if deadline > 0.0 and epochTime() >= deadline:
        try: process.terminate()
        except CatchableError, OSError: discard
        discard process.waitForExit(5_000)
        result.code = runShellTimedOutCode
        break
      sleep(PollSleepMs)
  else:
    let fds = [cint(process.outputHandle), cint(process.errorHandle)]
    for fd in fds:
      let prevFlags = fcntl(fd, F_GETFL)
      if prevFlags != -1:
        discard fcntl(fd, F_SETFL, prevFlags or O_NONBLOCK)
    proc drainAvailable(fd: cint; sink: var string): bool =
      ## Drain what is readable without blocking; true on a genuine EOF.
      var buf {.noinit.}: array[4096, char]
      while true:
        let n = read(fd, addr buf[0], buf.len)
        if n > 0:
          let prev = sink.len
          sink.setLen(prev + n)
          copyMem(addr sink[prev], addr buf[0], n)
        elif n == 0:
          return true
        else:
          if errno == EINTR:
            continue
          return false
    var eof = [false, false]
    result.code = -1
    while true:
      for i in 0 .. 1:
        if not eof[i]:
          eof[i] = drainAvailable(fds[i], sinks[i])
      if eof[0] and eof[1]:
        result.code = process.peekExitCode()
        if result.code == -1:
          result.code = process.waitForExit()
        break
      result.code = process.peekExitCode()
      if result.code != -1:
        for i in 0 .. 1:
          if not eof[i]:
            discard drainAvailable(fds[i], sinks[i])
        break
      if deadline > 0.0 and epochTime() >= deadline:
        try: process.terminate()
        except CatchableError, OSError: discard
        discard process.waitForExit(5_000)
        result.code = runShellTimedOutCode
        break
      sleep(PollSleepMs)
  result.stdout = sinks[0]
  result.stderr = sinks[1]

proc runShellSplit*(cmd: CmdSpec; cwd = getCurrentDir();
                    timeoutMs = 0): CmdSplitResult =
  ## ``runShell`` with stdout and stderr captured SEPARATELY; see
  ## ``runProgramSplit`` for when that is required.
  if cmd.args.len == 0:
    raise newException(ValueError, "shellCommand returned an empty argv")
  let envTable = cmdEnvTable(cmd)
  runProgramSplit(cmd.args[0], cmd.args[1..^1], cwd, envTable, timeoutMs)

proc requireSuccess*(cmd: CmdSpec; cwd = getCurrentDir()): string =
  ## Run ``cmd`` and assert exit-code 0. Returns the merged output so
  ## callers can keep chaining ``.contains("...")`` checks.
  let res = runShell(cmd, cwd)
  if res.code != 0:
    checkpoint(res.output)
  check res.code == 0
  res.output

proc requireFailure*(cmd: CmdSpec; cwd = getCurrentDir()): string =
  ## Mirror of ``requireSuccess`` for the negative-path callers that
  ## previously checked ``res.code != 0`` themselves.
  let res = runShell(cmd, cwd)
  if res.code == 0:
    checkpoint(res.output)
  check res.code != 0
  res.output

proc testCaseScratchSlug*(): string =
  ## Suffix that makes a test binary's scratch directory private to the
  ## process executing ONE test case.
  ##
  ## Under the binary-runner protocol a test binary is executed once per
  ## case (``<binary> --run "<suite>::<test>"``), so sibling cases of the
  ## same binary run as CONCURRENT processes. A scratch path baked in as
  ## a module-level constant is therefore shared mutable state across
  ## processes: the suite-level reset performed by one case deletes the
  ## fixture another case is part-way through using. That is not a
  ## hypothetical — it is what made ``t_adapter_chain``,
  ## ``t_integration_apply_lock_serializes`` and
  ## ``t_integration_pointer_envelope_and_history_enumeration`` fail the
  ## moment the suite gained per-case granularity, and each of them
  ## reproduces standalone at ``--threads=8`` and passes at
  ## ``--threads=1``.
  ##
  ## Keying on the ``--run`` name rather than on the pid is deliberate:
  ## it keeps the set of scratch directories BOUNDED (one per case, not
  ## one per execution) and stable across runs, so the tree does not
  ## grow without limit and a failed run's fixture is still there to
  ## inspect. Whole-binary execution — one process, cases strictly
  ## sequential — keeps the single shared directory it always had.
  ##
  ## The full case name is hashed rather than embedded so the result
  ## stays a short, filesystem-legal, collision-free component
  ## regardless of how long or how punctuated the suite/test names are.
  var runName = ""
  var i = 1
  while i <= paramCount():
    let p = paramStr(i)
    if p == "--run" and i < paramCount():
      runName = paramStr(i + 1)
      break
    elif p.startsWith("--run="):
      runName = p["--run=".len .. ^1]
      break
    inc i
  if runName.len == 0:
    return "whole"
  var h: uint32 = 2166136261'u32
  for c in runName:
    h = h xor uint32(ord(c))
    h = h * 16777619'u32
  "case-" & toHex(h, 8).toLowerAscii

proc testScratchSlug*(): string =
  ## ``testCaseScratchSlug`` qualified by the executable's name, for a scratch
  ## path that a HELPER MODULE hands out to several test binaries.
  ##
  ## The case slug is private within one binary, but a fixture helper
  ## imported by several binaries (``hcr-linux-rbhcr/m8_fixture.nim`` builds
  ## ``hcr_lx_m8_target`` for each of them) is shared ACROSS binaries too,
  ## and the suite runs those binaries concurrently: one relinks the target
  ## while another is executing it. Hashing the binary's name in with the
  ## case keeps the set bounded and stable (one directory per binary and
  ## case) while making it private to the one process that runs that case.
  ##
  ## Short on purpose -- ``p-`` and eight hex digits, like the case slug --
  ## because these directories hold Unix sockets, and ``sun_path`` allows
  ## 107 bytes for the WHOLE path.
  let caseSlug = testCaseScratchSlug()
  var h: uint32 = 2166136261'u32
  for c in getAppFilename().extractFilename.changeFileExt("") & "|" &
      caseSlug:
    h = h xor uint32(ord(c))
    h = h * 16777619'u32
  "p-" & toHex(h, 8).toLowerAscii

proc isTransientDirectoryNotEmpty(e: ref OSError): bool =
  ## Nim's OSError does not expose the failing errno portably. Keep this
  ## deliberately narrow: retry only the two cleanup races the full suite has
  ## observed, and re-raise every other cleanup failure.
  ##
  ## - ENOTEMPTY: a background writer added an entry after the walk listed
  ##   the directory.
  ## - ENOENT: a background writer removed an entry after the walk listed it
  ##   (a detached post-commit cache push renaming its pack temporaries away,
  ##   in `t_post_commit_publishes_evidence_and_excludes_from_cache_push`), so
  ##   removing that entry fails although the tree is going away anyway.
  let msg = e.msg.toLowerAscii()
  msg.contains("directory not empty") or
    msg.contains("directory is not empty") or
    msg.contains("no such file or directory")

const WindowsErrorPathNotFound* = 3'i32
  ## ERROR_PATH_NOT_FOUND, https://learn.microsoft.com/windows/win32/debug/system-error-codes--0-499-

proc isWindowsPathNotFound*(errorCode: int32; message: string): bool =
  ## True for the Windows failure that `RemoveDirectory`/`FindFirstFileW` report
  ## when a path inside the tree is longer than `MAX_PATH` and was not given the
  ## `\\?\` prefix: "The system cannot find the path specified". It is the
  ## second face of the long-path problem `removeDirEventually` documents (the
  ## first is ENOTEMPTY), and no amount of waiting clears it either. The code is
  ## compared first because the message is localised.
  errorCode == WindowsErrorPathNotFound or
    message.toLowerAscii().contains("cannot find the path specified")

proc removeDirEventually*(path: string; attempts = 25; sleepMs = 40) =
  ## Remove a test scratch directory, tolerating only transient ENOTEMPTY and
  ## ENOENT (an entry a background writer added or removed mid-walk).
  ##
  ## Some production paths briefly leave background filesystem activity in
  ## `.repro` / `.git` trees after all test assertions have passed. A plain
  ## `removeDir` can lose that race and fail with "Directory not empty". This
  ## helper gives that narrow condition a bounded chance to settle, then
  ## re-raises the final OSError so cleanup regressions stay visible.
  ##
  ## ENOTEMPTY on Windows has a SECOND cause that no amount of waiting fixes,
  ## and the two are indistinguishable from the error alone. `removeDir` walks
  ## with `FindFirstFileW`, which without the `\\?\` prefix cannot enumerate
  ## entries whose full path exceeds `MAX_PATH` (260). Such entries are not
  ## reported as an error — they are simply not yielded, so the walk deletes
  ## nothing, and the following `RemoveDirectory` fails on a directory the
  ## walk believed was empty. A workspace fork writes engine action-cache
  ## records at `…/hot-records/0-1-<64 hex>.rbar/<64 hex>.rec`, which is ~277
  ## characters under a `%TEMP%` fixture root — past the limit — so every fork
  ## test failed teardown on a host without `LongPathsEnabled` while its
  ## assertions had all passed. Retrying the extended-length form is what
  ## actually clears it, so a persistent ENOTEMPTY escalates to that before
  ## the error is allowed to stand.
  if path.len == 0 or not dirExists(path):
    return
  var last: ref OSError
  for attempt in 0 ..< attempts:
    try:
      removeDir(path)
      return
    except OSError as e:
      # ERROR_PATH_NOT_FOUND on a tree that still exists is the over-MAX_PATH
      # symptom: waiting cannot clear it, so go straight to the extended-length
      # form below instead of re-raising (a Windows runner without
      # LongPathsEnabled failed t_compiler_args_transport's teardown this way,
      # on nim 2.2.10's dist/nimble/tests tree, after every assertion passed).
      let longPathSymptom = when defined(windows):
          isWindowsPathNotFound(e.errorCode, e.msg) and dirExists(path)
        else:
          false
      if not longPathSymptom and not isTransientDirectoryNotEmpty(e):
        raise
      if not dirExists(path):
        return
      last = e
      if longPathSymptom:
        break
      if attempt + 1 < attempts:
        sleep(sleepMs)
  # Waiting did not help: try the long-path form before giving up. Kept as an
  # escalation rather than the default so the ordinary path stays exercised.
  when defined(windows):
    try:
      removeDir(extendedPath(path))
      return
    except OSError:
      discard
    if not dirExists(path):
      return
  if last != nil:
    raise last

proc fileUrl*(path: string): string =
  ## Build an RFC 8089 ``file://`` URL for a fixture path that is then
  ## interpolated into a TOML basic string (a manifest, lock, project
  ## file, etc.) AND/OR passed to ``git clone`` as a remote.
  ##
  ## On POSIX, ``path`` already starts with ``/`` so a plain
  ## ``"file://" & path`` already yields the canonical three-slash form
  ## ``file:///abs/path``. On Windows ``path`` looks like ``C:\Users\...``
  ## and the same concatenation produces ``file://C:\Users\...`` — which
  ## is doubly wrong:
  ##
  ## - RFC 8089 requires three slashes plus forward separators
  ##   (``file:///C:/Users/...``); a two-slash form reads ``C:`` as the
  ##   authority component.
  ## - More damaging in practice: a TOML basic string interprets ``\U``
  ##   as the start of an 8-hex-digit Unicode escape and ``\u`` as a
  ##   4-hex-digit one. ``\Users`` is an invalid escape, so the strict
  ##   reader rejects every workspace.toml / projects/*.toml fixture
  ##   that was assembled with the raw concatenation. The toml-
  ##   serialization library raises with an empty message in this case,
  ##   making the failure mode opaque on Linux-reviewed tests when they
  ##   run on a Windows host.
  ##
  ## The helper normalises both: forward slashes (TOML-safe + RFC-correct)
  ## and the explicit three-slash prefix on Windows. ``git`` accepts the
  ## normalised form on every supported host, so callers that previously
  ## passed ``"file://" & path`` straight to ``git clone`` keep working.
  when defined(windows):
    "file:///" & path.replace('\\', '/')
  else:
    "file://" & path

proc tomlBasicString*(value: string): string =
  ## ``value`` spelled as the BODY of a TOML basic string (``"..."``).
  ##
  ## The sibling of ``fileUrl`` for values that are NOT URLs: a native
  ## filesystem path written into a fixture manifest (``program = "..."``,
  ## ``local_path = "..."``), or an expected value asserted against TOML that
  ## reprobuild itself wrote.
  ##
  ## On POSIX this is the identity for every path a test produces, which is
  ## exactly why the omission is invisible there. On Windows a path is
  ## ``C:\Users\...`` and a lone ``\`` is not legal inside a basic string —
  ## ``\U`` starts an 8-hex-digit Unicode escape, ``\b`` / ``\t`` / ``\n`` are
  ## control escapes, and anything else is a hard parse error which the
  ## toml-serialization library reports with an EMPTY message.
  ##
  ## Matches what reprobuild's own writers emit (``repro_lock.tomlEscape``,
  ## ``develop_overrides.tomlEscape``, ``workspace_branch.tomlEscape``), so it
  ## is equally the right spelling for an assertion of the form
  ## ``check ("url = \"" & tomlBasicString(u) & "\"") in lockBody``.
  ##
  ## The alternative the reader's own diagnostic offers — a TOML LITERAL
  ## string ``'...'`` — is not used here because a literal string cannot
  ## express a value containing ``'`` and gives no escape hatch.
  result = newStringOfCap(value.len + 8)
  for ch in value:
    case ch
    of '\\': result.add("\\\\")
    of '"': result.add("\\\"")
    of '\n': result.add("\\n")
    of '\r': result.add("\\r")
    of '\t': result.add("\\t")
    of '\b': result.add("\\b")
    of '\f': result.add("\\f")
    else: result.add(ch)

proc daemonSocketEndpoint*(name: string): string =
  ## Portable per-test endpoint name. AF_UNIX socket paths are picked
  ## under ``/tmp`` on POSIX; on Windows the equivalent name lives in
  ## the kernel-managed named-pipe namespace.
  when defined(windows):
    r"\\.\pipe\" & name.replace('\\', '_').replace('/', '_')
  else:
    "/tmp" / (name & ".sock")

proc selectTestOwnedEndpointScope() =
  ## THE ENDPOINT IS THE TEST'S OWN, SO ITS POLICY IS ``private``. A daemon
  ## the test starts in a directory the test user owns is, by the spec's
  ## "Explicit private POSIX rendezvous", a ``RUNQUOTA_ENDPOINT_SCOPE=
  ## private`` endpoint. Under the host scope that endpoint is judged
  ## against the ``runquota`` account's uid on a host that has one, and the
  ## daemon refuses it (``refusing a path owned by uid 1000 ... configured
  ## daemon owner uid 953``) -- correctly for a host daemon, wrongly for a
  ## test. The daemon and the ``repro`` children it serves inherit this
  ## process's environment, so selecting the scope here puts the daemon and
  ## every client on one policy without each fixture repeating it. A scope
  ## the test (or a test about the host policy) already chose is left alone.
  ##
  ## BOTH WAYS A FIXTURE OBTAINS AN ENDPOINT CALL THIS, and that is the
  ## reason it is a proc of its own: ``runquotaSocketEndpoint`` (a socket
  ## name) and ``runquotaRendezvousDir`` (a directory the caller appends its
  ## socket to). The scope was first selected in the former only, and every
  ## fixture built on the latter -- ``t_every_launch_path_is_monitored``'s
  ## L2/L3/L3b among them -- kept the host scope and was refused on a host
  ## with a ``runquota`` account.
  when defined(posix):
    if not existsEnv("RUNQUOTA_ENDPOINT_SCOPE"):
      putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")

proc runquotaSocketEndpoint*(name: string): string =
  ## Per-test ``runquotad --socket`` argument that always lands on the
  ## right transport: a Unix socket inside a private per-test directory
  ## on POSIX, a Named-Pipe name in the kernel namespace on Windows.
  ## Tests thread the SAME string into ``RUNQUOTA_SOCKET`` so the client
  ## connects to the instance the test started.
  ##
  ## The rule about WHERE that socket may live is
  ## ``repro_core/paths.runquotaEndpointPath`` and is shared with the
  ## product's own daemon spawn, because a test that binds somewhere the
  ## shipped code would not is a test of something nobody runs.
  ##
  ## The endpoint is the test's own, so this selects the ``private`` scope
  ## (``selectTestOwnedEndpointScope``).
  selectTestOwnedEndpointScope()
  runquotaEndpointPath(name)

const RunquotaRendezvousSocketNameBudget* = 24
  ## The longest socket FILE NAME a caller of ``runquotaRendezvousDir`` may
  ## append to the directory it returns (callers use ``runquota.sock`` and
  ## ``d.sock``). The directory is chosen so that it plus ``/`` plus a name
  ## of this many bytes still fits ``sun_path`` with its NUL.
  ##
  ## The bound is ``sizeof(Sockaddr_un().sun_path)`` as ``std/posix``
  ## declares it — the same expression the product's
  ## ``runquotaEndpointPath`` uses. That is 108 on Linux but only 92 on
  ## macOS, where Nim declares a conservative array shorter than the
  ## kernel's 104 (measured on aarch64-darwin). The fallback directory is at
  ## most ``/tmp/repro-rqt-<uid:10>-<sha1:40>`` = 66 bytes, and 66 + 1 + 24
  ## leaves room for the NUL under 92.

proc runquotaRendezvousDir*(root: string): string =
  ## THE one place a test that owns a scratch tree decides where a
  ## locally spawned ``runquotad`` may bind. Returns the directory; the
  ## caller appends its own socket file name.
  ##
  ## WHY A DIRECTORY OF ITS OWN, AND NOT ``root`` ITSELF. The socket's
  ## PARENT DIRECTORY is the rendezvous point RunQuota verifies — the
  ## daemon before it binds and every client before it connects — and it
  ## must be owned by the configured owner and never group- or
  ## world-writable. A socket dropped straight into ``getTempDir()`` fails
  ## both halves: ``/tmp`` is root-owned ``1777``, so ``runquotad`` exits
  ## with ``runquota endpoint directory /tmp: refusing a path owned by uid
  ## 0 with mode 1777`` before it ever prints its listening line. That
  ## refusal is right — a rendezvous any local user can write is one any
  ## local user can REPLACE — so this is a path change, never a flag that
  ## turns the check off.
  ##
  ## THE MODE IS NOT WRITTEN DOWN HERE, and that is the point of routing
  ## through ``runquota_ipc.ensureEndpointDir`` instead of a local
  ## ``createDir`` + ``setFilePermissions(0700)``. The required mode is a
  ## FUNCTION OF THE HOST: ``rendezvousPolicy()`` yields ``0700``/owner-only
  ## on a host with no ``runquota`` group, and ``0750`` group-gated on a
  ## host that has one. Four copies of this helper had ``0700`` hard-coded
  ## and were silently correct only in the first case; on a provisioned
  ## host they would have created a directory the daemon then refuses for
  ## the OPPOSITE reason (``refusing mode 0700, required 0750``). Asking
  ## RunQuota to provision and verify its own rendezvous keeps the test on
  ## exactly the rule the product enforces, with no second copy of it.
  ##
  ## ``ensureEndpointDir`` VERIFIES as well as creates, and raises
  ## ``EndpointTrustError`` carrying the refusal text when it cannot. A
  ## caller must let that propagate: a fixture that cannot get a
  ## trustworthy rendezvous has not "skipped", it has failed to set up.
  ##
  ## THE SOCKET HAS TO FIT A ``sockaddr_un``, AND ``root`` MAY NOT LET IT.
  ## ``sun_path`` is 104 bytes on macOS and 108 on Linux, terminating NUL
  ## included (and Nim's ``std/posix`` bounds it at 92 on macOS), and
  ## ``bind`` of a longer path fails with ``socket path too long`` before
  ## the daemon exists. ``root`` is the caller's scratch tree,
  ## whose length is the suite TMPDIR plus whatever the caller nests under
  ## it: ``run_tests.sh``'s per-checkout slot under ``~/.cache`` is ~50
  ## bytes on its own, and ``<slot>/repro-inherited-env-XXXXXXXX/runquota/
  ## ep/runquota.sock`` measured 105 on aarch64-darwin — every case of the
  ## two engine fixtures failed. So when ``<root>/ep/`` plus a socket name
  ## of up to ``RunquotaRendezvousSocketNameBudget`` bytes would not fit,
  ## the rendezvous moves to a short private directory directly under
  ## ``/tmp``, named by this uid and a hash of the absolute ``root`` (so
  ## distinct roots never share one). This is the rule the product applies
  ## to its own spawn (``repro_core/paths.runquotaEndpointPath``), and the
  ## same rule the HCR fixtures adopted (reprobuild ``6210412a``): fixture
  ## IPC paths must fit the platform's socket address independently of how
  ## long the checkout or TMPDIR is. Only the endpoint moves; ``root`` keeps
  ## everything else.
  ##
  ## The relocated directory goes through the very same
  ## ``ensureEndpointDir`` provisioning and verification — moving it does
  ## not relax a single trust check (a pre-planted directory of another
  ## owner, a writable mode, or a symlink is still refused). Only ONCE it
  ## has passed that verification is it registered with
  ## ``releaseDirAtProcessExit``, so the process that asked for it removes
  ## it however it exits, as removing ``root`` would have removed
  ## ``<root>/ep``. Not before: the name is predictable, and a recursive
  ## removal registered for a path somebody else planted (a symlink, say)
  ## would be pointed by them.
  ##
  ## THE SCOPE IS SELECTED BEFORE THE DIRECTORY IS PROVISIONED. The
  ## rendezvous is the test's own, so its policy is ``private``
  ## (``selectTestOwnedEndpointScope``), and ``ensureEndpointDir`` creates
  ## and verifies under whichever policy is in force when it runs: selected
  ## afterwards, the directory would be made ``0750`` for the host's
  ## ``runquota`` group and judged against the ``runquota`` account's uid.
  result = root / "ep"
  selectTestOwnedEndpointScope()
  when defined(posix):
    let relocated = result.len + 1 + RunquotaRendezvousSocketNameBudget >=
      sizeof(Sockaddr_un().sun_path)
    if relocated:
      let identity = $secureHash(normalizedPath(absolutePath(root)))
      result = "/tmp" / ("repro-rqt-" & $getuid() & "-" & identity)
    ensureEndpointDir(unixEndpoint(result / "runquota.sock"))
    if relocated:
      releaseDirAtProcessExit(result)
  else:
    # Windows: named pipes live in the kernel object namespace and carry
    # their own ACL, so there is no directory to own and no mode to
    # widen. The directory is still created because callers put other
    # per-daemon scratch beside the endpoint.
    createDir(result)

proc runquotaEndpointReachable*(endpoint: string): bool =
  ## Polled readiness check used by ``ensureRunQuotaDaemon`` helpers
  ## across the suite. The POSIX path is "the socket file appeared";
  ## on Windows there is no file — the named pipe lives in
  ## ``\\.\pipe\`` — so we fall back to ``fileExists`` on POSIX and
  ## treat the daemon as ready on Windows once the process has not
  ## crashed (the caller's process-alive check is the real signal
  ## there).
  when defined(windows):
    endpoint.startsWith(r"\\.\pipe\") or endpoint.startsWith(r"\\?\pipe\")
  else:
    fileExists(endpoint)

const ReprobuildRepoRoot* =
  currentSourcePath().parentDir().parentDir().parentDir().parentDir()
  ## ``libs/repro_test_support/src/repro_test_support.nim`` -> the checkout
  ## root. ``currentSourcePath()`` is absolute on both compilers (measured in
  ## W14 on stock 2.2.8 and on the codetracer fork, from two working
  ## directories, with the source given both relatively and absolutely), so
  ## this is the repository that CONTAINS this file — never the directory the
  ## test process happened to be launched from.

proc reprobuildRecipeText*(root = ReprobuildRepoRoot): string =
  ## The checkout's ``repro.nim`` as the engine's compiles read it: each
  ## ``include "<file>"`` line replaced by the text of that file. The recipe
  ## keeps its engine-only part (its imports, tables and helper procedures)
  ## in ``repro_recipe_support.nim``, which it includes under a mode guard so
  ## that a program importing ``repro.nim`` compiles none of it; a test that
  ## audits the recipe's text reads both files through this.
  const Head = "include \""
  for line in readFile(root / "repro.nim").splitLines(keepEol = true):
    let stripped = line.strip()
    if stripped.len > Head.len and stripped.startsWith(Head) and
        stripped.endsWith("\""):
      let included = readFile(root / stripped[Head.len ..< stripped.len - 1])
      result.add(included)
      if included.len > 0 and not included.endsWith("\n"):
        result.add("\n")
    else:
      result.add(line)

proc nimProcessedModules*(output: string): seq[string] =
  ## The files a ``nim`` run names in its ``Processing`` hints, each once, in
  ## the order first named. Run the compiler with ``--hint:all:off
  ## --hint:Processing:on --processing:filenames``: every imported or
  ## included file, Nim's library too, is then named by its full path, warm
  ## nimcache or cold, as ``Hint: >> <importer>: import: <path>
  ## [Processing]`` (or ``include:``).
  const Suffix = " [Processing]"
  for line in output.splitLines:
    if not line.endsWith(Suffix):
      continue
    for marker in [": import: ", ": include: "]:
      let at = line.find(marker)
      if at >= 0:
        let path = line[at + marker.len ..< line.len - Suffix.len]
        if path notin result:
          result.add(path)
        break

const ReproEvalModeFlag* = "--define:reproEvalMode"
  ## The flag that gives a test's own out-of-tree compile of DSL code the full
  ## project DSL. Without a mode define, `import reprobuild` is the thin mode
  ## (`repro_project_dsl/mode`), and a main file outside this tree does not
  ## read this repository's `config.nims`, which defines the mode for every
  ## compile inside it.

type HostBinaryFormat* = enum
  ## Machine format of a file on disk, decided by its magic bytes.
  ##
  ## This exists because neither the NAME nor the mode bit answers the
  ## question a test actually needs answered before it executes something.
  ## ``build/`` is gitignored and shared between this host's Windows
  ## checkout (``M:\m\dev\reprobuild``) and the WSL view of the same tree
  ## (``/mnt/m/m/dev/reprobuild``), so a ``nix develop`` build drops an ELF
  ## beside the PE and 12 names exist in both forms. An extension-less path
  ## therefore names *whichever platform built last*, and on Windows
  ## ``fileExists`` says true, ``executableFile`` says true, and the exec
  ## then fails with "%1 is not a valid Win32 application" — a product-shaped
  ## error with a filesystem-residue cause.
  hbfMissing    ## no such file
  hbfUnknown    ## a file, but not a machine image this repo produces
  hbfElf
  hbfPe
  hbfMachO

proc binaryFormatOf*(path: string): HostBinaryFormat =
  ## Classify ``path`` by its header bytes. Reads at most 68 bytes.
  if path.len == 0 or not fileExists(path):
    return hbfMissing
  var f: File
  if not open(f, path, fmRead):
    return hbfUnknown
  defer: f.close()
  var head: array[64, uint8]
  let n = f.readBuffer(addr head[0], head.len)
  if n < 4:
    return hbfUnknown
  if head[0] == 0x7f'u8 and head[1] == uint8('E') and
      head[2] == uint8('L') and head[3] == uint8('F'):
    return hbfElf
  let magic32 = uint32(head[0]) or (uint32(head[1]) shl 8) or
    (uint32(head[2]) shl 16) or (uint32(head[3]) shl 24)
  case magic32
  of 0xfeedface'u32, 0xfeedfacf'u32, 0xcefaedfe'u32, 0xcffaedfe'u32,
     0xcafebabe'u32, 0xbebafeca'u32:
    return hbfMachO
  else: discard
  if head[0] == uint8('M') and head[1] == uint8('Z'):
    # A DOS stub is not a PE image. The PE signature sits at the offset
    # stored in the little-endian uint32 at 0x3C; a bare ``MZ`` (a truncated
    # copy, or a DOS-era stub) must NOT be accepted as this platform's
    # artefact just because the first two bytes look right.
    if n < 0x40:
      return hbfUnknown
    let lfanew = int(uint32(head[0x3c]) or (uint32(head[0x3d]) shl 8) or
      (uint32(head[0x3e]) shl 16) or (uint32(head[0x3f]) shl 24))
    if lfanew <= 0 or lfanew > int(getFileSize(f)) - 4:
      return hbfUnknown
    f.setFilePos(int64(lfanew))
    var sig: array[4, uint8]
    if f.readBuffer(addr sig[0], sig.len) != 4:
      return hbfUnknown
    if sig[0] == uint8('P') and sig[1] == uint8('E') and
        sig[2] == 0'u8 and sig[3] == 0'u8:
      return hbfPe
    return hbfUnknown
  hbfUnknown

func hostBinaryFormat*(): HostBinaryFormat =
  ## The machine format an executable must have to run on THIS host.
  when defined(windows): hbfPe
  elif defined(macosx): hbfMachO
  else: hbfElf

func hostBinaryName*(stem: string): string =
  ## ``stem`` with the host's executable suffix. The one spelling.
  stem.addFileExt(ExeExt)

proc reproBinaryPath*(repoRoot = ReprobuildRepoRoot;
                      stem = "repro"): string =
  ## The single supported way for a test to name a binary that
  ## ``scripts/build_apps.sh`` / the ``apps`` collection produced.
  ##
  ## ONE proc with TWO parameters, because two independent analyses each
  ## need one of them and each used to have its own overload. Both took a
  ## single ``string``, so every one-argument call was ambiguous and the
  ## module did not compile; the parameters are what tell the two uses
  ## apart, and the defaults are what keep the common call a bare
  ## ``reproBinaryPath()``.
  ##
  ## ``repoRoot`` — absolute path to the graph-built ``repro`` CLI inside
  ## it, produced by build-graph edge ``reprobuild.apps.repro``. Every
  ## helper in this module that needs the CLI goes through here, and that
  ## funnel is load-bearing, not tidiness:
  ## ``scripts/repro_binary_reachability.nim`` decides which tests get
  ## ``build/bin/repro`` declared as a typed input on their EXECUTE edge,
  ## and it SEEDS on a source spelling the binary's location — this one.
  ## Taint then propagates along symbol references, so a test that only
  ## calls ``prepareMonitorTools`` still gets the dependency, and a rebuild
  ## of the CLI invalidates it instead of the engine serving the test as up
  ## to date against a stale binary. Consequence for anyone adding a helper
  ## here: resolve the CLI through this proc and the analysis follows you
  ## for free; assemble the path some other way and every test calling your
  ## helper silently loses its dependency on the binary.
  ##
  ## ``stem`` — which produced binary. Source-anchored (not cwd-relative)
  ## and extension-correct. W14 fixed 69 files that each spelled
  ## ``build/bin/repro`` their own way; this is the helper it recommended
  ## so there is ONE spelling left to search for. The literal
  ## ``build/bin/repro`` in this comment is load-bearing for
  ## ``scripts/generate_test_edges.nim``'s ``detectReproBinaryUsage``,
  ## which substring-scans sources to decide ``requiresReproBinary``.
  ##
  ## Spelled componentwise rather than by joining a ``"build/bin/repro"``
  ## const so the result carries the host path separator — callers compare
  ## this against paths they built the same way, and on Windows the two
  ## spellings are not equal.
  repoRoot / "build" / "bin" / hostBinaryName(stem)

proc describeBinaryFormat*(path: string): string =
  ## A diagnostic that names what is actually on disk, for the failure
  ## message of ``requireHostBinary``.
  case binaryFormatOf(path)
  of hbfMissing: "missing"
  of hbfUnknown: "not a recognised executable image"
  of hbfElf: "ELF (Linux)"
  of hbfPe: "PE (Windows)"
  of hbfMachO: "Mach-O (macOS)"

proc requireHostBinary*(path: string): string {.discardable.} =
  ## Prove the binary about to be executed is THIS platform's — presence is
  ## not the property. Deliberately ``doAssert`` and not ``check``: this is
  ## called from helper procs, and on stock Nim 2.2.8 (the Windows pin) a
  ## ``check`` outside a ``test`` body prints and then reports ``[OK]``.
  let actual = binaryFormatOf(path)
  doAssert actual != hbfMissing,
    "required binary not found: " & path &
    "\n  build it with `just bootstrap` (or `bash scripts/build_apps.sh`)."
  doAssert actual == hostBinaryFormat(),
    "wrong machine format for this host: " & path &
    "\n  on disk: " & describeBinaryFormat(path) &
    "\n  required: " & (case hostBinaryFormat()
                        of hbfPe: "PE (Windows)"
                        of hbfMachO: "Mach-O (macOS)"
                        else: "ELF (Linux)") &
    "\n  `build/` is gitignored and shared across platforms on this host," &
    " so an artefact of the other platform can occupy this path."
  path

proc executableFile*(path: string): bool =
  if path.len == 0 or not fileExists(path):
    return false
  when defined(posix):
    let perms = getFilePermissions(path)
    result = fpUserExec in perms or fpGroupExec in perms or fpOthersExec in perms
  else:
    result = true

proc executableFromEnvOrPath*(envName, exeName: string): string =
  ## Resolve a test fixture executable from an explicit environment variable
  ## first, then PATH. Returns the empty string when neither location works.
  let fromEnv = getEnv(envName)
  if fromEnv.len > 0:
    if fileExists(fromEnv) and not executableFile(fromEnv):
      raise newException(OSError, envName & " is not executable: " & fromEnv)
    if executableFile(fromEnv):
      return normalizedPath(fromEnv)
  let fromPath = findExe(exeName)
  if fromPath.len > 0:
    return normalizedPath(fromPath)
  ""

proc workspaceRootForRepo*(repoRoot: string): string

proc runquotaSourceRoot*(repoRoot: string): string =
  ## Locate a built runquota checkout for tests that need to spawn their own
  ## daemon. The full test harness may run from a temporary reprobuild
  ## worktree, so ``repoRoot.parentDir / "runquota"`` is not always valid.
  let fromEnv = getEnv("RUNQUOTA_SRC")
  let sibling = repoRoot.parentDir / "runquota"
  let workspaceSibling = workspaceRootForRepo(repoRoot) / "runquota"
  if fromEnv.len > 0 and dirExists(fromEnv):
    let normalized = normalizedPath(fromEnv)
    let envDaemon = normalized / "build" / "bin" /
      addFileExt("runquotad", ExeExt)
    if not normalized.startsWith("/nix/store/") or fileExists(envDaemon):
      return normalized
  if dirExists(workspaceSibling):
    return normalizedPath(workspaceSibling)
  if dirExists(sibling):
    return normalizedPath(sibling)
  if fromEnv.len > 0 and dirExists(fromEnv):
    return normalizedPath(fromEnv)
  ""

proc absoluteCandidate(base, path: string): string =
  if path.len == 0:
    return ""
  if path.isAbsolute:
    normalizedPath(path)
  else:
    normalizedPath(base / path)

proc isCodeTracerSourceRoot(path: string): bool =
  path.len > 0 and
    fileExists(path / "src" / "frontend" / "tests" /
      "ipc_registry_test.nim") and
    fileExists(path / "test-programs" / "c_sudoku_solver" / "main.c")

proc gitCommonDir(repoRoot: string): string =
  try:
    # `git rev-parse --git-common-dir` prints ONE path and the result is used
    # as a path, so it is read from stdout ALONE: a stderr warning glued onto
    # it names a directory that does not exist. `gitRunSeparated` also drains
    # to EOF (N51: a short read yields a prefix of a directory name, which is
    # a plausible-looking wrong answer rather than a visible failure).
    let res = gitRunSeparated("git", ["-C", repoRoot, "rev-parse",
      "--path-format=absolute", "--git-common-dir"], nil)
    if res.code == 0:
      result = res.output.strip()
  except OSError:
    discard

proc hasKnownWorkspaceSibling(path: string): bool =
  dirExists(path / "reprobuild-examples") or
    dirExists(path / "reprobuild-cmake") or
    dirExists(path / "runquota") or
    isCodeTracerSourceRoot(path / "codetracer")

proc repoManagedWorkspace(commonDir: string): string =
  ## Android ``repo`` keeps project Git directories below
  ## ``<workspace>/.repo/projects`` (or ``project-objects``). A linked
  ## worktree's common dir therefore cannot use the ordinary
  ## ``<repo>/.git -> <workspace>`` parent walk.
  let portable = commonDir.replace('\\', '/')
  for marker in ["/.repo/projects/", "/.repo/project-objects/"]:
    let markerPos = portable.find(marker)
    if markerPos > 0:
      return normalizedPath(commonDir[0 ..< markerPos])

proc workspaceRootForRepo*(repoRoot: string): string =
  ## Locate the workspace root that owns ``repoRoot`` and its sibling repos.
  ## A temporary Git worktree may live outside the repo-managed workspace; in
  ## that case ``repoRoot.parentDir`` is only the temp parent. Follow the Git
  ## common dir back to the primary checkout and use its parent as the
  ## workspace root.
  let direct = repoRoot.parentDir
  let commonDir = gitCommonDir(repoRoot)
  if commonDir.len > 0:
    let repoWorkspace = repoManagedWorkspace(commonDir)
    if repoWorkspace.len > 0 and dirExists(repoWorkspace):
      return repoWorkspace
    let workspace = commonDir.parentDir.parentDir
    if hasKnownWorkspaceSibling(workspace):
      return normalizedPath(workspace)

  if hasKnownWorkspaceSibling(direct):
    return normalizedPath(direct)

  normalizedPath(direct)

proc resolveRunQuotaExecutable*(repoRoot, envName, exeName: string): string =
  ## Resolve runquota tools from env/PATH first, then a built source checkout.
  let executableName = addFileExt(exeName, ExeExt)
  result = executableFromEnvOrPath(envName, executableName)
  if result.len > 0:
    return
  let src = runquotaSourceRoot(repoRoot)
  if src.len > 0:
    let candidate = src / "build" / "bin" / executableName
    if fileExists(candidate) and not executableFile(candidate):
      raise newException(OSError,
        "runquota source candidate is not executable: " & candidate)
    if executableFile(candidate):
      return normalizedPath(candidate)

proc requireRunQuotaSourceRoot*(repoRoot: string): string =
  ## A runquota checkout is a declared fixture dependency for cross-project
  ## build cases. Resolve it through the canonical workspace identity so a
  ## linked reprobuild worktree still reaches the workspace's runquota member;
  ## absence is a hard, actionable fixture error rather than a skipped test.
  result = runquotaSourceRoot(repoRoot)
  if result.len == 0:
    raise newException(OSError,
      "runquota checkout missing; set RUNQUOTA_SRC or add runquota to the " &
      "workspace that owns " & repoRoot)

proc requireRunQuotaDaemonBin*(repoRoot: string): string =
  result = resolveRunQuotaExecutable(repoRoot, "RUNQUOTAD_BIN", "runquotad")
  if result.len == 0:
    raise newException(OSError,
      "runquotad binary missing; set RUNQUOTAD_BIN, put runquotad on PATH, " &
      "or set RUNQUOTA_SRC to a built runquota checkout")

proc requireRunQuotaCliBin*(repoRoot: string): string =
  result = resolveRunQuotaExecutable(repoRoot, "RUNQUOTA_BIN", "runquota")
  if result.len == 0:
    raise newException(OSError,
      "runquota binary missing; set RUNQUOTA_BIN, put runquota on PATH, " &
      "or set RUNQUOTA_SRC to a built runquota checkout")

type
  MonitorTools* = object
    monitorCliPath*: string
    monitorCliArgs*: seq[string]
    shim*: string

proc ctInterposeSrcPath*(repoRoot: string): string =
  ## Locate the stackable-hooks source tree the Windows monitor shim
  ## depends on. The legacy name is preserved (used by 25+ existing
  ## tests) so callers don't need a rename pass — the source-of-truth
  ## moved from codetracer-native-recorder/ct_interpose to
  ## metacraft-labs/nim-stackable-hooks, but the resolver shape is
  ## unchanged. Honours ``STACKABLE_HOOKS_SRC`` (the same env knob
  ## ``scripts/build_apps.sh`` and ``env.ps1`` honour), then falls
  ## back to the sibling checkout (Incremental-Test-Runner M7 removed the
  ## former in-tree ``repro_monitor_shim/vendor`` copy).
  ## Returns the empty string when nothing is found — the caller's
  ## compileNim call will then surface the missing
  ## ``stackable_hooks.nim`` path as a normal compile error rather
  ## than silently degrading.
  let explicit = getEnv("STACKABLE_HOOKS_SRC")
  if explicit.len > 0 and dirExists(explicit):
    return explicit
  # Incremental-Test-Runner M7: the monitor shim moved to the io-mon sibling;
  # nim-stackable-hooks is resolved from $STACKABLE_HOOKS_SRC then the sibling
  # checkout (the deleted ``repro_monitor_shim/vendor`` fallback is gone).
  let sibling = repoRoot.parentDir / "nim-stackable-hooks" / "src"
  if dirExists(sibling):
    return sibling
  ""

type MissingTestFixtureError* = object of CatchableError

proc requireBinary*(path, edgeName: string): string {.discardable.} =
  ## Test-Fixtures-In-Build-Graph: assert that a graph-built fixture binary
  ## already exists, instead of compiling it at test runtime. Returns ``path``
  ## on success; raises ``MissingTestFixtureError`` with a fail-fast diagnostic
  ## (the expected path + the build-graph edge that produces it) otherwise.
  ##
  ## Fixtures (the ``repro`` binary, the monitor shim, fixture providers, …)
  ## are built by ``repro build test`` as graph edges and are cached across
  ## runs; test code must depend on them and assert their presence here, never
  ## invoke a compiler. This replaces the per-test ``proc compileNim`` shell-outs
  ## (see ``Test-Fixtures-In-Build-Graph.md``).
  if not fileExists(path):
    raise newException(MissingTestFixtureError,
      "required test fixture binary not found: " & path & "\n" &
      "  it is produced by build-graph edge '" & edgeName & "'.\n" &
      "  run `repro build test` (which builds the fixture) before this test, " &
      "or declare that edge as a dependency of this test's execute edge.")
  path

proc graphArtifactPath*(repoRelative: string;
                        repoRoot = ReprobuildRepoRoot): string =
  ## Graph-Owned-Test-Artifacts M3: resolve a repo-relative artifact path that
  ## a ``repro.nim`` build edge declares as its output.
  ##
  ## THE POINT OF THIS PROC IS THE ARGUMENT IT REFUSES TO TAKE.
  ##
  ## M3 asked how a helper artifact's location reaches a test binary without
  ## reintroducing host-local assumptions, and this campaign has repeatedly
  ## found host paths leaking into cache keys. Two answers were available and
  ## only one of them is safe:
  ##
  ## * Pass the absolute path in through the environment. This is what the
  ##   pre-M3 tests effectively did by computing their own output location.
  ##   It moves the dependency OUT of the graph's sight — the engine cannot
  ##   fingerprint what it is not told about — and it puts a host path on the
  ##   edge, which is the exact defect the tracked-artifact redaction rules
  ##   elsewhere in this repository exist to catch.
  ##
  ## * Spell ONE repo-relative string, in exactly two places: the ``nim.c(...)``
  ##   edge that declares the output, and here. That string is what the engine
  ##   fingerprints and what ``testFixtureArtifacts`` in ``repro.nim`` puts on
  ##   the test's execute edge as a typed input. This proc turns it into an
  ##   absolute path only inside the running process, by joining it to
  ##   ``ReprobuildRepoRoot`` — which is derived from ``currentSourcePath()``,
  ##   i.e. the checkout that contains THIS FILE, never ``$PWD`` and never an
  ##   environment variable a runner may or may not have set.
  ##
  ## So no absolute path is ever written down, and a test cannot accidentally
  ## resolve an artifact from a different checkout than the one that built it.
  ## Pair it with ``requireBinary`` so a missing artifact names its producing
  ## edge instead of failing as a bare "file not found".
  repoRoot / repoRelative

proc useGraphBuiltEngine*(repoRoot = ReprobuildRepoRoot): string =
  ## Make the graph-built engine (``build/bin/reprobuild``) the image this
  ## test process names as "the engine that is running"
  ## (``REPRO_PUBLIC_CLI_PATH``, read by ``publicCliImagePath``), and return
  ## it. For a test that runs, in process, a graph edge whose process is the
  ## graph helper image beside the engine. A Nix tool's ``nix-realise`` edge
  ## is one (campaign M19 deliverable 5b). The running image is otherwise
  ## the test binary, and no helper sits beside it.
  ##
  ## The engine is resolved as every graph-built artifact is, through
  ## ``graphArtifactPath`` and asserted by ``requireBinary``; the helper is
  ## its sibling (``repro_core/cli_images.graphHelperImagePath``). The caller
  ## restores the previous value when it must.
  result = requireBinary(graphArtifactPath(
    when defined(windows): "build/bin/reprobuild.exe"
    else: "build/bin/reprobuild", repoRoot), "reprobuild.apps.reprobuild")
  putEnv("REPRO_PUBLIC_CLI_PATH", result)

const CtShimFixtureDir* = "build/test-fixtures/ct-test-unittest-parallel"
  ## Graph-Owned-Test-Artifacts M3: where the ``ct_test_unittest_parallel``
  ## protocol fixtures are built. Deliberately NOT ``build/test-bin``: one of
  ## the fixtures contains an intentionally failing case, and the suite runner
  ## enumerates ``build/test-bin`` — a fixture parked there is picked up and
  ## reported as a failing test of this repository.

proc ctShimFixturePath*(name: string; repoRoot = ReprobuildRepoRoot): string =
  ## Path of one graph-built ``ct_test_unittest_parallel`` fixture binary.
  ## ``name`` is the fixture's stem, e.g. ``"fixture_protocol_three_tests"``.
  graphArtifactPath(CtShimFixtureDir / name.addFileExt(ExeExt), repoRoot)

proc monitorShimPath*(repoRoot: string): string =
  ## Test-Fixtures-In-Build-Graph M2: the stable on-disk location of the
  ## graph-built monitor-shim library. This is the exact path
  ## ``scripts/build_apps.sh`` writes and the ``test-fixtures`` collection
  ## in ``repro.nim`` (edge ``reprobuild.test_fixtures.monitor_shim``)
  ## produces, so ``prepareMonitorTools`` and the self-shim outlier tests
  ## resolve the same artifact rather than each compiling their own copy.
  ## Centralised here so the path convention lives in one place.
  let libDir = repoRoot / "build" / "lib"
  when defined(linux): libDir / "librepro_monitor_shim.so"
  elif defined(windows): libDir / "librepro_monitor_shim.dll"
  else: libDir / "librepro_monitor_shim.dylib"

proc useGraphBuiltMonitorShim*(repoRoot: string): string {.discardable.} =
  ## For a test whose OUTCOME depends on the io monitor actually running
  ## inside its own process: a language convention's emit-time run
  ## (``repro_standard_provider/conventions/observed_reads``) is stored for
  ## reuse only when it was monitored, and Go's listing is refused outright
  ## when it was not. Without the shim such a test does not fail for its
  ## stated reason. It fails as a cache miss or as an "unobserved listing"
  ## error, and that looks like a provider defect.
  ##
  ## Asserts that the graph-built shim (``monitorShimPath``) is on disk, and
  ## raises ``MissingTestFixtureError`` naming its edge when it is not.
  ## Naming it here is also what makes the suite generator
  ## (``scripts/repro_binary_reachability.nim``, ``rtMonitorShim``) mark
  ## the caller's execute edge as depending on
  ## ``reprobuild.test_fixtures.monitor_shim``. io-mon's own discovery in
  ## the convention is product code, and product code does not seed that
  ## analysis.
  ##
  ## When ``REPRO_MONITOR_SHIM_LIB`` is unset it is pinned to that file, so
  ## the run uses the shim the edge declared whatever directory the test
  ## binary was built into. A value already set (the engine seeds one into
  ## every monitored execute edge, and an operator may pin one) is left
  ## alone: io-mon honours it or fails.
  result = requireBinary(monitorShimPath(repoRoot),
    "reprobuild.test_fixtures.monitor_shim")
  if getEnv("REPRO_MONITOR_SHIM_LIB").len == 0:
    putEnv("REPRO_MONITOR_SHIM_LIB", result)

proc prepareMonitorTools*(repoRoot, tempRoot, cacheKey: string): MonitorTools =
  ## Resolve the graph-built ``repro`` monitor driver and monitor shim.
  ##
  ## Test-Fixtures-In-Build-Graph M2: the monitor shim is no longer
  ## compiled here. It is produced once by the
  ## ``reprobuild.test_fixtures.monitor_shim`` graph edge (the
  ## ``test-fixtures`` collection in ``repro.nim``, built by
  ## ``scripts/run_tests.sh`` before the suite runs) at the stable path
  ## ``monitorShimPath`` returns; this proc asserts its presence via
  ## ``requireBinary`` instead of shelling out to ``nim c --app:lib`` on
  ## every call. The io-monitor driver is the graph-built ``repro`` binary
  ## reached through ``internal io monitor``; tests must not synthesize or
  ## compile a standalone monitor wrapper at runtime.
  ##
  discard tempRoot
  discard cacheKey
  result.monitorCliPath = requireBinary(
    reproBinaryPath(repoRoot),
    "reprobuild.apps.repro")
  result.monitorCliArgs = ioMonitorCliArgs
  result.shim = requireBinary(monitorShimPath(repoRoot),
    "reprobuild.test_fixtures.monitor_shim")

# ---------------------------------------------------------------------------
# Source-scanning helpers for STRUCTURAL AUDITS.
# ---------------------------------------------------------------------------
#
# A structural audit asserts something about a source file that no behavioural
# test can reach — "this call site is conjoined with that guard", "the CLI
# carries this flag", "the fixture really depends on PATH". Every one of them
# is a substring search over source text, and every one of them has the same
# failure mode:
#
#   AN AUDIT A COMMENT CAN SATISFY AUDITS THE PROSE.
#
# Measured twice, in two different files, by deleting the guarded thing and
# leaving its explanatory comment in place: the audit stayed GREEN, because the
# comment names the symbol the scan looks for. A structural audit whose subject
# is code must therefore be computed over code.
#
# These live here rather than as a private helper per audit because five test
# files need them — two under `libs/*/tests`, three under `tests/integration`
# — and because the two MODES below are not interchangeable: an audit that
# picks the wrong one is silently either over- or under-strict. One
# implementation, named modes, and `t_every_launch_path_is_monitored` drives a
# fixture through it, so a stripper that quietly returned its input is a red
# test there rather than five audits that assert nothing everywhere.
#
# THERE ARE NOW TWO SUCH FIXTURES, because the two halves fail differently.
# `t_every_launch_path_is_monitored` pins the COMMENT/LITERAL arms. The
# `when false:` arm added below can fail in the opposite direction as well — by
# eating the LIVE `else:` arm of a `when false:` — so it is pinned in BOTH
# directions by the fixture at the head of
# `tests/unit/t_m9r82_action_cache_cas_migration`'s first case, which is a
# cheap unit binary rather than a gate that needs a monitor and a C fixture to
# get as far as its stripper check.

proc isNimIdentChar(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '_'}

proc blankRange(s: var string; a, b: int) =
  for k in max(a, 0) ..< min(b, s.len):
    if s[k] != '\n': s[k] = ' '

proc nimSourceLexicallyStripped(src: string; blankStrings: bool): string =
  ## The LEXICAL half of ``nimSourceStripped``: comments and (optionally)
  ## literals. ``nimSourceStripped`` wraps it with the ``when false:`` arm.
  result = src
  var i = 0
  let n = src.len
  while i < n:
    let c = src[i]
    if c == '#':
      if i + 1 < n and src[i + 1] == '[':
        var depth = 1
        var j = i + 2
        while j < n and depth > 0:
          if j + 1 < n and src[j] == '#' and src[j + 1] == '[':
            inc depth
            j += 2
          elif j + 1 < n and src[j] == ']' and src[j + 1] == '#':
            dec depth
            j += 2
          else:
            inc j
        result.blankRange(i, j)
        i = j
      else:
        var j = i
        while j < n and src[j] != '\n': inc j
        result.blankRange(i, j)
        i = j
    elif c == '"':
      # A string literal is RAW when the quote is glued to an identifier
      # (``r"…"``, ``fmt"…"``): backslash is then an ordinary character and
      # a doubled quote is the escape.
      let raw = i > 0 and isNimIdentChar(src[i - 1])
      if i + 2 < n and src[i + 1] == '"' and src[i + 2] == '"':
        var j = src.find("\"\"\"", i + 3)
        j = if j < 0: n else: j + 3
        if blankStrings: result.blankRange(i, j)
        i = j
      else:
        var j = i + 1
        while j < n:
          if src[j] == '\n': break
          elif (not raw) and src[j] == '\\': j += 2
          elif raw and src[j] == '"' and j + 1 < n and src[j + 1] == '"': j += 2
          elif src[j] == '"':
            inc j
            break
          else: inc j
        if blankStrings: result.blankRange(i, j)
        i = j
    elif c == '\'':
      # A char literal — but NOT the apostrophe of ``1'u32`` or of a
      # custom numeric literal, which is glued to what precedes it.
      if i > 0 and isNimIdentChar(src[i - 1]):
        inc i
      else:
        var j = i + 1
        if j < n and src[j] == '\\':
          j += 2
          while j < n and src[j] != '\'' and src[j] != '\n': inc j
        elif j < n:
          inc j
        if j < n and src[j] == '\'': inc j
        if blankStrings: result.blankRange(i, j)
        i = j
    else:
      inc i

# ---------------------------------------------------------------------------
# `when false:` is a THIRD way to write a comment.
# ---------------------------------------------------------------------------
#
# Nim only PARSES a `when false:` body; it never sem-checks it. Measured: a
# file whose entire `when false:` body references `BuildActionDef`, `nim.c` and
# `collect` — none of them declared, no imports at all — compiles and runs. So
# a `when false:` body is as inert as a comment while being CODE to a lexical
# stripper, and "delete the code, leave its exact text standing" has a spelling
# the comment/literal arms above do not reach. It was demonstrated against
# `t_b1`'s apps-block slice: the tier-2 edge moved out of the collection and
# left behind under `when false:` widened the slice through the opening marker,
# satisfied the offset-anchored closing marker and supplied every literal the
# case then looked for — six assertions green over a project file that no
# longer built the binary.
#
# THE BODY IS LOCATED OVER THE FULLY-STRIPPED TEXT, NOT OVER THE RAW SOURCE,
# and that is the whole reason this is a second pass rather than another arm in
# the loop above. The body is indentation-delimited, so the scan has to be able
# to tell a line start from a byte that merely follows a newline — and the
# interior of a `"""…"""` literal, or of a `#[ … ]#` comment, is full of
# newlines followed by column-0 text that is not a line start at all:
#
#     when false:
#       let doc = """
#     collect("apps", reprobuildAppsActions)
#     """
#
# Over raw text a naive indentation walk ends the body at the literal's second
# line and leaves the rest standing as code. Over the code-only strip that
# interior is spaces, so it reads as blank lines and is swallowed by the body.
# Locating over the code-only strip in BOTH modes also keeps the two readers'
# blanked ranges identical up to the literal arm, which is what preserves
# `nimSourceCodeOnly` ⊇ `nimSourceCommentsBlanked` and lets an offset found in
# one index the other.
#
# POLARITY. Only the body of an exact `when false:` is blanked. `when true:`,
# `when defined(x):`, `when not defined(x):` and — crucially — the `elif` and
# `else` ARMS of a `when false:` are LIVE code, and blanking those would be a
# false NEGATIVE that reddens audits for the wrong reason. The indentation walk
# stops at the first non-blank line indented at or left of the `when` itself,
# which is exactly where `elif` / `else` sit, so an `else:` arm and its body are
# never entered. Graded in both directions by the fixture in
# `t_m9r82_action_cache_cas_migration`.
#
# KNOWN LIMITS, stated rather than hidden, all of them in the UNDER-blanking
# (i.e. pre-fix, no-worse) direction: `when (false):`, `when not true:`,
# `when false and x:` and `when defined(<a symbol nothing defines>):` are not
# recognised. A text stripper cannot decide the last one at all, and the others
# are not idioms in this tree. `if false:` is deliberately NOT recognised: Nim
# sem-checks that body, so it is real code, not a comment.

proc nimIndentOfLine(src: string; lineStart: int):
    tuple[indent: int; blank: bool] =
  ## The indentation width of the line beginning at ``lineStart``, and whether
  ## the line is whitespace-only. Tabs count as one column — Nim rejects tab
  ## indentation anyway, so the only thing this has to get right is that a tab
  ## is not code.
  var k = lineStart
  while k < src.len and src[k] in {' ', '\t'}: inc k
  (indent: k - lineStart, blank: k >= src.len or src[k] == '\n')

iterator nimWhenFalseBodies(codeOnly: string): tuple[a, b: int] =
  ## Every ``when false:`` body in ``codeOnly``, as a HALF-OPEN ``[a, b)`` byte
  ## range — the same convention ``blankRange`` takes, deliberately, because a
  ## ``Slice`` here would be inclusive and blank one byte short.
  ##
  ## ``codeOnly`` must already have had comments AND literals blanked, so that
  ## no ``when false:`` written inside a comment or a string literal is
  ## reported, and no literal interior is mistaken for a line start.
  let n = codeOnly.len
  var i = 0
  while i < n:
    # `when` has to begin a STATEMENT: nothing but indentation to its left on
    # its own line. That is also what makes its column the body's indent floor.
    if codeOnly[i] == 'w' and i + 4 <= n and
       (i == 0 or not isNimIdentChar(codeOnly[i - 1])) and
       codeOnly[i ..< i + 4] == "when" and
       (i + 4 >= n or not isNimIdentChar(codeOnly[i + 4])):
      var lineStart = i
      while lineStart > 0 and codeOnly[lineStart - 1] != '\n': dec lineStart
      var onlyIndent = true
      for k in lineStart ..< i:
        if codeOnly[k] notin {' ', '\t'}: onlyIndent = false
      if onlyIndent:
        let whenCol = i - lineStart
        var j = i + 4
        while j < n and codeOnly[j] in {' ', '\t'}: inc j
        let condStart = j
        while j < n and isNimIdentChar(codeOnly[j]): inc j
        if codeOnly[condStart ..< j] == "false":
          var k = j
          while k < n and codeOnly[k] in {' ', '\t'}: inc k
          if k < n and codeOnly[k] == ':':
            inc k
            var afterColon = k
            while afterColon < n and codeOnly[afterColon] in {' ', '\t'}:
              inc afterColon
            if afterColon < n and codeOnly[afterColon] != '\n':
              # ONE-LINE FORM, `when false: discard`. The body is the rest of
              # the line and nothing else — Nim does not allow a statement
              # after the colon AND an indented block.
              var stop = afterColon
              while stop < n and codeOnly[stop] != '\n': inc stop
              yield (afterColon, stop)
              i = stop
              continue
            # BLOCK FORM. Everything indented strictly deeper than the `when`
            # belongs to the body, blank lines included; the first non-blank
            # line at or left of `whenCol` ends it, and that line is where an
            # `elif` / `else` arm of this same `when` would sit.
            var lineAt = afterColon
            while lineAt < n and codeOnly[lineAt] != '\n': inc lineAt
            if lineAt < n: inc lineAt
            let bodyStart = lineAt
            var bodyEnd = bodyStart
            while lineAt < n:
              let (indent, blank) = nimIndentOfLine(codeOnly, lineAt)
              if not blank and indent <= whenCol:
                break
              var lineEnd = lineAt
              while lineEnd < n and codeOnly[lineEnd] != '\n': inc lineEnd
              if lineEnd < n: inc lineEnd
              if not blank: bodyEnd = lineEnd
              lineAt = lineEnd
            if bodyEnd > bodyStart:
              yield (bodyStart, bodyEnd)
            i = max(bodyEnd, afterColon)
            continue
      i += 4
    else:
      inc i

proc nimSourceStripped*(src: string; blankStrings: bool): string =
  ## ``src`` with every comment — and, when ``blankStrings``, every string
  ## and character literal — replaced by spaces, preserving length and line
  ## structure. The body of a ``when false:`` block is blanked in BOTH modes,
  ## because Nim never sem-checks one and it is therefore a comment.
  ##
  ## Length and line structure are preserved rather than the text removed so
  ## that a caller may index the result by the ORIGINAL offsets, report a
  ## line number from it, or splice it line-for-line beside the raw source.
  ##
  ## Handles ``#`` line comments, nestable ``#[ … ]#`` block comments,
  ## ``"…"`` / ``"""…"""`` / raw ``r"…"`` string literals and ``'c'`` char
  ## literals — including the apostrophe of ``1'u32``, which is not one — and
  ## ``when false:`` bodies in both their block and one-line spellings. See
  ## the comment block above ``nimWhenFalseBodies`` for what the last arm does
  ## NOT cover and why every gap there errs toward leaving text standing.
  result = nimSourceLexicallyStripped(src, blankStrings)
  # A `when false:` body is located over the CODE-ONLY strip in both modes, so
  # that a literal interior cannot break the indentation walk and so that both
  # readers blank the same ranges. When `blankStrings` is already true the
  # result IS that strip, so the second pass is skipped.
  let located =
    if blankStrings: result
    else: nimSourceLexicallyStripped(src, blankStrings = true)
  for (a, b) in nimWhenFalseBodies(located):
    result.blankRange(a, b)

proc nimSourceCodeOnly*(src: string): string =
  ## Comments AND literals blanked. The mode for a needle that is a CODE
  ## spelling — an identifier, a call, an operator — because such a needle
  ## can appear inside a message string as easily as inside a comment.
  ## Measured: ``check source.contains("findExe(")`` was satisfied by a
  ## `checkpoint("findExe(\"git\") -> " & …)` in the file it audited, so
  ## blanking comments alone would not have fixed that one.
  nimSourceStripped(src, blankStrings = true)

proc nimSourceCommentsBlanked*(src: string): string =
  ## Comments blanked, literals KEPT. The mode for a needle that IS a string
  ## literal — a CLI flag spelling, an environment variable name, a quoted
  ## module path. Blanking literals here would delete the very thing the
  ## audit is looking for, which fails in the SAFE direction for a positive
  ## assertion and in the unsafe direction for a negative one.
  nimSourceStripped(src, blankStrings = false)

# ---------------------------------------------------------------------------
# Whole-identifier counting, folded the way Nim folds identifiers.
# ---------------------------------------------------------------------------
#
# STRIPPING COMMENTS IS NECESSARY AND NOT SUFFICIENT. A substring search for a
# call spelling — `"someProc("` — was defeated three ways in this repository,
# all compiling, all the identical call, all leaving the audit green:
#
#   * `obj.someProc arg` — Nim has FOUR spellings of one call (`f(a, b)`,
#     `a.f(b)`, `f a, b`, `a.f b`) and only two of them carry a paren;
#   * `some_proc(obj, arg)` — Nim identifiers are case-insensitive after the
#     first character and underscore-insensitive, so a literal-text needle
#     counts ZERO for a name the compiler treats as identical;
#   * `myOwnProc(x)` — a substring needle without a left boundary also counts
#     the WRONG name, in the other direction.
#
# So a structural audit that means "this name is used" must count the WHOLE
# identifier, folded the way the language folds it, over code-only text.

proc nimIdentKey*(name: string): string =
  ## ``name`` folded to the key the Nim compiler compares identifiers by: the
  ## first character is significant (and case-sensitive), every character
  ## after it is lowercased, and underscores after the first character are
  ## dropped. ``someProc``, ``some_proc`` and ``somePROC`` share a key;
  ## ``SomeProc`` does not.
  result = newStringOfCap(name.len)
  var first = true
  for c in name:
    if first:
      result.add(c)
      first = false
    elif c == '_':
      discard
    else:
      result.add(toLowerAscii(c))

iterator nimWholeIdentifiers*(src: string): tuple[name: string; called: bool] =
  ## Every maximal identifier in ``src``, with whether it is immediately
  ## followed by ``(``.
  ##
  ## ``called = false`` is the half that sees an ALIAS and a command-syntax
  ## call. ``let engineSpawn = startDirect`` moves no paren-call count, and
  ## neither does `obj.startDirect arg`, but neither can avoid writing the
  ## name down.
  ##
  ## ``src`` should already have been through ``nimSourceCodeOnly`` — this
  ## iterator does not strip, because the caller's needle decides the mode.
  var i = 0
  while i < src.len:
    if isNimIdentChar(src[i]) and src[i] notin {'0' .. '9'} and
       (i == 0 or not isNimIdentChar(src[i - 1])):
      var stop = i
      while stop < src.len and isNimIdentChar(src[stop]): inc stop
      yield (src[i ..< stop], stop < src.len and src[stop] == '(')
      i = stop
    else:
      inc i

proc countNimIdentifier*(src, name: string): int =
  ## How many times ``name`` occurs in ``src`` as a WHOLE identifier, under
  ## Nim's identifier folding. Not a substring count: ``myOwnProc`` does not
  ## count for ``ownProc``, and ``own_proc`` does.
  ##
  ## ``src`` must already have been stripped by the caller —
  ## ``nimSourceCodeOnly`` for a code needle, which is what an identifier
  ## always is. Passing raw source counts prose, which is the whole defect
  ## this exists to close.
  let key = nimIdentKey(name)
  for ident in nimWholeIdentifiers(src):
    if nimIdentKey(ident.name) == key:
      inc result

proc containsNimIdentifier*(src, name: string): bool =
  ## ``countNimIdentifier(src, name) > 0``, spelled for a presence assertion.
  countNimIdentifier(src, name) > 0

# ---------------------------------------------------------------------------
# The same stripping problem, for POSIX shell.
# ---------------------------------------------------------------------------

proc shellSourceCommentsBlanked*(src: string): string =
  ## ``src`` with every ``#`` comment replaced by spaces, preserving length
  ## and line structure. String literals are KEPT, because a shell audit's
  ## needle is almost always a command line — ``cp -f a b`` — whose operands
  ## may or may not be quoted.
  ##
  ## A ``#`` opens a comment only at the start of a word and only outside
  ## quotes: ``echo a#b`` and ``echo "#x"`` and ``echo '#x'`` are not
  ## comments. ``$#`` and ``${#x}`` are not either, and both are covered by
  ## the start-of-word rule.
  ##
  ## KNOWN LIMIT, stated rather than hidden: heredoc BODIES are not tracked,
  ## so a ``#``-leading line inside one is blanked as though it were a
  ## comment. That errs toward blanking, i.e. toward a positive assertion
  ## going RED — the direction an audit can survive. A negative assertion
  ## whose subject lives in a heredoc needs a different reader.
  result = src
  var i = 0
  var quote = '\0'
  var atWordStart = true
  while i < src.len:
    let c = src[i]
    if quote == '\'':
      if c == '\'': quote = '\0'
      inc i
    elif quote == '"':
      if c == '\\': i += 2
      else:
        if c == '"': quote = '\0'
        inc i
    elif c == '\\':
      # A backslash-newline is a LINE CONTINUATION, so the next line starts a
      # word: `cp -f a \` / `  # b` really is a comment. Any other escaped
      # character is part of the current word.
      atWordStart = i + 1 < src.len and src[i + 1] == '\n'
      i += 2
    elif c == '\'' or c == '"':
      quote = c
      inc i
      atWordStart = false
    elif c == '#' and atWordStart:
      var j = i
      while j < src.len and src[j] != '\n': inc j
      result.blankRange(i, j)
      i = j
    elif c == '\n':
      atWordStart = true
      inc i
    elif c in {' ', '\t', ';', '&', '|', '(', ')'}:
      atWordStart = true
      inc i
    else:
      atWordStart = false
      inc i

# ---------------------------------------------------------------------------
# HX-S-10 — a skip that NAMES the host that does cover it.
#
# Two reprobuild gates -- `t_hcr_agent_process_target` and
# `t_hcr_watch_inference` -- fell through to a bare `skip()` off-platform. Each
# printed `[SKIPPED]`, reported 0 OK / 0 FAILED and exited 0, which anything
# keying on exit status reads as a pass. That is the family
# `codetracer-specs/Testing/Silent-Self-Pass-Audit-2026-08-23.md` exists to
# inventory, and HX-S-8 already settled the vocabulary for it, so this reuses
# that contract rather than inventing a second one:
#
#     UNSUPPORTED: <gate> requires <platform> (got <os> <arch>);
#     covered by <platform> CI on <runner-label>.
#
# One function, three call sites, because the LANE greps for this shape and a
# paraphrase at one site would silently stop satisfying it
# (Verification-Harness-Traps.md Sec. 30).
#
# WHY IT DOES NOT ALSO EXIT NON-ZERO, AND WHO HAS TO CHANGE
#
# HX-S-10's second deliverable offers two ways to stop a skip reading as green
# -- "either the runner refuses a zero-case result, or the skip path exits
# non-zero" -- and asks which was chosen, because the two differ in who has to
# change. THE RUNNER WAS CHOSEN. `scripts/run_hcr_lane.sh` refuses a zero-case
# result, refuses any `[SKIPPED]` the lane manifest did not declare, and
# refuses a declared skip that is not accompanied by this diagnostic.
#
# The alternative -- exiting non-zero here -- would redden `just test` on Linux
# for two gates that are legitimately macOS-arm64-only, i.e. it would move the
# cost onto every contributor running the whole suite in exchange for an
# honesty the lane already supplies. The declaration that they do not run on
# Linux lives in `scripts/hcr-lane-manifest.tsv`, is checked against the tree on
# every `just lint`, and is checked against a real run by the lane. So the
# change fell on the runner, and these sites owe only the NAME.
proc announceHcrUnsupportedHost*(gate, requiresPlatform, coveringLane: string) =
  ## Print the loud-unsupported diagnostic for a gate (or a single case) that
  ## cannot run on this host. Call it immediately before `skip()`.
  ##
  ## `coveringLane` must name a real lane -- "macOS arm64 CI on eph-macos-arm64"
  ## -- because "unsupported here" without "covered there" is how coverage goes
  ## missing rather than being relocated.
  stderr.writeLine(
    "UNSUPPORTED: " & gate & " requires " & requiresPlatform &
    " (got " & hostOS & " " & hostCPU & "); covered by " & coveringLane & ".")
  stderr.flushFile()
