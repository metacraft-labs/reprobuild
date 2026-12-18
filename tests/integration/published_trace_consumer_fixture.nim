## A producer on this host and a separately rooted consumer in a leased
## Incus container, for the published-trace gates.
##
## The producer builds a project with portable records on and publishes them,
## signed, to a binary-cache server on this host. The consumer is another
## machine in every way the gates can observe:
##
## * an Incus container created by gosti with a RunQuota socket shared into
##   it, so its builds lease. The daemon is a private `runquotad` this
##   fixture starts (4 CPU, 8 GiB), because the host's daemon predates the
##   fix that lets it serve a client in a sibling user namespace (M17 §8
##   gates design, §2 amendment of 2026-11-30);
## * another user with another `HOME`: the container's root, which Incus maps
##   to an unprivileged host subuid, not the producer's uid. (Not an ordinary
##   container user: the host RunQuota rendezvous gosti shares into a
##   container is reachable by the container's root only.)
## * another absolute checkout path at another depth;
## * an empty action cache and a store of its own;
## * a caches configuration whose only trusted signer is the producer's key.
##
## Nothing else is shared. The consumer runs reprobuild the way an installed
## package does: the host's `build/bin` and `build/lib` are mounted
## read-only, and so are this workspace (as the sources the package's wrapper
## names for compiling recipes; see `guestEngineEnv`) and `/nix/store` (the
## binaries' closure and the dev shell's library prefixes). The gate's
## scratch tree, which holds the producer's workspace and caches, is kept
## outside this workspace for that reason (`scratchParent`). The project's toolchain is
## the C toolchain the engine realizes into each side's own store
## (`--tool-provisioning=tarball`), so every toolchain read is under the
## `store` logical root.
##
## The oracle for a case is a fresh build in the same container: another
## checkout, another `HOME`, an empty action cache, no remote cache, every
## local cache disabled, no daemon. It keeps portable caching on, because
## that decides the environment its actions are launched with (see
## `guestBuild`). A consumer result passes when its
## outputs are byte-identical to the oracle's, or when it did not substitute.
##
## Prerequisites, each a printed SKIP when absent (a skip is not a pass):
## Linux; Incus reachable; the base image (`M17_GATE_INCUS_IMAGE`, default
## `im2-debian-cloud`); `build/bin/{repro,reprobuild,reprobuild-helper}` and
## `build/test-bin/repro_binary_cache` built from this tree.
##
## MOCK POLICY: none. Real binaries on both sides, a real signed cache
## server, a real container, a real toolchain, real files.

import std/[json, net, os, osproc, posix, strtabs, strutils, tables,
            tempfiles, times]

from repro_core/process_env import inheritedEnvTable
from repro_core/process_streams import drainStream
import repro_test_support

import gosti

import library_cache_sharing_fixture

const
  ConsumerUid* = 0
    ## The container's root (see the module doc for why not another account).
  ConsumerHome* = "/home/consumer"
  GuestBinDir* = "/opt/reprobuild/bin"
  GuestWorkspaceDir* = "/opt/ws"
  NixDaemonSocketDir = "/nix/var/nix/daemon-socket"
    ## The host Nix daemon's socket directory (`startGate(nixDaemon = true)`).
    ## This workspace, read-only in the container: the sources the
    ## consumer's installed reprobuild compiles recipes against.
  WrapperVariables = ["BLAKE3_PREFIX", "NIMCRYPTO_SRC", "BEARSSL_SRC",
    "STACKABLE_HOOKS_SRC", "REPRO_ENGINE_CODETRACER_TRACE_FORMAT_NIM_SRC",
    "REPRO_ENGINE_IO_MON_SRC", "REPRO_ENGINE_SHM_GSET_SRC",
    "REPRO_ENGINE_SHM_QUEUE_SRC", "CLI_SPEC_SRC", "ENTRYPOINTS_SRC",
    "CONFUTILS_SRC", "CODETRACER_PINNED_SRC", "REPRO_CT_TEST_RUNNER_SRC",
    "REPRO_TEST_ADAPTERS_SRC", "REPRO_ENGINE_TEST_CERTIFICATES_TOOLS_SRC",
    "REPROBUILD_USE_SYSTEM_HASH_LIBS", "RUNQUOTA_SRC", "SQLITE_PREFIX",
    "XXHASH_PREFIX", "CLINGO_PREFIX", "REPRO_NIM_COMPILER"]
    ## The variables an installed reprobuild's wrapper sets for compiling
    ## recipes (`runtime_contract.ReprobuildWrapperVariables`, less the two
    ## this fixture sets itself and `REPROBUILD_NIX_DAEMON_BIN`, which no
    ## gate build reaches). The consumer gets each one the host's dev shell
    ## sets, translated into the container; those the shell leaves unset the
    ## engine resolves as siblings of its source root, as on the host.
  DefaultImage = "im2-debian-cloud"

type
  Gate* = object
    scratch*: string
    image*: string
    incus*: IncusBackend
    container*: string
    daemonRoot*: string
    daemonProc*: Process
    serverProc*: Process
    serverUrl*: string
    producerKeyDir*: string
    producerPubHex*: string
    reportCount: int

  GuestRun* = object
    code*: int
    output*: string
    reportJson*: string
    edges*: OrderedTable[string, EdgeOutcome]
    declaredOutputs*: seq[string]
      ## Every action's declared outputs, absolute, from the build report
      ## (`evidence.declaredOutputs`): what an edge produces, and so what a
      ## substitution must reproduce. A compiler's depfile is not among
      ## them: it is a byproduct the engine reads only from an edge it ran.
    providerCompile*: seq[EdgeOutcome]
      ## The build's consultations of the provider-compile edge, from the
      ## report's `providerCompileActions`, with that edge's trace events. A
      ## build reaches the edge more than once (pool discovery, the snapshot
      ## refresh, the build itself), so this is a list.
    providerBinary*: string
      ## The provider binary the build ran (`providerBinary`), absolute in
      ## the container; "" when the report names none.

proc skipGate*(name, reason: string) =
  echo "[skip] " & name & ": " & reason
  quit(0)

proc hostBinDir(): string = ReprobuildRoot / "build" / "bin"

proc hostWorkspaceRoot(): string = workspaceRootForRepo(ReprobuildRoot)

proc scratchParent(): string =
  ## Where gate scratch trees go: `M17_GATE_SCRATCH`, else
  ## `~/.cache/m17-gate`. Never inside the workspace (see `startGate`).
  result = getEnv("M17_GATE_SCRATCH", getHomeDir() / ".cache" / "m17-gate")
  let ws = hostWorkspaceRoot()
  doAssert not (result & "/").startsWith(ws & "/"),
    "gate scratch " & result & " is inside the workspace " & ws &
    ", which the consumer mounts"

proc guestEngineEnv(): seq[(string, string)] =
  ## The consumer's half of an installed reprobuild's wrapper contract: its
  ## source root in the mounted workspace, and every wrapper variable the
  ## host's dev shell sets, with a path into this workspace translated to
  ## the mount and a store path passed as is (the store is mounted too).
  let ws = hostWorkspaceRoot()
  result.add(("REPROBUILD_SOURCE_ROOT", GuestWorkspaceDir /
    ReprobuildRoot.extractFilename))
  for name in WrapperVariables:
    if not existsEnv(name): continue
    let value = getEnv(name)
    if value.startsWith(ws & "/"):
      result.add((name, GuestWorkspaceDir & value[ws.len .. ^1]))
    elif value.startsWith("/") and not value.startsWith("/nix/store/"):
      raise newException(OSError, name & "=" & value & " is neither in " &
        "this workspace nor in /nix/store, so the container cannot reach it")
    else:
      result.add((name, value))
  # An installed package names its Nim compiler. The dev shell does not set
  # the variable (develop mode finds `nim` on PATH), so the consumer is given
  # the shell's own: without it, every fresh consumer `HOME` builds Nim from
  # its source archive before it can compile a recipe. Recipe compilation
  # only; no action's identity reads it.
  if not existsEnv("REPRO_NIM_COMPILER"):
    let nim = findExe("nim")
    if nim.len > 0:
      let real = expandFilename(nim)
      if real.startsWith("/nix/store/"):
        result.add(("REPRO_NIM_COMPILER", real))
proc guestNixQueryEnv*(): seq[(string, string)] =
  ## What a container started with `startGate(nixDaemon = true)` needs to
  ## ask the Nix store a store path's identity: this host's `nix`, by its
  ## `/nix/store` path (`REPRO_FOREIGN_ENV_NIX`), talking to the host's
  ## daemon through the mounted socket. The container has the host's store
  ## mounted but no `nix` of its own, so without it every read under
  ## `/nix/store` is unbindable there (`store-unqueryable`), which a
  ## consumer that has a Nix store would not see.
  let found = findExe("nix")
  if found.len == 0:
    raise newException(OSError, "no `nix` on PATH to lend the container")
  let real = expandFilename(found)
  if not real.startsWith("/nix/store/"):
    raise newException(OSError, "`nix` resolves to " & real &
      ", not under /nix/store, so the container cannot run it")
  @[("REPRO_FOREIGN_ENV_NIX", real), ("NIX_REMOTE", "daemon")]

proc serverBinary(): string =
  ReprobuildRoot / "build" / "test-bin" / addFileExt("repro_binary_cache",
    ExeExt)

proc run(cmd: string; args: seq[string]; env: StringTableRef = nil;
         workingDir = ""): tuple[code: int, output: string] =
  let p = startProcess(cmd, args = args, env = env, workingDir = workingDir,
    options = {poUsePath, poStdErrToStdOut})
  result.output = drainStream(p.outputStream)
  result.code = p.waitForExit()
  p.close()

proc pickPort(address: string): int =
  var sock = newSocket()
  sock.bindAddr(Port(0), address)
  result = int(sock.getLocalAddr()[1])
  sock.close()

proc waitForListener(p: Process; address: string; port: int): bool =
  for _ in 0 ..< 600:
    if not p.running():
      return false
    try:
      var sock = newSocket()
      sock.connect(address, Port(port))
      sock.close()
      return true
    except CatchableError:
      sleep(100)
  false

proc guestExec*(gate: Gate; args: seq[string]; user = 0;
                env: seq[(string, string)] = @[]; cwd = ""):
    tuple[code: int, output: string] =
  var argv = gate.incus.incusCmd[1 .. ^1]
  argv.add(@["exec", gate.container])
  if user != 0:
    argv.add(@["--user", $user, "--group", $user])
  for (k, v) in env:
    argv.add(@["--env", k & "=" & v])
  if cwd.len > 0:
    argv.add(@["--cwd", cwd])
  argv.add("--")
  argv.add(args)
  run(gate.incus.incusCmd[0], argv)

proc pushTree*(gate: Gate; local, guestParent: string) =
  ## Copy the directory `local` into the container under `guestParent`,
  ## owned by the consumer.
  doAssert gate.guestExec(@["mkdir", "-p", guestParent]).code == 0
  var argv = gate.incus.incusCmd[1 .. ^1]
  argv.add(@["file", "push", "-r", local,
    gate.container & guestParent & "/"])
  let r = run(gate.incus.incusCmd[0], argv)
  doAssert r.code == 0, "incus file push: " & r.output
  doAssert gate.guestExec(@["chown", "-R", $ConsumerUid & ":" & $ConsumerUid,
    guestParent]).code == 0

proc pullFile*(gate: Gate; guestPath, local: string): bool =
  var argv = gate.incus.incusCmd[1 .. ^1]
  argv.add(@["file", "pull", gate.container & guestPath, local])
  run(gate.incus.incusCmd[0], argv).code == 0

proc pullConsumerRecords*(gate: Gate; weakHex, consumerCacheRoot: string):
    seq[string] =
  ## Copy the consumer's portable records for `weakHex` into the scratch
  ## tree, beside the producer's (`producer-cache/portable-memo/<weak>`),
  ## and return the local paths: when the weak fingerprints agree and the
  ## strong ones do not, the two records name the input that differs. They
  ## are copied, not decoded: the gate reads no record format of the
  ## implementation's (V7).
  let listing = gate.guestExec(@["sh", "-c", "ls " & consumerCacheRoot &
    "/portable-memo/" & weakHex & "/*/*.memo 2>/dev/null"])
  let guestPaths = listing.output.strip().splitLines()
  for i, guestPath in guestPaths:
    if guestPath.len == 0:
      continue
    let local = gate.scratch / ("consumer-record-" & weakHex[0 ..< 8] & "-" &
      $i & ".memo")
    if gate.pullFile(guestPath, local):
      result.add(local)

proc runquotaBinDir(): string =
  let e = getEnv("M17_GATE_RUNQUOTA_BIN_DIR")
  if e.len > 0: e
  else: workspaceRootForRepo(ReprobuildRoot) / "runquota" / "build" / "bin"

proc startPrivateDaemon(gate: var Gate) =
  ## A RunQuota daemon of the gate's own, inside the gate's host lease,
  ## shared into the container (gosti shares this process's
  ## `RUNQUOTA_SOCKET`), as gosti's own container-lease test does. The
  ## container's builds lease from it; its budget is the gate's.
  ## Every file it would otherwise reach for on the host is under its root.
  gate.daemonRoot = createTempDir("rqgate-", "", "/tmp")  # sun_path is short
  doAssert chmod(gate.daemonRoot.cstring, Mode(0o700)) == 0
  let socket = gate.daemonRoot / "d.sock"
  let env = inheritedEnvTable()
  for k in ["RUNQUOTA_SOCKET", "RUNQUOTA_ENDPOINT_OWNER_UID",
            "RUNQUOTA_ENDPOINT_GROUP", "RUNQUOTA_SESSION",
            "RUNQUOTA_EXIT_WITH_PARENT", "LISTEN_PID", "LISTEN_FDS"]:
    env.del(k)
  env["RUNQUOTA_ENDPOINT_SCOPE"] = "private"
  gate.daemonProc = startProcess(runquotaBinDir() / "runquotad",
    args = @["--socket", socket,
      "--host-config", gate.daemonRoot / "host.toml",
      "--host-identity-file", gate.daemonRoot / "host-id",
      "--estimate-db", gate.daemonRoot / "est.sqlite",
      "--no-write-stats", "--ambient-sample-interval-millis", "0",
      "--memory-pressure-source", "unavailable",
      "--cpu-pressure-file", gate.daemonRoot / "cpu-pressure",
      "--cpu-milli", "4000",
      "--memory-bytes", $(8'i64 * 1024 * 1024 * 1024)],
    env = env, options = {poParentStreams})
  let deadline = epochTime() + 20.0
  var ready = false
  while epochTime() < deadline and not ready:
    var info: Stat
    if lstat(socket.cstring, info) == 0 and S_ISSOCK(info.st_mode):
      ready = true
    elif not gate.daemonProc.running():
      break
    else:
      sleep(50)
  doAssert ready, "the gate's runquotad did not start"
  putEnv("RUNQUOTA_SOCKET", socket)
  putEnv("RUNQUOTA_SESSION", "m17-gate-" & $getCurrentProcessId())

proc stopGate*(gate: var Gate)
  ## Defined below; `startGate` cleans up through it when it fails part way.

const GateContainerPrefix = "m17-gate-"
  ## A gate's container is this prefix and the gate process's pid.

proc sweepStaleContainers(incus: IncusBackend) =
  ## Deletes the containers of earlier gate runs whose process is gone. A
  ## run that is killed (a timeout, SIGKILL) never reaches `stopGate`, and
  ## its container, created non-ephemeral so that a failed case can be
  ## inspected, would otherwise stay. Only a container whose pid names no
  ## live process is deleted, so a gate running beside this one keeps its
  ## own.
  let listed = incus.runIncus(@["list", "-c", "n", "-f", "csv"],
    timeoutSec = 60)
  if listed.exitCode != 0:
    echo "[gate] could not list containers to sweep: ", listed.stdout
    return
  for line in listed.stdout.splitLines():
    let name = line.strip()
    if not name.startsWith(GateContainerPrefix):
      continue
    var pid: int
    try:
      pid = parseInt(name[GateContainerPrefix.len .. ^1])
    except ValueError:
      continue
    if pid == getCurrentProcessId():
      continue
    if posix.kill(Pid(pid), 0) == 0 or errno != ESRCH:
      continue
    let r = incus.deleteContainer(name)
    echo "[gate] deleted stale container ", name, " (its run, pid ", pid,
      ", is gone): exit ", r.exitCode

proc startGate*(name: string; nixDaemon = false): Gate =
  ## `nixDaemon` also gives the container this host's Nix daemon socket
  ## (`NixDaemonSocketDir`), so its engine can ask the store a store path's
  ## identity, as a consumer with a Nix store can (`guestNixQueryEnv`).
  when not defined(linux):
    skipGate(name, "Linux host required")
  for exe in ["repro", "reprobuild", "reprobuild-helper"]:
    if not fileExists(hostBinDir() / exe):
      skipGate(name, "build/bin/" & exe & " is not built (run `just build`)")
  if not fileExists(serverBinary()):
    skipGate(name, "build/test-bin/repro_binary_cache is not built")
  if not fileExists(runquotaBinDir() / "runquotad"):
    skipGate(name, "no runquotad at " & runquotaBinDir() &
      " (build the runquota sibling, or set M17_GATE_RUNQUOTA_BIN_DIR)")
  result.image = getEnv("M17_GATE_INCUS_IMAGE", DefaultImage)
  result.incus = newIncusBackend(baseImage = result.image)
  if not result.incus.probeAvailability():
    skipGate(name, "Incus is not reachable")
  # Anything started below is stopped again if a later step fails: the
  # caller has no gate to clean up until this returns.
  var started = false
  try:
    # The scratch tree holds the producer's workspace, so it must sit outside
    # the workspace the consumer mounts as its installed reprobuild's sources
    # (`GuestWorkspaceDir`): V2 forbids the consumer seeing the producer's
    # workspace.
    result.scratch = scratchParent() / (name & "-" & $getCurrentProcessId())
    createDir(result.scratch)
    # The cache server, on this host's loopback. The container reaches it
    # through an Incus proxy device (below), not over the bridge: a host
    # firewall may drop a container's connections to host ports (measured
    # on a NixOS CI host, 2026-11-30: a timeout from the container, 404
    # from the host), and the proxy's connection starts on the host side.
    let address = "127.0.0.1"
    let port = pickPort(address)
    # The server's output goes to a file. A pipe nobody reads fills after
    # some 64 KiB of request logging, and the server then blocks writing it:
    # every later lookup times out, and the consumer reads that as an
    # ordinary miss. `exec` keeps the server itself as the process
    # `stopGate` terminates.
    result.serverProc = startProcess("/bin/sh",
      args = @["-c", "exec \"$0\" \"$@\" >> " &
                 quoteShell(result.scratch / "server.log") & " 2>&1",
               serverBinary(),
               "--root=" & result.scratch / "server",
               "--listen=" & address & ":" & $port])
    doAssert waitForListener(result.serverProc, address, port),
      "binary cache server did not start"
    result.serverUrl = "http://" & address & ":" & $port
    # The producer's signing key, and its public half for the consumer.
    result.producerKeyDir = result.scratch / "producer-key"
    createDir(result.producerKeyDir)
    let keyEnv = inheritedEnvTable()
    keyEnv["REPRO_BINARY_CACHE_KEY_PATH"] = result.producerKeyDir / "key.pem"
    keyEnv["REPRO_BINARY_CACHE_CERT_PATH"] = result.producerKeyDir / "cert.pem"
    let gen = run(reproBinary(), @["cache", "gen-key"], keyEnv)
    doAssert gen.code == 0, "repro cache gen-key: " & gen.output
    for token in gen.output.splitWhitespace():
      if token.len == 130 and token.allCharsInSet(HexDigits):
        result.producerPubHex = token.toLowerAscii()
    doAssert result.producerPubHex.len == 130,
      "no public key in: " & gen.output
    # The consumer container: the host's store read-only (the reprobuild
    # binaries' closure), the binaries themselves, and the gate's RunQuota
    # daemon, which gosti shares in as the container's rendezvous.
    result.startPrivateDaemon()
    result.incus.sweepStaleContainers()
    result.container = GateContainerPrefix & $getCurrentProcessId()
    var mounts = @[
      IncusDiskMount(hostPath: "/nix/store", guestPath: "/nix/store",
        readOnly: true),
      IncusDiskMount(hostPath: hostBinDir(), guestPath: GuestBinDir,
        readOnly: true),
      # Beside `bin`, as in the build tree: the engine finds the monitor shim
      # and the DSL runtime library relative to its own image.
      IncusDiskMount(hostPath: ReprobuildRoot / "build" / "lib",
        guestPath: GuestBinDir.parentDir / "lib", readOnly: true),
      # The sources an installed reprobuild ships for compiling recipes
      # (its wrapper's `REPROBUILD_SOURCE_ROOT` and sibling `*_SRC`
      # variables; `guestEngineEnv`): this workspace, read-only.
      IncusDiskMount(hostPath: hostWorkspaceRoot(),
        guestPath: GuestWorkspaceDir, readOnly: true)]
    if nixDaemon:
      # Writable only because a client connects to the socket in it; the
      # container's root is an unprivileged host subuid, so it can create
      # nothing in this root-owned directory.
      mounts.add(IncusDiskMount(hostPath: NixDaemonSocketDir,
        guestPath: NixDaemonSocketDir, readOnly: false))
    discard result.incus.provisionEphemeralClone(EphemeralIncusSpec(
      name: result.container, ephemeral: false,
      ownerToken: result.container, mounts: mounts, shareHostRunQuota: true))
    # The server's port inside the container, forwarded to this host's
    # loopback: `bind=instance` listens in the container and connects from
    # the host (https://linuxcontainers.org/incus/docs/main/reference/devices_proxy/).
    # Both sides then name the cache by the same URL.
    let proxy = result.incus.runIncus(@["config", "device", "add",
      result.container, "m17cache", "proxy",
      "listen=tcp:127.0.0.1:" & $port, "connect=tcp:127.0.0.1:" & $port,
      "bind=instance"], timeoutSec = 60)
    doAssert proxy.exitCode == 0, "incus proxy device: " & proxy.stdout
    let home = result.guestExec(@["mkdir", "-p", ConsumerHome])
    doAssert home.code == 0, "mkdir " & ConsumerHome & ": " & home.output
    # The consumer trusts the producer's key, and no other.
    let conf = "[producer]\nurl = \"" & result.serverUrl & "\"\n" &
      "trusted-public-keys = \"" & result.producerPubHex & "\"\n" &
      "priority = 10\nscope = intermediate\n"
    writeFile(result.scratch / "caches.conf", conf)
    var argv = result.incus.incusCmd[1 .. ^1]
    argv.add(@["file", "push", result.scratch / "caches.conf",
      result.container & ConsumerHome & "/caches.conf"])
    doAssert run(result.incus.incusCmd[0], argv).code == 0
    started = true
  finally:
    if not started:
      result.stopGate()

proc stopGate*(gate: var Gate) =
  ## Removes the container, stops the server and the private daemon, and
  ## deletes the scratch trees. Idempotent: a test calls it from a `finally`
  ## (an unhandled exception does not run exit procedures) and from an exit
  ## procedure (`quit` does not unwind), and the second call finds nothing
  ## left to do.
  if gate.container.len > 0 and gate.incus.containerExists(gate.container):
    let r = gate.incus.deleteContainer(gate.container)
    if r.exitCode != 0:
      echo "[gate] could not delete container ", gate.container, ": ",
        r.stdout

  gate.container = ""
  for p in [gate.serverProc, gate.daemonProc]:
    if p != nil:
      try: p.terminate() except CatchableError: discard
      discard p.waitForExit()
      p.close()
  gate.serverProc = nil
  gate.daemonProc = nil
  if gate.daemonRoot.len > 0 and dirExists(gate.daemonRoot):
    removeDir(gate.daemonRoot)
  gate.daemonRoot = ""
  if gate.scratch.len > 0 and dirExists(gate.scratch):
    # `M17_GATE_KEEP_SCRATCH=1` keeps the producer's and the guest builds'
    # reports for diagnosis; the container goes either way.
    if getEnv("M17_GATE_KEEP_SCRATCH") == "1":
      echo "[gate] scratch kept at ", gate.scratch
    else:
      removeDir(gate.scratch)
  gate.scratch = ""

proc producerBuild*(gate: var Gate; project: string;
                    extraEnv: openArray[(string, string)] = []): BuildRun =
  ## The producer's build: portable records on, published signed to the
  ## gate's cache server, with outputs (intermediate scope). `extraEnv` is
  ## the environment a corpus case's edges observe.
  # One `SharedHost` per producer build would restart its report counter, and
  # every build would write the same `report-1.json` over the last. Each
  # producer build gets its own report directory instead.
  inc gate.reportCount
  let reportDir = gate.scratch / ("producer-report-" & $gate.reportCount)
  createDir(reportDir)
  var host = SharedHost(scratch: reportDir,
    actionCacheRoot: gate.scratch / "producer-cache",
    storeRoot: gate.scratch / "producer-store")
  createDir(host.actionCacheRoot)
  createDir(host.storeRoot)
  createDir(gate.scratch / "producer-home")
  # The producer trusts the gate's server and nothing else, like the
  # consumer: without an explicit configuration it would also read the
  # host's `/etc/repro/caches.conf`, and a cache named there that already
  # holds a path-set slot for one of the records would decide what this
  # producer believes it published: the record would be reported published
  # while the gate's server never received the slot that makes it findable.
  var env = @[
      ("HOME", gate.scratch / "producer-home"),
      ("REPRO_CACHES_CONFIG", gate.scratch / "caches.conf"),
      ("REPRO_BINARY_CACHE_URL", gate.serverUrl),
      ("REPRO_BINARY_CACHE_SCOPE", "intermediate"),
      ("REPRO_BINARY_CACHE_KEY_PATH", gate.producerKeyDir / "key.pem"),
      ("REPRO_BINARY_CACHE_CERT_PATH", gate.producerKeyDir / "cert.pem")]
  env.add(extraEnv)
  result = host.build(project, portable = true, provisioning = "tarball",
    extraEnv = env, dropEnv = ["REPRO_CACHE_DISABLE"])

proc guestToolPath(): string =
  ## The consumer's `PATH`: the reprobuild binaries, then the directories of
  ## the host tools the engine's provisioning shells out to (`xz` unpacks
  ## its tool archives), which the container reaches through the read-only
  ## `/nix/store` mount, then the image's own directories. The base image
  ## ships no `xz`.
  result = GuestBinDir
  for tool in ["xz"]:
    let found = findExe(tool)
    if found.len == 0:
      raise newException(OSError, "the host has no `" & tool & "` on PATH " &
        "to lend the consumer; run the gate from the dev shell")
    let real =
      if symlinkExists(found): expandSymlink(found).absolutePath(found.parentDir)
      else: found
    let dir = (if real.startsWith("/nix/store/"): real else: found).parentDir
    if not dir.startsWith("/nix/store/"):
      raise newException(OSError, "`" & tool & "` at " & found &
        " is not under /nix/store, so the container cannot reach it")
    result.add(":" & dir)
  result.add(":/usr/bin:/bin")

proc guestEnv(home: string; substitute: bool;
              extraEnv: openArray[(string, string)]): seq[(string, string)] =
  ## The environment of an engine run in the container as the consumer, with
  ## `home` as its `HOME`: shared by its builds and its graph runs, so the
  ## two see the same caches and the same provider. `substitute` trusts the
  ## producer's cache; without it the run is the oracle's, with no remote
  ## cache and every local cache disabled. `extraEnv` is added last.
  var env = @[("HOME", home), ("PATH", guestToolPath()),
    # One store root for every consumer-side build, the oracle's included.
    # The store holds provisioned tools, never action results, so sharing it
    # gives the oracle nothing to reuse. It must be one PATH because the
    # toolchain writes it into outputs: the depfiles list store-root headers,
    # and a linked executable names the store root's loader. Two roots
    # would differ in bytes for that reason alone.
    ("REPRO_STORE_ROOT", ConsumerHome & "/store"),
    # The consumer runs reprobuild as an installed package, not from a source
    # checkout, so the monitor shim is found through the installed-package
    # arm (`resolveMonitorShimLibPath` arm 4), as for a .deb install.
    ("REPROBUILD_RUNTIME_LIBRARY_PATH", GuestBinDir.parentDir / "lib")]
  env.add(guestEngineEnv())
  # Both builds keep portable caching on, because it decides how an action
  # is LAUNCHED, not only where its results come from: with it on, an action
  # gets an allowlisted environment (its declared entries, its passthrough
  # names, the host's essential set) instead of the whole host environment.
  # An oracle with it off would run every edge in another environment, and
  # an environment case would differ for that reason alone. The oracle
  # differs only in what it may reuse: no remote cache, and every local
  # cache disabled.
  env.add(("REPRO_PORTABLE_CACHE", "1"))
  if substitute:
    env.add(("REPRO_CACHES_CONFIG", ConsumerHome & "/caches.conf"))
  else:
    env.add(("REPRO_CACHE_DISABLE", "1"))
  # The build's flags as the environment as well, for the commands that do
  # not take them (`repro graph`): one action-cache root, so a graph run finds
  # the provider the build was served instead of compiling its own, one
  # provisioning mode, so a provider compile it does run is keyed like the
  # build's, and no daemon.
  env.add(("REPROBUILD_ACTION_CACHE_ROOT", home & "/cache"))
  env.add(("REPRO_TOOL_PROVISIONING", "tarball"))
  env.add(("REPRO_DAEMON", "off"))
  env.add(extraEnv)
  env

proc overriding(env: seq[(string, string)];
                 overrides: openArray[(string, string)]): seq[(string, string)] =
  ## `env` with each variable `overrides` names set to its value there: an
  ## existing entry replaced, a new one appended. One entry per name, so the
  ## container never sees a variable twice.
  result = env
  for (name, value) in overrides:
    var found = false
    for entry in result.mitems:
      if entry[0] == name:
        entry[1] = value
        found = true
    if not found:
      result.add((name, value))

proc guestBuildAs(gate: var Gate; checkout, home: string; user: int;
                  env: seq[(string, string)];
                  extraArgs: openArray[string] = []): GuestRun =
  ## `repro build` in the container as `user`, in `checkout`, with `env`,
  ## its action cache under `home`, its report pulled back and parsed.
  inc gate.reportCount
  let report = home & "/report-" & $gate.reportCount & ".json"
  var argv = @[GuestBinDir & "/repro", "build", "--daemon=off",
    "--tool-provisioning=tarball", "--action-cache-root=" & home & "/cache",
    "--measure=trace,cache-evidence", "--log=actions",
    "--write-report=" & report]
  argv.add(extraArgs)
  let r = gate.guestExec(argv, user = user, env = env, cwd = checkout)
  result.code = r.code
  result.output = r.output
  let local = gate.scratch / ("guest-report-" & $gate.reportCount & ".json")
  if gate.pullFile(report, local):
    result.reportJson = readFile(local)
    let parsed = parseJson(result.reportJson)
    for action in parsed["actions"]:
      let id = action["id"].getStr()
      result.edges[id] = EdgeOutcome(id: id,
        launched: action{"launched"}.getBool(),
        cacheDecision: action{"cacheDecision"}.getStr())
      for output in action{"evidence"}{"declaredOutputs"}.getElems():
        if output.getStr() notin result.declaredOutputs:
          result.declaredOutputs.add(output.getStr())
    result.providerBinary = parsed{"providerBinary"}.getStr()
    for action in parsed{"providerCompileActions"}.getElems():
      result.providerCompile.add(EdgeOutcome(id: action{"id"}.getStr(),
        launched: action{"launched"}.getBool(),
        cacheDecision: action{"cacheDecision"}.getStr(),
        cacheMissReason: action{"cacheMissReason"}.getStr(),
        cachePublishSkipReason: action{"cachePublishSkipReason"}.getStr()))
    for entry in parsed{"trace"}.getElems():
      let id = entry{"actionId"}.getStr()
      let event = TraceEvent(event: entry{"event"}.getStr(),
        detail: entry{"detail"}.getStr())
      if id in result.edges:
        result.edges[id].trace.add(event)
      for item in result.providerCompile.mitems:
        if item.id == id: item.trace.add(event)

proc guestBuild*(gate: var Gate; checkout, home: string;
                 substitute: bool;
                 extraEnv: openArray[(string, string)] = [];
                 user = ConsumerUid): GuestRun =
  ## A build in the container as the consumer (`user`, root unless a gate
  ## says otherwise), in `checkout`, with `home` as its `HOME` and an action
  ## cache and store under it (see `guestEnv`). `extraEnv` is added last, so
  ## a case can set what its edges observe.
  gate.guestBuildAs(checkout, home, user,
    guestEnv(home, substitute, extraEnv))

const
  GuestProducerUid* = 1500
    ## The in-container producer's account (`prepareGuestProducer`).
  GuestOrdinaryConsumerUid* = 1501
    ## An ordinary consumer account (`prepareGuestAccount`), for a gate whose
    ## consumer cannot be root (`guestNixQueryEnv`).

proc chownGuest*(gate: Gate; uid: int; path: string) =
  ## `path`, recursively, owned by `uid` in the container.
  doAssert gate.guestExec(@["chown", "-R", $uid & ":" & $uid, path]).code == 0

proc prepareGuestAccount*(gate: Gate; uid: int; name, home: string;
                          signingKey: bool) =
  ## An ordinary account in the container, `uid`, with `home` holding the
  ## gate's caches configuration and, when `signingKey`, the producer's
  ## signing key. Not root, so the host RunQuota rendezvous is out of its
  ## reach: its builds run without RunQuota (`--no-runquota`, or
  ## `REPROBUILD_NO_RUNQUOTA` where a command has no such flag), as the host
  ## producer's do.
  discard gate.guestExec(@["useradd", "-u", $uid, "-M", "-d", home, name])
  doAssert gate.guestExec(@["mkdir", "-p", home]).code == 0
  var files = @[(gate.scratch / "caches.conf", "caches.conf")]
  if signingKey:
    files.add((gate.producerKeyDir / "key.pem", "key.pem"))
    files.add((gate.producerKeyDir / "cert.pem", "cert.pem"))
  for (local, fileName) in files:
    var argv = gate.incus.incusCmd[1 .. ^1]
    argv.add(@["file", "push", local, gate.container & home & "/" & fileName])
    let r = run(gate.incus.incusCmd[0], argv)
    doAssert r.code == 0, "push " & fileName & ": " & r.output
  gate.chownGuest(uid, home)

proc prepareGuestProducer*(gate: Gate; home: string) =
  ## The producer's account (`GuestProducerUid`): a producer that runs the
  ## SAME installed engine as the consumer, for an edge whose identity
  ## includes the engine's own installation and environment (the provider
  ## compile).
  gate.prepareGuestAccount(GuestProducerUid, "m17producer", home,
    signingKey = true)

proc guestProducerBuild*(gate: var Gate; checkout, home: string;
                         extraEnv: openArray[(string, string)] = []):
                         GuestRun =
  ## The producer's build in the container (`prepareGuestProducer` first):
  ## the consumer's installed engine and environment, with its own `HOME`,
  ## store root and action cache, portable records on, published signed to
  ## the gate's server with outputs (intermediate scope). `checkout` must be
  ## owned by `GuestProducerUid`.
  var env = guestEnv(home, substitute = true, [])
  env = env.overriding([
    ("REPRO_STORE_ROOT", home & "/store"),
    ("REPRO_CACHES_CONFIG", home & "/caches.conf"),
    ("REPRO_BINARY_CACHE_URL", gate.serverUrl),
    ("REPRO_BINARY_CACHE_SCOPE", "intermediate"),
    ("REPRO_BINARY_CACHE_KEY_PATH", home & "/key.pem"),
    ("REPRO_BINARY_CACHE_CERT_PATH", home & "/cert.pem")])
  env = env.overriding(extraEnv)
  gate.guestBuildAs(checkout, home, GuestProducerUid, env,
    extraArgs = ["--no-runquota"])

proc guestGraph*(gate: var Gate; checkout, home: string; substitute: bool;
                 extraEnv: openArray[(string, string)] = [];
                 user = ConsumerUid):
                 tuple[code: int, json: string, output: string] =
  ## `repro graph --json` in the container as the consumer, in `checkout`,
  ## with the same environment as `guestBuild` for that `home`: the build
  ## graph the project's provider emits. The JSON goes to a file in the
  ## container, pulled back whole, so the engine's diagnostics on stdout and
  ## stderr cannot mix into it.
  inc gate.reportCount
  let graphFile = home & "/graph-" & $gate.reportCount & ".json"
  let env = guestEnv(home, substitute, extraEnv)
  # `repro graph` takes neither `--daemon` nor `--action-cache-root` nor
  # `--tool-provisioning`; `guestEnv` sets all three as variables.
  let r = gate.guestExec(@["sh", "-c", "exec " & quoteShell(GuestBinDir &
    "/repro") & " graph --json > " & quoteShell(graphFile)],
    user = user, env = env, cwd = checkout)
  result.code = r.code
  result.output = r.output
  let local = gate.scratch / ("guest-graph-" & $gate.reportCount & ".json")
  if gate.pullFile(graphFile, local):
    result.json = readFile(local)

proc guestFileDigest*(gate: Gate; guestPath: string): string =
  ## SHA-256 of one file in the container, or "" when it cannot be read.
  let r = gate.guestExec(@["sha256sum", guestPath])
  if r.code == 0: r.output.strip().split(' ')[0] else: ""

proc guestTreeDigests*(gate: Gate; checkout: string): OrderedTable[string, string] =
  ## Relative path -> SHA-256 of every regular file under `checkout` in the
  ## container: the sources, and the build outputs under `.repro/build`.
  ## `.git`, the rest of `.repro`, and `.repro/build/repro` (the engine's own
  ## state: its caches, reports and evidence, which name the build's `HOME`
  ## and cache root) are excluded. Two builds of the same sources compare
  ## equal exactly when every output is byte-identical. A tree with no
  ## `.repro/build` (a build that failed before producing anything) simply
  ## lists the sources.
  let r = gate.guestExec(@["sh", "-c", "cd '" & checkout & "' && { " &
    "find . -path ./.git -prune -o -path ./.repro -prune -o -type f -print0; " &
    "[ -d .repro/build ] && find .repro/build -path .repro/build/repro " &
    "-prune -o -type f -print0; } | sort -z | xargs -0 -r sha256sum"])
  doAssert r.code == 0, "sha256sum over " & checkout & ": " & r.output
  for line in r.output.splitLines():
    let parts = line.split("  ", maxsplit = 1)
    if parts.len == 2:
      result[parts[1]] = parts[0]

proc sourcesAndOutputs*(tree: OrderedTable[string, string];
                        checkout: string;
                        declared: openArray[string]):
    OrderedTable[string, string] =
  ## `tree` (from `guestTreeDigests`) reduced to what V1 compares: every
  ## source, and under `.repro/build` only the edges' declared outputs. A
  ## byproduct an edge leaves beside its outputs (a compiler's depfile) is
  ## not something a substitution reproduces, so a fresh build has it and a
  ## substituted one does not.
  var keep: seq[string]
  for output in declared:
    keep.add(output.relativePath(checkout))
  for path, digest in tree:
    if not path.startsWith(".repro/build/") or path in keep:
      result[path] = digest

proc treeDifference*(a, b: OrderedTable[string, string]): seq[string] =
  ## The files whose bytes, or presence, differ between `a` and `b`.
  for path, digest in a:
    if path notin b: result.add(path & " (only in the first)")
    elif b[path] != digest: result.add(path & " (bytes differ)")
  for path in b.keys:
    if path notin a: result.add(path & " (only in the second)")

proc guestFileBytes*(gate: Gate; guestPath: string): string =
  ## The bytes of a file in the container, or "" when it is absent.
  let local = gate.scratch / ("pulled-" & $epochTime().int & "-" &
    guestPath.extractFilename)
  if gate.pullFile(guestPath, local): readFile(local) else: ""

# ---------------------------------------------------------------------------
# The channels project: the §4 corpus channels the C example cannot carry.
# ---------------------------------------------------------------------------
#
# On Linux the store root holds one observable toolchain: the Bootlin GCC
# toolchain, whose binaries the engine relocates into it. So every channel
# here is carried by `gcc` itself.
#
# * Not a shell. The store-root `bash` is now observable: the catalog ships
#   a dynamically linked build relocated onto the gcc prefix. But it runs
#   through that loader at the store root's physical path, so an edge that
#   runs it is no more portable than a program the build links (next item).
# * Not a program the build compiles: the toolchain's link specs write the
#   store root's physical path into every executable it links (loader and
#   runpath), so such an executable, and every edge that runs it, is
#   non-portable.
# * Not `python3`, `perl` or `make`: the catalog has no Linux tarball of the
#   last two, and its `python3` needs an FHS loader a NixOS producer lacks.
#
# A monitor loss also disables the action cache for the rest of its build,
# so no canary shares a build with these edges.

const
  ChannelEpochVar* = "SOURCE_DATE_EPOCH"
    ## Declared as a passthrough on `ChannelEpochEdge` and read by `cc1`
    ## through `getenv`: it sets what `__DATE__` and `__TIME__` expand to.
    ## Only a declared passthrough reaches an action at all: portable caching
    ## launches actions with an allowlisted environment.
  ChannelProducerEnv* = [(ChannelEpochVar, "1700000000")]
    ## What the producer's build observed. The consumer's control and every
    ## file mutation build with these same values.
  ChannelNextCompileEdge* = "m17-channels-next-compile"
  ChannelHelperEdge* = "m17-channels-probed-helper"
  ChannelEpochEdge* = "m17-channels-observed-env"
  ChannelAllEdge* = "m17-channels-all"
  ChannelProbesEdge* = "m17-channels-probes"
    ## Preprocesses `src/probes.c`, whose includes carry the blind cases'
    ## probe shapes (§4 item 2): a parent walk, names that differ only in
    ## case or in Unicode normalization, a dangling link, a search-path
    ## probe and a header beside the including file.
  ChannelSiteEdge* = "m17-channels-site-probe"
    ## Preprocesses `src/site.c`, which only tests for a header two levels
    ## above `src/`: a probe outside every logical root, absent on the
    ## producer.
  ChannelLinkedHelperEdge* = "m17-channels-linked-helper"
    ## Like `ChannelHelperEdge`, but `tools2/as` is a link to `as.real`, so
    ## the executable bit gcc tests is behind a link.
  ChannelPchDirEdge* = "m17-channels-pch-dir"
    ## Compiles `src/pch.c`, whose first line includes `p.h`, found through
    ## `-I inc/p`. Beside it stands `inc/p/p.h.gch/`, a directory: cpplib
    ## then reads every entry of that directory as a candidate precompiled
    ## header (`pch_open_file`) and, finding none valid, reads `p.h`. The
    ## directory's membership is the channel (§4 item 1, "a new entry in an
    ## enumerated directory"): a valid precompiled header added there
    ## replaces `p.h`, and no read the producer made names it.
  ChannelEdges* = [ChannelNextCompileEdge, ChannelHelperEdge,
    ChannelEpochEdge, ChannelProbesEdge, ChannelSiteEdge,
    ChannelLinkedHelperEdge, ChannelPchDirEdge, ChannelAllEdge]
    ## The edges whose control must substitute: each carries one channel.
  ChannelOutsideEdge* = "m17-channels-outside-root"
    ## Preprocesses `#include "/etc/hostname"`: a read outside every logical
    ## root, different on the producer and the consumer. Its record is not
    ## portable, so it must never substitute: the
    ## `resolve-outside-logical-roots` falsifier makes it substitute the
    ## producer's bytes.
  ChannelTimestampEdge* = "m17-channels-timestamp-policy"
    ## Preprocesses `src/stamp.c` under the timestamp input-check policy.
    ## Such a record never leaves its host, so this edge must never
    ## substitute; the `publish-timestamp-policy` falsifier publishes it.

const
  NfdCafe* = "cafe\xcc\x81.h"
    ## `café.h` decomposed (NFD): `e` and a combining acute accent.
  NfcCafe* = "caf\xc3\xa9.h"
    ## `café.h` composed (NFC). A different name on Linux.
  ChannelLinkSetup* = "ln -s ../../gen/override.h inc/q/override.h && " &
    "ln -s as.real tools2/as"
    ## The channels project's symbolic links, made in the checkout after the
    ## copy: `inc/q/override.h` dangles (no `gen/`), and `tools2/as` names
    ## `as.real`. Made by a shell on both sides rather than copied, so the
    ## copy into the container never has to carry a link.

proc writeChannelsProject*(dest: string) =
  ## A project whose edges each carry one corpus channel:
  ##
  ## * a header found by `#include_next` (`inc/a/cfg.h` forwards to
  ##   `inc/b/cfg.h`);
  ## * a helper whose executable bit decides whether it runs: `gcc -B
  ##   tools/` executes `tools/as` as its assembler only while it is
  ##   executable, and falls back to the toolchain's own otherwise. The
  ##   helper is not a program, so the compile fails exactly when its bit is
  ##   set;
  ## * a passthrough variable `cc1` reads through `getenv`
  ##   (`SOURCE_DATE_EPOCH`);
  ## * a read outside every logical root (`ChannelOutsideEdge`);
  ## * a timestamp-policy edge (`ChannelTimestampEdge`);
  ## * a directory gcc enumerates, a precompiled-header directory
  ##   (`ChannelPchDirEdge`);
  ## * the blind cases' probes (`ChannelProbesEdge`, `ChannelSiteEdge`,
  ##   `ChannelLinkedHelperEdge`). Their links come from `ChannelLinkSetup`,
  ##   run after this.
  ##
  ## Every output is under `.repro/build`, where the gate compares bytes, and
  ## the compiles map the checkout's prefix away so their objects are
  ## reproducible across checkouts (§3).
  createDir(dest / "src")
  createDir(dest / "inc" / "a")
  createDir(dest / "inc" / "b")
  createDir(dest / "tools")
  createDir(dest / "tools2")
  createDir(dest / "inc" / "q")
  createDir(dest / "inc" / "z")
  createDir(dest / "src" / "walkdir")
  writeFile(dest / "src" / "walkdir" / ".keep", "")
  writeFile(dest / "src" / "next.c",
    "#include <cfg.h>\n\nint cfg_value(void) {\n    return CFG_VALUE;\n}\n")
  writeFile(dest / "inc" / "a" / "cfg.h",
    "#ifndef M17_CFG_A_H\n#define M17_CFG_A_H\n#include_next <cfg.h>\n" &
    "#endif\n")
  writeFile(dest / "inc" / "b" / "cfg.h",
    "#ifndef M17_CFG_B_H\n#define M17_CFG_B_H\n#define CFG_VALUE 1\n#endif\n")
  writeFile(dest / "src" / "helper.c", "int helper(void) { return 7; }\n")
  writeFile(dest / "tools" / "as", "not a program\n")
  setFilePermissions(dest / "tools" / "as", {fpUserRead, fpUserWrite,
    fpGroupRead, fpOthersRead})
  writeFile(dest / "src" / "epoch.c",
    "const char *built = __DATE__ \" \" __TIME__;\n")
  writeFile(dest / "src" / "outside.c", "#include \"/etc/hostname\"\n")
  writeFile(dest / "src" / "stamp.c", "int stamp = 1;\n")
  writeFile(dest / "src" / "probes.c",
    "#include \"walkdir/../walk.h\"\n#include \"Mode.h\"\n" &
    "#include \"" & NfdCafe & "\"\n#include \"override.h\"\n" &
    "#include \"absent5.h\"\n#include \"util.h\"\n" &
    "const int probes[] = { WALK, MODE, CAFE, OVERRIDE, A5, UTIL };\n")
  writeFile(dest / "src" / "walk.h", "#define WALK 1\n")
  writeFile(dest / "inc" / "q" / "Mode.h", "#define MODE 1\n")
  writeFile(dest / "inc" / "q" / "mode.h", "#define MODE 1\n")
  writeFile(dest / "inc" / "q" / NfdCafe, "#define CAFE 1\n")
  writeFile(dest / "inc" / "q" / NfcCafe, "#define CAFE 1\n")
  writeFile(dest / "inc" / "z" / "override.h", "#define OVERRIDE 0\n")
  writeFile(dest / "inc" / "z" / "absent5.h", "#define A5 0\n")
  writeFile(dest / "inc" / "z" / "util.h", "#define UTIL 1\n")
  writeFile(dest / "src" / "site.c",
    "#if __has_include(\"../../site.h\")\n#include \"../../site.h\"\n" &
    "#endif\n#ifdef SITE\nint site = SITE;\n#else\nint site = 0;\n#endif\n")
  writeFile(dest / "tools2" / "as.real", "not a program\n")
  setFilePermissions(dest / "tools2" / "as.real", {fpUserRead, fpUserWrite,
    fpGroupRead, fpOthersRead})
  # The precompiled-header directory: one entry, not a valid header, so the
  # compile reads `p.h`. `inc/p2/p.h` is what a mutation precompiles into
  # that directory; no edge includes it.
  createDir(dest / "inc" / "p" / "p.h.gch")
  createDir(dest / "inc" / "p2")
  writeFile(dest / "src" / "pch.c",
    "#include \"p.h\"\n\nint p_value(void) {\n    return P_VALUE;\n}\n")
  writeFile(dest / "inc" / "p" / "p.h", "#define P_VALUE 1\n")
  writeFile(dest / "inc" / "p" / "p.h.gch" / "placeholder",
    "not a precompiled header\n")
  writeFile(dest / "inc" / "p2" / "p.h", "#define P_VALUE 2\n")
  writeFile(dest / "src" / "all.c", "int all = 1;\n")
  # Every channel edge states `hybrid`: an edge that states no policy, and
  # whose tools declare none, takes `timestamp`, and such a record never
  # leaves its host. Only `TIMESTAMPEDGE` takes `timestamp`, on purpose.
  writeFile(dest / "repro.nim", """import std/os
import repro_project_dsl

package m17channels:
  uses:
    "gcc >=11"

  build:
    let root = activeProviderProjectRoot()
    let outDir = root / ".repro/build/channels"
    createDir(outDir)
    let prefixMap = "-ffile-prefix-map=" & root & "=."
    proc gccEdge(id: string; args: seq[string]; source, output: string;
                 policy = acfpHybrid): BuildActionDef =
      buildAction(id = id,
        call = inlineExecCall(@["gcc", prefixMap] & args &
          @["-o", output, root / source], root),
        inputs = @[root / source], outputs = @[output], pool = "compile",
        dependencyPolicy = automaticMonitorPolicy(),
        actionCachePolicy = policy, toolIdentityRefs = @["gcc"])
    let nextCompile = gccEdge("NEXTCOMPILE",
      @["-c", "-I", root / "inc/a", "-I", root / "inc/b"], "src/next.c",
      outDir / "next.o")
    let helper = gccEdge("HELPER", @["-c", "-B", root / "tools/"],
      "src/helper.c", outDir / "helper.o")
    var epoch = gccEdge("EPOCHEDGE", @["-E", "-P"], "src/epoch.c",
      outDir / "epoch.i")
    appendRegisteredActionEnvPassthrough(epoch, ["EPOCHVAR"])
    let outside = gccEdge("OUTSIDEEDGE", @["-E", "-P"], "src/outside.c",
      outDir / "outside.i")
    let stamp = gccEdge("TIMESTAMPEDGE", @["-E", "-P"], "src/stamp.c",
      outDir / "stamp.i", policy = acfpTimestamp)
    let probes = gccEdge("PROBESEDGE", @["-E", "-P", "-I", root / "inc/q",
      "-I", root / "inc/z"], "src/probes.c", outDir / "probes.i")
    let site = gccEdge("SITEEDGE", @["-E", "-P"], "src/site.c",
      outDir / "site.i")
    let linkedHelper = gccEdge("LINKEDHELPER", @["-c", "-B",
      root / "tools2/"], "src/helper.c", outDir / "helper2.o")
    let pchDir = gccEdge("PCHDIREDGE", @["-c", "-I", root / "inc/p"],
      "src/pch.c", outDir / "pch.o")
    let allObj = outDir / "all.o"
    let all = buildAction(id = "ALLEDGE",
      call = inlineExecCall(@["gcc", prefixMap, "-c", "-o", allObj,
        root / "src/all.c"], root),
      deps = @[nextCompile.id, helper.id, epoch.id, outside.id, stamp.id,
        probes.id, site.id, linkedHelper.id, pchDir.id],
      inputs = @[root / "src/all.c"], outputs = @[allObj], pool = "compile",
      dependencyPolicy = automaticMonitorPolicy(),
      actionCachePolicy = acfpHybrid, toolIdentityRefs = @["gcc"])
    defaultBuildAction(all)
""".multiReplace(("NEXTCOMPILE", ChannelNextCompileEdge),
    ("HELPER", ChannelHelperEdge), ("EPOCHEDGE", ChannelEpochEdge),
    ("EPOCHVAR", ChannelEpochVar), ("ALLEDGE", ChannelAllEdge),
    ("OUTSIDEEDGE", ChannelOutsideEdge),
    ("TIMESTAMPEDGE", ChannelTimestampEdge),
    ("PROBESEDGE", ChannelProbesEdge), ("SITEEDGE", ChannelSiteEdge),
    ("LINKEDHELPER", ChannelLinkedHelperEdge),
    ("PCHDIREDGE", ChannelPchDirEdge)))
  # A Git checkout with one commit, as the example's copy is.
  commitCheckout(dest)

# ---------------------------------------------------------------------------
# The §6 canary: an edge the monitor cannot observe, which must never
# publish. It is its own project, built on its own: a monitor loss disables
# the action cache for the rest of its build. It asserts the refusal on the
# producer (no record published) and, on the consumer, that the edge is not
# substituted.
#
# §6 lists two Linux canaries this corpus does not carry:
#
# * "a build on a host where the monitor is unavailable, simulated with the
#   documented monitor-off setting". No such setting exists any more: the
#   `REPRO_MONITOR_BYPASS` escape hatch was removed, and without a monitor
#   a monitored cacheable edge fails rather than running unobserved, so
#   nothing reaches publication;
# * "a Level-1 capture". On Linux io-mon publishes each dependency to shared
#   memory before the hooked call returns (lossless capture), so there is no
#   read batch for a kill to lose, and the kill-before-flush loss, the only
#   Level-1 class, cannot arise. The batched writer survives on macOS and
#   Windows, where that canary belongs.
# ---------------------------------------------------------------------------

const
  CanaryEdge* = "m17-canary"
    ## The canary project's edge that must not publish.

const CanaryLinkEdge* = "m17-canary-static-link"
  ## Links the canary's copy program with `-static`. An ordinary compile,
  ## fully observed; it runs before the canary.

proc writeCanaryProject*(dest: string) =
  ## A project whose `CanaryEdge` copies `src/input.txt` to
  ## `.repro/build/canary/out.txt` with a program the project links
  ## statically (`CanaryLinkEdge`, from the store-root gcc's `libc.a`), so it
  ## has no `PT_INTERP`: the monitor's shim cannot be preloaded into it, and
  ## the read is never observed.
  ##
  ## The canary used to run the store-root `bash`, when the catalog's Linux
  ## bash was a static build. The catalog now ships a dynamically linked
  ## bash, which the monitor observes and which publishes rightly, so the
  ## canary carries its own static image instead of depending on what the
  ## catalog ships.
  createDir(dest / "src")
  writeFile(dest / "src" / "input.txt", "canary-orig\n")
  writeFile(dest / "src" / "copy.c", """#include <stdio.h>

int main(int argc, char **argv) {
    if (argc != 3) return 2;
    FILE *in = fopen(argv[1], "rb");
    FILE *out = fopen(argv[2], "wb");
    if (!in || !out) return 1;
    int c;
    while ((c = fgetc(in)) != EOF) fputc(c, out);
    return fclose(out) != 0;
}
""")
  writeFile(dest / "repro.nim", """import std/os
import repro_project_dsl

package m17canary:
  uses:
    "gcc >=11"

  build:
    let root = activeProviderProjectRoot()
    let outDir = root / ".repro/build/canary"
    createDir(outDir)
    let copy = outDir / "copy"
    let link = buildAction(id = "LINKEDGE",
      call = inlineExecCall(@["gcc", "-ffile-prefix-map=" & root & "=.",
        "-static", "-o", copy, root / "src/copy.c"], root),
      inputs = @[root / "src/copy.c"], outputs = @[copy], pool = "compile",
      dependencyPolicy = automaticMonitorPolicy(),
      actionCachePolicy = acfpHybrid, toolIdentityRefs = @["gcc"])
    let output = outDir / "out.txt"
    let canary = buildAction(id = "CANARYEDGE",
      call = inlineExecCall(@[copy, root / "src/input.txt", output], root),
      deps = @[link.id],
      inputs = @[root / "src/input.txt", copy], outputs = @[output],
      dependencyPolicy = automaticMonitorPolicy(),
      actionCachePolicy = acfpHybrid)
    defaultBuildAction(canary)
""".multiReplace(("CANARYEDGE", CanaryEdge), ("LINKEDGE", CanaryLinkEdge)))
  commitCheckout(dest)
