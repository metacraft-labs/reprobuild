## The probe's confinement (NPC-AREQ8 step 3, threat model G6).
##
## The probe runs `nimble dump --json` on a `.nimble` the static reader
## cannot read, which evaluates the file's NimScript: package code, with
## `exec`, `writeFile` and everything else NimScript offers. `runProbe` runs
## it in a sandbox (bubblewrap) that gives it:
##
## * **no network**: new network, user, PID, IPC, UTS and cgroup
##   namespaces (`--unshare-all`); inside there is only a loopback
##   interface of the sandbox's own, so no address of the host or beyond it
##   is reachable;
## * **only the host's system directories, read-only**: the sandbox's root
##   is an empty directory of its own, made read-only, into which
##   ``SystemDirs``, the entries of `/etc` in ``EtcEntries`` (`/etc` is
##   bound by that allow-list, never as a whole) and the directories of
##   `nim` and `nimble` are bound read-only. Nothing else of the host exists
##   inside: not `/home`, `/root`, `/tmp`, `/var` or `/run`, and not
##   `/nix/var`, whose daemon socket would hand package code a build service
##   that reaches the network. A Unix socket is reachable through any mount
##   that shows it, read-only or not, so the host's tree is bound by
##   allow-list, never as a whole, and the allow-list's condition -- no Unix
##   socket in anything bound -- is enforced: ``probeArgs`` walks every
##   bound host path and refuses (``ProbeError``) to start the probe when
##   one is or holds a socket (see ``hostSocketsIn``);
## * **writes to scratch only**: the probe's scratch directory is the only
##   writable bind (`/dev` is the sandbox's own, discarded with it);
## * **an empty `NIMBLE_DIR`** in scratch, `HOME` in scratch, and an
##   environment built from nothing: `PATH` names the directories of `nim`
##   and `nimble` and nothing else;
## * **bounded time and output**: the sandbox is killed, with everything in
##   it (`--die-with-parent`; its PID namespace ends with its first
##   process), when the wall-clock limit passes. Its output is read while
##   it runs, so a large dump cannot stall it; at most ``MaxProbeDumpBytes``
##   of it are kept, and a dump over that is a failure.
##
## ``runProbe`` copies the `.nimble` into scratch; the generator's probe
## (``probe_edge``) first extracts the version's own tree there, so the file
## is evaluated beside the sources it `include`s or reads. No file of the
## host's beyond the view above is in the sandbox.
##
## Its outcome is data for the caller: the dump on success, and otherwise
## the exit status and the probe's own diagnostics, which name what the
## package's code tried (the failed `exec` command, the refused write).
## The caller keeps a failure as a capture record (`capture`,
## `probe-violation`).
##
## **Under the monitor** (spec § 4.3 step 3, threat model G6). The
## generator runs the probe as a monitored build edge: the engine wraps
## this process in io-mon (`monitoredAction`), whose shim follows every
## process it starts through `LD_PRELOAD` and writes what each one does to
## a capture directory. The sandbox would hide both -- its environment is
## built from nothing and its view holds neither the shim nor the capture
## directory -- so when this process runs under the monitor
## (``monitorRoute`` finds its variables), ``probeArgs`` binds the shim's
## directory read-only and the capture directory writable at their own
## paths, and passes the monitor's variables through ``--setenv``. The
## shared-memory capture channel is not one of them: the sandbox has its
## own `/dev`, so the shim writes its records as files. Package code in
## the sandbox can read those variables and write to that directory, as
## any process an `LD_PRELOAD` monitor records can tamper with its own
## records: the monitor is detection, the sandbox is the confinement.

import std/[os, osproc, posix, streams, strutils, times]

import repro_core/ambient_execution

import ./origin_git

const
  DefaultProbeWallSeconds* = 60
  MaxProbeDiagnosticBytes* = 16 * 1024
  MaxProbeDumpBytes* = 4 * 1024 * 1024
  SystemDirs* = ["/nix/store", "/usr", "/bin", "/sbin", "/lib", "/lib32",
    "/lib64"]
    ## the host directories the sandbox sees, read-only, when they exist:
    ## where a `nim` and a `nimble` and what they load live. `/etc` is not
    ## one of them: it holds service sockets on some hosts (pacman's
    ## `gpg-agent` keeps its sockets in `/etc/pacman.d/gnupg` on Arch), so
    ## only ``EtcEntries`` of it are bound. None may hold a Unix socket, and
    ## ``probeArgs`` refuses to start the probe when one does (see the
    ## module docstring)
  EtcEntries* = [
    # The dynamic loader of a `nim` or `nimble` installed outside the Nix
    # store (an FHS distribution's package) reads its search-path cache and
    # the configuration it was built from.
    "/etc/ld.so.cache", "/etc/ld.so.conf", "/etc/ld.so.conf.d",
    # glibc's name service: `nimble` looks its user up (strace of a probe
    # shows `nsswitch.conf` and `passwd` read), and a lookup by group reads
    # `group`.
    "/etc/nsswitch.conf", "/etc/passwd", "/etc/group",
    # The local time zone, read by the C library and by Nim's `times`.
    "/etc/localtime",
    # Nim's system configuration fallback (`getSystemConfigPath` in the
    # compiler's `nimconf`: `/etc/nim/<file>`), where a distribution's
    # packaged `nim` (Arch's) keeps `nim.cfg`.
    "/etc/nim"]
    ## the entries of the host's `/etc` the sandbox sees, read-only, at the
    ## same path, when they exist. Each is bound by its path, so one that is
    ## a symlink (NixOS: into `/etc/static`, and from there into the store)
    ## is resolved by bubblewrap and shows its target. The loader's preload
    ## lists (`ld.so.preload`, NixOS's `ld-nix.so.preload`) are left out on
    ## purpose: they inject host code into every process of the probe, which
    ## is not wanted there, and a loader that finds no preload list loads
    ## nothing extra

type
  ProbeConfig* = object
    sandboxBin*: string ## bubblewrap (`bwrap`), an absolute path
    nimbleBin*: string  ## `nimble`, an absolute path
    nimBin*: string     ## the `nim` NimScript is evaluated with
    wallSeconds*: int   ## <= 0: ``DefaultProbeWallSeconds``
    scratchAt*: string
      ## where scratch appears inside the sandbox: "" for its own host
      ## path, or an absolute path of the sandbox's own (the generator's
      ## probe uses ``ProbeScratchView``), so that the lookups Nim and Nimble
      ## make in the ancestors of the package's directory (`nim.cfg`,
      ## `config.nims`, `nimble.lock`) name only the sandbox's own
      ## directories and never a host path beside scratch

  MonitorRoute* = object
    ## The monitor's channels into the sandbox (see the module docstring):
    ## empty ``fragmentDir`` when this process is not monitored.
    fragmentDir*: string
    shimLib*: string
    vars*: seq[(string, string)]

  ProbeOutcome* = object
    ok*: bool           ## `nimble dump --json` exited 0
    exitCode*: int
    timedOut*: bool
    sandboxPid*: int    ## bubblewrap's host pid
    dump*: string       ## its standard output, when it succeeded
    diagnostics*: string
      ## its standard error, and for a failure its standard output (where
      ## Nimble reports a failed evaluation), at most
      ## ``MaxProbeDiagnosticBytes``

  ProbeError* = object of CatchableError

proc realDir(bin: string): string =
  if not bin.isAbsolute or not fileExists(bin):
    raise newException(ProbeError, "the probe needs an absolute path to an " &
      "existing executable, not " & bin.escape())
  parentDir(expandFilename(bin))

proc under(path, dir: string): bool =
  path == dir or path.startsWith(dir & "/")

proc hostSocketsIn(paths: openArray[string]): seq[string] =
  ## What a sandbox that binds ``paths`` would show of the host's Unix
  ## sockets: each socket among or under them, and each directory under
  ## them that is searchable but cannot be listed (a probe could still
  ## `connect()` to a socket in it whose name it guesses), the latter
  ## marked as such. Empty when binding them shows no host socket.
  ##
  ## Each path is walked once by its real path, and not at all when that is
  ## under one already walked (Arch's `/bin`, `/sbin`, `/lib` and `/lib64`
  ## are links into `/usr`), with `readdir`'s entry type so a large `/usr`
  ## is walked without a `stat` per file (`lstat` only where the file
  ## system reports no type), and never through a symlink: a link inside a
  ## bound tree resolves, inside the sandbox, to what the sandbox binds,
  ## which is walked in its own right.
  ##
  ## A path whose real path is under `/nix/store` is not walked: the store
  ## holds only what a NAR can represent -- regular and executable files,
  ## symlinks and directories -- so no socket can be in it, and walking all
  ## of it at every probe is not feasible. A directory that is neither
  ## listable nor searchable is skipped: the probe runs as the same host
  ## user and cannot reach into it either.
  ##
  ## Linux only, as the sandbox is: elsewhere it raises ``ProbeError``
  ## rather than answer for a tree it cannot walk.
  when not defined(linux):
    raise newException(ProbeError, "the probe's sandbox runs on Linux only")
  else:
    var seen: seq[string]
    var pending: seq[string]
    for p in paths:
      let real = try: expandFilename(p) except OSError: continue
      if real.under("/nix/store"): continue
      var covered = false
      for w in seen:
        if real.under(w): covered = true
      if covered: continue
      seen.add real
      var st: Stat
      if lstat(real.cstring, st) != 0: continue
      if S_ISSOCK(st.st_mode): result.add real
      elif S_ISDIR(st.st_mode): pending.add real
    while pending.len > 0:
      let dir = pending.pop()
      let d = opendir(dir.cstring)
      if d == nil:
        if access(dir.cstring, X_OK) == 0:
          result.add dir & " (a directory that cannot be listed)"
        continue
      try:
        while true:
          # `readdir` answers nil both at the end and on an error, told
          # apart by `errno`; a listing cut short by an error is reported as
          # a directory that cannot be listed, not taken as complete.
          errno = 0
          let e = readdir(d)
          if e == nil:
            if errno != 0:
              result.add dir & " (a directory that cannot be listed)"
            break
          let name = $cast[cstring](addr e.d_name[0])
          if name == "." or name == "..": continue
          let path = dir & "/" & name
          var kind = int(cast[uint8](e.d_type))
          if kind == DT_UNKNOWN:
            var st: Stat
            if lstat(path.cstring, st) != 0: continue
            kind = if S_ISSOCK(st.st_mode): DT_SOCK
                   elif S_ISDIR(st.st_mode): DT_DIR
                   else: -1
          if kind == DT_SOCK: result.add path
          elif kind == DT_DIR: pending.add path
      finally:
        discard closedir(d)

const MonitorRouteVars = ["REPRO_MONITOR_FRAGMENT_DIR",
  "REPRO_MONITOR_SESSION", "REPRO_MONITOR_SHIM_LIB",
  "REPRO_MONITOR_INTEREST", "REPRO_MONITOR_EVIDENCE",
  "REPRO_MONITOR_COLLECTION_EVIDENCE", "REPRO_MONITOR_OUTPUT",
  "REPRO_MONITOR_APP_ID"]
  ## The io-mon variables a monitored process passes to the processes it
  ## starts (its shim's capture route); `REPRO_MONITOR_DEP_SHM` is left
  ## out: the shared memory it names is not in the sandbox's `/dev`

proc monitorRoute*(): MonitorRoute =
  ## This process's monitor route, from its environment (io-mon's shim and
  ## driver set it); empty when it is not monitored.
  let dir = getEnv("REPRO_MONITOR_FRAGMENT_DIR")
  let shim = getEnv("REPRO_MONITOR_SHIM_LIB")
  if dir.len == 0 or shim.len == 0 or getEnv("REPRO_MONITOR_SESSION").len == 0:
    return
  result.fragmentDir = dir
  result.shimLib = shim
  for v in MonitorRouteVars:
    let x = getEnv(v)
    if x.len > 0: result.vars.add (v, x)
  result.vars.add ("LD_PRELOAD", shim)

const ProbeScratchView* = "/probe"
  ## The generator's probe sees its scratch here (``ProbeConfig.scratchAt``)

proc scratchView(cfg: ProbeConfig; scratch: string): string =
  if cfg.scratchAt.len > 0: cfg.scratchAt else: scratch

proc probeView*(cfg: ProbeConfig; scratch: string;
                route = MonitorRoute()): seq[string] =
  ## The paths the sandbox shows, as its own processes name them: every
  ## bound tree and the sandbox's `/dev` and `/proc`. A path outside all of
  ## them (and not one of their ancestors, nor an entry of the sandbox's own
  ## root) is outside the view: an access to it reaches nothing of the
  ## host, and the monitor's record of it is an attempt the sandbox refused
  ## (``outsideView``).
  for d in SystemDirs:
    if dirExists(d): result.add d
  for e in EtcEntries:
    if dirExists(e) or fileExists(e): result.add e
  result.add realDir(cfg.nimbleBin)
  result.add realDir(cfg.nimBin)
  if route.fragmentDir.len > 0:
    result.add parentDir(expandFilename(route.shimLib))
    result.add route.fragmentDir
  result.add @["/dev", "/proc", scratchView(cfg, scratch)]

proc outsideView*(view: openArray[string]; path: string): bool =
  ## Whether ``path`` (absolute, as a process of the sandbox named it) is
  ## outside ``view`` (``probeView``): not in a bound tree, not an ancestor
  ## of one (the directories the sandbox made to mount them), and not an
  ## entry of the sandbox's own root `/`, whose entries are only its mount
  ## points (a lookup of `/nim.cfg` reads nothing of the host).
  if path.len == 0 or path[0] != '/': return false
  let p = normalizedPath(path)
  if p == "/": return false
  if parentDir(p) == "/": return false
  for v in view:
    if p.under(v) or v.under(p): return false
  true

proc probeArgs*(cfg: ProbeConfig; scratch: string;
                route = MonitorRoute()): seq[string] =
  ## The sandbox's command line (see the module docstring). Raises
  ## ``ProbeError`` when a host path it would bind is or holds a Unix
  ## socket (``hostSocketsIn``): the probe is refused, not started with a
  ## host service reachable through a read-only bind.
  let nimbleDir = realDir(cfg.nimbleBin)
  let nimDir = realDir(cfg.nimBin)
  let inside = scratchView(cfg, scratch)
  if not inside.isAbsolute:
    raise newException(ProbeError, "the probe's scratch view must be absolute")
  result = @["--unshare-all", "--die-with-parent", "--new-session"]
  var bound: seq[string]
  for d in SystemDirs:
    if dirExists(d):
      bound.add d
      result.add @["--ro-bind", d, d]
  # `dirExists`/`fileExists` follow links: an entry whose link dangles is
  # not bound (bubblewrap would refuse it).
  for e in EtcEntries:
    if dirExists(e) or fileExists(e):
      bound.add e
      result.add @["--ro-bind", e, e]
  # The tools stay visible when they live elsewhere (a user's toolchain),
  # and so does the monitor's shim, which the loader maps into every
  # process of the sandbox.
  var toolDirs = @[nimbleDir, nimDir]
  if route.fragmentDir.len > 0:
    toolDirs.add parentDir(expandFilename(route.shimLib))
  for d in toolDirs:
    var seen = false
    for b in bound:
      if d.under(b): seen = true
    if not seen:
      bound.add d
      result.add @["--ro-bind", d, d]
  let sockets = hostSocketsIn(bound)
  if sockets.len > 0:
    raise newException(ProbeError, "the probe refuses to start: a host " &
      "Unix socket would be reachable through a read-only bind of its " &
      "sandbox: " & sockets.join(", "))
  result.add @["--dev", "/dev", "--proc", "/proc"]
  result.add @["--bind", scratch, inside]
  if route.fragmentDir.len > 0:
    # The monitor's capture directory: the shim in each process of the
    # sandbox writes its records there (see the module docstring).
    if hostSocketsIn([route.fragmentDir]).len > 0:
      raise newException(ProbeError, "the probe refuses to start: the " &
        "monitor's capture directory holds a Unix socket")
    result.add @["--bind", route.fragmentDir, route.fragmentDir]
  # Every mount point made, the sandbox's own root becomes read-only too
  # (not recursively: scratch stays writable).
  result.add @["--remount-ro", "/"]
  result.add @["--chdir", inside / "pkg", "--clearenv",
    "--setenv", "HOME", inside / "home",
    "--setenv", "NIMBLE_DIR", inside / "nimble",
    "--setenv", "XDG_CACHE_HOME", inside / "cache",
    "--setenv", "TMPDIR", inside / "tmp",
    "--setenv", "PATH", nimDir & ":" & nimbleDir]
  for (k, v) in route.vars:
    result.add @["--setenv", k, v]
  result.add @["--", expandFilename(cfg.nimbleBin),
    "--nimbleDir:" & inside / "nimble", "dump", "--json"]

proc runProbe*(cfg: ProbeConfig; nimbleBytes, nimbleName, scratch: string;
               route = MonitorRoute()): ProbeOutcome =
  ## Run `nimble dump --json` on ``nimbleBytes`` (named ``nimbleName``)
  ## inside the sandbox, with ``scratch`` (created empty, absolute) its only
  ## writable place.
  when not defined(linux):
    raise newException(ProbeError, "the probe's sandbox runs on Linux only")
  else:
    if not scratch.isAbsolute:
      raise newException(ProbeError, "the probe's scratch must be absolute")
    if nimbleName.len == 0 or '/' in nimbleName or
        not nimbleName.endsWith(".nimble"):
      raise newException(ProbeError, "not a .nimble file name: " &
        nimbleName.escape())
    for d in ["pkg", "home", "nimble", "cache", "tmp"]:
      createDir(scratch / d)
    writeFile(scratch / "pkg" / nimbleName, nimbleBytes)
    let args = probeArgs(cfg, scratch, route)
    let sandbox = if cfg.sandboxBin.isAbsolute: cfg.sandboxBin
                  else: raise newException(ProbeError,
                    "the sandbox needs an absolute path")
    let wall = if cfg.wallSeconds > 0: cfg.wallSeconds
               else: DefaultProbeWallSeconds
    var p: Process
    withSpawnLock:
      p = uncontrolledStartProcess(sandbox, workingDir = scratch, args = args,
        options = {})
      markCloseOnExec([cint(p.outputHandle), cint(p.errorHandle),
        cint(p.inputHandle)])
    result.sandboxPid = p.processID
    try:
      streams.close(p.inputStream)
      let outFd = cint(p.outputHandle)
      let errFd = cint(p.errorHandle)
      for fd in [outFd, errFd]:
        discard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) or O_NONBLOCK)
      # Both pipes are read while the sandbox runs (a full pipe would stall
      # it into the time limit), keeping at most a bounded prefix of each.
      var outOpen, errOpen = true
      var outText, errText: string
      var outOver = false
      var buf: array[65536, char]
      let deadline = epochTime() + float(wall)
      while true:
        if not outOpen and not errOpen:
          # Both pipes closed: the sandbox is ending, or its code closed
          # them and runs on; it is waited for under the same limit.
          if peekExitCode(p) != -1: break
          if epochTime() > deadline:
            result.timedOut = true
            break
          sleep(20)
          continue
        var pfds: array[2, TPollfd]
        pfds[0] = TPollfd(fd: (if outOpen: outFd else: -1), events: POLLIN)
        pfds[1] = TPollfd(fd: (if errOpen: errFd else: -1), events: POLLIN)
        let left = deadline - epochTime()
        if left <= 0:
          result.timedOut = true
          break
        let ready = posix.poll(addr pfds[0], Tnfds(2),
          cint(min(200.0, left * 1000.0)))
        if ready < 0 and errno != EINTR:
          raiseOSError(osLastError())
        if ready <= 0: continue
        for i in 0 .. 1:
          if pfds[i].revents == 0: continue
          let fd = if i == 0: outFd else: errFd
          let n = posix.read(fd, addr buf[0], buf.len)
          if n > 0:
            if i == 0:
              let keep = min(n, MaxProbeDumpBytes - outText.len)
              if keep < n: outOver = true
              if keep > 0:
                let at = outText.len
                outText.setLen(at + keep)
                copyMem(addr outText[at], addr buf[0], keep)
            else:
              let keep = min(n, MaxProbeDiagnosticBytes - errText.len)
              if keep > 0:
                let at = errText.len
                errText.setLen(at + keep)
                copyMem(addr errText[at], addr buf[0], keep)
          elif n == 0 or (errno != EAGAIN and errno != EWOULDBLOCK):
            if i == 0: outOpen = false else: errOpen = false
      if result.timedOut:
        # SIGKILL to bubblewrap: its child is killed with it
        # (`--die-with-parent`), and with that child the PID namespace and
        # every process in it.
        p.kill()
      result.exitCode = p.waitForExit()
      result.ok = not result.timedOut and not outOver and result.exitCode == 0
      result.diagnostics = errText
      if result.ok:
        result.dump = outText
      else:
        # Nimble reports a failed evaluation on its standard output.
        if outOver:
          result.diagnostics.add "the probe's output passed " &
            $MaxProbeDumpBytes & " bytes\n"
        result.diagnostics.add outText
      if result.diagnostics.len > MaxProbeDiagnosticBytes:
        result.diagnostics = result.diagnostics[0 ..< MaxProbeDiagnosticBytes]
    finally:
      p.close()
