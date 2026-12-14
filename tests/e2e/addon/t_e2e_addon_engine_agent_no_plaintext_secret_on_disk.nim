## Gate ``e2e_addon_engine_agent_no_plaintext_secret_on_disk`` (milestone
## A20; spec §10.3 *Legacy delivery*, §13 decision 199; threat model T17,
## deviation D8).
##
## A7's disk-scan gate (``e2e_addon_no_plaintext_secret_on_disk``) driven
## through the full engine's agent: ``<engine>/bin/repro deploy-agent ...
## --secrets-key /var/lib/repro/agent/recipient.key --secrets-dir D`` with
## ``D = /var/lib/repro/agent/engine-secrets``, on a bootstrapped add-on
## host with the engine installed (a Nix closure built from this tree,
## ``REPRO_ADDON_ENGINE_CLOSURE``). The canaries are absent from the raw
## disk image, also after the agent is killed mid-materialisation.
##
## Every origin is given by name, as rpi2's are: ``a20-origin.test``, which
## the guest's ``/etc/hosts`` maps to the test host (``HostFromGuest``)
## before bootstrap, serves the manifests and is ``caches.conf``'s cache.
## So each tick's root half resolves it through its unprivileged resolver
## unit, binds the answer as the fetch half's ``/etc/hosts`` and builds the
## fetch half's ``IPAddressAllow=`` from it: no origin is an address
## literal that would let the allow-list hold without the resolution.
##
## 1. *Migration* (the milestone's third deliverable; rpi2's
##    ``/var/lib/repro/agent/secrets``). ``D`` is a plain directory on the
##    root filesystem (``0700`` root) holding a legacy plaintext canary C0
##    at ``D/canary``, written and synced as the agent before A20 wrote it.
##    That agent registered ``D`` with the add-on
##    (``<add-on state>/addon/legacy-secrets-dirs``, which
##    ``registerLegacySecretsDir`` wrote before A20 without the ramfs
##    rule); the gate writes the registration itself, as
##    ``e2e_addon_agent_generations_and_rollback`` does, because the engine
##    of this tree refuses to register a directory on disk. A read of the
##    registry keeps only the path and ownership rules (spec §10.3, amended
##    by A20), so an operator's apply then deploys the consumer
##    ``a20-consumer.service`` with a hand-written
##    ``LoadCredential=canary:D/canary`` (``addon_apply.rawCredentialDirective``
##    accepts a source under a registered directory), under the fixture
##    floor waiver (an agent apply never adds a whole-floor waiver to a new
##    unit; spec §10.1, threat model C102). The consumer hashes what it
##    read into ``/run`` (a tmpfs): C0's SHA-256. Then
##    ``repro deploy-agent secrets-sink`` runs: ``D`` is a ramfs mount
##    point afterwards (``stat -f -c %T`` reads ``ramfs``, ``mountpoint -q``
##    succeeds), its report names ``canary`` moved off the disk and its disk
##    copy gone, the consumer, restarted, still reads C0's bytes, and in a
##    private mount namespace with the ramfs detached the covered disk
##    directory is empty. (The raw scan of step 5 is the proof that the
##    bytes are gone from the disk, not just the name.)
## 2. *Negative control, green build.* A tick of target ``a20-refused``
##    (its own ``--state-dir``, so the main target's floor and records are
##    untouched) with ``--secrets-dir`` on a second plain directory ``D2``
##    below ``/var/lib/repro/agent``, over a manifest sealing canary Cn:
##    exit 2, ``aoSecretsFailed`` / ``secrets_dir_not_ramfs`` in the tick
##    status record, ``D2`` empty, nothing applied.
## 3. Manifest 1 seals C1 as ``canary`` for the consumer and carries its
##    profile; the tick fetches it by name and applies it (``aoApplied``),
##    and the fetch half's ``/etc/hosts`` (``/run/repro-engine-agent/hosts``)
##    names the origin at the test host's address; the consumer, restarted,
##    reads C1; the sealed envelope is kept at
##    ``<state-dir>/deploy-agent/<target>.secrets.rdm`` (``0600`` root).
## 4. *Killed mid-materialisation.* Manifest 2 seals C2 split over 300
##    files of 64 KiB (each C2 repeated), then C1 as ``canary`` again, so
##    materialising it takes measurable time and whichever sequence is the
##    floor afterwards, the consumer's file is C1. The tick runs in the
##    background in the guest; a ``bash`` busy loop in the guest waits for
##    the first ``D/c2-*`` entry (its ``.staged`` name included) and
##    ``kill -9``s the agent's recorded pid at once. The kill must be
##    partial: fewer complete ``c2-*`` files than sealed. When it is not
##    (the materialisation finished first), the attempt is recorded and
##    repeated with the next sequence, up to five attempts.
## 5. Vacuity probe: 32 random bytes written to a file on the root
##    filesystem and synced. The guest is powered off and its disk image
##    converted to raw and scanned (``addon_secrets_support.scanDiskImage``)
##    for C0, C1, C2 and Cn in every form (bytes, base64, base64url, hex,
##    HEX): zero hits; the probe: found.
## 6. Boot again. The consumer failed at boot (``systemctl is-failed``: its
##    credential's source is an empty disk directory until the sink is
##    back). The agent then runs as rpi2's unit runs it: ``systemd-run
##    --wait --unit=a20-agent -p ExecStartPre='<engine>/bin/repro
##    deploy-agent secrets-sink ...' <engine>/bin/repro deploy-agent ...``
##    over the newest manifest served. In its journal the sink mounted the
##    ramfs again and re-materialised at least one file from the kept
##    envelope, and named the consumer as started again; the tick after it
##    is converged (or applied, when the last kill attempt never applied);
##    ``D`` is a ramfs mount; the consumer reads C1.
##
## *Negative control* (the milestone's): an engine built with
## ``REPRO_ADDON_MUTATION=engine-agent-secrets-dir-any-fs`` drops the
## refusal (``agent_record.ramfsMountError`` answers "" and the
## materialisation's ``requireRamfs`` is off). Step 2's tick is then not
## refused and writes Cn into ``D2`` on the root filesystem, so step 2's
## refusal and emptiness checks fail and step 5's scan finds Cn (and, as
## ``secrets-sink`` no longer mounts anything either, step 1's mount-point
## checks fail and the scan finds C1 and C2): RED. The mutation is the
## engine's, so the red run needs an engine built with it:
## ``REPRO_ADDON_ENGINE_CLOSURE=$(nix build --no-link --print-out-paths
## --impure --expr '((builtins.getFlake (toString ./.)).packages.${builtins
## .currentSystem}.reprobuild).overrideAttrs (_: { REPRO_ADDON_MUTATION =
## "engine-agent-secrets-dir-any-fs"; })') just
## e2e_addon_engine_agent_no_plaintext_secret_on_disk``
## (``scripts/build_apps.sh`` compiles the variable in). The record's
## ``engineClosure`` tells the two runs apart.
##
## Opt-in: ``REPRO_ADDON_VM_GATES=1`` and ``REPRO_ADDON_ENGINE_CLOSURE``.
##
## *Mocking.* One stand-in: the legacy directory's registration, written by
## the gate as the pre-A20 agent wrote it (above). The origin's name is an
## ``/etc/hosts`` entry rather than DNS: the resolution is still the host's
## own NSS answering the engine's unprivileged ``getent`` unit. The HTTP origin serving
## the manifests is a plain ``python3 -m http.server`` on the test host
## (``agent_e2e_support.startProducer``): a 19 MiB sealed manifest exceeds
## what systemd hands the fetch half as a credential, so the manifests are
## fetched over HTTP, as rpi2's are. Everything else is real: the engine in
## the guest, manifests signed and sealed with the agent's own code, real
## systemd credentials, a real power-off and the raw image.

import std/[json, os, strutils, unittest]

import nimcrypto/[hash, sha2]

import repro_test_support/reasoned_skip
from repro_addon/addon_apply import DefaultStateDir
from repro_addon/agent_record import legacySecretsDirsPath
from repro_addon/engine_sink import keptEnvelopePath

import ./addon_testbed
import ./agent_e2e_support
import ./addon_secrets_support
import ./engine_agent_support

const
  Gate = "e2e_addon_engine_agent_no_plaintext_secret_on_disk"
  Target = "a20-engine"
  StateDir = "/var/lib/repro/agent/state"
  SecretsDir = "/var/lib/repro/agent/engine-secrets"
  RefusedTarget = "a20-refused"
  RefusedStateDir = "/var/lib/repro/agent/state-refused"
  DiskSecretsDir = "/var/lib/repro/agent/engine-secrets-on-disk"
  RefusedMarker = "/etc/repro/a20-refused"
  Consumer = "a20-consumer.service"
  ProofFile = "/run/a20-proof/canary"
  SplitFiles = 300
  SplitFileBytes = 64 * 1024
  KillAttempts = 5
  ProbeMount = "/mnt/a20probe"

let engine = getEnv("REPRO_ADDON_ENGINE_CLOSURE")

proc sha256Hex(s: string): string =
  ($sha256.digest(s)).toLowerAscii()

proc consumerProfile(): string =
  ## The consumer: loads ``D/canary`` with a hand-written ``LoadCredential=``
  ## (the legacy delivery) and writes its SHA-256 to ``/run``.
  "systemd.systemUnit {\n" & FixtureFloorWaiver &
    "  name = \"" & Consumer & "\"\n" &
    "  content = \"[Unit]\nDescription=A20 legacy credential consumer\n\n" &
    "[Service]\nDynamicUser=yes\nLoadCredential=canary:" & SecretsDir &
    "/canary\nRuntimeDirectory=a20-proof\nRuntimeDirectoryMode=0755\n" &
    "ExecStart=/bin/sh -c 'sha256sum $$CREDENTIALS_DIRECTORY/canary | " &
    "cut -c1-64 > " & ProofFile & "; exec sleep infinity'\n\n" &
    "[Install]\nWantedBy=multi-user.target\n\"\n  enabled = true\n}\n"

proc proof(g: Guest): string =
  g.exec("for i in $(seq 1 30); do [ -s " & ProofFile & " ] && break; " &
         "sleep 1; done; cat " & ProofFile & " 2>/dev/null").stdout.strip()

proc restartedProof(g: Guest): string =
  ## Restart the consumer (systemd copies a credential at start; its
  ## runtime directory, and the old proof with it, goes at stop) and read
  ## what it hashed.
  discard g.exec("systemctl restart " & Consumer)
  g.proof()

proc putPlaintext(g: Guest; bytes, dest: string) =
  ## Write ``bytes`` to the guest file ``dest`` (``0400`` root) and sync,
  ## carried through a ramfs of the gate's own, so that the only copy on
  ## the disk is ``dest``'s.
  discard g.run("mkdir -p " & ProbeMount & " && { mountpoint -q " &
    ProbeMount & " || mount -t ramfs -o mode=0700 a20probe " & ProbeMount &
    "; }")
  writeFile(g.runDir / "plaintext.bin", bytes)
  g.copyTo(g.runDir / "plaintext.bin", ProbeMount & "/p")
  removeFile(g.runDir / "plaintext.bin")
  discard g.run("install -m 0400 -o root -g root " & ProbeMount & "/p " &
                dest & " && rm -f " & ProbeMount & "/p && sync")

proc ramfsMountPoint(g: Guest; dir: string): tuple[ok: bool; detail: string] =
  let r = g.exec("stat -f -c %T " & dir & " && mountpoint " & dir)
  (r.exitCode == 0 and r.stdout.splitLines()[0].strip() == "ramfs",
   r.stdout & r.stderr)

proc sinkCmd(): string =
  engine & "/bin/repro deploy-agent secrets-sink --target " & Target &
    " --state-dir " & StateDir & " --secrets-key " & AgentRecipientKey &
    " --secrets-dir " & SecretsDir & " --allowed-signers " &
    DeploySignersAnchors

proc killScript(url, tag: string): string =
  ## Step 4, in the guest (bash, for ``$SECONDS`` and builtin-only polling):
  ## start the tick, spin until the first ``c2-*`` entry exists, kill the
  ## agent's pid with SIGKILL, and report.
  "#!/bin/bash\nD=" & SecretsDir & "\nrm -f \"$D\"/c2-*\n" &
    engineTickCmd(engine, Target, url, StateDir, SecretsDir) & " > " &
    GuestWorkDir & "/" & tag & ".log 2>&1 &\npid=$!\nhit=\nend=$((SECONDS + 1800))\n" &
    "while [ $SECONDS -lt $end ]; do\n" &
    "  for f in \"$D\"/c2-*; do if [ -e \"$f\" ]; then hit=$f; break 2; fi; done\n" &
    "  read -r _ _ st _ 2>/dev/null < /proc/$pid/stat || break\n" &
    "  [ \"$st\" = Z ] && break\ndone\n" &
    "[ -n \"$hit\" ] && kill -9 \"$pid\"\nwait \"$pid\"\necho \"rc=$?\"\n" &
    "echo \"hit=$hit\"\n" &
    "echo \"complete=$(ls -A \"$D\" | grep -c '^c2-[0-9]*$')\"\n" &
    "echo \"staged=$(ls -A \"$D\" | grep -c '^c2-.*\\.staged$')\"\n" &
    "kill -0 \"$pid\" 2>/dev/null && echo alive=yes || echo alive=no\n"

proc field(output, key: string): string =
  for line in output.splitLines():
    if line.startsWith(key & "="): return line[key.len + 1 .. ^1].strip()

proc body(g: Guest; repro: string; step: StepFn; record: JsonNode;
          producer: var Producer) =
  # Which engine this verdict is about (a red run under the mutated engine
  # and a green run under the tree's own differ here).
  record["engineClosure"] = %engine
  g.installEngineClosure(engine)
  let anchors = g.installAnchors()
  producer = g.startProducer(anchors.deploySignerKeys[0])
  # Every origin is a host name, as rpi2's are: the producer serves the
  # manifests and doubles as caches.conf's cache (nothing is substituted
  # here), both as ``OriginName``, which the guest resolves from its
  # /etc/hosts. The root half resolves it through its unprivileged
  # resolver unit, and the fetch half's IPAddressAllow= comes from that
  # answer alone (no origin is an address literal).
  g.nameTheOrigin()
  if not g.bootstrapForEngine(repro, step, anchors, byName(producer.originUrl)):
    return
  # The engine's agent requires each target's sequence floor (spec §9.1,
  # G58); this host never applied for either, as an operator asserts. The
  # refused target's own floor keeps its refusal about the secrets
  # directory, not a missing floor.
  if not g.initialiseEngineFloor(repro, Target, StateDir, step): return
  if not g.initialiseEngineFloor(repro, RefusedTarget, RefusedStateDir, step):
    return
  let signer = anchors.deploySignerKeys[0]
  let pub = g.recipientPubHex()

  # 1. Migration of a legacy directory on disk.
  discard g.run("install -d -m 0700 -o root -g root " & SecretsDir)
  let c0 = randomBytes(32)
  g.putPlaintext(c0, SecretsDir & "/canary")
  let before = g.exec("stat -f -c %T " & SecretsDir).stdout.strip()
  step("fixture: the legacy directory is on the disk before the migration",
       before notin ["", "ramfs", "tmpfs"], before)
  let registry = legacySecretsDirsPath(DefaultStateDir)
  discard g.run("mkdir -p " & parentDir(registry) & " && printf '%s\\n' " &
                SecretsDir & " > " & registry & " && chmod 0644 " & registry)
  if not g.operatorDeploysWaived(repro, "a20-consumer", consumerProfile(),
                                 step):
    return
  let p0 = g.proof()
  step("before the migration the consumer reads the legacy canary C0 " &
       "from the disk", p0 == sha256Hex(c0), p0)
  let sink = g.exec(sinkCmd(), timeoutSec = 600)
  record["sinkMigration"] = %(sink.stdout & sink.stderr)
  step("secrets-sink migrates the directory: canary moved off the disk " &
       "and its disk copy removed", sink.exitCode == 0 and
       "moved off disk: canary" in sink.stdout and
       "disk copy gone: canary" in sink.stdout and
       "mounted now" in sink.stdout, sink.stdout & sink.stderr)
  let m1 = g.ramfsMountPoint(SecretsDir)
  step("the secrets directory is a ramfs mount point", m1.ok, m1.detail)
  let p0b = g.restartedProof()
  step("after the migration the consumer (restarted) still reads C0's " &
       "bytes, now from the ramfs", p0b == sha256Hex(c0), p0b)
  let covered = g.exec("unshare -m --propagation private sh -c 'umount -l " &
    SecretsDir & " && ls -A " & SecretsDir & " | wc -l && stat -f -c %T " &
    SecretsDir & "'")
  let cov = covered.stdout.splitLines()
  step("the covered disk directory is empty (seen with the ramfs detached " &
       "in a private mount namespace)", covered.exitCode == 0 and
       cov.len >= 2 and cov[0].strip() == "0" and cov[1].strip() != "ramfs",
       covered.stdout & covered.stderr)

  # 2. Negative control: a disk-backed --secrets-dir.
  discard g.run("install -d -m 0700 -o root -g root " & DiskSecretsDir)
  let cn = randomBytes(32)
  let urlN = producer.serve("refused-1.rdm", engineManifest(signer,
    RefusedTarget, 1, canonicalFile(RefusedMarker, "x"), @[("cn", cn)], pub), named = true)
  let tn = g.runEngineTick(engineTickCmd(engine, RefusedTarget, urlN,
    RefusedStateDir, DiskSecretsDir), RefusedStateDir, RefusedTarget)
  record["refusedTick"] = %($tn & "\n" & tn.output)
  step("a --secrets-dir on the disk is refused before the sealed section " &
       "is opened (exit 2, secrets_dir_not_ramfs)", tn.exitCode == 2 and
       tn.outcome == "aoSecretsFailed" and
       tn.errorCode == "secrets_dir_not_ramfs", $tn & "\n" & tn.output)
  let left = g.exec("ls -A " & DiskSecretsDir).stdout.strip()
  step("the disk-backed directory holds no file", left == "", left)
  step("the refused tick applied nothing",
       g.exec("test -e " & RefusedMarker).exitCode != 0, "")

  # 3. Manifest 1: C1 for the consumer.
  let c1 = randomBytes(32)
  let url1 = producer.serve("m1.rdm", engineManifest(signer, Target, 1,
    consumerProfile(), @[("canary", c1)], pub), named = true)
  let t1 = g.runEngineTick(engineTickCmd(engine, Target, url1, StateDir,
    SecretsDir), StateDir, Target)
  record["tick1"] = %($t1)
  step("manifest 1, from an origin given by name, is fetched and applied",
       t1.outcome == "aoApplied", $t1 & "\n" & t1.output)
  let hostsFile = g.exec("cat " & EngineHostsFile).stdout
  record["fetchHalfHosts"] = %hostsFile
  step("the root half resolved the origin's name for the fetch half (its " &
       "/etc/hosts names " & OriginName & " at " & HostFromGuest & ")",
       (HostFromGuest & " " & OriginName) in hostsFile, hostsFile)
  let p1 = g.restartedProof()
  step("the consumer reads C1", p1 == sha256Hex(c1), p1)
  let kept = keptEnvelopePath(StateDir, Target)
  let keptStat = g.exec("stat -c '%a %U' " & kept).stdout.strip()
  step("the sealed envelope is kept for a boot (0600 root)",
       keptStat == "600 root", kept & ": " & keptStat)

  # 4. Killed mid-materialisation.
  let c2 = randomBytes(32)
  var chunk = newString(SplitFileBytes)
  for i in 0 ..< SplitFileBytes: chunk[i] = c2[i mod c2.len]
  var entries: seq[tuple[path, content: string]]
  for i in 0 ..< SplitFiles: entries.add(("c2-" & align($i, 3, '0'), chunk))
  entries.add(("canary", c1))
  var newestUrl = url1
  var sequence = 2'u64
  var partial = false
  let attempts = newJArray()
  for attempt in 1 .. KillAttempts:
    let url = producer.serve("m" & $sequence & ".rdm", engineManifest(signer,
      Target, sequence, consumerProfile(), entries, pub), named = true)
    newestUrl = url
    let tag = "kill-" & $attempt
    writeFile(g.runDir / (tag & ".sh"), killScript(url, tag))
    g.copyTo(g.runDir / (tag & ".sh"), GuestWorkDir & "/" & tag & ".sh")
    let r = g.exec("bash " & GuestWorkDir & "/" & tag & ".sh",
                   timeoutSec = 2400)
    let hit = field(r.stdout, "hit")
    var complete = -1
    try: complete = parseInt(field(r.stdout, "complete"))
    except ValueError: discard
    let st = g.readEngineTick(StateDir, Target)
    attempts.add(%*{"attempt": attempt, "sequence": sequence,
      "hit": hit, "complete": complete, "staged": field(r.stdout, "staged"),
      "rc": field(r.stdout, "rc"), "alive": field(r.stdout, "alive"),
      "record": $st, "log": g.exec("cat " & GuestWorkDir & "/" & tag &
                                   ".log").stdout})
    if hit.len > 0 and complete >= 0 and complete < SplitFiles and
        field(r.stdout, "alive") == "no":
      partial = true
      break
    inc sequence
  record["killAttempts"] = attempts
  step("the agent was killed mid-materialisation (fewer C2 files than " &
       "sealed, the agent gone)", partial, $attempts)

  # 5. Vacuity probe, power off, scan.
  let probe = randomBytes(32)
  discard g.run("python3 -c 'import sys; sys.stdout.buffer.write(" &
    "bytes.fromhex(\"" & canaryForms(probe)[3].bytes & "\"))' > " &
    "/root/a20-scan-probe; sync")
  g.shutdown()
  var needles: seq[tuple[form, bytes: string]]
  for (tag, c) in [("c0", c0), ("c1", c1), ("c2", c2), ("cn", cn)]:
    for f in canaryForms(c): needles.add((tag & "-" & f.form, f.bytes))
  let hits = g.scanDiskImage(needles & @[("probe", probe)])
  record["scan"] = hitsJson(hits)
  var canaryHits, probeHits = 0
  for h in hits:
    if h.form == "probe": probeHits = h.hits else: canaryHits += h.hits
  step("vacuity guard: the scan finds the probe written to disk",
       probeHits > 0, $hits)
  step("no plaintext canary on the disk (C0, C1, C2, Cn; bytes, base64, " &
       "base64url, hex, HEX)", canaryHits == 0, $hits)

  # 6. Boot again: the agent's unit brings the sink back, and the consumer
  # with it.
  g.boot()
  discard g.waitReasserted()
  let atBoot = g.exec("systemctl is-failed " & Consumer).stdout.strip()
  record["consumerAtBoot"] = %(atBoot & "\n" & g.exec("systemctl show -p " &
    "ActiveState -p Result " & Consumer).stdout)
  step("the consumer failed at boot (its credential's source is an empty " &
       "disk directory until the sink is back)", atBoot == "failed", atBoot)
  # The agent as rpi2 runs it: a unit whose ExecStartPre= is the sink and
  # whose main process is the tick (of the newest manifest the gate served:
  # converged, or applied when the last kill attempt never applied).
  let unit = g.exec("systemd-run --wait --collect --unit=a20-agent " &
    "--property=" & quoteShell("ExecStartPre=" & sinkCmd()) & " " &
    engineTickCmd(engine, Target, newestUrl, StateDir, SecretsDir),
    timeoutSec = 3600)
  let journal = g.exec("journalctl -b -o cat --no-pager -u " &
                       "a20-agent.service").stdout
  record["agentUnit"] = %(unit.stdout & unit.stderr & "\n" & journal)
  var remat = 0
  for line in journal.splitLines():
    if line.strip().startsWith("rematerialised:"):
      try: remat = parseInt(line.strip()["rematerialised:".len .. ^1].strip())
      except ValueError: discard
  step("the agent unit's ExecStartPre= sink mounts the ramfs again and " &
       "re-materialises the kept envelope", "mounted now" in journal and
       remat >= 1, unit.stdout & unit.stderr & "\n" & journal)
  let t6 = g.readEngineTick(StateDir, Target)
  record["tickAfterBoot"] = %($t6)
  step("the agent unit's tick runs after its sink (converged or applied)",
       unit.exitCode == 0 and t6.outcome in ["aoConverged", "aoApplied"],
       $t6 & "\n" & unit.stdout & unit.stderr)
  let m2 = g.ramfsMountPoint(SecretsDir)
  step("the secrets directory is a ramfs mount point after the boot", m2.ok,
       m2.detail)
  step("the consumer that failed at boot is started again by the sink",
       ("restarted     : " & Consumer) in journal, journal)
  let p6 = g.proof()
  step("after the boot the consumer reads C1 from the re-materialised sink",
       p6 == sha256Hex(c1), p6 & "\n" & g.exec("journalctl -b -o cat " &
       "--no-pager -u " & Consumer & " | tail -20").stdout)

suite Gate:
  test "the engine's agent keeps every canary off the disk, also when " &
       "killed mid-write, and migrates a legacy directory on disk":
    if not gatesEnabled():
      skip("add-on VM gate: set REPRO_ADDON_VM_GATES=1 (just " & Gate & ")")
    elif engine.len == 0:
      echo "FAIL: REPRO_ADDON_ENGINE_CLOSURE is not set"
      check false
    else:
      check gateMain(Gate, body, bootstrap = false, diskGiB = 20).len == 0
