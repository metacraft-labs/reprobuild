## The A11 code review's eighth round (reprobuild-pm ``issues/2026-11-08-*``
## at ``25ce1d02``) and §13 decision 81, held at unit level through the real
## uninstall gate (``storeEvidenceGate``), the real completion step
## (``finishDiscard``) and the operator's command
## (``repro system addon verify-discard-record``).
##
## Decision 81: an uninstall that discards store evidence unshipped writes a
## signed INTENT record before it removes anything, and a signed COMPLETION
## record after the removal succeeded; both durable. ``verify-discard-record``
## reports "completed" (exit 0) or "authorised, not completed" (exit 3), and
## never claims a discard that did not finish.
##
## 1. A clean run: the intent, the removal, the completion. The completion
##    names the intent by its sha256 and is signed with the key read before
##    the removal (the key file itself goes with ``/var/lib/repro``): exit
##    0, through the intent record's name or the completion's.
## 2. A crash after the intent record, before anything is removed: exit 3.
## 3. A crash after the removal, before the completion is written: exit 3.
## 4. A crash between the completion's signature and its record (the
##    signature alone on disk): exit 3.
## 5. The completion record's directory sync fails: the record reached its
##    name, so it is true and stays (exit 0), and the failure is reported.
## 6. A completion record of another intent, put beside this one: it does
##    not verify (exit 1).
## 7. A pending object still in place at the end of an otherwise clean run:
##    no completion (exit 3).
##
## Round 9 (reprobuild-pm issues 2026-11-13-*; §13 decisions 112, 113):
##
## 8. Under ``--keep-store`` the object kept with the store is listed as
##    kept, not discarded, and the command exits 4.
## 9. A completion whose removed + kept lists do not cover the intent's
##    objects: invalid (exit 1).
## 10. A completion whose signature does not hold: one byte of the record
##    changed after signing, an empty ``.sig``, and a record signed by
##     another key but naming the enrolled key as its ``attestationKey``:
##    each invalid (exit 1).
## 11. The removal is made durable (the syncer) before the completion is
##    written, and a failed sync writes no completion: exit 3.
## 12. A second discard in the same second takes a new name and never
##    writes over an earlier record; the writer itself refuses a taken
##    name.
## 13. (round 10) An aside whose removal failed, without ``--keep-store``,
##     is classified as neither removed nor kept, and its discard is not
##     completed: exit 3. With ``--keep-store`` it is kept.
## 14. (round 10) ``finishDiscard`` itself: an object that the kept list
##     names, without ``--keep-store``, still holds the completion back
##     (exit 3).
## 15-17. (round 12) A completion that fails is not lost: see that suite.
## 19-22. (round 13, §13 decision 148) A plain re-run completes no intent
##     without a valid discard marker: P1 (run 1 stopped with its object in
##     place, run 2 completed its own), P2 (the operator deleted the object),
##     a marker that binds another intent, a forged or unsigned marker.
##     Cases 15 and 16 also check the marker: written before a completion
##     that fails, and never when the removal could not be synced.
##     Falsifiers ``resume-without-marker`` (19, 20), ``marker-not-bound-to-
##     intent`` (21), ``marker-signature-unchecked`` (22),
##     ``marker-before-sync`` (16).
## 18. (round 12, §13 decision 56) Records no run can ship (the sink's
##     configuration gone) are refused with the override named, never "run
##     uninstall again once it has"; records the sink only has not
##     acknowledged yet still are. Its ``ship`` answers as
##     ``shipAndConfirm`` does when the configuration is gone.
##
## (Drift or an error after the intent record, and the intent record's own
## failed directory sync, are ``t_addon_review_round5`` cases 4 and 5.)
##
## Round 9's decisions are §13 111 to 113, not the 86 to 88 first reserved
## for them, which the Arch track's decisions hold (reprobuild-pm issue
## ``2026-11-13-a11-round-9-decisions-are-cited-as-86-to-88-and-numbered-
## 111-to-113-twice``). The last suite reads round 9's sources, tests and
## scripts: none cites an Arch-track number, each cites the decision it
## implements, and none describes a record as renamed into place.
##
## Falsifying builds (each turns its own case red):
## ``discard-completion-key-read-late`` (1, 8: both remove the key file
## before the completion),
## ``discard-verify-ignores-completion`` (2, 3; and every case that checks
## a status other than a plain "completed": 1-4 and 6-12),
## ``discard-verify-completion-sig-alone`` (4),
## ``discard-completion-sync-error-swallowed`` (5),
## ``discard-verify-skips-intent-digest`` (6),
## ``discard-verify-skips-completion-signature`` (10),
## ``discard-completed-objects-present`` (7),
## ``discard-verify-reports-intent-objects`` (8, 9),
## ``discard-completion-skips-sync`` (11),
## ``intent-overwrites-existing`` (12),
## ``discard-failed-removal-counted-as-kept`` (13),
## ``finish-trusts-kept-list`` (14).
##
## Mocks: ``ship`` is a stub answering "not acknowledged" -- the sink's
## refusal is held against a real sink by ``t_addon_review_round4`` case 2;
## what these cases hold is what happens after it. A crash is the process
## stopping between two writes, so it is modelled by stopping there: the
## steps after it are not run (2, 3), or the writer raises between the
## completion's signature and its record and nothing cleans up after it
## (4, which calls ``writeDiscardCompletion`` directly). Case 5's writer
## writes the file as the real one does and then raises, as the real one
## does when the directory's fsync fails after the link(2) that names the
## file (a failure of the
## file system cannot be produced on demand). Nothing else.

import std/[json, os, posix, sequtils, strutils, times, unittest]

import repro_addon/attestation
import repro_addon/cli
import repro_addon/addon_apply
import repro_addon/ledger
import repro_addon/evidence as addonEvidence
import repro_addon/store_custody
import repro_addon/uninstall
import repro_addon/record_dir

import ./spec_citations

let root = getTempDir() / ("a11-round8-" & $getCurrentProcessId())
removeDir(root)
createDir(root)

proc scratchSite(name, keyPath: string): CustodySite =
  let st = root / name / "state"
  createDir(st / "addon")
  writeFile(root / name / "evidence.conf", "sink = 127.0.0.1:1\n")
  createDir(root / name / "store")
  custodySite(st, root / name / "store").withEvidence(EvidenceSite(
    stateDir: st, dir: root / name / "ev", outbox: root / name / "ev" / "outbox",
    confPath: root / name / "evidence.conf", attestationKey: keyPath,
    host: "h", journal: false))

proc leaveAside(site: CustodySite; name: string): string =
  let obj = site.storeRoot / "prefixes" / "x" / name
  createDir(obj)
  writeFile(obj / "f", "altered\n")
  moveAside(site, obj)

proc notAcknowledged(): tuple[ok: bool; why: string] =
  (false, "1 record(s) still queued: the sink did not acknowledge")

let override = UninstallOptions(discardUnacknowledgedStoreEvidence: true)

type Scene = object
  site: CustodySite
  key, pub, aside: string
  gate: tuple[pending, errors: seq[string]; overrideRecord,
              overrideRecordText: string]

proc scene(name: string): Scene =
  ## A host with its attestation key, one altered object left aside, and an
  ## uninstall gate that wrote the intent record.
  result.key = root / name / "agent" / "attestation.key"
  createDir(parentDir(result.key))
  result.pub = ensureAttestationKey(result.key).publicKeyHex
  result.site = scratchSite(name, result.key)
  result.aside = leaveAside(result.site, "1-a")
  result.gate = storeEvidenceGate(result.site, override, notAcknowledged,
                                  overrideDir = root / name / "log")
  doAssert result.gate.errors.len == 0, result.gate.errors.join("\n")
  doAssert fileExists(result.gate.overrideRecord)

proc resultOf(s: Scene): UninstallResult =
  UninstallResult(overrideRecord: s.gate.overrideRecord,
                  overrideRecordText: s.gate.overrideRecordText)

proc verifyExit(s: Scene; path = ""): int =
  runAddonCli(@["verify-discard-record",
                (if path.len > 0: path else: s.gate.overrideRecord),
                "--key", s.pub])

suite "the A11 code review's eighth round: §13 decision 81":
  test "1: a clean run is completed, signed with the key read before the removal":
    let s = scene("clean")
    check verifyExit(s) == 3                 # the intent alone
    var signer = loadTextSigner(s.key)
    # The removal takes the key file with /var/lib/repro.
    removeFile(s.key)
    removeDir(s.aside)
    var r = resultOf(s)
    finishDiscard(r, s.site, signer, s.gate.pending)
    signer.wipe()
    checkpoint r.errors.join("\n")
    check r.errors.len == 0
    check r.completionRecord == completionPathOf(s.gate.overrideRecord)
    check fileExists(r.completionRecord & DiscardRecordSigExt)
    let done = parseJson(readFile(r.completionRecord))
    check done["intent"].getStr() == extractFilename(s.gate.overrideRecord)
    check done["removed"].getElems().len == 1
    let v = verifyDiscardRecord(s.gate.overrideRecord, s.pub)
    checkpoint v.why
    check v.status == dsCompleted
    check verifyExit(s) == 0
    check verifyExit(s, r.completionRecord) == 0

  test "2: a crash after the intent record, before any removal, is not a discard":
    let s = scene("crash-intent")
    check dirExists(s.aside)
    let v = verifyDiscardRecord(s.gate.overrideRecord, s.pub)
    checkpoint v.why
    check v.status == dsAuthorised
    check "not known to have completed" in v.why
    check verifyExit(s) == 3

  test "3: a crash after the removal, before the completion, is not claimed":
    let s = scene("crash-removed")
    removeDir(s.aside)
    check verifyDiscardRecord(s.gate.overrideRecord, s.pub).status == dsAuthorised
    check verifyExit(s) == 3

  test "4: a crash between the completion's signature and its record":
    let s = scene("crash-completion")
    removeDir(s.aside)
    var signer = loadTextSigner(s.key)
    let crashAfterSig = proc (path, text: string) =
      if path.endsWith(DiscardRecordSigExt):
        atomicRecordWriter(path, text)
      else:
        raise newException(IOError, "the process stopped here")
    expect IOError:
      discard writeDiscardCompletion(s.site, signer, s.gate.overrideRecord,
        s.gate.overrideRecordText, @[s.aside], @[], crashAfterSig)
    signer.wipe()
    let cpath = completionPathOf(s.gate.overrideRecord)
    check fileExists(cpath & DiscardRecordSigExt)
    check not fileExists(cpath)
    check verifyDiscardRecord(s.gate.overrideRecord, s.pub).status == dsAuthorised
    check verifyExit(s) == 3

  test "5: a completion whose directory sync fails stays, and the failure is reported":
    let s = scene("completion-sync")
    removeDir(s.aside)
    var signer = loadTextSigner(s.key)
    let failAfterRename = proc (path, text: string) =
      atomicRecordWriter(path, text)
      if not path.endsWith(DiscardRecordSigExt):
        raise newException(OSError, "fsync of the record's directory failed")
    var r = resultOf(s)
    finishDiscard(r, s.site, signer, s.gate.pending, failAfterRename)
    signer.wipe()
    checkpoint r.errors.join("\n")
    check r.errors.len == 1 and r.errors.len > 0 and
      "making it durable failed" in r.errors[0]
    check r.completionRecord == completionPathOf(s.gate.overrideRecord)
    check verifyExit(s) == 0

  test "6: the completion of another intent record does not complete this one":
    let a = scene("digest-a")
    let b = scene("digest-b")
    # Signed with a's key and naming a's object as removed, so the
    # signature and the object accounting both hold: only the intent
    # digest (b's, not a's) tells it apart (round 9).
    var signer = loadTextSigner(a.key)
    removeDir(a.aside)
    let other = writeDiscardCompletion(a.site, signer, b.gate.overrideRecord,
      b.gate.overrideRecordText, @[a.aside], @[])
    signer.wipe()
    let cpath = completionPathOf(a.gate.overrideRecord)
    copyFile(other.path, cpath)
    copyFile(other.path & DiscardRecordSigExt, cpath & DiscardRecordSigExt)
    let v = verifyDiscardRecord(a.gate.overrideRecord, a.pub)
    checkpoint v.why
    check v.status == dsInvalid
    check "completes another intent record" in v.why
    check verifyExit(a) == 1

  test "7: an object still in place at the end is not completed":
    let s = scene("present")
    var signer = loadTextSigner(s.key)
    var r = resultOf(s)                      # no drift, no error
    finishDiscard(r, s.site, signer, s.gate.pending)
    signer.wipe()
    check dirExists(s.aside)
    check r.completionRecord.len == 0
    check not fileExists(completionPathOf(s.gate.overrideRecord))
    check verifyExit(s) == 3

  # ---- round 9 (reprobuild-pm issues 2026-11-13-*; §13 decisions 112, 113)

  test "8: objects kept with the store are not reported as discarded":
    # --keep-store: the object stays on the host, and the completion says
    # it was kept. verify-discard-record lists it apart and exits 4.
    let s = scene("kept")
    var signer = loadTextSigner(s.key)
    removeFile(s.key)
    var r = resultOf(s)
    r.keptEvidence = @[s.aside]           # what runAddonUninstall sets
    r.keepStore = true                    # ... and only under --keep-store
    finishDiscard(r, s.site, signer, s.gate.pending)
    signer.wipe()
    checkpoint r.errors.join("\n")
    check dirExists(s.aside)
    check r.completionRecord.len > 0
    let v = verifyDiscardRecord(s.gate.overrideRecord, s.pub)
    checkpoint v.why
    check v.status == dsCompletedKept
    check v.removed.len == 0
    check v.kept == @[s.aside]
    let text = renderCompletedDiscard(v.keyHex, v.removed, v.kept)
    check "0 object(s) discarded unshipped" in text
    check "1 object(s) kept with the store" in text
    # Round 10: the verdict names the kept objects first.
    check text.startsWith("completed with 1 object(s) kept with the store (--keep-store)")
    check not text.startsWith("completed:")
    check verifyExit(s) == 4

  test "13: an aside whose removal failed is not kept with the store":
    # reprobuild-pm issues/2026-11-13-discard-completion-records-an-object-*:
    # without --keep-store, an aside still on disk (the /repro removal
    # raised, or the store was still mounted) is neither gone nor kept. No
    # completion is written; the intent stands (exit 3).
    let s = scene("failed-removal")
    var signer = loadTextSigner(s.key)
    var r = resultOf(s)
    r.errors.add("/repro: Operation not permitted")
    classifyLeftAside(r, s.gate.pending, asideRoot(s.site), keepStore = false)
    check r.keptEvidence.len == 0
    check r.removed.len == 0
    finishDiscard(r, s.site, signer, s.gate.pending)
    signer.wipe()
    check dirExists(s.aside)
    check r.completionRecord.len == 0
    check not fileExists(completionPathOf(s.gate.overrideRecord))
    check verifyDiscardRecord(s.gate.overrideRecord, s.pub).status == dsAuthorised
    check verifyExit(s) == 3
    # With --keep-store the same aside is kept.
    var k = resultOf(s)
    classifyLeftAside(k, s.gate.pending, asideRoot(s.site), keepStore = true)
    check k.keptEvidence == @[s.aside]

  test "9: a completion that does not account for the intent's objects is invalid":
    let s = scene("unaccounted")
    removeDir(s.aside)
    var signer = loadTextSigner(s.key)
    discard writeDiscardCompletion(s.site, signer, s.gate.overrideRecord,
      s.gate.overrideRecordText, @[], @[])   # names neither removed nor kept
    signer.wipe()
    check verifyDiscardRecord(s.gate.overrideRecord, s.pub).status == dsInvalid
    check verifyExit(s) == 1

  test "10: a completion whose signature does not hold is invalid":
    let s = scene("completion-sig")
    removeDir(s.aside)
    var signer = loadTextSigner(s.key)
    let genuine = writeDiscardCompletion(s.site, signer, s.gate.overrideRecord,
      s.gate.overrideRecordText, @[s.aside], @[])
    signer.wipe()
    let cpath = completionPathOf(s.gate.overrideRecord)
    let sigPath = cpath & DiscardRecordSigExt
    let text = readFile(cpath)
    let sig = readFile(sigPath)
    check cpath == genuine.path
    check verifyExit(s) == 0                 # the genuine pair, as the control

    # One byte changed after signing (the host name; still valid JSON).
    let at = text.find("\"host\": \"h\"")
    check at >= 0
    writeFile(cpath, text[0 ..< at + 9] & "x" & text[at + 10 .. ^1])
    var v = verifyDiscardRecord(s.gate.overrideRecord, s.pub)
    checkpoint v.why
    check v.status == dsInvalid
    check verifyExit(s) == 1
    writeFile(cpath, text)
    check verifyExit(s) == 0

    # An empty signature.
    writeFile(sigPath, "")
    v = verifyDiscardRecord(s.gate.overrideRecord, s.pub)
    checkpoint v.why
    check v.status == dsInvalid
    check verifyExit(s) == 1

    # Signed by another key, while the record names the enrolled one.
    let otherKey = root / "completion-sig" / "other" / "attestation.key"
    createDir(parentDir(otherKey))
    discard ensureAttestationKey(otherKey)
    var other = loadTextSigner(otherKey)
    writeFile(sigPath, signWith(other, text) & "\n")
    other.wipe()
    v = verifyDiscardRecord(s.gate.overrideRecord, s.pub)
    checkpoint v.why
    check v.status == dsInvalid
    check verifyExit(s) == 1
    writeFile(sigPath, sig)
    check verifyExit(s) == 0


  test "11: the removal is made durable before the completion, and a failed sync writes none":
    let s = scene("sync")
    removeDir(s.aside)
    var calls: seq[string]
    let logSync = proc (removed: seq[string]) =
      calls.add("sync " & $removed.len)
    let logWrite = proc (path, text: string) =
      calls.add("write " & extractFilename(path))
      atomicRecordWriter(path, text)
    var signer = loadTextSigner(s.key)
    var r = resultOf(s)
    finishDiscard(r, s.site, signer, s.gate.pending, logWrite, logSync)
    checkpoint calls.join(", ")
    check calls.len == 3
    check calls.len > 0 and calls[0] == "sync 1"
    check r.completionRecord.len > 0

    # A failed sync: no completion, "authorised, not completed".
    let s2 = scene("syncfail")
    removeDir(s2.aside)
    let failSync = proc (removed: seq[string]) =
      raise newException(OSError, "syncfs failed")
    var r2 = resultOf(s2)
    finishDiscard(r2, s2.site, signer, s2.gate.pending, atomicRecordWriter, failSync)
    signer.wipe()
    checkpoint r2.errors.join("\n")
    check r2.errors.anyIt("making its removal durable failed" in it)
    check r2.completionRecord.len == 0
    check not fileExists(completionPathOf(s2.gate.overrideRecord))
    check verifyExit(s2) == 3

  test "12: a second discard in the same second never writes over the first":
    let key = root / "same" / "agent" / "attestation.key"
    createDir(parentDir(key))
    let pub = ensureAttestationKey(key).publicKeyHex
    let site = scratchSite("same", key)
    discard leaveAside(site, "1-a")
    let logDir = root / "same" / "log"
    createDir(logDir)
    # Earlier records at every name the next 21 seconds would give.
    let t0 = getTime()
    var earlier: seq[string]
    for sec in 0 .. 20:
      let p = logDir / ("uninstall-" &
        (t0 + initDuration(seconds = sec)).utc.format("yyyyMMdd'T'HHmmss'Z'") &
        DiscardIntentSuffix)
      writeFile(p, "an earlier intent record\n")
      writeFile(p & DiscardRecordSigExt, "an earlier signature\n")
      earlier.add(p)
    let g = storeEvidenceGate(site, override, notAcknowledged, overrideDir = logDir)
    checkpoint g.errors.join("\n")
    check g.errors.len == 0
    check g.overrideRecord notin earlier
    for p in earlier:
      check readFile(p) == "an earlier intent record\n"
      check readFile(p & DiscardRecordSigExt) == "an earlier signature\n"
    check verifyDiscardRecord(g.overrideRecord, pub).status == dsAuthorised
    # And the writer itself refuses a taken name.
    expect RecordExistsError:
      exclusiveRecordWriter(earlier[0], "over it\n")
    check readFile(earlier[0]) == "an earlier intent record\n"


  # ---- round 10 (reprobuild-pm issue 2026-11-13-discard-completion-
  # records-an-object-a-failed-store-removal-left-as-kept-with-the-store)

  test "14: an object listed as kept without --keep-store is not completed":
    # The result runAddonUninstall left before round 10 when removing
    # /repro raised: the error recorded and the surviving aside in the
    # kept list. Without --keep-store it was not kept: no completion,
    # "authorised, not completed". (A scene of its own: case 13's aside
    # would otherwise be pending here too, and hold the completion back
    # whatever finishDiscard did with the kept list.)
    let s = scene("listed-kept")
    check s.gate.pending == @[s.aside]
    var signer = loadTextSigner(s.key)
    var r = resultOf(s)
    r.errors.add("/repro: removal failed part-way")
    r.keptEvidence = @[s.aside]
    r.keepStore = false
    finishDiscard(r, s.site, signer, s.gate.pending)
    signer.wipe()
    check dirExists(s.aside)
    check r.completionRecord.len == 0
    check not fileExists(completionPathOf(s.gate.overrideRecord))
    check verifyDiscardRecord(s.gate.overrideRecord, s.pub).status == dsAuthorised
    check verifyExit(s) == 3

suite "the A11 code review's round 12: a completion that fails is not lost (§13 decisions 62, 113)":
  ## The completion is written after the evidence is gone and BEFORE the
  ## attestation key and the state are removed; when it cannot be written
  ## (or the removal cannot be made durable) the state and the key stay, and
  ## a second uninstall signs the completion of the first run's intent.
  ## Falsifier ``discard-completion-failure-discards-key`` (15, 16).
  ## The writer and the syncer that fail are stand-ins: a file system that
  ## refuses a write or a sync cannot be produced on demand (the VM gate
  ## ``e2e_addon_store_custody`` makes the log directory immutable instead).
  let failWriter = proc (path, text: string) =
    raise newException(IOError, "Operation not permitted")
  let failSync = proc (removed: seq[string]) =
    raise newException(OSError, "syncfs failed")

  proc stateOf(s: Scene): string = parentDir(parentDir(s.key)) / "state"
  proc logOf(s: Scene): string = parentDir(s.gate.overrideRecord)
  proc ledgerAt(s: Scene): Ledger =
    result = Ledger(generation: "g0")
    writeLedger(ledgerCopyPath(stateOf(s)), result)

  test "15: a completion that cannot be written keeps the key and the state":
    let s = scene("r12-write")
    removeDir(s.aside)
    var signer = loadTextSigner(s.key)
    var r = resultOf(s)
    let stop = completeDiscardBeforeKeys(r, ledgerAt(s), stateOf(s), s.site,
                                         signer, s.gate.pending, failWriter)
    signer.wipe()
    checkpoint r.errors.join("\n")
    check stop
    check r.completionRecord.len == 0
    check r.errors.anyIt("could not be written" in it)
    check r.errors.anyIt("are kept" in it)
    # Decision 148: the marker is in the state, written before the
    # completion that failed.
    check fileExists(discardMarkerPath(s.site, s.gate.overrideRecord))
    check fileExists(s.key)
    check fileExists(ledgerCopyPath(stateOf(s)))
    check not fileExists(completionPathOf(s.gate.overrideRecord) & DiscardRecordSigExt)
    check verifyExit(s) == 3

  test "16: a second run completes the intent the first could not":
    for failing in ["write", "sync"]:
      let s = scene("r12-rerun-" & failing)
      removeDir(s.aside)
      var first = loadTextSigner(s.key)
      var r1 = resultOf(s)
      if failing == "write":
        check completeDiscardBeforeKeys(r1, ledgerAt(s), stateOf(s), s.site,
                                        first, s.gate.pending, failWriter)
      else:
        check completeDiscardBeforeKeys(r1, ledgerAt(s), stateOf(s), s.site,
                                        first, s.gate.pending,
                                        atomicRecordWriter, failSync)
      first.wipe()
      check verifyExit(s) == 3
      if failing == "sync":
        # Decision 148: the removal was never made durable, so no marker
        # was written (falsifier marker-before-sync), and the intent stays
        # "authorised, not completed" for good: no later run completes it.
        check not fileExists(discardMarkerPath(s.site, s.gate.overrideRecord))
        check storeEvidenceGate(s.site, override, notAcknowledged,
                                overrideDir = logOf(s)).overrideRecord.len == 0
        check verifyExit(s) == 3
        continue
      # The second uninstall: nothing is pending any more.
      let before = toSeq(walkFiles(logOf(s) / "*")).len
      let g = storeEvidenceGate(s.site, override, notAcknowledged,
                                overrideDir = logOf(s))
      checkpoint g.errors.join("\n")
      check g.errors.len == 0
      check g.overrideRecord == s.gate.overrideRecord
      check g.overrideRecordText == s.gate.overrideRecordText
      check g.pending == s.gate.pending
      var second = loadTextSigner(s.key)
      var r2 = UninstallResult(overrideRecord: g.overrideRecord,
                               overrideRecordText: g.overrideRecordText)
      check not completeDiscardBeforeKeys(r2, ledgerAt(s), stateOf(s), s.site,
                                          second, g.pending)
      second.wipe()
      check r2.completionRecord == completionPathOf(s.gate.overrideRecord)
      check verifyExit(s) == 0
      # No new intent was written for it, only the completion and its signature.
      check toSeq(walkFiles(logOf(s) / "*")).len == before + 2
      # A third run finds nothing to complete.
      check storeEvidenceGate(s.site, override, notAcknowledged,
                              overrideDir = logOf(s)).overrideRecord.len == 0

  test "17: an intent that is completed, signed by another key, or altered is not resumed":
    let s = scene("r12-skip")
    removeDir(s.aside)
    var signer = loadTextSigner(s.key)
    var r = resultOf(s)
    finishDiscard(r, s.site, signer, s.gate.pending)
    signer.wipe()
    check r.completionRecord.len > 0
    check unfinishedDiscardIntent(s.site, logOf(s)).path.len == 0
    # Another key's intent in the same directory, with no completion.
    let other = scene("r12-other")
    let foreign = logOf(s) / "uninstall-29990101T000000Z-discard-intent.json"
    copyFile(other.gate.overrideRecord, foreign)
    copyFile(other.gate.overrideRecord & DiscardRecordSigExt,
             foreign & DiscardRecordSigExt)
    check unfinishedDiscardIntent(s.site, logOf(s)).path.len == 0
    # An intent of this host's own key whose bytes changed does not verify.
    let own = scene("r12-tamper")
    let tampered = logOf(s) / "uninstall-29990102T000000Z-discard-intent.json"
    writeFile(tampered, readFile(own.gate.overrideRecord) & " ")
    copyFile(own.gate.overrideRecord & DiscardRecordSigExt,
             tampered & DiscardRecordSigExt)
    check unfinishedDiscardIntent(own.site, logOf(s)).path != tampered
    check unfinishedDiscardIntent(own.site, logOf(s)).path.len == 0

  # ---- A11 code review round 13, §13 decision 148: a re-run completes
  # only an intent that carries a valid discard marker. The reviewer's unit
  # probes P1 and P2 (reprobuild-pm issue 2026-11-14-addon-uninstall-re-run-
  # completes-an-earlier-run-s-intent-including-one-that-stopped-before-its-
  # objects-were-gone), and the marker's binding and signature.
  let plain = UninstallOptions()
  proc twoRuns(name: string): tuple[s: Scene; i1, i2: string] =
    ## Run 1 wrote I1 and stopped with its object in place; run 2 wrote I2,
    ## removed the object and completed I2 (with its marker).
    let s = scene(name)
    sleep(1100)
    let g2 = storeEvidenceGate(s.site, override, notAcknowledged,
                               overrideDir = logOf(s))
    doAssert g2.errors.len == 0 and g2.overrideRecord != s.gate.overrideRecord
    removeDir(s.aside)
    var sg = loadTextSigner(s.key)
    var r2 = UninstallResult(overrideRecord: g2.overrideRecord,
                             overrideRecordText: g2.overrideRecordText)
    doAssert not completeDiscardBeforeKeys(r2, ledgerAt(s), stateOf(s), s.site,
                                           sg, g2.pending)
    sg.wipe()
    (s, s.gate.overrideRecord, g2.overrideRecord)

  test "19: P1, a plain re-run never completes a run that stopped before its object was gone":
    # Falsifier resume-without-marker.
    let (s, i1, i2) = twoRuns("r13-p1")
    check verifyExit(s, i2) == 0
    check verifyExit(s, i1) == 3
    let g3 = storeEvidenceGate(s.site, plain, notAcknowledged,
                               overrideDir = logOf(s))
    checkpoint extractFilename(g3.overrideRecord)
    check g3.errors.len == 0 and g3.overrideRecord.len == 0
    check verifyExit(s, i1) == 3

  test "20: P2, an object the operator deleted by hand completes nothing":
    # Falsifier resume-without-marker.
    let s = scene("r13-p2")
    removeDir(s.aside)                    # the operator, by hand
    let g = storeEvidenceGate(s.site, plain, notAcknowledged,
                              overrideDir = logOf(s))
    check g.overrideRecord.len == 0
    check verifyExit(s) == 3

  test "21: a marker that binds another intent completes nothing":
    # Falsifier marker-not-bound-to-intent: I2's valid marker, put where
    # I1's would be.
    let (s, i1, i2) = twoRuns("r13-bind")
    let m1 = discardMarkerPath(s.site, i1)
    let m2 = discardMarkerPath(s.site, i2)
    check fileExists(m2)
    copyFile(m2, m1)
    copyFile(m2 & DiscardRecordSigExt, m1 & DiscardRecordSigExt)
    check storeEvidenceGate(s.site, plain, notAcknowledged,
                            overrideDir = logOf(s)).overrideRecord.len == 0
    check verifyExit(s, i1) == 3

  test "22: a forged or unsigned marker completes nothing":
    # Falsifier marker-signature-unchecked. The marker binds I1 exactly and
    # its object is gone, but another key signed it, or nothing did.
    for how in ["forged", "unsigned"]:
      let (s, i1, _) = twoRuns("r13-" & how)
      let other = scene("r13-" & how & "-other")
      var foreign = loadTextSigner(other.key)
      writeDiscardMarker(s.site, foreign, i1, readFile(i1),
                         @[s.aside], @[])
      foreign.wipe()
      let m1 = discardMarkerPath(s.site, i1)
      if how == "unsigned":
        writeFile(m1 & DiscardRecordSigExt, "")
      checkpoint how
      check storeEvidenceGate(s.site, plain, notAcknowledged,
                              overrideDir = logOf(s)).overrideRecord.len == 0
      check verifyExit(s, i1) == 3

  test "23: a run that completes an earlier intent says how to verify it":
    # §13 decision 162 (A11 round 15, F4): the resumed-intent output ends
    # with the same verify-discard-record hint a run that authorised the
    # discard prints, whether the completion was written or not.
    let hint = "check it with `repro system addon verify-discard-record " &
               "/var/log/repro-addon/x-discard.json --key <enrolled key>`\n"
    for completed in [true, false]:
      let r = UninstallResult(overrideRecord: "/var/log/repro-addon/x-discard.json",
        resumedIntent: true, completionRecord:
          (if completed: "/var/log/repro-addon/x-done.json" else: ""))
      let text = discardReport(r)
      checkpoint text
      check text.startsWith("completing the discard an earlier uninstall")
      check text.endsWith(hint)
      check "was authorised;" notin text

suite "A11 code review round 18: the records' directory is never a link's target":
  test "a link planted in the records' directory's place is refused, its target untouched":
    # Falsifier record-dir-link-followed. Ubuntu's /var/log is
    # root:syslog 0775: a group member can put a link where
    # /var/log/repro-addon goes. The gate must neither chmod the link's
    # target nor write the signed records into it.
    let name = "linkdir"
    let key = root / name / "agent" / "attestation.key"
    createDir(parentDir(key))
    discard ensureAttestationKey(key)
    let site = scratchSite(name, key)
    discard leaveAside(site, "1-a")
    let victim = root / name / "victim"
    createDir(victim)
    setFilePermissions(victim, {fpUserRead, fpUserWrite, fpUserExec,
      fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})
    createSymlink(victim, root / name / "log")
    let gate = storeEvidenceGate(site, override, notAcknowledged,
                                 overrideDir = root / name / "log")
    checkpoint $gate.errors
    check gate.errors.len > 0 and gate.overrideRecord.len == 0
    var n = 0
    for _ in walkDir(victim): inc n
    check n == 0
    var st: Stat
    check stat(victim.cstring, st) == 0 and (int(st.st_mode) and 0o7777) == 0o755
    check symlinkExists(root / name / "log")

suite "A11 code review round 19: the records are read, listed and probed by descriptor":
  ## Falsifier ``record-read-by-path`` (round 18's path-based reads): a
  ## resumable intent -- its objects removed, its marker written, its
  ## completion refused -- is completed by the next run only when it is
  ## read through the records directory's checked descriptor. A .sig that
  ## is a link, a link in the directory's place, and a FIFO under an
  ## intent's name must each be refused; the FIFO must not block the gate
  ## (it runs in a child process, killed after 10 s). ``corrupt-check-after-
  ## gate``: the corrupt-record stop comes before the gate, so no intent is
  ## written.
  let failWriter19 = proc (path, text: string) =
    raise newException(IOError, "Operation not permitted")
  proc resumable(name: string): Scene =
    result = scene(name)
    removeDir(result.aside)
    let st = parentDir(parentDir(result.key)) / "state"
    writeLedger(ledgerCopyPath(st), Ledger(generation: "g0"))
    var signer = loadTextSigner(result.key)
    var r = resultOf(result)
    doAssert completeDiscardBeforeKeys(r, Ledger(generation: "g0"), st,
      result.site, signer, result.gate.pending, failWriter19)
    signer.wipe()
  proc logOf19(s: Scene): string = parentDir(s.gate.overrideRecord)

  test "the resumable intent is completed through the checked read":
    let s = resumable("r19-base")
    let g = storeEvidenceGate(s.site, override, notAcknowledged,
                              overrideDir = logOf19(s))
    check g.errors.len == 0 and g.overrideRecord == s.gate.overrideRecord

  test "a .sig that is a link is not followed":
    let s = resumable("r19-siglink")
    let sig = s.gate.overrideRecord & DiscardRecordSigExt
    let moved = root / "r19-siglink" / "elsewhere.sig"
    moveFile(sig, moved)
    createSymlink(moved, sig)
    let g = storeEvidenceGate(s.site, override, notAcknowledged,
                              overrideDir = logOf19(s))
    checkpoint g.overrideRecord
    check g.overrideRecord.len == 0

  test "a link in the records directory's place is not read through":
    let s = resumable("r19-dirlink")
    let log = logOf19(s)
    moveDir(log, log & "-real")
    createSymlink(log & "-real", log)
    let g = storeEvidenceGate(s.site, override, notAcknowledged,
                              overrideDir = log)
    checkpoint g.overrideRecord
    check g.overrideRecord.len == 0

  test "a FIFO under an intent's name does not block the gate":
    let s = resumable("r19-fifo")
    let fifo = logOf19(s) / "uninstall-29990101T000000Z-discard-intent.json"
    check mkfifo(fifo.cstring, Mode(0o600)) == 0
    let pid = fork()
    if pid == 0:
      discard storeEvidenceGate(s.site, override, notAcknowledged,
                                overrideDir = logOf19(s))
      quit(0)
    var status: cint
    var done = false
    for _ in 0 ..< 100:
      if waitpid(pid, status, WNOHANG) == pid:
        done = true
        break
      sleep(100)
    if not done:
      discard kill(pid, SIGKILL)
      discard waitpid(pid, status, 0)
    check done

  test "a corrupt input record stops uninstall before the gate writes an intent":
    let name = "r19-corrupt"
    let key = root / name / "agent" / "attestation.key"
    createDir(parentDir(key))
    discard ensureAttestationKey(key)
    let site = scratchSite(name, key)
    discard leaveAside(site, "1-a")
    writeLedger(ledgerCopyPath(site.stateDir), Ledger(generation: "g0",
      entries: @[LedgerEntry(class: lcRoot, path: root / name / "agentdir",
        mode: "0700", owner: "0:0", replaced: "dir 0750 1000:1000",
        collision: "adopt", observation: PriorCapturedBeforeTakeover)]))
    let log = root / name / "log"
    createDir(log)
    let r = runAddonUninstall(UninstallOptions(stateDir: site.stateDir,
      logDir: log, custody: site, ship: notAcknowledged,
      discardUnacknowledgedStoreEvidence: true))
    checkpoint $r.errors
    check r.errors.len > 0 and r.errors[^1].startsWith("nothing was removed")
    var intents = 0
    for f in walkFiles(log / "*-discard-intent.json"): inc intents
    check intents == 0

suite "A11 code review round 20: a record read never blocks and is bounded":
  ## Falsifiers ``record-read-blocking`` (the checked read opened without
  ## O_NONBLOCK), ``record-read-unbounded`` (no 1 MiB cap) and
  ## ``operator-read-blocking`` (verify-discard-record reads its path with
  ## a blocking, unbounded read). A FIFO with no writer blocks a blocking
  ## open for ever, so each read runs in a child process, killed after
  ## 10 s; round 19's FIFO under an intent's name never reached a read
  ## (the listing skips what is not a regular file), so these put the FIFO
  ## at the names that are read directly: an intent's .sig and its
  ## completion.
  let failWriter20 = proc (path, text: string) =
    raise newException(IOError, "Operation not permitted")
  proc resumable20(name: string): Scene =
    result = scene(name)
    removeDir(result.aside)
    let st = parentDir(parentDir(result.key)) / "state"
    writeLedger(ledgerCopyPath(st), Ledger(generation: "g0"))
    var signer = loadTextSigner(result.key)
    var r = resultOf(result)
    doAssert completeDiscardBeforeKeys(r, Ledger(generation: "g0"), st,
      result.site, signer, result.gate.pending, failWriter20)
    signer.wipe()
  proc finishesWithin10s(body: proc ()): bool =
    let pid = fork()
    if pid == 0:
      try: body()
      except CatchableError: discard
      quit(0)
    var status: cint
    for _ in 0 ..< 100:
      if waitpid(pid, status, WNOHANG) == pid: return true
      sleep(100)
    discard kill(pid, SIGKILL)
    discard waitpid(pid, status, 0)
    false

  test "a FIFO at an intent's .sig does not block the gate":
    let s = resumable20("r20-fifo-sig")
    let sig = s.gate.overrideRecord & DiscardRecordSigExt
    removeFile(sig)
    check mkfifo(sig.cstring, Mode(0o600)) == 0
    check finishesWithin10s(proc () =
      discard storeEvidenceGate(s.site, override, notAcknowledged,
                                overrideDir = parentDir(s.gate.overrideRecord)))
    check finishesWithin10s(proc () =
      discard readInCheckedDir(sig))

  test "a FIFO at an intent's completion name does not block the gate":
    let s = resumable20("r20-fifo-done")
    let done = completionPathOf(s.gate.overrideRecord)
    removeFile(done)
    check mkfifo(done.cstring, Mode(0o600)) == 0
    check finishesWithin10s(proc () =
      discard storeEvidenceGate(s.site, override, notAcknowledged,
                                overrideDir = parentDir(s.gate.overrideRecord)))
    check finishesWithin10s(proc () =
      discard readInCheckedDir(done))

  test "a record over 1 MiB is refused, by descriptor and by path":
    let dir = root / "r20-big"
    ensureCheckedDir(dir)
    writeFile(dir / "big.json", newString(MaxRecordBytes + 1))
    expect OSError:
      discard readInCheckedDir(dir / "big.json")
    expect OSError:
      discard readBoundedByPath(dir / "big.json")
    writeFile(dir / "fits.json", newString(MaxRecordBytes))
    check readInCheckedDir(dir / "fits.json").len == MaxRecordBytes

  test "verify-discard-record on a FIFO neither blocks nor verifies":
    let s = scene("r20-verify-fifo")
    let fifo = root / "r20-verify-fifo" / "x-discard-intent.json"
    check mkfifo(fifo.cstring, Mode(0o600)) == 0
    check finishesWithin10s(proc () =
      discard verifyDiscardRecord(fifo, s.pub))
    check finishesWithin10s(proc () =
      discard readBoundedByPath(fifo))
    let sig = s.gate.overrideRecord & DiscardRecordSigExt
    removeFile(sig)
    check mkfifo(sig.cstring, Mode(0o600)) == 0
    let finished = finishesWithin10s(proc () =
      discard verifyDiscardRecord(s.gate.overrideRecord, s.pub))
    check finished
    if finished:
      check verifyDiscardRecord(s.gate.overrideRecord, s.pub).status == dsInvalid

suite "A11 code review round 12: §13 decision 56, amended":
  test "18: records no run can ship are never waited for":
    # The refusal names the override, never "run uninstall again once it
    # has", when no acknowledgement can arrive (the sink's configuration
    # gone). ``ship`` answers as ``shipAndConfirm`` does then; the VM gate
    # e2e_addon_store_custody holds that the configuration is kept.
    let site = scratchSite("cannot-ship", root / "cannot-ship" / "k")
    discard leaveAside(site, "1-a")
    let gone = proc (): tuple[ok: bool; why: string] =
      (false, "2 record(s) still queued, and the sink configuration " &
        "/etc/repro/evidence.conf is gone, so they " & CannotBeShipped)
    let g = storeEvidenceGate(site,
      UninstallOptions(discardStoreEvidence: true), gone,
      overrideDir = root / "cannot-ship" / "log")
    checkpoint g.errors.join("\n")
    check g.errors.anyIt("no later run can ship them" in it and
      "--discard-unacknowledged-store-evidence" in it)
    check not g.errors.anyIt("once it has" in it)
    let waiting = storeEvidenceGate(site,
      UninstallOptions(discardStoreEvidence: true), notAcknowledged,
      overrideDir = root / "cannot-ship" / "log")
    check waiting.errors.anyIt("once it has" in it)

suite "round 9's decisions are cited by their own §13 numbers":
  # The three decisions of round 9 were reserved as §13 86 to 88, but the
  # Arch track's decisions took 86 to 110 (and 116 to 125) first, so the
  # spec records round 9's as 111 (the listing digests), 112 (the removal
  # made durable before the completion) and 113 (the completion follows
  # the evidence) -- the note "*Numbers 111 to 113*" (reprobuild-pm issue
  # ``2026-11-13-a11-round-9-decisions-are-cited-as-86-to-88-and-numbered-
  # 111-to-113-twice``). A citation of an Arch number in round 9's code
  # lands on a network-guard decision. Every literal below is split after
  # "decision", so this file's own text cites nothing it should not.
  const
    ArchTrack = toSeq(86 .. 110) & toSeq(116 .. 125)
    Listing = 111       # what the helper-dependency list's digests count
    Durable = 112       # the removal is synced before the completion
    Evidence = 113      # the completion follows the evidence
    Resolution = 114    # round 10: config files and subdirectories count
  let repoRoot = currentSourcePath().parentDir.parentDir.parentDir.parentDir
  proc source(rel: string): string =
    let path = repoRoot / rel
    check fileExists(path)
    readFile(path)
  proc rowsNamed(text, prefix: string): string =
    ## The ``## ``name``  meaning`` rows of ``mutations.nim``'s table whose
    ## name starts with ``prefix``, each with its continuation lines.
    var keep = false
    for line in text.splitLines:
      let row = line.strip(trailing = false)
      if row.startsWith("## ``"):
        keep = row.startsWith("## ``" & prefix)
      elif not row.startsWith("##"):
        keep = false
      if keep: result.add(line & "\n")
  proc linesNaming(text, needle: string): string =
    for line in text.splitLines:
      if needle in line: result.add(line & "\n")
  proc noArch(rel, text: string) =
    for n in citedDecisions(text):
      if n in ArchTrack:
        checkpoint rel & " cites decision " & $n & ", an Arch-track decision"
      check n notin ArchTrack
  proc uncited(rel, text: string; wanted: openArray[int]): seq[int] =
    ## The numbers of ``wanted`` that ``text`` does not cite, each named in
    ## a checkpoint; the caller checks that there are none.
    let got = citedDecisions(text)
    for n in wanted:
      if n notin got:
        checkpoint rel & " cites " & $got & ", not decision " & $n
        result.add(n)

  test "the reader finds a citation in a list and over a shell comment":
    check citedDecisions("§13 decisions" & " 81, 112 and 113: x") ==
      @[81, 112, 113]
    check citedDecisions("# §13 decision" & "\n    # 111: only") == @[111]
    check citedDecisions("(round 9, decision" & " 111) A") == @[111]

  test "no round-9 source, test or script cites an Arch-track number":
    for rel in ["libs/repro_addon/src/repro_addon/cli.nim",
                "libs/repro_addon/tests/t_addon_review_round5.nim",
                "libs/repro_addon/tests/t_addon_review_round8.nim",
                "libs/repro_test_support/src/repro_test_support/fresh_binary.nim",
                "libs/repro_test_support/tests/" &
                  "t_fresh_helper_binary_refuses_a_stale_build.nim",
                "scripts/write_helper_deps.sh",
                "tests/integration/t_plain_test_compile_keeps_the_helpers_fresh.nim"]:
      noArch(rel, source(rel))
    # Two shared files: only round 9's part of each.
    let rows = rowsNamed(source("libs/repro_addon/src/repro_addon/mutations.nim"),
                         "discard-completion-")
    check rows.len > 0
    noArch("mutations.nim (discard-completion-*)", rows)
    let disposition = linesNaming(
      source("scripts/test-body-helper-compilation-dispositions.tsv"),
      "t_plain_test_compile_keeps_the_helpers_fresh.nim")
    check disposition.len > 0
    noArch("test-body-helper-compilation-dispositions.tsv", disposition)

  test "uninstall.nim cites an Arch-track number only for the Arch track's own rules":
    # uninstall.nim is shared since the Arch track's landings (AR1-AR6): its
    # removal of the root snapshots and of the network guard's leftovers
    # cites the Arch track's own snapshot and guard numbers by right. Each such citation must stand near what §13 records under its
    # number (the committed list's key words, as t_addon_floor_round12
    # reads them), so a round-9 rule cited by an Arch number -- a citation
    # that lands on a network-guard or snapshot decision -- is still
    # refused; and round 9's own rules keep their numbers (the next test).
    let list = readDecisionList(readFile(currentSourcePath().parentDir /
                                         "addon_spec_section13.txt"))
    let text = source("libs/repro_addon/src/repro_addon/uninstall.nim")
    var arch = 0
    for c in citations(text):
      if c.number in ArchTrack: inc arch
    check arch > 0       # the shared premise holds: it does cite some
    for why in citationRefusals(text, list):
      for n in ArchTrack:
        if ("decision " & $n & " ") in why or ("decision " & $n & ",") in why:
          checkpoint "uninstall.nim cites " & why
          check false
    # A round-9 rule cited by an Arch number is refused (the control).
    check citationRefusals("the completion follows the evidence (§13 decision" &
                           " 122)", list).len == 1

  test "each decision is cited where it is implemented":
    let uninstall = source("libs/repro_addon/src/repro_addon/uninstall.nim")
    check uncited("uninstall.nim", uninstall, [Durable, Evidence]).len == 0
    check uncited("mutations.nim (discard-completion-*)", rowsNamed(
      source("libs/repro_addon/src/repro_addon/mutations.nim"),
      "discard-completion-"), [Durable, Evidence]).len == 0
    for rel in ["libs/repro_test_support/src/repro_test_support/fresh_binary.nim",
                "scripts/write_helper_deps.sh",
                "tests/integration/t_plain_test_compile_keeps_the_helpers_fresh.nim"]:
      check uncited(rel, source(rel), [Listing]).len == 0
    check uncited("test-body-helper-compilation-dispositions.tsv", linesNaming(
      source("scripts/test-body-helper-compilation-dispositions.tsv"),
      "t_plain_test_compile_keeps_the_helpers_fresh.nim"), [Listing]).len == 0

  test "round 10's listing rules cite decision 114, not a missing decision":
    # A11's round-10 decision is 114 (*Numbers 111 to 113*'s note); the
    # four places that implement or test its listing rules once said §13
    # records no decision for them (reprobuild-pm issue ``2026-11-14-
    # round-10-listing-rules-say-section-13-records-no-decision-though-
    # decision-114-is-theirs``).
    const Stale = ["record " & "yet", "no §13 " & "decision", "records no " &
                   "decision", "123 is " & "another"]
    for rel in ["libs/repro_test_support/src/repro_test_support/fresh_binary.nim",
                "scripts/write_helper_deps.sh",
                "libs/repro_test_support/tests/" &
                  "t_fresh_helper_binary_refuses_a_stale_build.nim"]:
      let text = source(rel)
      check uncited(rel, text, [Resolution]).len == 0
      for phrase in Stale:
        if phrase in text: checkpoint rel & " still says \"" & phrase & "\""
        check phrase notin text

  test "a record is described as linked into place, never renamed":
    # §13 decision 81's round-9 amendment: records are written exclusively,
    # with link(2), by writeFileExclusiveDurable; the round-8 writer
    # renamed them into place and could write over a record.
    let uninstall = source("libs/repro_addon/src/repro_addon/uninstall.nim")
    check ("writeFile" & "Atomic") notin uninstall
    check ("renamed into" & " place") notin uninstall
    for rel in ["libs/repro_addon/tests/t_addon_review_round5.nim",
                "libs/repro_addon/tests/t_addon_review_round8.nim"]:
      checkpoint rel
      check ("after the" & " rename") notin source(rel)

suite "rounds 10 and 11's decisions are cited by their own §13 numbers":
  # Round 10's listing rules were cited as having no §13 decision after
  # the owner had decided them as 114 (reprobuild-pm issue
  # ``2026-11-14-round-10-listing-rules-say-section-13-records-no-
  # decision-though-decision-114-is-theirs``); round 11's coverage and
  # tool-directory rules are 115. Literals are split after "decision" as
  # above, so this file's own text cites nothing it should not.
  const
    ArchTrack11 = toSeq(86 .. 110) & toSeq(116 .. 138)
    Rules = 114       # configuration files and subdirectories count
    Coverage = 115    # parent configs, search directories, tool dirs
  let repoRoot = currentSourcePath().parentDir.parentDir.parentDir.parentDir
  let files = ["libs/repro_test_support/src/repro_test_support/fresh_binary.nim",
               "scripts/write_helper_deps.sh",
               "libs/repro_test_support/tests/" &
                 "t_fresh_helper_binary_refuses_a_stale_build.nim"]

  test "the helper list's writer, reader and test cite 114 and 115":
    for rel in files:
      let got = citedDecisions(readFile(repoRoot / rel))
      checkpoint rel & " cites " & $got
      check Rules in got
      check Coverage in got

  test "round 12's decisions are cited where they are implemented":
    # Round 12 amended decisions 81 (the completion before the keys) and
    # 56 (the sink's configuration kept until the state goes); the
    # uninstall cites those, never 139 or 140, which are A9's (a listener
    # below /run/<stem>/, a unit only a timer starts) -- reprobuild-pm
    # issue ``2026-11-14-addon-uninstall-removes-the-sink-configuration-
    # before-it-knows-the-run-will-finish-so-a-re-run-cannot-ship``.
    # 142 (--skipUserCfg) in the helper builder, writer and reader.
    # Literals split as above.
    for rel in ["libs/repro_addon/src/repro_addon/uninstall.nim",
                "tests/e2e/addon/t_e2e_addon_store_custody.nim"]:
      let got = citedDecisions(readFile(repoRoot / rel))
      checkpoint rel & " cites " & $got
      check 56 in got
      check 81 in got
      check 139 notin got
      check 140 notin got
    for rel in ["scripts/build_apps.sh", "scripts/write_helper_deps.sh",
                "libs/repro_test_support/src/repro_test_support/fresh_binary.nim"]:
      let got = citedDecisions(readFile(repoRoot / rel))
      checkpoint rel & " cites " & $got
      check 142 in got

  test "none of them cites an Arch-track number or says §13 has no decision":
    for rel in files:
      let text = readFile(repoRoot / rel)
      for n in citedDecisions(text):
        if n in ArchTrack11:
          checkpoint rel & " cites decision " & $n & ", an Arch-track decision"
        check n notin ArchTrack11
      let flat = text.replace("#", " ").splitWhitespace().join(" ")
      for stale in ["records no" & " decision", "no §13" & " decision",
                    "another" & " track's", "does not" & " record yet",
                    "§13 does" & " not record"]:
        checkpoint rel & ": " & stale
        check stale notin flat

removeDir(root)
