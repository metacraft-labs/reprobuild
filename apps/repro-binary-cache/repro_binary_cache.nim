## ReproOS-Generations-And-Foreign-Packages A2 — repro-binary-cache CLI.
##
## Drives the HTTP server defined in
## ``libs/repro_binary_cache_server/src/repro_binary_cache_server/server.nim``.
## On startup it:
##
##   * Materialises the on-disk layout under ``--root``
##     (``/var/lib/repro-binary-cache`` on the deployed repro-cache distro).
##   * Loads or generates the persistent ECDSA-P256 producer keypair
##     at ``<root>/trust/server-ecdsa-p256.{key,cert}``.
##   * Writes the ``cache-info.bin`` record under
##     ``<root>/index/`` so a client can poll the advertised
##     ``StoreDir`` + priority + mass-query flag + producer pubkey
##     without hitting the network.
##   * Binds the REST handlers on ``--listen`` (defaults to
##     ``0.0.0.0:7878``).
##
## Idempotent: rerunning against a populated ``--root`` reloads the
## existing producer key + manifests; no state is reset.

import std/[asyncdispatch, os, parseopt, sets, strutils]

import repro_binary_cache_server
import repro_local_store
import repro_daemon_core/windows_service

const
  WindowsCacheStateDir* = r"C:\ProgramData\reprobuild-binary-cache"
    ## The DEFAULT on-disk root on Windows, and the value the packaging
    ## layer renders into the service's command line.
    ##
    ## Distribution-And-Packaging M1's N22: the MSI registered the
    ## service with the POSIX ``--root=/var/lib/repro-binary-cache``,
    ## which is not a path Windows has. ``%ProgramData%`` is the
    ## machine-wide state location every Windows install has and the one
    ## a LocalSystem service can write; it is spelled out rather than
    ## taken from the environment because the SCM does NOT expand
    ## environment references in a service's argument list, so a
    ## ``%ProgramData%`` left unexpanded would become a literal
    ## directory of that name.
    ##
    ## Pinned against the packaging layer's copy by
    ## ``t_packaging_service_exec_args`` -- two spellings of one fact are
    ## exactly the shape that drifts.
  WindowsServiceName* = "repro-binary-cache"
    ## The SCM service name the MSI's ``ServiceInstall`` row registers.
    ## Pinned against the packaging layer's ``ServiceDef.name`` by
    ## ``t_packaging_service_exec_args``: the name the binary answers to
    ## and the name the installer enrols MUST be one string, and nothing
    ## in Windows tells you when they are two.
  PosixCacheStateDir* = "/var/lib/repro-binary-cache"
    ## The same fact on Linux/macOS. See ``WindowsCacheStateDir``.

proc defaultCacheRoot*(): string =
  when defined(windows): WindowsCacheStateDir
  else: PosixCacheStateDir

const
  Usage = """
repro-binary-cache — ReproOS-Generations-And-Foreign-Packages A2 daemon.

Usage:
  repro-binary-cache [--root=PATH] [--listen=HOST:PORT] [--store-dir=PATH]

Options:
  --root=PATH         On-disk layout root. Default: $REPRO_BINARY_CACHE_ROOT,
                      else /var/lib/repro-binary-cache (POSIX) or
                      C:\ProgramData\reprobuild-binary-cache (Windows).
  --listen=HOST:PORT  Bind address. Default: 0.0.0.0:7878.
  --store-dir=PATH    Value advertised in GET /cache-info as StoreDir.
                      Default: <root>/store.
  --tls-cert=PATH     PEM certificate for HTTPS. When BOTH --tls-cert and
                      --tls-key are set (or REPRO_BINARY_CACHE_TLS_CERT /
                      _TLS_KEY), the server serves over TLS; otherwise it
                      serves plain HTTP (unchanged). Requires -d:ssl.
  --tls-key=PATH      PEM private key for the HTTPS cert.
  --allowed-signers=PATH
                      Publish-authorization allowlist: one 130-char hex
                      ECDSA-P256 producer pubkey per non-blank/#-line.
                      When set (or via REPRO_BINARY_CACHE_ALLOWED_SIGNERS),
                      POST /publish is ENFORCED — a manifest whose producer
                      pubkey is not listed is rejected 403 with NOTHING
                      stored. Unset ⇒ permissive (v1 default). The server's
                      own producer key is always allowed.
  --sentinel-token-file=PATH
                      Bearer token that POST and DELETE /sentinel/<key>
                      must present (Authorization: Bearer <token>). One
                      line of at least 32 characters from A-Z a-z 0-9
                      - . _ ~ + / (optional trailing '='), for example
                      `openssl rand -hex 32`, in a regular file that is
                      not a symlink; on POSIX owned by the server's user
                      with mode 0600. Default: <root>/trust/sentinel-token when it
                      exists (or REPRO_BINARY_CACHE_SENTINEL_TOKEN_FILE).
                      With no token, sentinel writes are refused (403);
                      a token file that fails these checks stops the
                      server. GET /sentinel/<key> needs no token.
  --print-pubkey      Print the producer ECDSA-P256 public key hex on
                      stdout AND keep running. Useful for trust-anchor
                      provisioning + integration tests.
  --once              Bind, print the producer key, then exit without
                      entering the accept loop. Test-only.
  -h, --help          Show this help.

The server runs forever once bound. Logs go to stderr.
"""

type
  CliOpts = object
    root: string
    listen: string
    storeDir: string
    tlsCert: string
    tlsKey: string
    allowedSigners: string
    sentinelTokenFile: string
    printPubkey: bool
    once: bool
    showHelp: bool

proc parseCli(): CliOpts =
  result.listen = DefaultListenAddr
  result.root = getEnv("REPRO_BINARY_CACHE_ROOT", defaultCacheRoot())
  result.tlsCert = getEnv("REPRO_BINARY_CACHE_TLS_CERT", "")
  result.tlsKey = getEnv("REPRO_BINARY_CACHE_TLS_KEY", "")
  result.allowedSigners = getEnv("REPRO_BINARY_CACHE_ALLOWED_SIGNERS", "")
  result.sentinelTokenFile = getEnv("REPRO_BINARY_CACHE_SENTINEL_TOKEN_FILE", "")
  var p = initOptParser(commandLineParams())
  while true:
    p.next()
    case p.kind
    of cmdEnd:
      break
    of cmdShortOption, cmdLongOption:
      case p.key.toLowerAscii()
      of "h", "help":
        result.showHelp = true
      of "root":
        result.root = p.val
      of "listen":
        result.listen = p.val
      of "store-dir", "storedir":
        result.storeDir = p.val
      of "tls-cert", "tlscert":
        result.tlsCert = p.val
      of "tls-key", "tlskey":
        result.tlsKey = p.val
      of "allowed-signers", "allowedsigners":
        result.allowedSigners = p.val
      of "sentinel-token-file", "sentineltokenfile":
        result.sentinelTokenFile = p.val
      of "print-pubkey", "printpubkey":
        result.printPubkey = true
      of "once":
        result.once = true
      else:
        stderr.writeLine("unknown option: --" & p.key)
        quit(2)
    of cmdArgument:
      stderr.writeLine("unexpected positional argument: " & p.key)
      quit(2)

proc hex65(pub: PublicKeyBytes): string =
  const HexChars = "0123456789abcdef"
  result = newStringOfCap(130)
  for b in pub:
    result.add(HexChars[int(b shr 4) and 0x0f])
    result.add(HexChars[int(b) and 0x0f])

proc main(asService = false) {.async.} =
  let opts = parseCli()
  if opts.showHelp:
    echo Usage
    quit(0)
  if asService:
    # BEFORE the first ``stderr.writeLine`` below. A service inherits no
    # standard handles and Nim's ``File`` write RAISES when the write
    # does not complete, so an un-redirected progress line is a crash
    # rather than a lost message.
    discard redirectStdioToFile(opts.root / "logs" / "service.log")
    stderr.writeLine("repro-binary-cache: started by the Windows Service " &
                     "Control Manager")
  if opts.root.len == 0:
    stderr.writeLine("--root or REPRO_BINARY_CACHE_ROOT is required")
    quit(2)
  # A4 P4 / Debt 2 — env-driven cap config. 0 disables the
  # corresponding cap; the operator handbook documents the per-host
  # tuning recipe. The pin-list lives at
  # ``recipes/cache/pinned-entries.txt`` in production; the operator
  # can override the path via REPRO_BINARY_CACHE_PIN_LIST.
  let softCap = block:
    let raw = getEnv("REPRO_BINARY_CACHE_SOFT_CAP_BYTES")
    if raw.len == 0: DefaultSoftCapBytes
    else:
      try: parseBiggestInt(raw).int64
      except ValueError:
        stderr.writeLine("WARN: invalid REPRO_BINARY_CACHE_SOFT_CAP_BYTES=" & raw &
                         "; falling back to default")
        DefaultSoftCapBytes
  let hardCap = block:
    let raw = getEnv("REPRO_BINARY_CACHE_HARD_CAP_BYTES")
    if raw.len == 0: DefaultHardCapBytes
    else:
      try: parseBiggestInt(raw).int64
      except ValueError:
        stderr.writeLine("WARN: invalid REPRO_BINARY_CACHE_HARD_CAP_BYTES=" & raw &
                         "; falling back to default")
        DefaultHardCapBytes
  let pinListPath = getEnv("REPRO_BINARY_CACHE_PIN_LIST", "")
  let state = openBinaryCacheServer(opts.root, opts.storeDir,
                                    softCapBytes = softCap,
                                    hardCapBytes = hardCap,
                                    pinListPath = pinListPath)
  defer: close(state)
  # Windows-Runner-Binary-Cache-Deploy M6 — publish-authorization allowlist.
  # Load from --allowed-signers (or REPRO_BINARY_CACHE_ALLOWED_SIGNERS)
  # when set; the server's own key is always allowed. Absent ⇒ permissive.
  if opts.allowedSigners.len > 0:
    if not fileExists(opts.allowedSigners):
      stderr.writeLine("--allowed-signers file not found: " & opts.allowedSigners)
      quit(2)
    loadAllowedSignersFile(state, opts.allowedSigners)
    stderr.writeLine("repro-binary-cache publish authz ENFORCED (" &
      $state.allowedSigners.publicKeys.len & " allowed signer(s))")
  # Sentinel write authorization: fail closed. An explicit token file must
  # exist; the default one is optional. Either one, when present, must pass
  # every check in ``loadSentinelTokenFile`` or the server does not start.
  let tokenPath =
    if opts.sentinelTokenFile.len > 0: opts.sentinelTokenFile
    else: opts.root / "trust" / SentinelTokenFileName
  if opts.sentinelTokenFile.len > 0 or fileExists(tokenPath) or
     symlinkExists(tokenPath) or dirExists(tokenPath):
    try:
      state.sentinelToken = loadSentinelTokenFile(tokenPath)
    except SentinelError as e:
      stderr.writeLine("repro-binary-cache: " & e.msg)
      quit(2)
    stderr.writeLine("repro-binary-cache sentinel writes ENABLED (token from " &
      tokenPath & ")")
  else:
    stderr.writeLine("repro-binary-cache sentinel writes DISABLED (no token at " &
      tokenPath & ")")
  if opts.printPubkey or opts.once:
    stdout.writeLine(hex65(state.producerKeypair.publicKey))
    stdout.flushFile()
  if opts.once:
    return
  let srv = newBinaryCacheHttpServer(state)
  # Windows-Runner-Binary-Cache-Deploy M6 — opt-in HTTPS.
  if opts.tlsCert.len > 0 or opts.tlsKey.len > 0:
    if opts.tlsCert.len == 0 or opts.tlsKey.len == 0:
      stderr.writeLine("--tls-cert and --tls-key must be set together")
      quit(2)
    srv.tlsCertFile = opts.tlsCert
    srv.tlsKeyFile = opts.tlsKey
  await srv.start(opts.listen)
  let scheme = if srv.tlsEnabled(): "https" else: "http"
  # The address actually bound: with port 0 the kernel chose it, and a
  # caller that asked for one reads it from this line.
  stderr.writeLine("repro-binary-cache listening on " & srv.listenHost &
                   ":" & $int(srv.listenPort) & " (" & scheme & ")")
  stderr.writeLine("repro-binary-cache root          = " & opts.root)
  stderr.writeLine("repro-binary-cache storeDir adv  = " & state.info.storeDir)
  stderr.flushFile()
  # RUNNING is reported only HERE -- after ``srv.start`` returned and the
  # listener is bound. Reporting it from ``serviceMain`` would make ``sc
  # start`` succeed for a daemon that went on to fail its bind, which is
  # precisely the class of "installed, enrolled and dead" the service
  # host exists to stop hiding.
  if asService:
    reportWindowsServiceRunning()
  # 250 ms rather than 1 s: this is now also the stop latency the SCM
  # measures, and a service that takes a second to notice STOP looks
  # wedged in the Services console.
  while srv.running and not windowsServiceStopRequested():
    await sleepAsync(250)
  if asService and windowsServiceStopRequested():
    reportWindowsServiceStopping()
    stderr.writeLine("repro-binary-cache: stop requested by the SCM")
    stderr.flushFile()
    srv.close()

when isMainModule:
  # Ask the SCM whether it launched us. ``false`` -- which is what a
  # console run, and every POSIX run, gets -- leaves the behaviour below
  # exactly what it was before the service host existed.
  let asService = beginWindowsServiceHost(WindowsServiceName)
  try:
    waitFor main(asService)
  finally:
    endWindowsServiceHost(0)
