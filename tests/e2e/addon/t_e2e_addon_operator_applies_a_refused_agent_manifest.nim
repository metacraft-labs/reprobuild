## Gate ``e2e_addon_operator_applies_a_refused_agent_manifest`` (ReproOS
## Add-On Mode §10.1, *An agent apply never weakens the floor*; operator
## decision Q16, 2026-12-12; Deploy-Agent.md ``aoOperatorAction``).
##
## rpi2's sequence 21, on a test bed. The full engine's
## ``repro deploy-agent`` on a bootstrapped add-on host (a Nix closure
## built from this tree) is given a signed manifest -- canonical text, a
## sealed secret, the v3 attestation block -- whose generation gives a
## running unit that had no floor its first floor, and waives the floor of
## a running unit that had one. Its ``--secrets-dir`` is made the ramfs
## sink first, with ``repro deploy-agent secrets-sink``, as an add-on host
## runs it before the agent's ticks (§10.3, *Legacy delivery*): the plan
## and the apply go through the engine's privilege split and its sink.
## Then:
##
## 1. the unattended tick refuses it: exit 2, ``aoOperatorAction``
##    (``operator_action_required``), and its message names
##    `repro deploy-agent --operator-plan` and
##    `--operator-apply <plan-digest>`, not the `repro system addon plan`
##    that does not exist;
## 2. ``--operator-plan`` exits 0, lists the unit whose floor is introduced
##    and the unit whose floor is waived, prints a plan digest and the
##    command that applies it, and writes nothing: the agent's state, the
##    add-on's generations and ledger, the units' files and invocations,
##    the marker the generation writes and the secret are as before;
## 3. ``--operator-apply`` with another digest exits 2, and writes nothing;
## 4. ``--operator-apply`` with the printed digest exits 0
##    (``aoApplied``): the generation is current, its agent record keeps
##    the digest, the sequence is recorded, the secret and the marker are
##    there and both units run;
## 5. the next unattended tick of the same manifest is ``aoConverged``,
##    exit 0.
##
## Vacuity guard: the state snapshot steps 2 and 3 compare does change in
## step 4.
##
## Falsifying mutation (``REPRO_ADDON_MUTATION=operator-apply-skips-digest-check``):
## `--operator-apply` never compares the digest it was given, so step 3
## applies and the gate is red. The mutation lives in the engine, so the
## red run needs an engine built with it:
## ``REPRO_ADDON_ENGINE_CLOSURE=$(nix build --no-link --print-out-paths
## --impure --expr '((builtins.getFlake (toString ./.)).packages.${builtins
## .currentSystem}.reprobuild).overrideAttrs (_: { REPRO_ADDON_MUTATION =
## "operator-apply-skips-digest-check"; })')``.
##
## Opt-in: ``REPRO_ADDON_VM_GATES=1`` and ``REPRO_ADDON_ENGINE_CLOSURE``.
##
## *Mocking.* None: the real engine in the guest, real switches, manifests
## signed and secrets sealed with the agent's own code.

import std/[json, os, sequtils, strutils, times, unittest]

import repro_test_support/reasoned_skip
import repro_deploy_agent/manifest
import repro_deploy_agent/secrets as agentSecrets
import repro_peer_cache/auth as peerAuth

import ./addon_testbed
import ./agent_e2e_support

const
  Gate = "e2e_addon_operator_applies_a_refused_agent_manifest"
  Target = "q16-engine"
  StateDir = "/var/lib/repro/agent/state"
  KeyPath = StateDir & "/recipient.key"
  SecretsDir = StateDir & "/secrets"
  Status = StateDir & "/deploy-agent/" & Target & ".last-tick.json"
  SeqFile = StateDir & "/deploy-agent/" & Target & ".seq"
  AddonState = "/var/lib/repro/system"
  UnitA = "repro-q16-a.service"   ## no floor (waived), then floored
  UnitB = "repro-q16-b.service"   ## floored, then waived
  Marker = "/etc/repro/q16-marker"
  ManifestPath = "/root/q16.rdm"

let engine = getEnv("REPRO_ADDON_ENGINE_CLOSURE")

proc flags(): string =
  " --target " & Target & " --manifest " & ManifestPath &
    " --allowed-signers /etc/repro/anchors/deploy-signers.anchors" &
    " --state-dir " & StateDir & " --host " & CompileHost &
    " --secrets-key " & KeyPath & " --secrets-dir " & SecretsDir

type Run = object
  exitCode: int
  output, outcome, errorCode, message: string

proc agent(g: Guest; extra = ""): Run =
  let r = g.exec(engine & "/bin/repro deploy-agent" & flags() & extra,
                 timeoutSec = 3600)
  result.exitCode = r.exitCode
  result.output = r.stdout & r.stderr
  let st = g.exec("cat " & Status)
  if st.exitCode == 0:
    try:
      let j = parseJson(st.stdout)
      result.outcome = j{"outcome"}.getStr()
      result.errorCode = j{"errorCode"}.getStr()
      result.message = j{"message"}.getStr()
    except CatchableError: discard

proc `$`(r: Run): string =
  "exit " & $r.exitCode & ", " & r.outcome & " (" & r.errorCode & "): " &
    r.message & "\n" & r.output

proc put(g: Guest; signer: PeerKeypair; m: var DeployManifest) =
  signManifest(signer, m)
  let wire = encodeManifest(m)
  var bytes = newString(wire.len)
  for i, b in wire: bytes[i] = char(b)
  writeFile(g.runDir / "q16.rdm", bytes)
  g.copyTo(g.runDir / "q16.rdm", ManifestPath)

proc snapshot(g: Guest): string =
  ## Everything an operator's plan or a refused apply must leave alone.
  g.exec("cd / && { find " & StateDir & " " & AddonState & "/generations " &
    "-xdev \\( -type f -o -type l \\) 2>/dev/null | sort | " &
    "while read -r f; do printf '%s ' \"$f\"; " &
    "if [ -L \"$f\" ]; then readlink \"$f\"; else sha256sum < \"$f\"; fi; done; " &
    "readlink " & AddonState & "/current; " &
    "sha256sum /etc/systemd/system/" & UnitA & " /etc/systemd/system/" & UnitB &
    " 2>&1; ls -l " & Marker & " 2>&1; " &
    "systemctl show -p InvocationID -p ActiveState " & UnitA & " " & UnitB &
    "; } 2>&1").stdout

proc pubKeyOf(hex: string): peerAuth.PublicKeyBytes =
  let raw = parseHexStr(hex.strip())
  doAssert raw.len == result.len, "recipient key: " & hex
  for i, c in raw: result[i] = byte(c)

proc body(g: Guest; repro: string; step: StepFn; record: JsonNode;
          producer: var Producer) =
  record["engineClosure"] = %engine
  g.installEngineClosure(engine)
  let (ok, anchors) = g.bootstrapAddonWithAnchors(repro, step)
  if not ok: return
  # The engine's agent requires the target's sequence floor (spec §9.1,
  # G58); this host never applied for it, as an operator asserts.
  if not g.initialiseEngineFloor(repro, Target, StateDir, step): return
  let signer = anchors.deploySignerKeys[0]
  let storeRepro = g.exec("ls -d /repro/store/prefixes/repro-addon/*/bin/repro" &
    " | head -1").stdout.strip()
  step("the add-on's own binary is in the store",
       storeRepro.startsWith("/repro/store/"), storeRepro)
  # The add-on's own binary (the seam build, which keeps `test-sleep`):
  # a store path, so it runs under the floor as well as waived.
  let sleep = storeRepro & " system addon test-sleep 864000"
  # The host as rpi2 had it: unit A running with no floor (here: waived,
  # by an operator's apply), unit B running under the floor.
  let installed = unitProfile(UnitA, sleep, floorWaiver = true) &
    unitProfile(UnitB, sleep, floorWaiver = false)
  let op = g.applyProfile(repro, "q16-operator", installed)
  step("an operator's apply installs A (no floor) and B (floored)",
       op.exitCode == 0, op.stdout & op.stderr)
  if op.exitCode != 0: return
  # The agent's own state, with the directory its legacy `--secrets-dir`
  # delivery writes into, as rpi2's deploy-agent unit has them.
  let keygen = g.exec("mkdir -p " & StateDir & " && install -d -m 0700 " &
    SecretsDir & " && " & engine &
    "/bin/repro deploy-agent keygen --secrets-key " & KeyPath)
  step("the agent's recipient key", keygen.exitCode == 0,
       keygen.stdout & keygen.stderr)
  if keygen.exitCode != 0: return
  let recipient = pubKeyOf(keygen.stdout)
  # The sink an add-on host runs before the agent's ticks (spec §10.3,
  # *Legacy delivery*): without it every tick refuses the directory.
  let sink = g.exec(engine & "/bin/repro deploy-agent secrets-sink" &
    " --target " & Target & " --state-dir " & StateDir &
    " --secrets-key " & KeyPath & " --secrets-dir " & SecretsDir &
    " --allowed-signers /etc/repro/anchors/deploy-signers.anchors")
  let fsType = g.exec("stat -f -c %T " & SecretsDir).stdout.strip()
  step("secrets-sink makes the secrets directory a ramfs",
       sink.exitCode == 0 and fsType == "ramfs",
       fsType & "\n" & sink.stdout & sink.stderr)
  if sink.exitCode != 0: return

  # Sequence 1: the installed generation, as the agent's: no change.
  var m1 = DeployManifest(target: Target, sequence: 1,
    deploymentId: "q16-1", profileText: installed,
    issuedAt: uint64(getTime().toUnix()), maxAgeSeconds: 86_400)
  g.put(signer, m1)
  let t1 = g.agent()
  step("sequence 1 (the installed generation) applies unattended",
       t1.exitCode == 0 and t1.outcome == "aoApplied", $t1)

  # Sequence 2: A gets its first floor, B's floor is waived, a marker
  # file and a sealed secret.
  var m2 = DeployManifest(target: Target, sequence: 2,
    deploymentId: "q16-2",
    profileText: unitProfile(UnitA, sleep, floorWaiver = false) &
      unitProfile(UnitB, sleep, floorWaiver = true) &
      canonicalFile(Marker, "q16"),
    issuedAt: uint64(getTime().toUnix()), maxAgeSeconds: 86_400)
  m2.hasSecrets = true
  m2.secrets = sealSecrets(recipient, Target, @[SecretFile(path: "q16.env",
    mode: 0o600, content: cast[seq[byte]]("Q16=sealed\n"))],
    RevokedRecipientKeys())
  g.put(signer, m2)

  # 1. The unattended tick refuses it.
  let t2 = g.agent()
  record["refusedTick"] = %($t2)
  step("the unattended tick refuses for an operator (aoOperatorAction, exit 2)",
       t2.exitCode == 2 and t2.outcome == "aoOperatorAction" and
       t2.errorCode == "operator_action_required", $t2)
  step("the refusal names --operator-plan and --operator-apply",
       "repro deploy-agent --operator-plan" in t2.message and
       "repro deploy-agent --operator-apply <plan-digest>" in t2.message and
       "system addon plan" notin t2.message, t2.message)
  step("the refusal names both units", UnitA in t2.message and
       UnitB in t2.message, t2.message)
  # The refused tick materialised the secret (a tick opens the sealed
  # section before its apply); take it away so steps 2-4 show who writes it.
  discard g.run("rm -f " & SecretsDir & "/q16.env")
  let before = g.snapshot()
  record["snapshotBefore"] = %before

  # 2. The operator's plan.
  let p = g.agent(" --operator-plan")
  record["operatorPlan"] = %p.output
  var digest = ""
  for l in p.output.splitLines():
    let s = l.strip()
    if s.startsWith("plan digest"):
      digest = s.split(':')[^1].strip()
  step("--operator-plan exits 0 and prints a plan digest",
       p.exitCode == 0 and digest.len == 32 and
       digest.allCharsInSet({'0'..'9', 'a'..'f'}), p.output)
  step("--operator-plan lists the introduced floor and the waiver",
       UnitA in p.output and UnitB in p.output and
       "hardening floor introduced or upgraded (1)" in p.output and
       "confinement weakened" in p.output, p.output)
  step("--operator-plan prints the command that applies the digest",
       ("--operator-apply " & digest) in p.output, p.output)
  let afterPlan = g.snapshot()
  step("--operator-plan wrote nothing", afterPlan == before,
       "before:\n" & before & "\nafter:\n" & afterPlan)
  step("--operator-plan materialised no secret",
       g.exec("test -e " & SecretsDir & "/q16.env").exitCode != 0, "")

  # 3. Another digest.
  var wrong = digest
  if wrong.len > 0: wrong[^1] = (if wrong[^1] == '0': '1' else: '0')
  else: wrong = repeat('0', 32)
  let w = g.agent(" --operator-apply " & wrong)
  record["wrongDigest"] = %w.output
  step("--operator-apply with another digest is refused (exit 2)",
       w.exitCode == 2 and "refused" in w.output, w.output)
  let afterWrong = g.snapshot()
  step("--operator-apply with another digest wrote nothing",
       afterWrong == before, "before:\n" & before & "\nafter:\n" & afterWrong)

  # 4. The reviewed digest.
  let a = g.agent(" --operator-apply " & digest)
  record["operatorApply"] = %a.output
  step("--operator-apply with the reviewed digest applies (exit 0, aoApplied)",
       a.exitCode == 0 and a.outcome == "aoApplied" and digest in a.message,
       $a)
  let seqNow = g.exec("cat " & SeqFile).stdout.strip()
  step("the sequence is recorded", seqNow == "2", seqNow)
  let rec = g.exec("cat " & AddonState & "/generations/$(readlink " &
    AddonState & "/current | xargs basename)/addon-agent").stdout
  record["agentRecord"] = %rec
  step("the generation's agent record keeps the reviewed digest",
       ("operator-plan\t" & digest) in rec and "sequence\t2" in rec, rec)
  step("the secret and the marker are there",
       g.exec("cat " & SecretsDir & "/q16.env").stdout == "Q16=sealed\n" and
       g.exec("cat " & Marker).stdout == "q16", g.exec("ls -l " &
       SecretsDir & " " & Marker & " 2>&1").stdout)
  let active = g.exec("systemctl is-active " & UnitA & " " & UnitB).stdout
  step("both units run", active.splitLines().countIt(it == "active") == 2,
       active & g.exec("systemctl status " & UnitA & " " & UnitB &
       " | tail -30").stdout)
  step("vacuity guard: the snapshot changes when the apply writes",
       g.snapshot() != before, "")

  # 5. The next unattended tick.
  let t3 = g.agent()
  step("the next unattended tick is converged (exit 0)",
       t3.exitCode == 0 and t3.outcome == "aoConverged", $t3)

suite Gate:
  test "an operator reviews and applies the agent manifest a tick refused":
    if not gatesEnabled():
      skip("add-on VM gate: set REPRO_ADDON_VM_GATES=1 (just " & Gate & ")")
    elif engine.len == 0:
      echo "FAIL: REPRO_ADDON_ENGINE_CLOSURE is not set"
      check false
    else:
      check gateMain(Gate, body, bootstrap = false, diskGiB = 20).len == 0
