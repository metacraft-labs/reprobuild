## What the gates of the full engine's agent on an add-on host share
## (milestone A20; spec §9.1, §10.3 *Legacy delivery*, §13 decision 199):
## a bootstrap whose cache origin is an address literal, signed manifests
## (sealed or not) served over HTTP from the test host, engine ticks run in
## the foreground or in the background with the agent's pid recorded, the
## tick status record, and a deliberately slow HTTP origin.
##
## *Why the cache origin is the gate's own.* The engine's root half
## resolves every origin it hands its unprivileged fetch half -- the
## manifest sources and every cache ``/etc/repro/caches.conf`` names --
## before the fetch starts (``engine_split.runEngineFetch``), and refuses
## the tick when one does not resolve. The add-on test bed's default cache,
## ``TestCacheUrl``, is a ``.invalid`` name that never resolves, so these
## gates bootstrap with an origin on the test host: ``HostFromGuest`` as an
## address literal, or ``OriginName``, a name the guest's ``/etc/hosts``
## maps to it (``nameTheOrigin``), so that a gate exercises the resolution
## production depends on.
##
## *The slow origin* (``startSlowOrigin``) is a test-host HTTP server: it
## serves a directory, or forwards each request to an upstream server (the
## real binary cache) and returns its response, and in both cases trickles
## the response body over a chosen number of seconds. It exists so that the
## guest process reading the body stays connected long enough to be
## identified (``ss -tnp``) and inspected while it reads. It changes no
## byte of what is served, only when the bytes arrive; the cache's response
## is the real daemon's, signed with the real protocol.

import std/[json, os, osproc, sequtils, strutils, times]

import repro_deploy_agent/[manifest, secrets]
import repro_peer_cache/auth as peerAuth
import repro_profile

import ./addon_testbed
import ./agent_e2e_support
import ./addon_secrets_support

const
  AgentRecipientKey* = "/var/lib/repro/agent/recipient.key"
    ## The host's recipient key, as bootstrap installs it.
  DeploySignersAnchors* = "/etc/repro/anchors/deploy-signers.anchors"
    ## The deploy signers bootstrap installed: the engine agent's
    ## ``--allowed-signers``.
  GuestWorkDir* = "/root/a20"
    ## The gate's own files in the guest (scripts, pid files, logs).
  DynamicUidFirst* = 61184
  DynamicUidLast* = 65519
    ## systemd's range for ``DynamicUser=`` (systemd.exec(5),
    ## https://systemd.io/UIDS-GIDS/).
  AddonGenerationsDir* = "/var/lib/repro/system/generations"

const
  OriginName* = "a20-origin.test"
    ## A host name for ``HostFromGuest``, given to the guest's resolver by
    ## ``nameTheOrigin``, so a gate can name its origins as production
    ## names them: the root half then resolves them through the
    ## unprivileged ``getent ahosts`` unit (``engine_split.resolveUnprivileged``),
    ## binds the answer as the fetch half's ``/etc/hosts`` and builds its
    ## ``IPAddressAllow=`` from the resolved address. (``.test`` is reserved
    ## for testing, RFC 6761 §6.2; 10.0.2.2 is neither a loopback nor a
    ## link-local answer, which the resolver drops.)
  EngineHostsFile* = "/run/repro-engine-agent/hosts"
    ## Where the root half writes the fetch half's ``/etc/hosts``.

proc nameTheOrigin*(g: Guest) =
  ## Make ``OriginName`` resolve to ``HostFromGuest`` in the guest (an
  ## ``/etc/hosts`` line, which NSS's ``files`` source answers first).
  discard g.run("grep -q ' " & OriginName & "$' /etc/hosts || printf '%s %s\\n' " &
    HostFromGuest & " " & OriginName & " >> /etc/hosts; getent ahosts " &
    OriginName & " | grep -q '^" & HostFromGuest & " '")

proc byName*(url: string): string =
  ## ``url`` with ``HostFromGuest`` replaced by ``OriginName``.
  url.replace("://" & HostFromGuest & ":", "://" & OriginName & ":")

proc hexKeyOf*(k: openArray[byte]): string =
  for b in k: result.add(toHex(int(b), 2).toLowerAscii())

proc bootstrapForEngine*(g: Guest; repro: string; step: StepFn;
                         anchors: Anchors; cacheUrl: string;
                         cachePublishers: seq[string] = @[]): bool =
  ## Preflight and bootstrap the static add-on (no agent units: the engine
  ## is the agent) with the deploy signers of ``anchors``
  ## (``installAnchors``), ``cacheUrl`` as the one cache in
  ## ``caches.conf``, trusting ``cachePublishers`` (hex public keys;
  ## ``anchors``' fresh key no one holds when empty). See the module header
  ## for why ``cacheUrl`` is an address literal.
  var publishers = "/root/addon/cache-publishers.anchors"
  if cachePublishers.len > 0:
    writeFile(g.runDir / "engine-cache-publishers.anchors",
              cachePublishers.join("\n") & "\n")
    publishers = "/root/addon/engine-cache-publishers.anchors"
    g.copyTo(g.runDir / "engine-cache-publishers.anchors", publishers)
  let flags = " --deploy-signers /root/addon/deploy-signers.anchors" &
    " --cache-publishers " & publishers & " --cache-url " & cacheUrl
  let pre = g.exec(repro & " system addon preflight" & flags)
  step("preflight is compatible", pre.exitCode == 0, pre.stdout & pre.stderr)
  if pre.exitCode != 0: return false
  let boot = g.exec(repro & " system addon bootstrap --plan " &
                    planDigestOf(pre.stdout) & flags, timeoutSec = 1800)
  step("bootstrap", boot.exitCode == 0, boot.stdout & boot.stderr)
  if boot.exitCode != 0: return false
  discard g.run("mkdir -p " & GuestWorkDir)
  true

# ---------------------------------------------------------------------------
# Manifests.
# ---------------------------------------------------------------------------

proc engineManifest*(signer: PeerKeypair; target: string; sequence: uint64;
                     profileText: string;
                     secrets: seq[tuple[path, content: string]] = @[];
                     sealToHex = "";
                     buildActions: seq[ProfileBuildAction] = @[];
                     closureDigests: seq[ClosureDigest] = @[]): string =
  ## A fresh RDMF v3 manifest (the attestation block an add-on host's
  ## agent requires: issued now, a day's maximum age), its ``secrets``
  ## sealed to the recipient key ``sealToHex``, signed by ``signer``; the
  ## encoded bytes.
  var m = DeployManifest(target: target, sequence: sequence,
    deploymentId: "a20-" & target & "-" & $sequence, profileText: profileText,
    issuedAt: uint64(getTime().toUnix()), maxAgeSeconds: 86_400'u64,
    buildActions: buildActions, closureDigests: closureDigests)
  if secrets.len > 0:
    var files: seq[SecretFile]
    for s in secrets:
      files.add(SecretFile(path: s.path, mode: 0o400,
                           content: s.content.toSeq.mapIt(byte(it))))
    m.hasSecrets = true
    m.secrets = sealSecrets(pubFromHex(sealToHex), target, files,
                            noRevokedRecipientKeys("test"))
  signManifest(signer, m)
  let enc = encodeManifest(m)
  result = newString(enc.len)
  for i, x in enc: result[i] = char(x)

proc serve*(p: Producer; name, bytes: string; named = false): string =
  ## Put ``bytes`` at ``/a20/<name>`` of the producer's HTTP origin (written
  ## whole, then renamed); its URL as the guest reaches it: through
  ## ``OriginName`` when ``named``, else the address literal.
  createDir(p.dir / "a20")
  let tmp = p.dir / "a20" / ("." & name & ".tmp")
  writeFile(tmp, bytes)
  moveFile(tmp, p.dir / "a20" / name)
  result = p.originUrl & "/a20/" & name
  if named: result = byName(result)

# ---------------------------------------------------------------------------
# Engine ticks.
# ---------------------------------------------------------------------------

type EngineTick* = object
  exitCode*: int           ## the process's exit code (-1: not waited for)
  recordExitCode*: int     ## the status record's
  outcome*, errorCode*, message*, output*: string

proc `$`*(t: EngineTick): string =
  t.outcome & " (exit " & $t.exitCode & ", record " & $t.recordExitCode &
    ", " & t.errorCode & "): " & t.message

proc engineTickStatus*(stateDir, target: string): string =
  stateDir & "/deploy-agent/" & target & ".last-tick.json"

proc engineTickCmd*(engine, target, manifestUrl, stateDir: string;
                    secretsDir = ""): string =
  ## One tick of the full engine's agent: ``--manifest`` one URL; with
  ## ``secretsDir``, the recipient key and that ``--secrets-dir``.
  result = engine & "/bin/repro deploy-agent --target " & target &
    " --manifest " & quoteShell(manifestUrl) & " --allowed-signers " &
    DeploySignersAnchors & " --state-dir " & stateDir & " --host " &
    CompileHost
  if secretsDir.len > 0:
    result.add(" --secrets-key " & AgentRecipientKey & " --secrets-dir " &
               secretsDir)

proc readEngineTick*(g: Guest; stateDir, target: string): EngineTick =
  ## The tick status record the last tick wrote ("no-record" when none).
  result.exitCode = -1
  let st = g.exec("cat " & engineTickStatus(stateDir, target))
  if st.exitCode != 0:
    result.outcome = "no-record"
    return
  try:
    let j = parseJson(st.stdout)
    result.outcome = j{"outcome"}.getStr()
    result.errorCode = j{"errorCode"}.getStr()
    result.message = j{"message"}.getStr()
    result.recordExitCode = j{"exitCode"}.getInt(-1)
  except CatchableError as e:
    result.outcome = "unreadable-record"
    result.message = e.msg

proc runEngineTick*(g: Guest; cmd, stateDir, target: string): EngineTick =
  ## ``cmd`` (``engineTickCmd``) in the foreground, after removing the
  ## previous status record, so a record read afterwards is this tick's.
  discard g.exec("rm -f " & engineTickStatus(stateDir, target))
  let r = g.exec(cmd, timeoutSec = 3600)
  result = g.readEngineTick(stateDir, target)
  result.exitCode = r.exitCode
  result.output = r.stdout & r.stderr

proc startEngineTick*(g: Guest; cmd, tag, stateDir, target: string): string =
  ## Start ``cmd`` in the background, in a session of its own; returns the
  ## guest file holding the agent's pid. The script ``exec``s the engine,
  ## so the recorded pid IS the root agent's (the store's ``bin/repro``
  ## launcher and the thin client both ``exec`` the engine).
  discard g.exec("rm -f " & engineTickStatus(stateDir, target))
  result = GuestWorkDir & "/" & tag & ".pid"
  let script = "rm -f " & result & "\necho $$ > " & result & "\nexec " & cmd &
    " > " & GuestWorkDir & "/" & tag & ".log 2>&1\n"
  writeFile(g.runDir / (tag & ".sh"), script)
  g.copyTo(g.runDir / (tag & ".sh"), GuestWorkDir & "/" & tag & ".sh")
  g.startGuestSession("sh " & GuestWorkDir & "/" & tag & ".sh",
                      GuestWorkDir & "/" & tag & ".group")
  discard g.run("for i in $(seq 100); do [ -s " & result & " ] && exit 0; " &
    "sleep 0.1; done; echo 'no pid in " & result & "' >&2; exit 1")

proc waitEngineTick*(g: Guest; pidFile, tag, stateDir, target: string;
                     timeoutSec = 3600): EngineTick =
  ## Wait until the agent whose pid ``startEngineTick`` recorded has ended,
  ## then read its record and log.
  discard g.exec("p=$(cat " & pidFile & "); for i in $(seq 1 " & $timeoutSec &
    "); do kill -0 \"$p\" 2>/dev/null || exit 0; sleep 1; done; exit 1",
    timeoutSec + 60)
  result = g.readEngineTick(stateDir, target)
  result.output = g.exec("cat " & GuestWorkDir & "/" & tag & ".log").stdout

proc addonGenerations*(g: Guest): string =
  ## The add-on's generation directories, one per line: what an apply
  ## that committed adds to.
  g.exec("ls -1 " & AddonGenerationsDir & " 2>/dev/null").stdout.strip()

# ---------------------------------------------------------------------------
# The slow origin.
# ---------------------------------------------------------------------------

const SlowOriginPy = """
import argparse, http.client, http.server, os, sys, time, urllib.parse
ap = argparse.ArgumentParser()
ap.add_argument("--dir")
ap.add_argument("--upstream")
ap.add_argument("--seconds", type=float, required=True)
a = ap.parse_args()
up = urllib.parse.urlsplit(a.upstream) if a.upstream else None

def log(s):
    sys.stdout.write(s + "\n")
    sys.stdout.flush()

class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *args):
        pass
    def fetch(self):
        if up is None:
            name = os.path.basename(urllib.parse.urlsplit(self.path).path)
            p = os.path.join(a.dir, name)
            if name and os.path.isfile(p):
                with open(p, "rb") as f:
                    return 200, [("Content-Type", "application/octet-stream")], f.read()
            return 404, [], b""
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n) if n > 0 else None
        hdrs = {k: v for k, v in self.headers.items()
                if k.lower() not in ("host", "connection", "keep-alive",
                                     "content-length", "transfer-encoding")}
        if body is not None:
            hdrs["Content-Length"] = str(len(body))
        c = http.client.HTTPConnection(up.hostname, up.port, timeout=120)
        try:
            c.request(self.command, self.path, body=body, headers=hdrs)
            r = c.getresponse()
            data = r.read()
            return r.status, r.getheaders(), data
        finally:
            c.close()
    def handle_one(self):
        start = time.monotonic()
        log("request %s %s" % (self.command, self.path))
        status, headers, body = self.fetch()
        self.send_response(status)
        for k, v in headers:
            if k.lower() in ("content-length", "connection", "keep-alive",
                             "transfer-encoding", "date", "server"):
                continue
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.flush()
        sent = 0
        try:
            if self.command != "HEAD" and body:
                steps = min(len(body), 150)
                chunk = -(-len(body) // steps)
                pause = a.seconds / steps
                while sent < len(body):
                    time.sleep(pause)
                    piece = body[sent:sent + chunk]
                    self.wfile.write(piece)
                    self.wfile.flush()
                    sent += len(piece)
            log("served %s %s %d %d %.1f" % (self.command, self.path, status,
                                             sent, time.monotonic() - start))
        except (BrokenPipeError, ConnectionResetError):
            log("aborted %s %s %d %d" % (self.command, self.path, status, sent))
        self.close_connection = True
    do_GET = do_HEAD = do_POST = do_PUT = handle_one

srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
log("slow-origin listening on 127.0.0.1 port %d" % srv.server_address[1])
srv.serve_forever()
"""

type SlowOrigin* = ref object
  port*: int
  dir*: string             ## served directory (directory mode)
  logPath*: string
  process: Process

proc startSlowOrigin*(g: Guest; name: string; seconds: float;
                      upstream = ""): SlowOrigin =
  ## A slow HTTP origin on the test host's loopback (see the module
  ## header): it serves ``<runDir>/<name>`` (files by base name), or
  ## forwards to ``upstream`` (``http://127.0.0.1:<port>``) when given, and
  ## trickles every response body over ``seconds``. It binds port 0 and the
  ## wait ends on the line naming its port or on its exit, never on a
  ## deadline (``startProducer``'s reasoning). It logs ``request M P`` when
  ## a request arrives and ``served M P status bytes seconds`` when its
  ## response is complete.
  result = SlowOrigin(dir: g.runDir / name, logPath: g.runDir / (name & ".log"))
  createDir(result.dir)
  let script = g.runDir / (name & ".py")
  writeFile(script, SlowOriginPy)
  var cmd = "exec python3 -u " & quoteShell(script) & " --seconds " &
    formatFloat(seconds, ffDecimal, 1)
  if upstream.len > 0: cmd.add(" --upstream " & quoteShell(upstream))
  else: cmd.add(" --dir " & quoteShell(result.dir))
  result.process = startProcess("/bin/sh", args = ["-c",
    cmd & " >> " & quoteShell(result.logPath) & " 2>&1"])
  const Marker = "slow-origin listening on 127.0.0.1 port "
  while true:
    if fileExists(result.logPath):
      for line in readFile(result.logPath).splitLines():
        if line.startsWith(Marker):
          result.port = parseInt(line[Marker.len .. ^1].strip())
          return
    let code = result.process.peekExitCode()
    if code != -1:
      raise newException(TestBedError, "the slow origin exited (status " &
        $code & "): " &
        (if fileExists(result.logPath): readFile(result.logPath) else: ""))
    sleep(50)

proc guestUrl*(o: SlowOrigin): string =
  "http://" & HostFromGuest & ":" & $o.port

proc log*(o: SlowOrigin): string =
  if fileExists(o.logPath): readFile(o.logPath) else: ""

proc served*(o: SlowOrigin; path: string): bool =
  ## Whether a ``GET`` of ``path`` was answered 200 to its last byte.
  for line in o.log.splitLines():
    let f = line.splitWhitespace()
    if f.len >= 5 and f[0] == "served" and f[1] == "GET" and
        f[2].toLowerAscii() == path.toLowerAscii() and f[3] == "200":
      return true
  false

proc requested*(o: SlowOrigin; path: string): bool =
  for line in o.log.splitLines():
    let f = line.splitWhitespace()
    if f.len >= 3 and f[0] == "request" and
        f[2].toLowerAscii() == path.toLowerAscii():
      return true
  false

proc stop*(o: SlowOrigin) =
  if o != nil and o.process != nil:
    try:
      o.process.terminate()
      discard o.process.waitForExit(5000)
      o.process.close()
    except CatchableError: discard
