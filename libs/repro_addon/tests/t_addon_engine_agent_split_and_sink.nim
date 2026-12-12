## The full engine's ``repro deploy-agent`` on an add-on host: its fetch half
## is unprivileged and its ``--secrets-dir`` a ramfs sink (ReproOS Add-On
## Mode §9, §9.1, §10.3 *Legacy delivery*; §13 decision 199; milestone A20;
## threat model T8, T17, deviation D8).
##
## What a unit test can hold without a VM (the two VM gates,
## ``e2e_addon_engine_agent_no_plaintext_secret_on_disk`` and
## ``e2e_addon_engine_agent_decoders_are_unprivileged``, hold the rest):
##
## * the fetch half's transient unit is a dynamic user with no capability,
##   the agent's state, recipient key and secrets directory hidden, IP
##   egress denied except to the origins, and the root half's local files
##   handed over as credentials;
## * of what the unprivileged resolver prints, the root half keeps only IP
##   literals;
## * the tick refuses a ``--secrets-dir`` the sink check rejects BEFORE it
##   reads the recipient key (``secrets_dir_not_ramfs``, not the
##   ``secrets_failed`` a missing key would give), writes nothing and does
##   not apply;
## * a converged tick writes the applied secrets again, and the verified
##   envelope is kept for a boot;
## * ``materialiseSecrets(requireRamfs)`` refuses a directory on disk and
##   leaves no file behind;
## * ``ramfsMountError`` refuses a disk directory, a tmpfs and a directory
##   that is only inside a ramfs, and accepts a ramfs mount point -- the
##   positive case in a user and mount namespace of this test's own
##   (``unshare -rm``), where an unprivileged process may mount a ramfs;
## * the scrub overwrites and removes regular files and never follows a
##   link;
## * an operator's plan (``--operator-plan``, §10.1) checks the sink and
##   opens nothing through the locked opener, writes nothing and keeps no
##   envelope; the operator's apply of the reviewed plan writes through the
##   opener once and keeps the envelope, as a tick's apply does.
##
## Falsifier: ``scripts/run_addon_unit_mutation.sh
## t_addon_engine_agent_split_and_sink engine-agent-secrets-dir-any-fs``:
## the ramfs check accepts any directory, so the disk and tmpfs cases are
## red.
##
## *Mocking.* The apply hook records instead of running a switch: what is
## under test is the tick's ordering around the sealed section, and a
## switch needs a bootstrapped add-on host (the VM gates run one). The sink
## check of the tick test is a stub returning a refusal, because a ramfs
## mount point cannot be made by an unprivileged test in the directory the
## real check is pointed at; ``ramfsMountError`` itself is tested against
## real filesystems below.

import std/[os, osproc, sequtils, strutils, tempfiles, unittest]

import repro_test_support/reasoned_skip
import repro_peer_cache/auth as peerAuth
import repro_deploy_agent/agent
import repro_deploy_agent/manifest
import repro_deploy_agent/secrets

import repro_addon/addon_apply
import repro_addon/agent_record
import repro_addon/operator_apply
import repro_addon/engine_sink
import repro_addon/engine_split

proc bytesOf(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  for i, c in s: result[i] = byte(c)

proc hexOf(priv: peerAuth.PrivateKeyBytes): string =
  for b in priv: result.add(toHex(int(b), 2).toLowerAscii)

# ---------------------------------------------------------------------------
# The ramfs probe, run in a user and mount namespace of the test's own.
# ---------------------------------------------------------------------------

const ProbeEnv = "REPRO_A20_RAMFS_PROBE"

if existsEnv(ProbeEnv):
  # check:<dir> prints ramfsMountError(dir); write:<dir> writes one secret
  # with requireRamfs and prints "written" or the error.
  let arg = getEnv(ProbeEnv)
  if arg.startsWith("check:"):
    echo "check=" & ramfsMountError(arg["check:".len .. ^1])
  elif arg.startsWith("write:"):
    try:
      discard materialiseSecrets(@[SecretFile(path: "probe", mode: 0o400,
        content: bytesOf("probe"))], arg["write:".len .. ^1],
        requireRamfs = true)
      echo "write=written"
    except CatchableError as e:
      echo "write=" & e.msg
  quit(0)

proc ramfsProbe(): tuple[ran: bool; output, why: string] =
  ## Mount a ramfs in a namespace of this test's own and run the probes in
  ## it: the mount root, a directory inside it, and a write.
  let unshareExe = findExe("unshare")
  if unshareExe.len == 0:
    return (false, "", "unshare(1) is not on PATH")
  let script = "set -e; d=$(mktemp -d); mount -t ramfs ramfs \"$d\"; " &
    "mkdir \"$d/inside\"; " &
    ProbeEnv & "=check:\"$d\" \"$0\"; " &
    ProbeEnv & "=check:\"$d/inside\" \"$0\"; " &
    ProbeEnv & "=write:\"$d\" \"$0\""
  let (output, code) = execCmdEx(quoteShellCommand([unshareExe, "--user",
    "--map-root-user", "--mount", "--propagation", "private", "/bin/sh",
    "-c", script, getAppFilename()]))
  if code != 0:
    return (false, output, "an unprivileged user and mount namespace " &
      "with a ramfs could not be made here (exit " & $code & "): " &
      output.strip())
  (true, output, "")

# ---------------------------------------------------------------------------
# The tick harness.
# ---------------------------------------------------------------------------

var gApplied = 0
var gKept: seq[uint64]

proc recordingApply(m: DeployManifest): tuple[ok: bool; message: string]
    {.gcsafe.} =
  {.cast(gcsafe).}:
    inc gApplied
  (true, "applied")

type Harness = object
  root, secretsDir, sourcePath: string
  producer, recipient: peerAuth.PeerKeypair
  cfg: AgentConfig

proc newHarness(name: string): Harness =
  result.root = createTempDir("a20-" & name & "-", "")
  result.secretsDir = result.root / "secrets"
  result.sourcePath = result.root / "latest.rdm"
  result.producer = peerAuth.generateKeypair()
  result.recipient = peerAuth.generateKeypair()
  let keyPath = result.root / "recipient.key"
  writeFile(keyPath, "ecdsa-p256:" & hexOf(result.recipient.privateKey) & "\n")
  result.cfg = AgentConfig(target: "a20-host", sources: @[result.sourcePath],
    anchors: anchorsFromKeypairs([result.producer.publicKey]),
    stateDir: result.root / "state", fetchTimeoutMs: 5000,
    secretsKeyPath: keyPath, secretsDir: result.secretsDir)
  gApplied = 0
  gKept = @[]

proc publish(h: Harness; sequence: uint64; token: string) =
  var m = DeployManifest(target: h.cfg.target, sequence: sequence,
    deploymentId: "a20-" & $sequence,
    profileText: "profile \"x\":\n  resources:\n    discard\n")
  m.hasSecrets = true
  m.secrets = sealSecrets(h.recipient.publicKey, h.cfg.target,
    @[SecretFile(path: "svc/token", mode: 0o400, content: bytesOf(token))],
    noRevokedRecipientKeys("test"))
  signManifest(h.producer, m)
  var wire = ""
  for b in encodeManifest(m): wire.add(char(b))
  writeFile(h.sourcePath, wire)

let deps = AgentDeps(apply: recordingApply)

# ---------------------------------------------------------------------------

suite "the engine agent's fetch half is unprivileged (A20)":
  test "the fetch unit is a dynamic user with no capability and the agent's secrets hidden":
    let argv = engineFetchArgv("/usr/bin/systemd-run", "/e/bin/reprobuild",
      "a20-host", @["https://deploy.example/m.rdm", "/root/m.rdm",
                    "file:///srv/n.rdm"],
      "/etc/repro/anchors/deploy-signers.anchors", @["192.0.2.1"],
      "/run/repro-engine-agent/hosts",
      @["/var/lib/repro-deploy-agent", "/etc/repro/agent-key/recipient.key"],
      30_000)
    for p in ["DynamicUser=yes", "CapabilityBoundingSet=",
              "AmbientCapabilities=", "NoNewPrivileges=yes",
              "ProtectSystem=strict", "ProtectHome=yes",
              "IPAddressDeny=any", "IPAddressAllow=192.0.2.1",
              "RestrictNamespaces=yes", "MemoryDenyWriteExecute=yes",
              "BindReadOnlyPaths=/run/repro-engine-agent/hosts:/etc/hosts",
              "LoadCredential=allowed-signers:" &
                "/etc/repro/anchors/deploy-signers.anchors",
              "LoadCredential=manifest-1:/root/m.rdm",
              "LoadCredential=manifest-2:/srv/n.rdm"]:
      check ("--property=" & p) in argv
    var hidden = ""
    for a in argv:
      if a.startsWith("--property=InaccessiblePaths=-/var/lib/repro "):
        hidden = a
    check "-/var/lib/repro-hwm" in hidden
    check "-/var/lib/repro-deploy-agent" in hidden
    check "-/etc/repro/agent-key/recipient.key" in hidden
    # The program is the engine's fetch verb; a URL is passed as it is, a
    # local file only as the credential systemd hands the unit.
    let at = argv.find("--")
    check at > 0
    check argv[at + 1 .. at + 3] == @["/e/bin/reprobuild", "deploy-agent",
                                      "fetch-stage"]
    let tail = argv[at + 1 .. ^1].join(" ")
    check "--manifest https://deploy.example/m.rdm" in tail
    check "--manifest credential:manifest-1" in tail
    check "--manifest credential:manifest-2" in tail
    check "/root/m.rdm" notin tail
    check "--allowed-signers credential:allowed-signers" in tail
    check "PrivateNetwork" notin argv.join(" ")

  test "the resolver is a dynamic user with no capability":
    let argv = resolveArgv("/usr/bin/systemd-run", "/usr/bin/getent",
                           "deploy.example")
    check "--property=DynamicUser=yes" in argv
    check "--property=CapabilityBoundingSet=" in argv
    check argv[^3 .. ^1] == @["/usr/bin/getent", "ahosts", "deploy.example"]

  test "of what the resolver printed, only remote IP literals are kept":
    check parseGetent("192.0.2.7       STREAM deploy.example\n" &
      "192.0.2.7       DGRAM\n2001:db8::1     RAW\n" &
      "$(id) STREAM x\n../../etc/passwd\nnot-an-address STREAM\n" &
      "127.0.0.1 STREAM\n169.254.169.254 STREAM\n::1 STREAM\n" &
      "fe80::1 STREAM\n0.0.0.0 STREAM\n\n") ==
      @["192.0.2.7", "2001:db8::1"]

  test "a credential argument names only a file in the credentials directory":
    putEnv("CREDENTIALS_DIRECTORY", "/run/credentials/x.service")
    check credentialPath("credential:allowed-signers") ==
      "/run/credentials/x.service/allowed-signers"
    check credentialPath("/srv/m.rdm") == "/srv/m.rdm"
    for bad in ["credential:", "credential:../key", "credential:a/b",
                "credential:.."]:
      expect ValueError:
        discard credentialPath(bad)
    delEnv("CREDENTIALS_DIRECTORY")

  test "the hosts file names only the resolved origins":
    let text = renderHosts(@[("192.0.2.7", "deploy.example")])
    check "192.0.2.7 deploy.example\n" in text

suite "the engine agent's --secrets-dir is a ramfs sink (A20)":
  test "a sink the check refuses is refused before the recipient key is read":
    var h = newHarness("refused")
    h.publish(1, "TOKEN-1")
    # The key file is removed: had the tick read it, the refusal would be
    # secrets_failed. secrets_dir_not_ramfs shows the check came first.
    removeFile(h.cfg.secretsKeyPath)
    h.cfg.secretsDirCheck = proc(dir: string): string {.gcsafe.} =
      "is not a ramfs mount (filesystem type 0xef53)"
    let o = runAgentTick(h.cfg, deps)
    check o.kind == aoSecretsFailed
    check o.errorCode == "secrets_dir_not_ramfs"
    check "was not opened" in o.message
    check gApplied == 0
    check not dirExists(h.secretsDir) or
      toSeq(walkDirRec(h.secretsDir)).len == 0
    check readLastAppliedSequence(h.cfg) == 0'u64

  test "a converged tick writes the applied secrets again and keeps the envelope":
    var h = newHarness("converged")
    h.cfg.secretsDirCheck = proc(dir: string): string {.gcsafe.} = ""
    h.cfg.rematerialiseConverged = true
    h.cfg.keepSealed = proc(m: DeployManifest; env: seq[byte]) {.gcsafe.} =
      {.cast(gcsafe).}:
        gKept.add(m.sequence)
    h.publish(1, "TOKEN-1")
    check runAgentTick(h.cfg, deps).kind == aoApplied
    check readFile(h.secretsDir / "svc/token") == "TOKEN-1"
    check gKept == @[1'u64]
    # A reboot empties a ramfs: the next tick, converged, writes it again.
    removeDir(h.secretsDir)
    let again = runAgentTick(h.cfg, deps)
    check again.kind == aoConverged
    check readFile(h.secretsDir / "svc/token") == "TOKEN-1"
    check gApplied == 1
    check gKept == @[1'u64, 1'u64]

  test "without the flag a converged tick opens nothing":
    var h = newHarness("converged-off")
    h.publish(1, "TOKEN-1")
    check runAgentTick(h.cfg, deps).kind == aoApplied
    removeDir(h.secretsDir)
    check runAgentTick(h.cfg, deps).kind == aoConverged
    check not fileExists(h.secretsDir / "svc/token")

  test "requireRamfs refuses a directory on disk and leaves nothing behind":
    let d = createTempDir("a20-disk-", "")
    defer: removeDir(d)
    expect SecretsError:
      discard materialiseSecrets(@[SecretFile(path: "s/token", mode: 0o400,
        content: bytesOf("PLAINTEXT"))], d, requireRamfs = true)
    var left: seq[string]
    for f in walkDirRec(d): left.add(f)
    check left.len == 0

  test "a disk directory and a tmpfs are not ramfs mounts":
    let d = createTempDir("a20-notramfs-", "")
    defer: removeDir(d)
    check "is not a ramfs mount" in ramfsMountError(d)
    if dirExists("/dev/shm"):
      check "is not a ramfs mount" in ramfsMountError("/dev/shm")

  test "a ramfs mount point is accepted, a directory inside one is not":
    let p = ramfsProbe()
    if not p.ran:
      skip(p.why)
    else:
      check "check=\n" in p.output & "\n"
      check "is inside a ramfs but is not the mount's root" in p.output
      check "write=written" in p.output

  test "the kept envelope is the target's, 0600":
    let d = createTempDir("a20-kept-", "")
    defer: removeDir(d)
    keepSealedEnvelope(d, "a20-host", bytesOf("RDMF-BYTES"))
    let p = keptEnvelopePath(d, "a20-host")
    check p == d / "deploy-agent" / "a20-host.secrets.rdm"
    check readFile(p) == "RDMF-BYTES"
    check getFilePermissions(p) == {fpUserRead, fpUserWrite}

  test "the scrub overwrites and removes files and never follows a link":
    let d = createTempDir("a20-scrub-", "")
    let outside = createTempDir("a20-outside-", "")
    defer:
      removeDir(d)
      removeDir(outside)
    writeFile(outside / "keep", "NOT-YOURS")
    writeFile(d / "a", "PLAINTEXT-A")
    createDir(d / "svc")
    writeFile(d / "svc" / "b", "PLAINTEXT-B")
    createSymlink(outside / "keep", d / "link")
    let r = scrubDirectory(d)
    check r.error == ""
    check toSeq(walkDir(d)).len == 0
    check readFile(outside / "keep") == "NOT-YOURS"
    check "a" in r.scrubbed and "svc/b" in r.scrubbed and "link" in r.scrubbed

  test "a failed unit's LoadCredential= sources are matched by directory":
    # busctl --json=short get-property output (measured, systemd 260).
    let dir = "/var/lib/repro/agent/secrets"
    check credentialSourcesUnder("""{"type":"a(ss)","data":[["token",""" &
      """"/var/lib/repro/agent/secrets/svc/token"]]}""", dir)
    check credentialSourcesUnder("""{"type":"a(ss)","data":[["a","/etc/x"],""" &
      """["token","/var/lib/repro/agent/secrets/t"]]}""", dir)
    check not credentialSourcesUnder("""{"type":"a(ss)","data":[["token",""" &
      """"/var/lib/repro/agent/secrets-x/t"]]}""", dir)
    check not credentialSourcesUnder("""{"type":"a(ss)","data":[]}""", dir)
    # A directory credential: the source is the directory itself.
    check credentialSourcesUnder("""{"type":"a(ss)","data":[["all",""" &
      """"/var/lib/repro/agent/secrets"]]}""", dir)
    check not credentialSourcesUnder("", dir)
    # What `systemctl show -P LoadCredential` prints for this a(ss)
    # property: it names no source, and must not be taken for one.
    check not credentialSourcesUnder("[unprintable]", dir)
    check not credentialSourcesUnder(
      "token:/var/lib/repro/agent/secrets/svc/token", dir)

  test "only a unit that failed setting up its credentials is started again":
    # `systemctl show -p Result -p ExecMainStatus` of a unit whose
    # LoadCredential= file was missing (measured, systemd 260).
    check failedForMissingCredential("Result=exit-code\nExecMainStatus=243\n")
    check failedForMissingCredential("ExecMainStatus=243\nResult=start-limit-hit\n")
    # An operator's stop that ended in a non-zero exit (SIGTERM -> 143).
    check not failedForMissingCredential("Result=exit-code\nExecMainStatus=143\n")
    # A crash, and a unit that ran and failed on its configuration.
    check not failedForMissingCredential("Result=signal\nExecMainStatus=11\n")
    check not failedForMissingCredential("Result=exit-code\nExecMainStatus=1\n")
    check not failedForMissingCredential("Result=timeout\nExecMainStatus=243\n")
    check not failedForMissingCredential("")

  test "a unit's object path is read from busctl's GetUnit answer":
    check unitObjectPath("""{"type":"o","data":""" &
      """["/org/freedesktop/systemd1/unit/a20_2dconsumer_2eservice"]}""") ==
      "/org/freedesktop/systemd1/unit/a20_2dconsumer_2eservice"
    check unitObjectPath("") == ""
    check unitObjectPath("""{"type":"o","data":[]}""") == ""
    check unitObjectPath("""o "/org/freedesktop/systemd1/unit/x" """) == ""

  test "a failed unit is found whether or not its line starts with a marker":
    check failedServiceUnits("\u25cf a20-consumer.service loaded failed failed A20\n" &
      "x.service loaded failed failed X\n\n") ==
      @["a20-consumer.service", "x.service"]

suite "the engine agent's plaintext stays in locked memory (A20)":
  test "a sealed section opens through a locked buffer and is written only when it changed":
    var h = newHarness("locked")
    h.publish(1, "TOKEN-LOCKED")
    let m = decodeManifest(bytesOf(readFile(h.sourcePath)))
    let dest = h.root / "sink"
    check openSealedLocked(h.cfg.secretsKeyPath, m.target, m.secrets, dest,
                           requireRamfs = false) == 1
    check readFile(dest / "svc/token") == "TOKEN-LOCKED"
    check getFilePermissions(dest / "svc/token") == {fpUserRead}
    # The same section again: nothing to write.
    check openSealedLocked(h.cfg.secretsKeyPath, m.target, m.secrets, dest,
                           requireRamfs = false) == 0
    # Required on a ramfs, refused on this disk directory, nothing left.
    let disk = h.root / "disk"
    expect CatchableError:
      discard openSealedLocked(h.cfg.secretsKeyPath, m.target, m.secrets,
                               disk, requireRamfs = true)
    check not fileExists(disk / "svc/token")
    check not fileExists(disk / "svc/token.staged")

  test "the scrub does not zero a file through another hard link":
    let d = createTempDir("a20-scrub-link-", "")
    let outside = createTempDir("a20-outside-link-", "")
    defer:
      removeDir(d)
      removeDir(outside)
    writeFile(outside / "shared", "NOT-YOURS")
    createHardlink(outside / "shared", d / "token")
    let r = scrubDirectory(d)
    check r.error == ""
    check not fileExists(d / "token")
    check readFile(outside / "shared") == "NOT-YOURS"

suite "an operator's plan and apply keep the ramfs sink (A20 with §10.1)":
  # The locked opener (``engine_sink.openSealedLocked`` in production) is a
  # stub that writes the one file and counts its calls: what is under test
  # is when the operator's plan and apply call it.
  var opened = 0
  proc operatorHarness(name: string): Harness =
    result = newHarness(name)
    opened = 0
    result.cfg.secretsDirCheck = proc(dir: string): string {.gcsafe.} = ""
    result.cfg.secretsOpener = proc(m: DeployManifest; destDir: string): int
        {.gcsafe.} =
      {.cast(gcsafe).}:
        inc opened
        createDir(destDir / "svc")
        writeFile(destDir / "svc/token", "OPENED")
        1
    result.cfg.keepSealed = proc(m: DeployManifest; env: seq[byte]) {.gcsafe.} =
      {.cast(gcsafe).}:
        check env.len > 0
        gKept.add(m.sequence)
  let plan: AddonPlanHook = proc(m: DeployManifest;
      sink: proc(r: AddonApplyResult) {.closure, gcsafe.}):
      tuple[ok: bool; message: string] {.closure, gcsafe.} =
    sink(AddonApplyResult(planId: repeat('a', OperatorPlanDigestHexLen)))
    (true, "planned")
  let applyFor: OperatorApplyHookFor = proc(addonPlanId, digest: string):
      ApplyHook {.closure, gcsafe.} =
    recordingApply

  test "the plan opens nothing through the opener and writes nothing":
    var h = operatorHarness("operator-plan")
    h.publish(1, "TOKEN-1")
    let step = planPendingManifest(h.cfg, deps, plan)
    check step.pending and step.exitCode == 0
    check opened == 0
    check not dirExists(h.secretsDir)
    check gKept.len == 0 and gApplied == 0
    check readLastAppliedSequence(h.cfg) == 0'u64

  test "the plan refuses a sink the check refuses":
    var h = operatorHarness("operator-plan-refused")
    h.publish(1, "TOKEN-1")
    h.cfg.secretsDirCheck = proc(dir: string): string {.gcsafe.} =
      "is not a ramfs mount (filesystem type 0xef53)"
    let step = planPendingManifest(h.cfg, deps, plan)
    check not step.pending
    check step.outcome.errorCode == "secrets_dir_not_ramfs"
    check opened == 0 and gApplied == 0

  test "the reviewed apply writes through the opener once and keeps the envelope":
    var h = operatorHarness("operator-apply")
    h.publish(1, "TOKEN-1")
    let reviewed = planPendingManifest(h.cfg, deps, plan)
    check opened == 0
    let r = applyReviewedPlan(h.cfg, deps, plan, applyFor,
                              reviewed.plan.digest)
    check r.applied and r.exitCode == 0
    check opened == 1
    check readFile(h.secretsDir / "svc/token") == "OPENED"
    check gApplied == 1
    check gKept == @[1'u64]
    check readLastAppliedSequence(h.cfg) == 1'u64
