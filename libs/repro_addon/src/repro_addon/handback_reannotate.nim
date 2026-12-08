## ``repro system addon handback-reannotate --pre-bootstrap-fingerprint F
## [--state-dir D] [--dry-run]`` (ReproOS-Add-On-Mode.md §9 "Migration",
## §13 decision 203): the one-time re-annotation of a ledger a migration
## wrote before decision 203 (rpi2's), so that a rollback to generation 0 or
## an uninstall deletes the legacy agent's writes instead of restoring them.
##
## It refuses, with nothing written, when:
##
## * the state directory is not an add-on host's, or a switch is pending;
## * the ledger copy or a generation's ledger cannot be parsed (corrupt), or
##   the copy is not the current generation's ledger (mismatched);
## * no generation, or more than one, records ``migrated-from`` (not a
##   migrated host), or the migration generation's predecessor is not
##   generation 0;
## * the fingerprint is missing or unreadable, or it is not generation 0's
##   pre-bootstrap fingerprint (``preBootstrapMismatch``), or a different
##   one is already recorded beside the ledger.
##
## Otherwise it annotates the ledger copy, written atomically under the host
## apply lock (the generation ledgers stay as committed and attested; the
## next switch commits the annotation); the original copy is kept once
## beside it, and the fingerprint is recorded at
## ``<state>/addon/pre-bootstrap.fingerprint``.
## A second run finds nothing to change and writes nothing. ``--dry-run``
## prints what would change and writes nothing.

import std/[algorithm, os, sets, strutils, tables]

import repro_core/host_apply_lock
import repro_infra

import ./addon_apply
import ./agent_record
import ./fingerprint
import ./ledger
import ./prebootstrap_handback
import ./static_tree

type
  ReannotateResult* = object
    migrationGeneration*, gen0*: string
    written*: seq[string]       ## ledger files rewritten
    changed*: seq[string]       ## the annotation's lines (the copy's)
    keptPresent*: seq[string]
    dryRun*: bool

const OriginalLedgerName* = "ledger.before-prebootstrap-handback"

proc liveHostProbe*(): HostProbe = liveHandbackProbe()

proc parseLedgerAt(path, what: string): Ledger =
  if not fileExists(path):
    raise newException(HandbackError, what & " is missing at " & path)
  try: parseLedger(readFile(path))
  except CatchableError as e:
    raise newException(HandbackError, what & " at " & path &
      " is corrupt: " & e.msg)

proc migrationGenerationOf*(stateDir: string): string =
  ## The one generation whose agent record names ``migrated-from``.
  var found: seq[string]
  let root = generationsRoot(stateDir)
  if dirExists(root):
    for kind, p in walkDir(root):
      if kind != pcDir: continue
      let g = extractFilename(p)
      if readAgentRecord(stateDir, g).migratedFrom.len > 0: found.add(g)
  found.sort()
  if found.len == 0:
    raise newException(HandbackError, "no generation of " & stateDir &
      " records migrated-from: this host was not migrated from a legacy " &
      "agent, and there is nothing to re-annotate")
  if found.len > 1:
    raise newException(HandbackError, "more than one generation records " &
      "migrated-from (" & found.join(", ") & "); refusing to guess which " &
      "migration adopted what")
  found[0]

proc predecessorOf(stateDir, gen: string): string =
  try: readGenerationEnvelope(pointerPath(stateDir, gen)).previousGenerationId
  except CatchableError as e:
    raise newException(HandbackError, "the envelope of generation " & gen &
      " cannot be read: " & e.msg)

proc generation0LedgerOf*(stateDir: string): Ledger =
  ## Generation 0's ledger: the generation at the start of the current
  ## one's chain of predecessors.
  let copy = parseLedgerAt(ledgerCopyPath(stateDir), "the ledger copy")
  var g = copy.generation
  var seen = 0
  while true:
    let p = predecessorOf(stateDir, g)
    if p.len == 0: break
    g = p
    inc seen
    if seen > 100000:
      raise newException(HandbackError, "the generation chain does not end")
  parseLedgerAt(generationLedgerPath(stateDir, g), "generation 0's ledger")

proc runHandbackReannotate*(stateDir, fingerprintPath: string;
                            dryRun: bool; probe = liveHostProbe()):
    ReannotateResult =
  ## Only the ledger copy is rewritten: it is what every later switch builds
  ## its ledger from (first-touch fields carried forward) and what uninstall
  ## reads. The generation ledgers stay the records each switch committed,
  ## which the generation attestations name (a rewrite would read as
  ## tampering, DET-AO-9); the next switch commits the annotated entries.
  result.dryRun = dryRun
  if not isAddonHost(stateDir):
    raise newException(HandbackError, stateDir & " is not an add-on state " &
      "directory (no ownership ledger)")
  # Every read below is under the lock, so no switch commits between the
  # checks and the write.
  var lock = acquireHostApplyLock("repro system addon handback-reannotate")
  defer: lock.release()
  if hasPendingMarker(stateDir):
    raise newException(HandbackError, "a switch is pending in " & stateDir &
      "; finish or revert it first")
  if fingerprintPath.len == 0 or not fileExists(fingerprintPath):
    raise newException(HandbackError, "the pre-bootstrap fingerprint is " &
      "missing (" & (if fingerprintPath.len == 0: "none given"
                     else: fingerprintPath) & ")")
  let baseText = readFile(fingerprintPath)
  let base = try: parseFingerprint(baseText)
             except CatchableError as e:
               raise newException(HandbackError, "the pre-bootstrap " &
                 "fingerprint " & fingerprintPath & " cannot be read: " & e.msg)
  let copy = parseLedgerAt(ledgerCopyPath(stateDir), "the ledger copy")
  let current = parseLedgerAt(generationLedgerPath(stateDir, copy.generation),
    "the current generation's (" & copy.generation & ") ledger")
  let mig = migrationGenerationOf(stateDir)
  result.migrationGeneration = mig
  let gen0 = predecessorOf(stateDir, mig)
  if gen0.len == 0 or predecessorOf(stateDir, gen0).len != 0:
    raise newException(HandbackError, "the migration generation " & mig &
      " does not follow generation 0 directly (its predecessor is '" & gen0 &
      "')")
  result.gen0 = gen0
  let gen0Ledger = parseLedgerAt(generationLedgerPath(stateDir, gen0),
                                 "generation 0's ledger")
  let migLedger = parseLedgerAt(generationLedgerPath(stateDir, mig),
                                "the migration generation's ledger")
  let why = preBootstrapMismatch(base, gen0Ledger)
  if why.len > 0:
    raise newException(HandbackError, fingerprintPath & " is not generation " &
      "0's pre-bootstrap fingerprint: " & why)
  let recorded = preBootstrapFingerprintPath(stateDir)
  if fileExists(recorded) and readFile(recorded) != baseText:
    raise newException(HandbackError, "a different pre-bootstrap " &
      "fingerprint is already recorded at " & recorded)
  # The migration's adoptions that the copy still records as the migration
  # recorded them: an object a later switch removed and adopted again has
  # first-touch fields of its own, and is not the migration's.
  var migFirstTouch = initTable[string, (string, string)]()
  for e in migLedger.entries:
    migFirstTouch[ledgerEntryKey(e)] = (e.replaced, e.preserved)
  var candidates = initHashSet[string]()
  for k in migrationCandidates(migLedger, gen0Ledger): candidates.incl(k)
  var filtered = initHashSet[string]()
  for e in current.entries:
    let k = ledgerEntryKey(e)
    if k notin candidates: continue
    let (r, p) = migFirstTouch[k]
    if e.preserved == p and (e.replaced == r or e.replaced.len == 0):
      filtered.incl(k)
  # The copy must be the current generation's ledger -- or that ledger
  # annotated already (a re-run after this command wrote the copy).
  let fromCurrent = annotatePreBootstrap(current, filtered, base, probe)
  if render(copy) != render(current) and
      render(copy) != render(fromCurrent.ledger):
    raise newException(HandbackError, "the ledger copy " &
      ledgerCopyPath(stateDir) & " is neither the current generation's " &
      "ledger (" & generationLedgerPath(stateDir, copy.generation) & ") nor " &
      "its re-annotation; refusing to re-annotate a mismatched pair")
  let a = annotatePreBootstrap(copy, filtered, base, probe)
  result.changed = a.changed
  result.keptPresent = a.keptPresent
  if dryRun or render(a.ledger) == render(copy):
    return
  let original = addonDir(stateDir) / OriginalLedgerName
  if not fileExists(original):
    writeFileAtomic(original, readFile(ledgerCopyPath(stateDir)), 0o600)
  if not fileExists(recorded):
    writeFileAtomic(recorded, baseText, 0o600)
  writeLedger(ledgerCopyPath(stateDir), a.ledger)
  result.written.add(ledgerCopyPath(stateDir))

proc runHandbackReannotateCommand*(stateDir, fingerprintPath: string;
                                   dryRun: bool): int =
  const verb = "repro system addon handback-reannotate"
  try:
    let r = runHandbackReannotate(stateDir, fingerprintPath, dryRun)
    stdout.write("migration generation: " & r.migrationGeneration &
      " (after generation 0 " & r.gen0 & ")\n")
    for l in r.changed: stdout.write("  " & l & "\n")
    for l in r.keptPresent: stdout.write("  kept: " & l & "\n")
    if r.changed.len == 0 and r.written.len == 0:
      stdout.write("nothing to re-annotate: the ledger already hands back " &
        "the pre-bootstrap state\n")
    elif r.dryRun:
      stdout.write("dry run: nothing was written\n")
    else:
      for w in r.written: stdout.write("written: " & w & "\n")
    0
  except HandbackError as e:
    stderr.write(verb & ": refused, nothing written: " & e.msg & "\n")
    2
  except CatchableError as e:
    stderr.write(verb & ": " & e.msg & "\n")
    1
