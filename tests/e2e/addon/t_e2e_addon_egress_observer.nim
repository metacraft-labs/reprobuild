## Gate ``e2e_addon_egress_observer`` (milestone A11; owner decision
## 2026-11-04; threat model DET-AO-3, G40; spec §10.4).
##
## The add-on's own nftables table, from bootstrap to uninstall:
##
## 1. **Fail closed.** With the base's ``nft`` made unavailable, the
##    preflight of a host with the deploy agent and an Evidence sink is
##    incompatible, naming ``EAddOnEgressObserverUnavailable``; bootstrap has
##    nothing to fall back to.
## 2. **Bootstrap installs it, ledgered.** The table ``inet
##    repro_addon_egress`` exists, the ledger has its ``nftTable`` entry, and
##    the fingerprint diff (its ``nftables`` component included) equals the
##    ledger's delta, record by record. No other table changed.
## 3. **It counts.** A connect to a third address from inside the paused
##    fetch unit is refused by the unit's filter, counted by the table, and
##    recorded by the check (``addon-egress`` / ``egress-refused``), which
##    reaches the gate's sink.
## 3a. **Its positive control trips under the real units** (DET-4; spec
##    §10.4 "Scheduled positive controls"). The datagram every fetch sends
##    to the control address passes the fetch unit's address-family filter,
##    is counted by the table, is never recorded as a refused destination,
##    and the check's heartbeat says its control tripped.
## 3b. **A burst does not rate-limit the shipping units** (A11 audit F2).
##    Thirty refused destinations, their records handed to the drop
##    directory one per shipping run once the service's start-limit window
##    has closed: every record leaves and the path unit stays alive, and
##    the record shows the sixth start was asked for within ten seconds of
##    the first.
## 3c. **The re-assert sees the host's table** (A11 audit session 2, G4).
##    A reboot of the healthy host: the re-assert reports ``ok``, with no
##    finding about the table. Then the table is deleted and the re-assert
##    run again (``reassert --boot``): it sees the table missing, not
##    ``unreadable``, and reloads the observer, which loads it again (§13
##    decision 187).
## 3d. **A re-pin reloads the table** (A11 review round 2). The cache
##    origin is a name in the base's ``/etc/hosts``; it moves to another
##    address and ``agent-repin`` applies the new plan: ``egress.nft``, the
##    fetch unit's ``IPAddressAllow=`` and the kernel's LOADED ``allowed4``
##    set all hold the new address and not the old.
## 3e. **The host's ``nftables.service`` does not leave it deleted**
##    (reprobuild-pm issue
##    ``2026-11-16-addon-egress-table-stays-deleted-after-nftables-service-flushes-the-ruleset.md``).
##    That service flushes the whole ruleset at start, reload and stop. A
##    restart and a reload of it each leave the table loaded again; a stop
##    stops the observer with it, and the observer's next start loads it.
##    A stop of the observer over a table deleted by hand does not leave
##    it failed. The service's state, the fetch timer's and the
##    host's tables are left as found.
## 3f. **A start of ``nftables.service`` while the observer is active**
##    (§13 decision 187). ``systemctl enable --now nftables`` on a running
##    observer deletes the table and leaves the observer active. ``verify``,
##    ``infra plan`` and the egress check leave it missing (read-only), and
##    the check's ``egress-observer-missing`` reaches the sink; the next
##    apply (the operator's ``repro infra apply`` of the same profile)
##    reloads the observer and the table is back; a flush by
##    hand, then the boot re-assertion (``repro-addon-reassert.service``
##    restarted: ``reassert --boot``), likewise.
## 4. **Uninstall removes it.** After uninstall the table is gone and the
##    fingerprint equals the pre-bootstrap one.
##
## Falsifying mutations: ``egress-observer-not-installed`` (the observer
## unit never loads the table: steps 2 and 3 go red);
## ``evidence-path-rate-limited`` (the burst step: the burst hands its
## thirty records to the drop directory one per shipping run, the sixth
## start inside one ten-second window, so the service's default start limit
## refuses it and the path unit fails with it, on every run whatever the
## host's speed; A11 audit F2, issue
## ``2026-12-17-the-egress-gates-burst-step-is-red-under-evidence-path-rate-limited-only-when-the-burst-arrives-slowly``.
## The rendered units' ``StartLimitIntervalSec=0`` and
## ``TriggerLimitIntervalSec=0`` are also asserted by the unit suite
## ``t_addon_evidence_units_and_tick_records``); ``uninstall-keeps-fetch-state`` (the
## fetch unit's state directory survives uninstall, A11 audit F5);
## ``reassert-nft-in-own-netns`` (the re-assert lists the tables in its own
## private network namespace: both steps of 3c go red, session 2 G4);
## ``egress-unit-ignores-table`` (the observer unit does not name its
## table, so the re-pin switch leaves the old set loaded: step 3d red);
## ``egress-unit-ignores-host-ruleset`` (the observer unit is not tied to
## ``nftables.service``: in 3e the restart, reload and stop steps go red,
## and with them the steps after, which then find the observer and the
## host's tables not as expected);
## ``read-only-commands-reload-egress`` (verify, plan and the check reload the
## table: 3f's read-only step red); ``apply-skips-egress-reload`` (3f's
## apply step red); ``reassert-skips-egress-reload`` (3f's re-assertion step
## red).
##
## Seam build (the fetch unit's pause). Opt-in: ``REPRO_ADDON_VM_GATES=1``.
##
## *Mocking.* None.

import std/[json, os, sequtils, strutils, times, unittest]

import repro_test_support/reasoned_skip

import ./addon_testbed
import ./agent_e2e_support
import ./evidence_e2e_support
import repro_peer_cache/auth as peerAuth
import repro_peer_cache/evidence
import repro_addon/egress_observer
from repro_addon/generation0 import EgressDropDir, EvidenceDirPath,
  EvidenceOutboxPath, EvidenceShipPathUnit, EvidenceShipTimer, EvidenceShipUnit

const
  Gate = "e2e_addon_egress_observer"
  CacheName = "repro-cache.a11.test"
  CacheOldAddr = "10.0.2.3"
  CacheNewAddr = "10.0.2.4"

proc hexKey(k: openArray[byte]): string =
  for b in k: result.add(toHex(int(b), 2).toLowerAscii())

proc tmpMountFacts(g: Guest): string =
  ## What decides how ``/tmp``'s tmpfs options read: the kernel prints
  ## ``size=`` only when the mount's block limit differs from the default
  ## (half of RAM at the time of reading), so ``MemTotal`` beside the
  ## options says whether a difference is the base's RAM accounting.
  g.exec("grep -E 'MemTotal' /proc/meminfo; findmnt -no OPTIONS /tmp; " &
    "systemctl show tmp.mount -p Options -p ActiveEnterTimestampMonotonic; " &
    "dmesg | grep -iE 'Memory:|Freeing|balloon|hotplug' | tail -8").stdout

const
  BurstStageDir = EvidenceDirPath & "/gate-burst-stage"
    ## Root-only, beside the drop directory (one filesystem: a rename moves
    ## an entry whole); removed when the burst ends.

proc burstStageScript(): string =
  ## Stop the path unit and the heartbeat timer, wait for any shipping run,
  ## run the egress check, and move its ``*.evr`` drop entries aside; then
  ## start both units again. Prints ``staged=<n>`` and what else the drop
  ## directory held.
  "set -u; svc=" & EvidenceShipUnit & "; path=" & EvidenceShipPathUnit &
  "; timer=" & EvidenceShipTimer & "; drop=" & EgressDropDir &
  "; stage=" & BurstStageDir & "\n" &
  "systemctl stop $path $timer\n" &
  "for i in $(seq 1 600); do st=$(systemctl show -P ActiveState $svc); " &
  "case $st in activating|active|deactivating) sleep 0.1 ;; *) break ;; " &
  "esac; done\n" &
  "systemctl start repro-addon-egress-check.service\n" &
  "mkdir -m 0700 $stage\n" &
  "for f in $drop/*.evr; do [ -e \"$f\" ] && mv \"$f\" $stage/; done\n" &
  "echo \"staged=$(ls -A $stage | wc -l)\"\n" &
  "echo \"dropOther=$(ls -A $drop | tr '\\n' ' ')\"\n" &
  "systemctl start $timer $path\n"

proc burstWavesScript(): string =
  ## Wait until the shipping service last started more than 10.5 s ago and
  ## is not running (its default start-limit window has closed), then hand
  ## the staged entries back one per wave: each wave waits for a new
  ## invocation of the service that has finished with the drop directory
  ## and the outbox empty, for at most 20 s, and stops the burst if the
  ## path unit failed. Times are ``/proc/uptime`` seconds, the service's
  ## start its ``InactiveExitTimestampMonotonic`` (the guest never
  ## suspends, so the two clocks agree). The entries of a stuck wave and
  ## those after it go back to the drop directory, and the stage is removed.
  "set -u; svc=" & EvidenceShipUnit & "; path=" & EvidenceShipPathUnit &
  "; drop=" & EgressDropDir & "; outbox=" & EvidenceOutboxPath &
  "; stage=" & BurstStageDir & "\n" &
  "up() { read -r u _ < /proc/uptime; echo \"$u\"; }\n" &
  "empty() { [ -z \"$(ls -A \"$1\" 2>/dev/null)\" ]; }\n" &
  "q=0\n" &
  "for i in $(seq 1 120); do\n" &
  "  st=$(systemctl show -P ActiveState $svc)\n" &
  "  last=$(systemctl show -P InactiveExitTimestampMonotonic $svc)\n" &
  "  q=$(awk -v n=\"$(up)\" -v l=\"${last:-0}\" 'BEGIN{printf \"%.2f\", n - l/1e6}')\n" &
  "  if [ \"$st\" = inactive ] && empty $drop && empty $outbox && " &
  "awk -v q=\"$q\" 'BEGIN{exit !(q > 10.5)}'; then break; fi\n" &
  "  sleep 0.5\n" &
  "done\n" &
  "echo \"quiet=$q\"\n" &
  "k=0\n" &
  "for f in $stage/*.evr; do\n" &
  "  [ -e \"$f\" ] || continue\n" &
  "  k=$((k + 1)); before=$(systemctl show -P InvocationID $svc)\n" &
  "  t0=$(up); mv \"$f\" $drop/\n" &
  "  ok=0; inv=$before; st=\n" &
  "  for i in $(seq 1 400); do\n" &
  "    st=$(systemctl show -P ActiveState $svc); inv=$(systemctl show -P InvocationID $svc)\n" &
  "    if [ \"$inv\" != \"$before\" ] && [ \"$st\" = inactive ] && " &
  "empty $drop && empty $outbox; then ok=1; break; fi\n" &
  "    [ \"$(systemctl is-failed $path)\" = failed ] && break\n" &
  "    sleep 0.05\n" &
  "  done\n" &
  "  echo \"wave=$k asked=$t0 started=$(systemctl show -P InactiveExitTimestampMonotonic $svc) " &
  "done=$(up) ok=$ok state=$st inv=$inv\"\n" &
  "  if [ $ok = 0 ]; then\n" &
  "    for r in $stage/*.evr; do [ -e \"$r\" ] && mv \"$r\" $drop/; done\n" &
  "    break\n" &
  "  fi\n" &
  "done\n" &
  "rmdir $stage\n" &
  "echo \"pathFailed=$(systemctl is-failed $path)\"\n" &
  "echo \"shipResult=$(systemctl show -P Result $svc)\"\n"

type
  BurstWave = object
    asked, done: float     ## /proc/uptime seconds
    startedUs: int64       ## the service's InactiveExitTimestampMonotonic
    ok: bool
  Burst = object
    staged: int
    quietSec: float
    waves: seq[BurstWave]
    drainedWaves: int
    allDrained, pathFailed: bool
    shipResult: string     ## the service's Result= after the burst
    sixthAskedAfterSec: float  ## -1 when there was no sixth wave
    stuckAskedAfterSec: float  ## the first undrained wave's; -1 if none
    startsInWindow: int    ## starts within 10 s of the first (drained waves)

proc parseBurst(text: string): Burst =
  result.sixthAskedAfterSec = -1.0
  result.stuckAskedAfterSec = -1.0
  result.quietSec = -1.0
  for line in text.splitLines():
    let l = line.strip()
    if l.startsWith("staged="):
      result.staged = try: parseInt(l[7 .. ^1]) except ValueError: -1
    elif l.startsWith("quiet="):
      result.quietSec = try: parseFloat(l[6 .. ^1]) except ValueError: -1.0
    elif l.startsWith("pathFailed="):
      result.pathFailed = l[11 .. ^1] == "failed"
    elif l.startsWith("shipResult="):
      result.shipResult = l[11 .. ^1]
    elif l.startsWith("wave="):
      var w = BurstWave(startedUs: -1)
      for kv in l.splitWhitespace():
        let eq = kv.find('=')
        if eq < 0: continue
        let (k, v) = (kv[0 ..< eq], kv[eq + 1 .. ^1])
        try:
          case k
          of "asked": w.asked = parseFloat(v)
          of "done": w.done = parseFloat(v)
          of "started": w.startedUs = parseBiggestInt(v)
          of "ok": w.ok = v == "1"
          else: discard
        except ValueError: discard
      result.waves.add(w)
      if w.ok: inc result.drainedWaves
  result.allDrained = result.waves.len > 0 and
    result.waves.allIt(it.ok)
  if result.waves.len > 0 and result.waves[0].ok and
      result.waves[0].startedUs > 0:
    let first = float(result.waves[0].startedUs) / 1e6
    if result.waves.len >= 6:
      result.sixthAskedAfterSec = result.waves[5].asked - first
    for w in result.waves:
      if not w.ok:
        result.stuckAskedAfterSec = w.asked - first
        break
    for w in result.waves:
      if w.ok and w.startedUs > 0 and
          float(w.startedUs) / 1e6 - first < 10.0:
        inc result.startsInWindow

proc body(g: Guest; repro: string; step: StepFn; record: JsonNode;
          producer: var Producer) =
  var sink = startGateSink(g)
  defer: sink.stop()
  g.provideSinkCa(sink)
  # 1. Fail closed without nft (the binary hidden for the preflight only).
  let anchors = g.installAnchors()
  var probe = g.startProducer(anchors.deploySignerKeys[0])
  let flags = agentFlags(anchors, probe) & sink.evidenceFlags
  let nft = g.exec("command -v nft || ls /usr/sbin/nft").stdout.strip()
  discard g.exec("mount --bind /dev/null " & nft)
  let refused = g.exec(repro & " system addon preflight" & flags)
  discard g.exec("umount " & nft)
  probe.stop()
  step("without nft the preflight is incompatible, naming the observer",
       refused.exitCode != 0 and "EAddOnEgressObserverUnavailable" in refused.stdout,
       refused.stdout & refused.stderr)
  # 2. Bootstrap installs the table, ledgered.
  # Step 3c reboots the host, and the units a cloud image runs only on its
  # first boot (ldconfig, sysusers, machine-id commit, ...) are active in a
  # first boot's fingerprint and not after: the baseline is taken after a
  # boot that is not the first, so step 4 compares like with like.
  g.rebootGuest()
  # A cache origin given by name (step 3d moves it): resolved through the
  # base's /etc/hosts at bootstrap and pinned in the fetch unit's allow-list.
  # Nothing listens there; only the allow-list matters.
  discard g.exec("printf '%s\\n' " & quoteShell(CacheOldAddr & " " & CacheName) &
                 " >> /etc/hosts")
  record["tmpBefore"] = %g.tmpMountFacts()
  let f0 = g.takeFingerprint(repro)
  let bs = g.bootstrapWithAgent(repro, step, extraFlags = sink.evidenceFlags,
    cacheUrl = "http://" & CacheName & ":9",
    cachePublishers = @[hexKey(peerAuth.generateKeypair().publicKey)])
  producer = bs.producer
  if not bs.ok: return
  let host = g.enrol(sink)
  let tables = g.exec("nft list tables").stdout
  record["tables"] = %tables
  step("the add-on's table is loaded", "table inet repro_addon_egress" in tables,
       tables)
  let l1 = g.ledgerOf()
  step("the ledger tracks the table", "nftTable" in l1 and
       "inet repro_addon_egress" in l1, "")
  # bootstrapWithAgent stopped the fetch timer (the gates drive ticks);
  # generation 0 left it active, which is what its ledger records.
  discard g.exec("systemctl start repro-agent-fetch.timer")
  let f1 = g.takeFingerprint(repro)
  discard g.exec("systemctl stop repro-agent-fetch.timer")
  let d = deltaReport(f0, f1, "", l1)
  step("bootstrap's fingerprint diff (nftables included) == the ledger's delta",
       d.ok, d.text)
  # 3. It counts a forbidden connect from the fetch unit.
  discard producer.publish(PublishSpec(sequence: 1,
    profileText: canonicalFile("/etc/repro/a11-egress", "x\n")))
  let since = sink.headSeq()
  let fc = g.forbiddenConnectFromFetch()
  step("the fetch unit's connect to a third address is refused",
       fc.paused and fc.connect != 0, $fc)
  let counted = g.exec("nft list set inet repro_addon_egress refused4").stdout
  record["refused4"] = %counted
  step("the table counted the refused destination", "1.1.1.1" in counted, counted)
  discard g.exec("systemctl start repro-addon-evidence.service")
  step("the DET-AO-3 record reached the sink",
       sink.waitFor(host, "addon-egress", "egress-refused", 180, since = since),
       g.exec("journalctl -q -o cat -u repro-addon-egress-check.service | tail -20").stdout)
  # 3a. The fetch's positive control (DET-4).
  step("the table counted the fetch's control datagram",
       EgressControlAddress in counted, counted)
  var tripped = false
  for _ in 0 ..< 30:
    for e in sink.entries():
      if e.seq > since and e.kind == ekRecord and
          e.record.detector == "addon-egress" and
          e.record.field("control") == "tripped": tripped = true
    if tripped: break
    discard g.exec("systemctl start repro-addon-evidence.service")
    sleep(2000)
  step("the egress check's heartbeat says its control tripped", tripped,
       g.exec("journalctl -q -o cat -u repro-agent-fetch.service | tail -20").stdout)
  step("the control address is never recorded as a refused destination",
       not sink.entries().anyIt(it.kind == ekRecord and
         it.record.field("destination") == EgressControlAddress), "")
  # 3b. A burst of records (A11 audit F2): thirty refused destinations from
  # the fetch slice make the check write thirty records. The path unit must
  # survive the burst and ship them all. The unit's IPAddressDeny= drops
  # each SYN rather than refusing the connect, so a connect waits for TCP's
  # retries (measured: 6-7 packets per address, A11 round 26); the thirty
  # run at once, each in its own background subshell, and are killed after
  # ten seconds, long enough for every one to start and send its first SYN
  # on a loaded host (a serial `timeout 1 bash` that did not start within
  # its second sent none, round 25). The table's set is recorded, so a
  # destination the table never counted is told apart from a record that
  # did not ship.
  #
  # What the burst proves is that the shipping service may be started many
  # times in a few seconds (spec §10.4 "Shipping": no StartLimitIntervalSec=
  # or TriggerLimitIntervalSec= limit). Thirty records the check writes at
  # once are drained by one or two runs, which no start limit stops, so the
  # burst cannot be left to the check's timing (issue
  # 2026-12-17-the-egress-gates-burst-step-is-red-under-evidence-path-rate-
  # limited-only-when-the-burst-arrives-slowly). The check writes them with
  # the path unit and the heartbeat timer stopped; the gate moves its
  # entries aside, starts both again, waits until the shipping service has
  # not started for more than its default ten-second start-limit interval,
  # and then hands the entries back to the drop directory one at a time,
  # each only once the run it started has finished and left the drop
  # directory and the outbox empty. Every entry is then its own start of
  # the service, the first opens a fresh start-limit window, and the record
  # shows that the sixth start was asked for inside it: systemd's default
  # (five starts in ten seconds) refuses that start and fails the path unit
  # with it, whatever the host's speed, while the product's units ship all
  # thirty.
  let burstSince = sink.headSeq()
  discard g.exec("systemd-run --wait --quiet --slice=" & "system-reproagent.slice" &
    " -p DynamicUser=yes -p IPAddressDeny=any -p IPAddressAllow=10.0.2.2 " &
    "/bin/bash -c 'for i in $(seq 20 49); do " &
    "( exec 3<>/dev/tcp/198.51.100.$i/443 ) >/dev/null 2>&1 & done; " &
    "sleep 10; kill $(jobs -p) 2>/dev/null; wait; true'",
    timeoutSec = 300)
  let burstSet = g.exec("nft list set inet repro_addon_egress refused4").stdout
  var burstCounted = 0
  for i in 20 .. 49:
    if ("198.51.100." & $i) in burstSet: inc burstCounted
  step("the table counted all thirty burst destinations", burstCounted == 30,
       $burstCounted & " counted: " & burstSet)
  let burstStart = epochTime()
  let staged = g.exec(burstStageScript(), timeoutSec = 600).stdout
  let waves = g.exec(burstWavesScript(), timeoutSec = 900).stdout
  let b = parseBurst(staged & "\n" & waves)
  var arrived = 0
  var tookSec = -1.0
  while epochTime() - burstStart < 180:
    arrived = 0
    for e in sink.entries():
      if e.seq > burstSince and e.kind == ekRecord and
          e.record.trigger == "egress-refused" and
          e.record.field("destination").startsWith("198.51.100."): inc arrived
    if arrived >= 30:
      tookSec = epochTime() - burstStart
      break
    # A stuck wave under a start limit ships nothing more: no point waiting.
    if not b.allDrained and b.pathFailed: break
    sleep(2000)
  let pathState = g.exec("systemctl is-failed " & EvidenceShipPathUnit).stdout.strip()
  let pathShow = g.exec("systemctl show -p Result -p ActiveState " &
    EvidenceShipPathUnit & " " & EvidenceShipUnit).stdout
  record["burst"] = %*{"arrived": arrived, "pathUnit": pathState,
                       "counted": burstCounted, "tookSec": tookSec,
                       "refused4": burstSet, "staged": b.staged,
                       "quietSec": b.quietSec, "waves": b.waves.len,
                       "drained": b.drainedWaves,
                       "sixthAskedAfterSec": b.sixthAskedAfterSec,
                       "stuckAskedAfterSec": b.stuckAskedAfterSec,
                       "shipResult": b.shipResult,
                       "startsInWindow": b.startsInWindow,
                       "units": pathShow, "trace": staged & waves}
  # Every one of the thirty must arrive, but not every one need be staged:
  # a record the check wrote before the path unit was stopped leaves at
  # once (measured: 28 staged, 30 arrived). How dense the staged waves are
  # is the guard's to judge, below.
  step("a burst of thirty records all leave, each its own start of the " &
       "shipping service, the path unit alive",
       arrived >= 30 and pathState != "failed" and b.staged > 0 and
         b.allDrained and b.drainedWaves == b.staged,
       $arrived & " arrived in " & $tookSec & " s; path " & pathState & "; " &
       $b.drainedWaves & " of " & $b.staged & " waves drained\n" & pathShow &
       "\n" & waves)
  # The burst's own vacuity guard: it was dense enough for systemd's
  # default start limit (5 in 10 s) to refuse a start. Either its sixth
  # wave was asked for within ten seconds of a first start that opened a
  # fresh window (a wave is at least one start), or the limit did refuse
  # one inside that window (a run the path unit's re-check starts counts
  # too, so a falsifying build can trip before the sixth wave). The
  # product's units never trip it, so for them only the first can hold;
  # under the mutation the step says the burst could trip the limit, the
  # step above says it did.
  let limitTripped = b.shipResult == "start-limit-hit" and
    b.stuckAskedAfterSec >= 0.0 and b.stuckAskedAfterSec < 10.0
  step("the burst asked for a sixth start of the shipping service within " &
       "ten seconds of a first start that opened a fresh start-limit window",
       b.quietSec > 10.0 and ((b.waves.len >= 6 and
         b.sixthAskedAfterSec >= 0.0 and b.sixthAskedAfterSec < 9.5) or
         limitTripped),
       "quiet " & $b.quietSec & " s before the first start; sixth asked " &
       $b.sixthAskedAfterSec & " s after it; limit hit " & $limitTripped &
       " (wave asked " & $b.stuckAskedAfterSec & " s after it, service " &
       b.shipResult & ")\n" & waves)
  # 3b'. The egress units' CONF-1 floor (A11 round 28): both carry
  # MemoryDenyWriteExecute= and a syscall filter, and the steps above (the
  # table loaded, the check reading its counters and recording thirty
  # destinations) ran under it. A process given the check's own installed
  # [Service] confinement cannot read the sink write credential.
  let floor = g.exec("systemctl show -p MemoryDenyWriteExecute -p SystemCallErrorNumber " &
    "-p SystemCallFilter repro-addon-egress.service repro-addon-egress-check.service").stdout
  record["egressFloor"] = %floor
  step("both egress units carry MemoryDenyWriteExecute= and a syscall filter",
       floor.count("MemoryDenyWriteExecute=yes") == 2 and
         floor.count("SystemCallErrorNumber=1\n") + floor.count("SystemCallErrorNumber=EPERM\n") == 2 and
         floor.splitLines().filterIt(it.startsWith("SystemCallFilter=") and
           it.len > "SystemCallFilter=".len).len == 2, floor)
  let checkCat = g.exec("systemctl cat repro-addon-egress-check.service")
  var checkProps = ""
  var inCheckService = false
  for l in checkCat.stdout.splitLines():
    if l.startsWith("["): inCheckService = l == "[Service]"
    elif inCheckService and '=' in l and not l.startsWith("Exec") and
        not l.startsWith("Type="):
      checkProps.add(" -p " & quoteShell(l))
  let credProbe = g.exec("systemd-run --wait --pipe --quiet --collect" & checkProps &
    " /bin/sh -c " & quoteShell("echo probe-ran; " &
      "cat /var/lib/repro/evidence/host-ca.key >/dev/null 2>&1 && " &
      "echo credential-read; true"))
  record["egressCheckCredential"] = %(credProbe.stdout & credProbe.stderr)
  step("the egress check's confinement cannot read the sink credential",
       "probe-ran" in credProbe.stdout and "credential-read" notin credProbe.stdout and
         g.exec("test -s /var/lib/repro/evidence/host-ca.key").exitCode == 0,
       credProbe.stdout & credProbe.stderr)
  # 3c. The re-assert, confined to a private network namespace, reads the
  # HOST's table (session 2, G4): a healthy reboot is ``ok``, a deleted
  # table is ``missing``.
  g.rebootGuest()
  discard g.waitReasserted()
  let healthy = g.exec("cat /var/lib/repro/system/addon/reassert-report").stdout
  record["reassertHealthy"] = %healthy
  step("a healthy reboot: the re-assert is ok, nothing about the table (G4)",
       "repro-addon reassert: ok" in healthy and
         "nftTable" notin healthy and "was missing" notin healthy, healthy)
  discard g.exec("nft delete table inet repro_addon_egress")
  discard g.exec("systemctl restart repro-addon-reassert.service",
                 timeoutSec = 900)
  let removed = g.exec("cat /var/lib/repro/system/addon/reassert-report").stdout
  record["reassertRemoved"] = %removed
  # Since §13 decision 187 the boot re-assertion does not stop at reporting
  # a missing table: it reloads the observer, which loads it again, and
  # says so. Seeing it missing at all is what G4 needs: a re-assert that
  # listed its own private namespace would also find it "missing" on the
  # healthy reboot above.
  step("the table deleted: the re-assert sees it missing and reloads it (G4)",
       "egress table inet repro_addon_egress was missing; reloaded" in removed and
         "nftTable inet repro_addon_egress: missing" notin removed,
       removed)
  step("the observer unit loaded the table again",
       "table inet repro_addon_egress" in g.exec("nft list tables").stdout, "")
  # 3d. A re-pin reloads the kernel's table (A11 review round 2): the cache
  # name moves to another address, `agent-repin` re-renders the fetch unit
  # and egress.nft, and the switch must restart the observer so the LOADED
  # set is the new one -- the file alone is not enough.
  proc liveSet(): string =
    g.exec("nft list set inet repro_addon_egress allowed4").stdout
  step("before the re-pin the loaded set holds the cache's address",
       CacheOldAddr in liveSet(), liveSet())
  discard g.exec("sed -i " & quoteShell("s/^" & CacheOldAddr & " " & CacheName &
                 "$/" & CacheNewAddr & " " & CacheName & "/") & " /etc/hosts")
  let plan = g.exec(repro & " system addon agent-repin")
  var digest = ""
  for l in plan.stdout.splitLines():
    let i = l.find("--apply ")
    if l.startsWith("plan ") and i >= 0: digest = l[i + "--apply ".len .. ^1].strip()
  let applied = g.exec(repro & " system addon agent-repin --apply " & digest,
                       timeoutSec = 1800)
  record["repin"] = %(plan.stdout & applied.stdout & applied.stderr)
  step("agent-repin plans and applies the moved origin",
       digest.len > 0 and applied.exitCode == 0, plan.stdout & applied.stdout &
         applied.stderr)
  step("egress.nft names the new address",
       CacheNewAddr in g.exec("cat /etc/repro/egress.nft").stdout, "")
  let live = liveSet()
  step("the kernel's loaded set holds the new address, not the old",
       CacheNewAddr in live and CacheOldAddr notin live, live)
  step("the fetch unit allows the new address",
       CacheNewAddr in g.exec("systemctl show -p IPAddressAllow --value " &
         "repro-agent-fetch.service").stdout, "")
  discard g.exec("sed -i " & quoteShell("s/^" & CacheNewAddr & " " & CacheName &
                 "$/" & CacheOldAddr & " " & CacheName & "/") & " /etc/hosts")
  # 3e. The host's nftables.service flushes the whole ruleset at start,
  # reload and stop (Debian's and Ubuntu's /etc/nftables.conf begins
  # `flush ruleset`; its ExecStop= is `nft flush ruleset`). The observer is
  # tied to it by reference, so a restart or reload of it leaves the table
  # loaded again and a stop takes the observer down with it.
  proc tableLoaded(): bool =
    "table inet repro_addon_egress" in g.exec("nft list tables").stdout
  proc observerState(): string =
    g.exec("systemctl is-active repro-addon-egress.service").stdout.strip()
  let nftUnit = g.exec("systemctl cat nftables.service")
  step("the base has nftables.service", nftUnit.exitCode == 0,
       nftUnit.stdout & nftUnit.stderr)
  let nftWasActive =
    g.exec("systemctl is-active nftables.service").stdout.strip() == "active"
  # A fetch tick would start the observer again (its Requires=) between a
  # stop and its check: the timer is held for the step.
  let timerWasActive = g.exec("systemctl is-active " &
    "repro-agent-fetch.timer").stdout.strip() == "active"
  discard g.exec("systemctl stop repro-agent-fetch.timer")
  let tablesBefore = g.exec("nft list tables").stdout
  # The service's flush deletes every table; only the add-on's may be
  # there, or restoring the host's tables afterwards is not possible.
  step("the guest has no nftables table but the add-on's",
       tablesBefore.strip() == "table inet repro_addon_egress", tablesBefore)
  let restarted = g.exec("systemctl restart nftables.service")
  record["nftablesRestart"] = %(restarted.stdout & restarted.stderr)
  step("a restart of nftables.service leaves the table loaded",
       restarted.exitCode == 0 and tableLoaded() and
         observerState() == "active",
       g.exec("nft list tables").stdout & observerState())
  let reloaded = g.exec("systemctl reload nftables.service")
  step("a reload of nftables.service leaves the table loaded",
       reloaded.exitCode == 0 and tableLoaded() and
         observerState() == "active",
       g.exec("nft list tables").stdout & observerState())
  discard g.exec("systemctl stop nftables.service")
  step("a stop of nftables.service stops the observer with it",
       observerState() != "active" and not tableLoaded(),
       observerState() & " / " & g.exec("nft list tables").stdout)
  if nftWasActive:
    discard g.exec("systemctl start nftables.service")
  discard g.exec("systemctl start repro-addon-egress.service")
  step("the observer's next start loads the table again",
       tableLoaded() and observerState() == "active", observerState())
  # A flush nothing repaired (here by hand), then a stop of the observer:
  # its ExecStop= finds no table and must not leave the unit failed.
  discard g.exec("nft delete table inet repro_addon_egress")
  discard g.exec("systemctl stop repro-addon-egress.service")
  step("a stop of the observer over a deleted table is not a failure",
       observerState() == "inactive", observerState())
  discard g.exec("systemctl start repro-addon-egress.service")
  step("the observer loads the table again",
       observerState() == "active" and tableLoaded(), observerState())
  if timerWasActive:
    discard g.exec("systemctl start repro-agent-fetch.timer")
  step("nftables.service and the host's tables are as found",
       g.exec("nft list tables").stdout == tablesBefore and
         (g.exec("systemctl is-active nftables.service").stdout.strip() ==
            "active") == nftWasActive,
       tablesBefore & " / " & g.exec("nft list tables").stdout)
  # 3f. §13 decision 187: a START of nftables.service while the observer is
  # active (`enable --now`, the usual way an operator adopts it) flushes
  # the table, and the observer stays active. plan, verify and the check
  # only report it; an apply, and the boot re-assertion, reload the
  # observer and the table is back.
  discard g.exec("systemctl stop repro-agent-fetch.timer")
  let nftEnabledBefore =
    g.exec("systemctl is-enabled nftables.service").stdout.strip()
  if g.exec("systemctl is-active nftables.service").stdout.strip() == "active":
    discard g.exec("systemctl stop nftables.service")
  discard g.exec("systemctl start repro-addon-egress.service")
  step("3f: the observer is active with its table before nftables starts",
       tableLoaded() and observerState() == "active", observerState())
  let en = g.exec("systemctl enable --now nftables.service")
  record["nftablesEnableNow"] = %(en.stdout & en.stderr)
  step("3f: enable --now nftables.service on a running observer deletes " &
       "the table, the observer still active",
       en.exitCode == 0 and not tableLoaded() and observerState() == "active",
       g.exec("nft list tables").stdout & observerState())
  let sinceMissing = sink.headSeq()
  discard g.exec("printf %s " & quoteShell(canonicalFile("/etc/repro/a11-egress",
    "x\n")) & " > /var/tmp/a11-egress.profile")
  let ver = g.exec(repro & " system addon verify")
  let pl = g.exec(repro & " infra plan --profile /var/tmp/a11-egress.profile")
  discard g.exec("systemctl start repro-addon-egress-check.service")
  record["readOnly"] = %(ver.stdout & ver.stderr & pl.stdout & pl.stderr)
  step("3f: verify, plan and the egress check leave the table missing " &
       "(read-only)", not tableLoaded(),
       g.exec("nft list tables").stdout & ver.stdout)
  discard g.exec("systemctl start repro-addon-evidence.service")
  step("3f: the check's egress-observer-missing reached the sink",
       sink.waitFor(host, "addon-egress", "egress-observer-missing", 180,
                    since = sinceMissing),
       g.exec("journalctl -q -o cat -u repro-addon-egress-check.service | " &
              "tail -20").stdout)
  # The operator's apply of the same profile (`repro infra apply`, which
  # runs the add-on's apply on an add-on host): every committed apply
  # converges the missing table.
  let ap = g.exec(repro & " infra apply --profile /var/tmp/a11-egress.profile",
                  timeoutSec = 1800)
  record["applyAfterFlush"] = %(ap.stdout & ap.stderr)
  step("3f: the next apply reloads the observer and the table is back",
       ap.exitCode == 0 and tableLoaded() and observerState() == "active",
       ap.stdout & ap.stderr & " / " & g.exec("nft list tables").stdout)
  discard g.exec("nft delete table inet repro_addon_egress")
  step("3f: a flush while the observer is active deletes the table again",
       not tableLoaded() and observerState() == "active", observerState())
  let ra = g.exec("systemctl restart repro-addon-reassert.service",
                  timeoutSec = 600)
  step("3f: the boot re-assertion reloads the observer and the table is back",
       ra.exitCode == 0 and tableLoaded() and observerState() == "active",
       ra.stdout & ra.stderr & g.exec("nft list tables").stdout &
         g.exec("cat /var/lib/repro/system/addon/reassert-report").stdout)
  # Back as found: nftables.service's enablement and state, the observer.
  if nftEnabledBefore != "enabled":
    discard g.exec("systemctl disable nftables.service")
  if not nftWasActive:
    discard g.exec("systemctl stop nftables.service")
    discard g.exec("systemctl start repro-addon-egress.service")
  if timerWasActive:
    discard g.exec("systemctl start repro-agent-fetch.timer")
  step("3f: nftables.service and the observer are as found",
       tableLoaded() and observerState() == "active" and
         (g.exec("systemctl is-active nftables.service").stdout.strip() ==
            "active") == nftWasActive,
       observerState() & " / " & g.exec("nft list tables").stdout)
  # 4. Uninstall removes it.
  let un = g.exec(repro & " system addon uninstall", timeoutSec = 1800)
  step("uninstall succeeds", un.exitCode == 0, un.stdout & un.stderr)
  let after = g.exec("nft list tables").stdout
  step("the table is gone", "repro_addon_egress" notin after, after)
  let leftover = g.exec("ls -d /var/lib/private/repro-agent-fetch " &
    "/var/lib/repro-agent-fetch 2>/dev/null").stdout.strip()
  step("the fetch unit's state directory is gone (A11 audit F5)",
       leftover.len == 0, leftover)
  # The one enumerated exception (spec §6.4): the kernel's packet-logger
  # bindings the table's log statement loaded stay after the table is gone.
  record["tmpAfter"] = %g.tmpMountFacts()
  let id = identityReport(f0, g.takeFingerprint(repro),
                          ["sysctl:net.netfilter.nf_log.*"])
  step("the fingerprint equals the pre-bootstrap one (but the logger " &
       "bindings)", id.ok, id.text)

suite Gate:
  test "the egress observer: fail closed, ledgered, counting, uninstalled":
    if not gatesEnabled():
      skip("add-on VM gate: set REPRO_ADDON_VM_GATES=1 (just " & Gate & ")")
    else:
      check gateMain(Gate, body, bootstrap = false).len == 0
