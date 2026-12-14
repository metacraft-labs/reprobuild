## Gate ``e2e_addon_engine_agent_decoders_are_unprivileged`` (milestone A20;
## spec §9.1, §13 decision 199; threat model T8, T10, T12, deviation D8).
##
## A malformed manifest and a hostile cache archive reach the full engine
## agent's decoders; the process that decodes them has no capabilities,
## runs as a dynamic user and cannot read the recipient key; the root half
## has no network. On a bootstrapped add-on host with the engine installed
## (a Nix closure built from this tree, ``REPRO_ADDON_ENGINE_CLOSURE``),
## each case is one tick of ``<engine>/bin/repro deploy-agent``, started in
## the background with its pid recorded, while a sampler in the guest
## watches the transfer:
##
## 1. *A malformed manifest* (bytes no RDMF decoder accepts) is the tick's
##    ``--manifest http://10.0.2.2:<port>/malformed.rdm``, served by a slow
##    origin on the test host that trickles it over 15 s. While the body is
##    in flight the sampler finds the process that owns the TCP connection
##    to that port (``ss -tnpH``) and reads, from ``/proc/<pid>/status``:
##    its real and effective uid are in systemd's dynamic-user range
##    (61184-65519; so not 0); ``CapPrm``, ``CapEff``, ``CapBnd`` and
##    ``CapAmb`` are all zero; and ``nsenter -t <pid> -m -S <uid> -G <gid>
##    -- cat /etc/repro-a20/recipient.key`` fails (root on the host reads
##    it: the vacuity guard). The agent's ``--secrets-key`` is that copy of
##    the recipient key (``0400`` root, in a ``0700`` root directory),
##    deliberately outside ``/var/lib/repro``: the fetch half hides
##    ``/var/lib/repro`` whatever it is given, so the default key path
##    would be hidden even if the path the agent names were not. Because
##    the file's mode alone already keeps a dynamic user out, the sampler
##    also reads it as root inside the process's mount namespace only
##    (``nsenter -t <pid> -m -- cat``): it must not yield the key's bytes,
##    which only the fetch half's ``InaccessiblePaths=`` of the named key
##    achieves (root may read the empty inode systemd mounts over it). It also reads the root agent process
##    (the recorded pid: uid 0, ``deploy-agent`` on its command line): its
##    network namespace (``/proc/<pid>/ns/net``) is not PID 1's, and its
##    ``/proc/<pid>/net/dev`` lists ``lo`` alone. After the tick: outcome
##    ``aoRejected`` with ``malformed_manifest``, and no add-on generation
##    was added.
## 2. *A hostile cache archive.* Two build actions of a validly signed
##    manifest (served at full speed) are pinned to archives signed by a
##    publisher ``caches.conf`` trusts: one holds a link
##    ``bin -> /var/lib/private/repro-engine-agent-fetch`` (a directory the
##    fetch half may write, outside its staging) and then
##    ``bin/x-a20-escaped``; the other an entry whose path climbs out with
##    ``..`` to ``/var/lib/private/repro-engine-agent-fetch/x-a20-traversal``.
##    The cache (the real ``repro-binary-cache`` daemon) is reached through
##    a slow origin that forwards to it and trickles each response over
##    10 s; it is the cache ``caches.conf`` names. While a response is in
##    flight the sampler makes step 1's assertions on the connection's
##    owner and the root agent. Afterwards: both archives' payloads were
##    served to their last byte (they reached the extractor), the fetch
##    half's notes say neither action was staged, neither ``x-a20-*`` file
##    exists anywhere on the root filesystem, neither store prefix exists,
##    the profile's marker was not written, the tick did not apply, and no
##    add-on generation was added.
##
## Vacuity guards: in each case the slow origin logged the request and the
## sampler found a connection owner. A sampler that never sees the
## connection would otherwise pass every assertion about it.
##
## *Negative control* (the milestone's): an engine built with
## ``REPRO_ADDON_MUTATION=engine-agent-decodes-as-root`` keeps the pre-A20
## tick: one root process, with the network, fetches and decodes the
## manifest and substitutes and extracts the archives itself. The
## connection's owner is then the root agent (uid 0, every capability),
## so the uid, capability and recipient-key assertions fail, and so does
## the root half's network check: RED. The mutation is the engine's, so
## the red run needs an engine built with it:
## ``REPRO_ADDON_ENGINE_CLOSURE=$(nix build --no-link --print-out-paths
## --impure --expr '((builtins.getFlake (toString ./.)).packages.${builtins
## .currentSystem}.reprobuild).overrideAttrs (_: { REPRO_ADDON_MUTATION =
## "engine-agent-decodes-as-root"; })') just
## e2e_addon_engine_agent_decoders_are_unprivileged``
## (``scripts/build_apps.sh`` compiles the variable in). The record's
## ``engineClosure`` and its ``samples`` tell the two runs apart.
##
## Opt-in: ``REPRO_ADDON_VM_GATES=1`` and ``REPRO_ADDON_ENGINE_CLOSURE``.
##
## *Mocking.* Two test-host stand-ins, neither of the code under test. The
## slow origin (``engine_agent_support.startSlowOrigin``) is a small HTTP
## server that serves the malformed manifest, or forwards to the real cache
## daemon, and changes only when the bytes arrive: a real origin answers in
## milliseconds, too fast to find the reading process while it reads. The
## fast manifest origin is ``python3 -m http.server``. The archives' bytes
## are hand-built, because no well-formed tree holds them; they travel the
## real publish and substitute paths, signed and pinned.

import std/[json, os, strutils, tables, unittest]

import repro_test_support/reasoned_skip
import repro_profile
import repro_deploy_agent/manifest
import repro_peer_cache/auth as peerAuth

import ./addon_testbed
import ./agent_e2e_support
import ./cache_e2e_support
import ./engine_agent_support

const
  Gate = "e2e_addon_engine_agent_decoders_are_unprivileged"
  Target = "a20-decoders"
  StateDir = "/var/lib/repro/agent/state"
  FetchState = "/var/lib/private/repro-engine-agent-fetch"
    ## The fetch half's own state directory (a dynamic user's): writable
    ## by it, outside its staging.
  Marker = "/etc/repro/a20-hostile"
  ManifestTrickleSeconds = 15.0
  CacheTrickleSeconds = 10.0
  OwnKeyDir = "/etc/repro-a20"
  OwnKey = OwnKeyDir & "/recipient.key"
    ## The agent's ``--secrets-key``, outside ``/var/lib/repro``: the fetch
    ## half hides ``/var/lib/repro`` whole whatever the agent is given, so
    ## only a key elsewhere shows that the path the agent names is hidden.
  Malformed = "A20 malformed manifest: no RDMF decoder accepts this.\n"
    ## Followed by padding, so the trickle has bytes to spread.

let engine = getEnv("REPRO_ADDON_ENGINE_CLOSURE")

const Sampler = """#!/bin/bash
# Find the process that owns the connection to port $1 while it is open,
# and describe it and the root agent (pid in $2).
port=$1; pidfile=$2; key=$3
end=$((SECONDS + 180)); pid=
while [ $SECONDS -lt $end ]; do
  pid=$(ss -tnpH state established "( dport = :$port )" 2>/dev/null |
        grep -o 'pid=[0-9]*' | head -n1 | cut -d= -f2)
  [ -n "$pid" ] && break
  sleep 0.1
done
echo "owner=$pid"
if [ -n "$pid" ]; then
  echo "ownerCmd=$(tr '\0' ' ' < /proc/$pid/cmdline 2>/dev/null)"
  for k in Uid Gid CapPrm CapEff CapBnd CapAmb; do
    echo "$k=$(awk -v k="$k:" '$1 == k {$1 = ""; print}' /proc/$pid/status | sed 's/^ *//')"
  done
  uid=$(awk '$1 == "Uid:" {print $3}' /proc/$pid/status)
  gid=$(awk '$1 == "Gid:" {print $3}' /proc/$pid/status)
  echo "ownerCgroup=$(tr '\n' ' ' < /proc/$pid/cgroup 2>/dev/null)"
  if nsenter -t "$pid" -m -S "$uid" -G "$gid" -- cat "$key" > /dev/null 2>&1; then
    echo ownerReadsKey=yes
  else
    echo ownerReadsKey=no
  fi
  # As root, in the unit's mount namespace only: what InaccessiblePaths=
  # hides, whatever the file's permissions. Root may read the empty,
  # mode-0000 inode systemd mounts over a hidden file, so the bytes are
  # compared with the key's, not the exit status read.
  if nsenter -t "$pid" -m -- cat "$key" 2>/dev/null | cmp -s - "$key"; then
    echo keyVisibleInOwnerMountNs=yes
  else
    echo keyVisibleInOwnerMountNs=no
  fi
fi
if cat "$key" > /dev/null 2>&1; then echo rootReadsKey=yes; else echo rootReadsKey=no; fi
rpid=$(cat "$pidfile" 2>/dev/null)
echo "agent=$rpid"
if [ -n "$rpid" ] && [ -d /proc/$rpid ]; then
  echo "agentUid=$(awk '$1 == "Uid:" {print $3}' /proc/$rpid/status)"
  echo "agentCmd=$(tr '\0' ' ' < /proc/$rpid/cmdline)"
  echo "agentNet=$(readlink /proc/$rpid/ns/net)"
  echo "pid1Net=$(readlink /proc/1/ns/net)"
  echo "agentIfaces=$(awk -F: 'NR > 2 {gsub(/ /, "", $1); print $1}' /proc/$rpid/net/dev | tr '\n' ' ' | sed 's/ *$//')"
fi
"""

proc parseSample(output: string): Table[string, string] =
  for line in output.splitLines():
    let eq = line.find('=')
    if eq > 0: result[line[0 ..< eq]] = line[eq + 1 .. ^1].strip()

proc allZero(caps: string): bool =
  caps.len > 0 and caps.allCharsInSet({'0'})

proc uidsDynamic(uidLine: string): bool =
  ## The real and effective uid (the first two fields of ``Uid:``) are in
  ## systemd's dynamic-user range.
  let f = uidLine.splitWhitespace()
  if f.len < 2: return false
  try:
    for x in f[0 .. 1]:
      let u = parseInt(x)
      if u < DynamicUidFirst or u > DynamicUidLast: return false
    true
  except ValueError:
    false

proc sampleDuring(g: Guest; port: int; pidFile: string): Table[string, string] =
  writeFile(g.runDir / "sampler.sh", Sampler)
  g.copyTo(g.runDir / "sampler.sh", GuestWorkDir & "/sampler.sh")
  parseSample(g.exec("bash " & GuestWorkDir & "/sampler.sh " & $port & " " &
                     pidFile & " " & OwnKey, timeoutSec = 300).stdout)

proc tickCmd(url: string): string =
  ## The tick with the recipient key at ``OwnKey`` (and the default
  ## ``--secrets-dir`` under its state directory): the root half hides
  ## both from the fetch half.
  engineTickCmd(engine, Target, url, StateDir) & " --secrets-key " & OwnKey

proc judge(step: StepFn; what: string; s: Table[string, string];
           requested: bool) =
  ## The assertions both cases make on what the sampler saw.
  let owner = s.getOrDefault("owner")
  step(what & ": vacuity guard: the origin saw the request and the " &
       "sampler found the connection's owner", requested and owner.len > 0,
       $s)
  step(what & ": the decoding process runs as a dynamic user (real and " &
       "effective uid in " & $DynamicUidFirst & "-" & $DynamicUidLast & ")",
       uidsDynamic(s.getOrDefault("Uid")), $s)
  for cap in ["CapPrm", "CapEff", "CapBnd", "CapAmb"]:
    step(what & ": the decoding process has no capability (" & cap & ")",
         allZero(s.getOrDefault(cap)), cap & "=" & s.getOrDefault(cap))
  step(what & ": vacuity guard: root on the host reads the recipient key",
       s.getOrDefault("rootReadsKey") == "yes", $s)
  step(what & ": the decoding process cannot read the recipient key " &
       OwnKey, owner.len > 0 and s.getOrDefault("ownerReadsKey") == "no", $s)
  step(what & ": the recipient key the agent names is hidden from the " &
       "decoding process's mount namespace (root there cannot read it)",
       owner.len > 0 and s.getOrDefault("keyVisibleInOwnerMountNs") == "no",
       $s)
  step(what & ": the root agent is the recorded uid-0 deploy-agent " &
       "process, and not the connection's owner",
       s.getOrDefault("agentUid") == "0" and
       "deploy-agent" in s.getOrDefault("agentCmd") and
       s.getOrDefault("agent") != owner, $s)
  step(what & ": the root agent is not in PID 1's network namespace",
       s.getOrDefault("agentNet").len > 0 and
       s.getOrDefault("agentNet") != s.getOrDefault("pid1Net"), $s)
  step(what & ": the root agent's network has the loopback interface only",
       s.getOrDefault("agentIfaces") == "lo", $s)

proc fetchNotes(g: Guest): string =
  ## The notes of the fetch half's latest staging (it outlives the tick;
  ## the root half's copy does not).
  g.exec("d=" & FetchState & "/staging; cat \"$d/$(cat $d/latest)/notes\" " &
         "2>/dev/null").stdout

proc body(g: Guest; repro: string; step: StepFn; record: JsonNode;
          producer: var Producer) =
  record["engineClosure"] = %engine
  g.installEngineClosure(engine)
  # The cache, its archives and its slow front; the slow manifest origin.
  let cache = g.startCache()
  defer: cache.stop()
  let anchored = peerAuth.generateKeypair()
  let link = ProfileBuildAction(id: "a20-hostile-link", argv: @["/bin/true"],
    cwd: "/repro/store/prefixes/a20-hostile-link/1", outputs: @["bin"],
    commandStatsId: "a20-hostile-link", substituteOnly: true)
  let climb = ProfileBuildAction(id: "a20-hostile-traversal",
    argv: @["/bin/true"], cwd: "/repro/store/prefixes/a20-hostile-traversal/1",
    outputs: @["bin"], commandStatsId: "a20-hostile-traversal",
    substituteOnly: true)
  let linkDigest = cache.publishRawArchive(anchored, link, rbcarcV2(@[
    (path: "bin", kind: 2, mode: 0o777, data: FetchState),
    (path: "bin/x-a20-escaped", kind: 0, mode: 0o644, data: "escaped\n")]))
  let climbDigest = cache.publishRawArchive(anchored, climb, rbcarcV2(@[
    (path: "bin/" & repeat("../", 12) & FetchState[1 .. ^1] &
       "/x-a20-traversal", kind: 0, mode: 0o644, data: "escaped\n")]))
  let slowCache = g.startSlowOrigin("slow-cache", CacheTrickleSeconds,
                                    upstream = cache.hostUrl)
  defer: slowCache.stop()
  let slowManifest = g.startSlowOrigin("slow-manifest",
                                       ManifestTrickleSeconds)
  defer: slowManifest.stop()
  let anchors = g.installAnchors()
  producer = g.startProducer(anchors.deploySignerKeys[0])
  if not g.bootstrapForEngine(repro, step, anchors, slowCache.guestUrl,
                              @[hexKeyOf(anchored.publicKey)]):
    return
  # The engine's agent requires the target's sequence floor (spec §9.1,
  # G58); this host never applied for it, as an operator asserts.
  if not g.initialiseEngineFloor(repro, Target, StateDir, step): return
  let signer = anchors.deploySignerKeys[0]
  # The recipient key the agent is given, outside /var/lib/repro.
  discard g.run("install -d -m 0700 -o root -g root " & OwnKeyDir &
    " && install -m 0400 -o root -g root " & AgentRecipientKey & " " & OwnKey)
  let samples = newJObject()
  record["samples"] = samples

  # 1. A malformed manifest, trickled.
  writeFile(slowManifest.dir / "malformed.rdm", Malformed & repeat('\xff', 600))
  let gens0 = g.addonGenerations()
  let pid1 = g.startEngineTick(tickCmd(slowManifest.guestUrl &
    "/malformed.rdm"), "malformed",
    StateDir, Target)
  let s1 = g.sampleDuring(slowManifest.port, pid1)
  let t1 = g.waitEngineTick(pid1, "malformed", StateDir, Target)
  samples["malformedManifest"] = %s1
  record["malformedTick"] = %($t1 & "\n" & t1.output)
  record["slowManifestLog"] = %slowManifest.log
  judge(step, "malformed manifest", s1,
        slowManifest.requested("/malformed.rdm"))
  step("the malformed manifest is rejected (aoRejected, malformed_manifest)",
       t1.outcome == "aoRejected" and t1.errorCode == "malformed_manifest",
       $t1 & "\n" & t1.output)
  step("the malformed manifest applied nothing (no add-on generation " &
       "added)", g.addonGenerations() == gens0, g.addonGenerations())

  # 2. A hostile cache archive, trickled.
  let url = producer.serve("hostile-1.rdm", engineManifest(signer, Target, 1,
    canonicalFile(Marker, "x\n"), buildActions = @[link, climb],
    closureDigests = @[ClosureDigest(actionId: link.id, digest: linkDigest),
                       ClosureDigest(actionId: climb.id, digest: climbDigest)]))
  let pid2 = g.startEngineTick(tickCmd(url), "hostile", StateDir, Target)
  let s2 = g.sampleDuring(slowCache.port, pid2)
  let t2 = g.waitEngineTick(pid2, "hostile", StateDir, Target)
  samples["hostileArchive"] = %s2
  record["hostileTick"] = %($t2 & "\n" & t2.output)
  record["slowCacheLog"] = %slowCache.log
  var cacheRequested = false
  for line in slowCache.log.splitLines():
    if line.startsWith("request "): cacheRequested = true
  judge(step, "hostile archive", s2, cacheRequested)
  let linkPayload = "/payloads/" & linkDigest["blake3:".len .. ^1]
  let climbPayload = "/payloads/" & climbDigest["blake3:".len .. ^1]
  step("vacuity guard: both hostile archives were served to their last " &
       "byte (they reached the extractor)", slowCache.served(linkPayload) and
       slowCache.served(climbPayload), slowCache.log)
  let notes = g.fetchNotes()
  record["fetchNotes"] = %notes
  step("the fetch half staged neither hostile archive",
       ("action " & link.id & ": not staged") in notes and
       ("action " & climb.id & ": not staged") in notes, notes)
  let escaped = g.exec("find / -xdev \\( -name x-a20-escaped -o -name " &
    "x-a20-traversal \\) 2>/dev/null").stdout.strip()
  record["escaped"] = %escaped
  step("nothing escaped the fetch half's staging (no x-a20-* file)",
       escaped == "", escaped)
  step("nothing reached the store", g.exec("test -e " & link.cwd & " || " &
       "test -e " & climb.cwd).exitCode != 0, "")
  step("the hostile manifest was not applied (marker absent, no add-on " &
       "generation added, the tick not applied)",
       g.exec("test -e " & Marker).exitCode != 0 and
       g.addonGenerations() == gens0 and
       t2.outcome notin ["aoApplied", "aoConverged", "no-record"],
       $t2 & "\n" & g.addonGenerations())

suite Gate:
  test "the engine agent's decoders run unprivileged and its root half " &
       "has no network":
    if not gatesEnabled():
      skip("add-on VM gate: set REPRO_ADDON_VM_GATES=1 (just " & Gate & ")")
    elif engine.len == 0:
      echo "FAIL: REPRO_ADDON_ENGINE_CLOSURE is not set"
      check false
    else:
      check gateMain(Gate, body, bootstrap = false, diskGiB = 20).len == 0
