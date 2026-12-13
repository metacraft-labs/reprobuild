## Pre-bootstrap hand-back for a host migrated from a legacy agent
## (ReproOS-Add-On-Mode.md §9 "Migration", §6.4; §13 decision 203).
##
## A legacy agent applied outside the switch between bootstrap and the
## migration, so the migration found its writes on the host and adopted each
## one "as it is". The ledger then recorded the legacy agent's bytes and unit
## states as the objects' first-touch state, and a hand-back (a rollback to
## generation 0, an uninstall) restored them instead of the host the
## preflight accepted. Decision 203 settles it the other way: every object the
## migration adopts is checked against generation 0's pre-bootstrap
## fingerprint, and
##
## * one the fingerprint shows absent is ledgered as created by Reprobuild:
##   first-touch ``absent`` (``replaced`` empty, so removal deletes it, the
##   preserved bytes staying under the state directory for the operator);
## * one it shows present keeps its first-touch bytes;
## * a unit the fingerprint's ``unit-files`` does not list gets no base state
##   (a hand-back stops it and leaves it disabled); one it lists gets the
##   fingerprint's enablement and activity (``active-units``) as its base
##   state. A unit-state requirement is not an object (§4.1: a removed one
##   changes nothing) and is not annotated;
## * a kernel parameter (``lcSysctl``) the fingerprint's ``sysctl``
##   component records takes that value as its first touch, the value a
##   hand-back writes back; one the fingerprint does not record, or records
##   only partly (fields the kernel sizes from memory), keeps the
##   migration's, and is listed;
## * the install links the legacy agent made for an absent unit, and the
##   directories it created under ``/etc`` for absent objects, are added to
##   the ledger: the switch never recorded them, because they were already
##   there when it ran.
##
## ``annotatePreBootstrap`` is pure apart from ``HostProbe``, which reads
## what the host has now (a unit's text, a link's target, a directory's mode).
## It is used at migration, inside the switch, and by the one-time
## re-annotation of a ledger an earlier migration wrote
## (``handback_reannotate``).

import std/[algorithm, os, sets, strutils, tables]

import repro_infra/host_exec

import ./fingerprint
import ./ledger
import ./mutations

type
  PreBootstrapVerdict* = enum
    pbvAbsent      ## the fingerprint has no record of the object
    pbvPresent     ## it has one
    pbvNotCovered  ## the fingerprint does not record objects of this kind
                   ## or place, so nothing is changed

  HostProbe* = object
    ## What the annotation reads from the host as it is now.
    unitText*: proc (path: string): string {.closure.}
      ## A unit file's text, "" when it cannot be read.
    installLinks*: proc (unit, text: string): seq[string] {.closure.}
      ## The links ``systemctl enable`` creates for the unit
      ## (``addon_apply.installLinkPaths``).
    linkTarget*: proc (path: string): string {.closure.}
      ## A symbolic link's target, "" when ``path`` is not one.
    dirStat*: proc (path: string): tuple[ok: bool; mode, owner: string]
        {.closure.}
      ## A directory's mode and owner; ``ok`` false when it is not one.

  HandbackAnnotation* = object
    ledger*: Ledger
    changed*: seq[string]
      ## One line per entry re-annotated or added, for the operator.
    keptPresent*: seq[string]
      ## Objects present before bootstrap whose bytes the legacy agent
      ## changed: the fingerprint holds only their digest, so a hand-back
      ## restores the migration's bytes, not the pre-bootstrap ones.

  HandbackError* = object of CatchableError

const
  PreBootstrapFingerprintName* = "pre-bootstrap.fingerprint"
    ## Under ``<state>/addon``: generation 0's pre-bootstrap fingerprint, as
    ## the migration and the re-annotation read it.

proc preBootstrapFingerprintPath*(stateDir: string): string =
  stateDir / "addon" / PreBootstrapFingerprintName

type BaseIndex = Table[(FingerprintComponent, string), string]

proc indexOf(base: Fingerprint): BaseIndex =
  for r in base.records: result[(r.component, r.key)] = r.value

proc underEtc(p: string): bool = p == "/etc" or p.startsWith("/etc/")

proc verdictOf(idx: BaseIndex; e: LedgerEntry): PreBootstrapVerdict =
  case e.class
  of lcEtcFile, lcUnit, lcDropIn, lcInstallLink, lcDir, lcRevertHold:
    if not underEtc(e.path): pbvNotCovered
    elif (fcEtc, e.path) in idx: pbvPresent
    else: pbvAbsent
  of lcAccount:
    if (fcAccounts, e.path) in idx: pbvPresent else: pbvAbsent
  of lcSysctl:
    # The fingerprint leaves out the volatile keys and the ones the kernel
    # sizes wholly from memory: it says nothing about them.
    let fk = sysctlFingerprintKey(e.path)
    if isVolatileSysctl(fk) or not withoutMemoryDerived(fk, "-").keep:
      pbvNotCovered
    elif (fcSysctl, fk) in idx: pbvPresent
    else: pbvAbsent
  else: pbvNotCovered

proc preBootstrapVerdict*(base: Fingerprint; e: LedgerEntry):
    PreBootstrapVerdict =
  verdictOf(indexOf(base), e)

proc entryKey(e: LedgerEntry): string =
  $e.class & "\t" & e.path & "\t" & e.unit

proc annotatePreBootstrap*(l: Ledger; candidates: HashSet[string];
                           base: Fingerprint; probe: HostProbe):
    HandbackAnnotation =
  ## ``l`` with every entry whose key (``ledgerEntryKey``) is in
  ## ``candidates`` -- the objects a migration adopted, never generation 0's
  ## and never a pre-bootstrap input -- re-annotated against ``base``, and
  ## the install links and directories of the absent ones added. Idempotent:
  ## annotating the result again changes nothing.
  let idx = indexOf(base)
  var entries = l.entries
  var known = initHashSet[string]()
  for e in entries: known.incl(entryKey(e))
  var additions: seq[LedgerEntry]
  for i in 0 ..< entries.len:
    var e = entries[i]
    if entryKey(e) notin candidates or e.isPreBootstrapInput: continue
    let v = verdictOf(idx, e)
    var what: seq[string]
    # A file's first touch, by whether its path existed before bootstrap.
    if e.class in {lcEtcFile, lcUnit, lcDropIn, lcRevertHold}:
      if v == pbvAbsent and e.replaced.len > 0:
        when not mutated("handback-keeps-legacy-first-touch"):
          # (The falsifying build lets the migration's adoption stand, so a
          # hand-back restores the legacy agent's writes, as d6f04a2843 did.)
          e.replaced = ""
          what.add("first touch absent")
      elif v == pbvPresent and e.replaced.len > 0:
        let baseV = idx.getOrDefault((fcEtc, e.path), "")
        if baseV.len > 0 and baseV != e.replaced:
          result.keptPresent.add(e.path & ": present before bootstrap as " &
            baseV & "; the migration found " & e.replaced & ", which a " &
            "hand-back restores (the fingerprint holds no bytes)")
    # A kernel parameter's first touch: the value the fingerprint recorded
    # before bootstrap, not the one the legacy agent had set by then.
    if e.class == lcSysctl:
      let fk = sysctlFingerprintKey(e.path)
      let was = e.replaced.splitWhitespace().join(" ")
      case v
      of pbvPresent:
        let base = idx[(fcSysctl, fk)]
        let masked = withoutMemoryDerived(fk, was).value
        if isMemoryDerivedSysctl(fk) and masked != was:
          # The fingerprint holds only the fields the kernel does not size
          # from memory: the full value cannot be read back from it.
          if masked != base:
            result.keptPresent.add("sysctl " & e.path & ": before " &
              "bootstrap " & base & " (fields sized from memory not " &
              "recorded); the migration found " & was & ", which a " &
              "hand-back restores")
        elif was != base:
          when not mutated("handback-keeps-legacy-sysctl"):
            # (The falsifying build lets the legacy agent's value stand as
            # the first touch, so a hand-back writes it back.)
            e.replaced = base
            what.add("first touch " & base & " from the fingerprint, was " &
                     was)
      of pbvAbsent:
        result.keptPresent.add("sysctl " & e.path & ": not in the " &
          "pre-bootstrap fingerprint (unreadable then); the migration's " &
          was & " is what a hand-back restores")
      of pbvNotCovered: discard
    # A unit's base state, by whether systemd knew the unit before
    # bootstrap (``unit-files``) -- not by its path: a copy in
    # /etc/systemd/system may shadow a package's unit that was enabled and
    # running, which a hand-back must leave so. Units the fingerprint does
    # not record are left as the migration recorded them.
    if e.class == lcUnit and e.unit.len > 0 and not isVolatileUnit(e.unit):
      if (fcUnitFiles, e.unit) notin idx:
        when not mutated("handback-keeps-legacy-first-touch"):
          if e.baseUnitState.len > 0 or e.baseActiveState.len > 0:
            e.baseUnitState = ""
            e.baseActiveState = ""
            what.add("no base state")
          # The links ``systemctl enable`` made for a unit that did not
          # exist before bootstrap are the legacy agent's too.
          let text = probe.unitText(e.path)
          if text.len > 0:
            for link in probe.installLinks(e.unit, text):
              let target = probe.linkTarget(link)
              if target.len == 0 or (fcEtc, link) in idx: continue
              let li = LedgerEntry(class: lcInstallLink, path: link,
                unit: e.unit, linkTarget: target, resource: e.resource)
              if entryKey(li) notin known:
                known.incl(entryKey(li))
                additions.add(li)
                result.changed.add("+ installLink " & link & " (" & e.unit &
                  ", made by the legacy agent)")
      else:
        let uf = idx.getOrDefault((fcUnitFiles, e.unit), "")
        # The ActiveState of an idle-exiting unit is not recorded
        # (``VolatileActiveUnits``): the migration's record of it stands.
        let active =
          if e.unit in VolatileActiveUnits: e.baseActiveState
          else: idx.getOrDefault((fcActiveUnits, e.unit), "inactive")
        if e.baseUnitState != uf or e.baseActiveState != active:
          when not mutated("handback-keeps-legacy-first-touch"):
            e.baseUnitState = uf
            e.baseActiveState = active
            what.add("base state " & uf & "/" & active &
                     " from the fingerprint")
    if what.len > 0:
      result.changed.add("~ " & $e.class & " " & e.path &
        (if e.unit.len > 0 and e.unit != e.path: " (" & e.unit & ")" else: "") &
        ": " & what.join(", "))
    entries[i] = e
  # The directories the legacy agent created under /etc for objects that
  # were absent: each one the fingerprint does not show, that is a
  # directory now and that no entry records yet. Recorded as created, so
  # removal takes it once it is empty.
  var dirsFor = initOrderedTable[string, string]()   # dir -> resource
  var absentPaths: seq[tuple[path, resource: string]]
  for e in entries:
    if entryKey(e) in candidates and not e.isPreBootstrapInput and
        e.class != lcDir and underEtc(e.path) and
        verdictOf(idx, e) == pbvAbsent:
      absentPaths.add((e.path, e.resource))
  for a in additions: absentPaths.add((a.path, a.resource))
  when mutated("handback-keeps-legacy-first-touch"):
    absentPaths.setLen(0)
  var ledgeredDirs = initHashSet[string]()
  for e in entries:
    if e.class in {lcDir, lcRoot}: ledgeredDirs.incl(e.path)
  for (p, res) in absentPaths:
    var d = parentDir(p)
    while d.len > "/etc".len and underEtc(d):
      if (fcEtc, d) in idx or d in ledgeredDirs: break
      if not probe.dirStat(d).ok: break
      if d notin dirsFor: dirsFor[d] = res
      d = parentDir(d)
  var newDirs: seq[LedgerEntry]
  for d, res in dirsFor:
    let st = probe.dirStat(d)
    newDirs.add(LedgerEntry(class: lcDir, path: d, mode: st.mode,
      owner: st.owner, resource: res))
    result.changed.add("+ dir " & d & " (created by the legacy agent)")
  # Parents first, each before the first entry it holds: removal and
  # uninstall take a directory only once what it holds is gone.
  newDirs.sort(proc (a, b: LedgerEntry): int = cmp(a.path.len, b.path.len))
  var ordered: seq[LedgerEntry]
  var placed = initHashSet[string]()
  for e in entries & additions:
    for nd in newDirs:
      if nd.path notin placed and e.path.startsWith(nd.path & "/"):
        ordered.add(nd)
        placed.incl(nd.path)
    ordered.add(e)
  for nd in newDirs:
    if nd.path notin placed: ordered.add(nd)
  result.ledger = Ledger(generation: l.generation, entries: ordered)

proc ledgerEntryKey*(e: LedgerEntry): string = entryKey(e)

proc migrationCandidates*(migrated, gen0: Ledger): HashSet[string] =
  ## The entries a migration adopted: in the migration generation's ledger
  ## (``migrated``), produced by a resource, and not generation 0's.
  var g0 = initHashSet[string]()
  for e in gen0.entries: g0.incl(entryKey(e))
  for e in migrated.entries:
    if e.resource.len == 0 or e.isPreBootstrapInput: continue
    if entryKey(e) in g0: continue
    result.incl(entryKey(e))

proc preBootstrapMismatch*(base: Fingerprint; gen0: Ledger): string =
  ## Why ``base`` cannot be generation 0's pre-bootstrap fingerprint, or "":
  ## it shows an object bootstrap created (a generation-0 file or unit
  ## under /etc recorded as absent before it), or an add-on root bootstrap
  ## created as present.
  let idx = indexOf(base)
  if idx.len == 0:
    return "the fingerprint has no records"
  for e in gen0.entries:
    if e.isPreBootstrapInput: continue
    case e.class
    of lcEtcFile, lcUnit, lcDropIn, lcStaticLink:
      if underEtc(e.path) and e.replaced.len == 0 and
          (fcEtc, e.path) in idx:
        return "the fingerprint records " & e.path & ", which generation " &
          "0 (" & gen0.generation & ") created: it was not taken before " &
          "bootstrap"
    of lcRoot:
      if e.collision.len == 0 and (fcAddonRoots, e.path) in idx and
          idx[(fcAddonRoots, e.path)] != "absent":
        return "the fingerprint records the add-on root " & e.path & " as " &
          idx[(fcAddonRoots, e.path)] & ", which bootstrap created: it was " &
          "not taken before bootstrap"
    else: discard
  ""
