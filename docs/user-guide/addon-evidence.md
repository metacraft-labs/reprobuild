# Add-on mode: evidence that leaves the host

An add-on host records what it does: every apply, every refusal, every
rollback and quarantine, every boot-time re-assertion, every apt hook run
and every deploy-agent tick. Each record is written on the host and shipped
to an **Evidence sink** on another host, where the add-on's detectors run.
A record that reached the sink stays there even if the host is later taken
over: the sink only ever accepts appends.

## The sink

The sink is `repro-evidence-sink`, shipped with Reprobuild. Run it on a host
other than the add-on hosts:

```sh
repro-evidence-sink serve --dir /var/lib/evidence/store \
  --identity /var/lib/evidence/identity --anchors /var/lib/evidence/anchors \
  --checkpoint-key /var/lib/evidence/checkpoint-key \
  --revoked /var/lib/evidence/revoked --bind <address> --port <port>
```

`--revoked` names a file of host ids, one per line, that the sink refuses
at their next frame even while their certificate is still in the anchors
directory.

Every option takes its value either as `--name value` or as
`--name=value`.

It accepts appends only. It has no command that lists, reads, overwrites
or deletes a record over the network. It chains every record with a hash
and signs the head after every batch. It also stamps each record with the
identity of the host that sent it, taken from that host's TLS credential.
You read the store on the sink host itself, for example with
`repro-evidence-sink read --dir /var/lib/evidence/store`.

## Giving a host a sink

At bootstrap, add the sink's address and its CA certificate (the sink's
`identity/host-ca.crt`) to both the preflight and the bootstrap command:

```sh
repro system addon preflight --deploy-signers /root/deploy-signers.anchors \
  --evidence-sink 10.0.0.5:7443 --evidence-sink-ca /root/evidence-sink.crt
repro system addon bootstrap --plan <digest> \
  --deploy-signers /root/deploy-signers.anchors \
  --evidence-sink 10.0.0.5:7443 --evidence-sink-ca /root/evidence-sink.crt
```

Add your other bootstrap options (the deploy agent's `--target` and
`--manifest`, a binary cache) to both commands in the same way.

To give a host that was bootstrapped without a sink one, run:

```sh
repro system addon evidence-enrol --evidence-sink 10.0.0.5:7443 \
  --evidence-sink-ca /root/evidence-sink.crt
```

Either way, the host gets two keys of its own. Neither is ever reused or
overwritten; `evidence-enrol` refuses a host that already has either one.

- **The attestation key** (`/var/lib/repro/agent/attestation.key`). It
  signs a statement of what the add-on activated in every record. The
  statement names its scope and what it does not cover: the kernel, the
  bootloader and the distribution's packages. It is not an attestation of
  the host.
- **The sink write credential** (`/var/lib/repro/evidence/host-ca.crt` and
  its key). Copy the certificate into the sink's `--anchors` directory to
  let the host append. Remove it from there to revoke that host alone.
  Until you copy it, records wait on the host.

The unit that ships records, `repro-addon-evidence.service`, does not run
as root. It runs as its own dynamic user (`repro-addon-evidence`) with no
capabilities, and systemd hands it the sink credential at start
(`LoadCredential=`), so the credential file itself stays readable by root
only. The unit can reach the sink's address and nothing else; it cannot
open a Unix socket, so it cannot talk to systemd or the system bus. Its
queue of records waiting to leave, the outbox, lives in that user's state
directory, `/var/lib/private/repro-addon-evidence/outbox`.
`evidence-credential-check`, `contain` and `release` reach the sink the
same way: they start a short-lived unit with exactly that confinement and
read its result.

To check the credential from the host, run
`repro system addon evidence-credential-check`. An append must be
acknowledged, and a list, a read, an overwrite and a delete must each be
refused: the sink records each refusal and says so. An operation the sink
never received (it went away, or could not be reached) proves nothing
about the credential, and fails the check. The check announces itself to the sink first, so the sink's
detectors list it as the host's `self-test` instead of four alerts. Four
refused operations that were not announced that way still alert.

## The deploy agent's egress observer

On a host that runs the deploy agent and ships to a sink, the add-on
installs one nftables table of its own, `inet repro_addon_egress`. The table
counts and logs every packet the agent's network-facing fetch unit sends to
an address it is not allowed to reach. The unit's own filter still refuses
those packets; the table only makes the refusals visible. After each fetch,
a check turns every new refused destination into a record. The add-on
touches no other table. Uninstall removes this one. Bootstrap refuses
(`EAddOnEgressObserverUnavailable`) a base that has no `nft`, or whose kernel
lacks the `socket cgroupv2` match, rather than running without the
observer.

## Running the detectors

On the sink host, run:

```sh
repro-evidence-sink addon-check --dir /var/lib/evidence/store \
  --hosts hosts.txt --manifests /var/lib/evidence/published \
  --deploy-signers deploy-signers.anchors
```

`hosts.txt` lists one enrolled host per line: its host id (printed by
bootstrap or `evidence-enrol`) and its deploy-agent target, then
optionally its attestation key and generation 0 (`-` for one left out).
Two optional fields may stand anywhere after the host id:
`numbered@<n>`, the first evidence number to expect from the host (see
the evidence sequence below), and `retired@<sequence>:<new host id>` (see
re-keying). A line such as

```text
<host id> web-1 - - numbered@1
```

enrols a host whose numbered records the command expects from number 1. `--manifests`
is a directory of the manifests the producer serves. It may hold only the
newest copy of each: the command keeps, in a state file beside the hosts
file (`hosts.txt.check-state`, or `--state <file>`), when it first saw each
published sequence, and counts a host's lag from that. Run it at least once
while each sequence's first copy is served -- for example from a timer
every few minutes. Keep the state file: losing it restarts every count,
and the command reports a missing one as `check-state new`. A state file
it cannot read or write is an alert of its own
(`check-state-unreadable`, `check-state-unwritable`), and an unreadable
one is never overwritten. The command prints
a status for each detector of each host (`live-idle`, `live-detecting`,
`silent`, `never-reported` or `unproven`) and one `ALERT` line for each
finding. It exits 1 when there is at least one alert. The findings are:

- every refusal, rollback, re-assert drift, apt hook finding and refused
  connection a host recorded;
- a host that stopped reporting: no tick, no shipping heartbeat, no
  re-assertion for a boot, or no apt hook record after a dpkg run;
- a signed statement that does not verify, a generation that changed
  between records, or a generation that no published manifest produced;
- a host still behind the producer's latest manifest after that manifest's
  maximum age;
- a detector that reports in, but whose positive control has not tripped
  (`control-missing`, status `unproven`): see below;
- a gap in a host's evidence sequence (`DET-AO-11`): see below.

Every record a host's root processes write is numbered, from 1, by a
counter only root can write (`/var/lib/repro/system/addon/evidence-seq`),
and the number is signed together with the record's digest by the host's
attestation key before the shipping unit can see the record. The shipping
unit holds neither, so it can delay records but cannot drop one, renumber
one or forge one to fill a gap without the command noticing. Each deploy
agent tick also carries the last number the host assigned. The command
raises, for each host:

- `evidence-seq-skipped` when a number below one it received has not
  arrived within three shipping heartbeat intervals of that later record,
  and `evidence-seq-unacknowledged` when the missing number is at or below
  the last number a tick had reported by the time that later record
  arrived. Each gap (a run of missing numbers) is its own alert, raised on
  the record just above it and naming the gap's lowest number: the host's
  evidence is incomplete from there on. Acknowledging one gap therefore
  leaves any other gap reported. The heartbeat interval is the one the
  shipping unit reports, but never more than the default (300 s): the
  shipping unit is what this check watches, so its word may shorten the
  wait, not lengthen it;
- `evidence-seq-reused` when two different records carry the same number,
  which is what a counter restored from a backup produces. The same record
  received twice is not reuse;
- `evidence-seq-forged` for a numbered record whose signature does not
  verify under the host's enrolled attestation key. It does not fill a gap;
- `evidence-seq-unnumbered` for a host whose records are numbered, or
  whose hosts file line carries `numbered@`, and that sent a record
  without a number, once per run of such records (a run ends at the next
  numbered record): written by a binary from before the sequence, by
  something other than the host's own writers (a shipping unit that strips
  the numbers), or, when the record says why (`evidenceSeqError`), because
  the host could not number it (a counter that is empty or not a number is
  never restarted).

The shipping unit's own records (`addon-evidence-ship`) and a key
hand-over (`rekey-handover`) carry no number.

Three kinds of record are not written by a process that can sign: the
egress check's (it runs without access to the attestation key), the
`verify-*` events of the apt hook's and the ALPM hook's wrappers, and
records an earlier Reprobuild left in the outbox it used before. Root
numbers them as it moves them into the outbox, and marks each with
`evidenceSeqSource` (`egress-check`, `apt-hook-wrapper`,
`alpm-hook-wrapper`, `legacy-outbox`). It numbers only what that source's
writer writes: from the egress check, its own `addon-egress` detections
and heartbeats; from each hook wrapper, its `verify-*` events (the ALPM
hook's are of kind `alpm-hook-verify-*`); from the earlier outbox, records
of the add-on's own detectors. Anything else, and any
record that already carries an `evidenceSeq*` field, is not numbered or
shipped: it is moved aside, beside the directory it was found in (for
example `/var/lib/repro/system/addon/evidence/egress-drop-rejected`), and
named in the shipping unit's journal. Look at what is there: on a healthy
host it stays empty.

Each hook's log is read from a cursor of its own (`apt-hook.cursor`,
`alpm-hook.cursor`). A host that has no cursor yet, such as an Arch host on
its first run after an upgrade, reads the log from its start: whatever the
hook recorded before is reported once, by design, rather than skipped.

**Enrol each host with `numbered@`.** From the sink's side, a host whose
records carry no number at all looks the same whether it was set up before
the sequence or its shipping unit strips the number off every record
before the first numbered one reaches the sink. A shipping unit doing the
latter could then drop any record unseen. The `numbered@<n>` field in the
hosts file tells the two apart: it is the first number the command
expects from the host, and from the host's first record on, a record
without a number is `evidence-seq-unnumbered`. Write `numbered@1` when you
enrol a host bootstrapped by a Reprobuild release that numbers its records
(every release that has this section). Without it, `--update-hosts`
writes the mark the first time it sees a numbered record from the host:
the lowest verified number then in the store, followed by `:<sequence>`,
the sink sequence of the host's first record. It writes both once and
never changes them, like the attestation key. A mark you wrote is kept;
`--update-hosts` only adds the `:<sequence>` to it. Because it is trust on
first use, a mark written this way cannot see records dropped before that
first run; `numbered@1` written at enrolment can.

Where the expectation starts:

- with `numbered@<n>`: at `n`, wherever any other host's numbers start.
  If the sink's retention has deleted the store's oldest records and the
  host's first record (`:<sequence>`) was among them, numbers below the
  lowest one the store still holds for the host are not reported: they
  may have been deleted, not dropped. Retention deletes the oldest records
  first, so a host whose first record came after the deleted ones lost
  nothing to it. A mark without `:<sequence>` cannot tell, and the
  command keeps expecting from `n`: after retention, that can raise a gap
  for numbers retention deleted. Check it against the host's history, and
  run `--update-hosts` regularly so the sequence is recorded before
  retention runs;
- without `numbered@`: a host none of whose records carries a number is
  not judged. Once one of its records carries a number, every number from
  1 on is expected, except on a sink whose retention has already deleted
  old records: there the lowest number it still holds is the start.

The status row `evidence-seq` reads `incomplete` while an alert above
stands for the host. Otherwise it reads `complete` for a host with
`numbered@` from which the sink has received numbers, `none-received` for
a host with `numbered@` from which it has received none yet, and
`not-numbered` for a host without the mark, even one whose
records carry numbers: without the mark, nothing shows what its shipping
unit stripped or dropped before the first number the sink received. The
row's detail names the number the host is judged from.

Three detectors test themselves on the host every time they run, because
what they depend on there can stop working while they keep reporting:

- the manifest check (`DET-AO-1`) offers the agent a manifest signed by a
  key made up for the test, and the host's deploy anchors must refuse it;
- the egress observer (`DET-AO-3`) receives one packet that each fetch
  sends to `127.68.69.84`, a loopback address that never leaves the host,
  and must count it;
- the apt hook (`DET-AO-6`) looks up the package that owns
  `/usr/bin/dpkg`, and must find `dpkg`.

Each run reports whether its test passed. The command raises
`control-missing` when a host is reporting and no test of the manifest
check or of the egress observer has passed within three tick intervals,
or when the latest apt hook run's test did not pass. A test that fails on
the host is also reported as its own alert (`manifest-control-missed`,
`hook-control-missed`). An egress observer that stops counting usually
means its nftables rules no longer match the fetch unit, for example
because they were flushed. Restarting `repro-addon-egress.service` loads
the table again.

Each `ALERT` line reads `ALERT <host id> <detector> <trigger> seq=<n>
<detail>`: the detector's identifier, what triggered it, and the sink
sequence of the record that raised it. One record can raise more than one
alert, each with its own detector and trigger.

A detection you have dealt with stays in the store, and the command keeps
listing it. To mark it handled, acknowledge it by its sink sequence and its
`<detector>/<trigger>`, both as its `ALERT` line prints them:

```sh
repro-evidence-sink ack --dir /var/lib/evidence/store --seq 15 \
  --alert <detector>/<trigger> --operator alice \
  --reason "compromised compiler replaced; host recovered"
```

Any alert that names a sequence can be acknowledged, whatever record
raised it: a refusal, a heartbeat or an operator's record.
The acknowledgement handles that alert only. Another alert the same record
raised (a signature that does not verify, say) stays until you acknowledge
it too.

The running sink appends the acknowledgement to the store under its own
identity. From then on the command prints the alert as a `HANDLED` line,
with who acknowledged it and why, and it no longer counts toward the exit
code. A silence alert names no sequence and cannot be acknowledged: it
clears when the host reports again.

To see what a record captured (the bytes a refusal refused), print its
payload:

```sh
repro-evidence-sink payload --dir /var/lib/evidence/store --seq 15
```

The payload is printed between `BEGIN UNTRUSTED PAYLOAD` and
`END UNTRUSTED PAYLOAD` markers, and every byte outside printable ASCII is
written `\xNN`, because it is whatever the compromised component produced.
Add `--out <file>` to write the raw bytes to a new file instead. The
`read` command lists each record that has a payload with its size.

## Responding to a detection

When the detectors raise an alert that is not explained by something you
did:

1. **Contain the host.** On the host, run

   ```sh
   repro system addon contain --operator alice --reason "refused compile at seq 15"
   ```

   It first stops the deploy agent's fetch and apply units from starting,
   and waits up to three minutes for a run already in progress to finish.
   Then it records the containment, stops the units at once, and only then
   ships the record to the sink. A sink that does not answer therefore
   never keeps the agent running: the record stays queued on the host and
   is shipped as soon as the sink takes it, and `contain` says so. Until it
   arrives, the sink's detectors read the agent as silent. Once the sink is
   back, run `contain` again. On a host that is already contained,
   `contain` re-issues the containment: the new record names the first
   containment record, and the sink judges the containment from that
   record's arrival, so re-running `contain` is always safe. The sink
   refuses a containment record made more than ten minutes before it
   arrives, and the re-issue is fresh, so this is also the remedy when the
   sink's check reports `containment-stale`. If the first record has not
   left the host yet, it stays queued and is shipped before its re-issue;
   an older re-issue still queued is replaced. A sink older than this version does not know
   re-issued records: it keeps the host contained and reports one
   `containment-invalid` alert per re-issue, which you can acknowledge. While the
   containment lasts the units do not start again, not after a reboot
   either. If a run is still going when
   the wait ends, `contain` says so; any record that run writes later
   reaches the sink as `ticked-while-contained`. If `contain` is
   interrupted before it records, run it again. The host stays on its current
   generation. The sink's detectors then report the agent as `contained`
   instead of `silent`. A stop that was not recorded this way, or that came
   after the agent had already gone silent, still reads as silence.
2. **Investigate from the sink.** Read the alert's record
   (`repro-evidence-sink read --dir /var/lib/evidence/store`) and its payload
   (`repro-evidence-sink payload --dir /var/lib/evidence/store --seq 15`). A
   refusal record names the copy of what was
   refused that the host keeps (`stagingCopy`, under
   `/var/lib/repro/agent/refused/`) and the profile compiler it ran
   (`compiler`, `compilerSha256`). Copy the staging copy off the host
   before anything else changes.
3. **Fix the cause.** For example, put back the compiler, or have the
   producer publish a corrected manifest.
4. **Re-key if root may have been reached.** If you cannot rule out that
   the attacker became root on the host, its attestation key and its sink
   credential must be treated as compromised. See "Re-keying a host".
5. **Release the host.**

   ```sh
   repro system addon release --operator alice --reason "compiler restored"
   ```

   It records the release, lets the agent's units start again and starts
   its fetch timer.
6. **Close the alerts.** Once the host has applied the next sequence and the
   detectors show it live, acknowledge each alert you dealt with, as shown
   above.

## Altered store objects

Every store object a generation runs from is checked, at every switch,
against the digest recorded when it was realised. An object whose bytes
changed is recovered from a trusted source (the switch's own plan, the
generation's own file bodies, or the apt archives the closure's lock pins)
and the altered copy is kept on the host, readable by root only, under
`/var/lib/repro/system/addon/store-evidence/`. Each entry holds the object
as it was found (`tree/`), a `manifest` of its entries' digests and a
`record` of what was expected and found. The host ships an `addon-store`
record for it: `store-recovered` once the object holds its original bytes
again, its `recoveredFrom` field naming the trusted source. If the host lost power during a recovery, the next switch files
what it had moved aside and ships `store-recovery-interrupted`. At most
eight entries are kept, none older than 90 days.

Uninstalling the add-on removes `/var/lib/repro`, and with it these
entries. So while any exist, `repro system addon uninstall` refuses: it
names each entry and removes nothing. It also names any object a recovery
left in the store when the host lost power, and records each of them,
and each entry whose record was never written, at the sink first.
`--discard-store-evidence` is refused until the sink has acknowledged
those records. Copy the entries off the host, then
run

```sh
repro system addon uninstall --discard-store-evidence
```

If the sink cannot acknowledge them (it is gone, or no longer accepts
this host) and you must remove the add-on anyway, override the refusal
explicitly:

```sh
repro system addon uninstall --discard-unacknowledged-store-evidence
```

Before it removes anything, this writes an **intent record**: every
object it is about to discard without the sink having acknowledged it,
and every record still queued, in
`/var/log/repro-addon/uninstall-<time>-discard-intent.json` (root only;
a second discard in the same second gets `uninstall-<time>-1-…`, and a
record is never written over another).
The record names the public half of the host's attestation key, and
`<record>.sig` beside it holds that key's signature over exactly the
bytes of the record file. The intent record says the discard was
authorised. It does not say the discard happened.

Once the objects are gone and their removal has been flushed to disk
(the filesystems that held them are synced), uninstall writes a
**completion record**
beside it, `uninstall-<time>-discard-completed.json` with its own `.sig`.
The completion record names the intent record and its SHA-256, the
objects removed, and any kept with the store (`--keep-store`). It is
signed with the same key, which uninstall reads before the removal takes
it away. Each file is flushed to disk and so is its directory before
uninstall goes on.

If the uninstall drifts or stops before the objects are gone, or the sync
fails, no completion record is written, and the intent record stays as
"authorised, not completed". The completion is written as soon as the
objects are gone, before the keys and the add-on's state are removed, so
a failure later in the uninstall (removing `/etc/repro`, say) is reported
as an error of its own and does not hold the completion back. Uninstall
prints both paths and says whether the discard completed.

An uninstall that does not finish keeps the add-on's state, the ledger,
the attestation key and the Evidence sink's configuration, so you can fix
the cause and run uninstall again. The next run ships the records still
queued: once the sink acknowledges them, plain `--discard-store-evidence`
goes ahead, with no override and no intent record of its own; while it
does not, that run is refused like the first and you can wait or use the
override. If the completion record itself could
not be written (its directory read-only, say), the evidence is already
gone and the attestation key is kept. Before it tried, the run wrote a
**discard marker** in the add-on's state (under `/var/lib/repro`, so a
read-only log directory cannot stop it): a record, signed with the host's
attestation key and flushed to disk once every object of its intent was
removed and the removal flushed, that names that exact intent by file name
and SHA-256. The next uninstall completes an earlier intent only when it
carries a valid marker. It writes no intent of its own for it, and says
"completing the discard an earlier uninstall authorised and carried out",
never that it authorised anything itself, then prints the completion's
path.

Each run that discards writes its own intent record. When a run stops
before the objects are gone (or before their removal is flushed), it writes
no marker, and its intent record stays "authorised, not completed" for
good, whatever happens to the objects later, and the run that finishes writes a new intent record
and completes that one (or, when the sink acknowledged the records by
then and the run used plain `--discard-store-evidence`, writes none:
nothing was discarded unshipped). To tell them apart, check each intent record in
`/var/log/repro-addon` with `verify-discard-record`: the one that reports
**completed** is the discard that happened, and the completion record
beside it names it by file name and SHA-256. At most one intent reports
completed per discarded object: an intent completed by a later run is the
one whose own run removed its objects and left a marker. The others are the
authorisations of runs that stopped: such a run may already have removed
some of the objects its intent names, and the completed discard names only
what was still there when its run began. All the files stay after uninstall:
keep them with the entries you copied off the host. If the attestation key is
missing, or the intent record cannot be written, uninstall refuses and
removes nothing.

To check a discard, on the host or on any machine you copied the files
to, give the intent record (or its completion record) and, as `<key>`,
the attestation key the sink has enrolled for the host (the one bootstrap
printed):

```sh
repro system addon verify-discard-record \
  /var/log/repro-addon/uninstall-20261108T101500Z-discard-intent.json \
  --key <key>
```

`--key` is required: without it the command refuses with a usage error
(exit 2), because a signature that matches only the key the record names
itself proves nothing about who wrote the record. Every signature must be
over its file's exact bytes and by the key you gave. The command then
reports one of:

- **completed** (exit 0): the intent record and a completion record of
  that same intent record both verify, and every object was removed. It
  lists the objects.
- **completed, some kept** (exit 4): as above, but some objects were kept
  with the store (`--keep-store`). Those are still on the host and were
  not discarded; the command lists them apart from the discarded ones.
- **authorised, not completed** (exit 3): the intent record verifies, but
  there is no completion record. The discard was authorised, and nothing
  shows that it finished.
- **does not verify** (exit 1): a changed byte, another key, an empty
  signature (on either record), a completion record that names a
  different intent record, or one whose removed and kept objects are not
  exactly the intent record's.

A host bootstrapped by an older release is brought up to date by its
first switch, or at once with

```sh
repro system addon migrate
```

## Re-keying a host

To replace a host's attestation key and its sink credential together, run
on the host:

```sh
repro system addon evidence-enrol --rekey
```

It creates the next keys beside the current ones. The current attestation
key then signs a hand-over to the new key and the new credential, and the
hand-over is shipped with the current credential. The new keys replace the
old ones only after the sink has acknowledged the hand-over. The command
prints the new credential's host id. On the sink host:

1. copy the new `/var/lib/repro/evidence/host-ca.crt` into the anchors
   directory, and remove the old certificate from it (the sink then refuses
   the old credential at its next connection). On a sink started with
   `--revoked`, also list the old host id in that file, so it is refused at
   its next frame;
2. run the check with `--update-hosts`:
   `repro-evidence-sink addon-check --dir /var/lib/evidence/store --hosts hosts.txt --update-hosts`.
   It follows the signed hand-over: it adds the new host id to the hosts
   file, with the old line's `numbered@` mark (the host keeps its evidence
   counter), and marks the old line `retired@<sequence>:<new host id>`. A
   hand-over to an id already in the hosts file, or to the same key, is
   refused and alerted.

If the old key may itself be compromised, do not let it vouch for the new
one:

```sh
repro system addon evidence-enrol --rekey --no-handover
```

Then enrol the new host id and key in the hosts file yourself: add a line
for the new id with its key, and add `retired@<sequence>:<new host id>` to
the old line (anywhere after its host id), using the sink's newest sequence
at the moment you decided the key was compromised. The new id continues the
old one's evidence numbers: give it the old line's `numbered@<n>` too (the
command also applies the old line's mark to a new id that has none). The check then refuses
any hand-over signed by the old key after that point, alerts on any record
that still arrives under the old id, and checks the new id's silence. A
retired line with no enrolled successor is itself an alert.

## A host that lost its sequence floor

The deploy agent keeps, for each target, the highest sequence it has
applied: its sequence floor (`/var/lib/repro/agent/state/deploy-agent/<target>.seq`).
The floor is what keeps a manifest that is validly signed and not yet
expired, but older than one the host already applied, from being applied
again. Bootstrap writes the floor of the target it configures the agent for
(0 on a new host), so an agent configured for a target whose floor file is
gone knows that the floor was lost -- by a disk restore, say -- and does not
read it as 0. Every tick then:

- reads no manifest and applies nothing;
- reports the outcome `aoFloorMissing` (exit status 2, the class that needs
  an operator; error code `floor_missing`) in the tick's status and history;
- records a `floor-missing` detection, which `addon-check` reports as a
  `DET-AO-7` alert, on every tick until the floor is back.

A floor that is there but empty or unreadable, or is a link or a directory
rather than a file, is different: the tick fails, and nothing is recovered over it. Move it aside
first.

The floor comes back from the sink. Every tick's heartbeat carries the
floor the tick left, under the host's evidence number, which the host's
attestation key signs. On the sink host, export the host's highest reported
floor for the target:

```sh
repro-evidence-sink addon-floor --dir /var/lib/evidence/store \
  --hosts hosts.txt --host <host-id> --target web-1 --out web-1.floor
```

It takes, of the host's tick heartbeats for that target whose evidence
number verifies under the host's enrolled attestation key, the one with the
highest floor, and writes it as the sink stored it (the file must not
exist). It exits 1 when there is none. Copy the file to the host and, as
root, run:

```sh
repro system addon floor-recover --target web-1 --from web-1.floor
```

It checks the record again before it writes anything: its signature under
this host's own attestation key, for this host's own sink credential; that
it is a deploy-agent tick heartbeat of that target; and that its floor is a
number. Then it writes the floor, and records a `floor-recovered` audit
record naming the record it came from. It never lowers a floor: if one is
there and as high, it is kept. The agent's next tick reads manifests again.

A host that was re-bootstrapped has a new attestation key, and the record
was signed with its earlier one. Give that key, as the hosts file enrols
it, with `--attestation-key`:

```sh
repro system addon floor-recover --target web-1 --from web-1.floor --attestation-key <key>
```

The record's signature then binds the host id the export names. To
re-bootstrap a host the sink already knows, give bootstrap the export and
that key, and it writes the recovered floor instead of 0:

```sh
repro system addon bootstrap --plan <digest> --target web-1 \
  --manifest https://deploy.example/web-1.rdm --deploy-signers deploy-signers.anchors \
  --floor-from web-1.floor --floor-attestation-key <key>
```

A full-engine `repro deploy-agent` on an add-on host keeps its floor in its
own `--state-dir`; pass the same directory to `floor-recover` with
`--state-dir`.

`floor-recover` reads and writes the floor while it holds the host's apply
lock, which the agent's tick also holds, so a tick that applies a newer
sequence at the same moment is never undone. The floor is only ever taken
from a heartbeat the deploy agent's tick numbered itself, never from a
record root numbered on the egress check's or an earlier outbox's behalf.

**Bootstrap cannot tell a re-bootstrap from a first bootstrap.** Without
`--floor-from` it writes 0, and the host then applies an older signed
manifest above 0. `addon-check` shows it: when a tick reports a floor
lower than one an earlier tick of the same host (or of a host whose keys
were handed over to it) reported for the target, it raises a `DET-AO-7`
`floor-regressed` alert, once for each time the floor goes down. Recover
the floor with `floor-recover --from` when you see one. A heartbeat from a
release before the floor field is compared by its applied sequence, which
only raises what later ticks are expected to report.

### A host that never applied

A host enrolled before its release wrote a floor, and that has never
applied a manifest, has no floor and no tick that ever reported one: its
heartbeats say `floor=missing`, and there is nothing to export. The same
goes for a full-engine `repro deploy-agent` with a `--state-dir` of its
own on a host where it has never applied. For such a target, as root:

```sh
repro system addon floor-recover --target web-1 --initial [--state-dir <dir>]
```

It writes floor 0 only when nothing at all is at the floor's path -- not a
file, empty or not, nor a link, a directory or anything else -- and refuses
otherwise, writing nothing. It takes neither `--from` nor
`--attestation-key`. Because 0 is your assertion that the host never
applied anything for the target, it is recorded as a `floor-initialised`
detection, numbered and shipped like any other, and `addon-check` reports
it as a `DET-AO-7` alert for someone to confirm. If the record cannot be
written, the floor stays written and the command exits 1.

What the signature proves is that the host itself once reported that floor,
not that it never reported a higher one later. The export is the highest
floor the sink holds for the host, so carry it to the host by a channel you
trust.
