## The collision observer and the decision table of add-on mode.
##
## Before the add-on writes an object into a distribution's ``/etc`` it
## asks the distribution's own records who owns the target: does an
## installed package list the path (and is it a conffile), is the path
## diverted, and does a package already provide a unit of that name. Each
## answer comes from the distribution's database, never from a guess, and
## the answers decide, per object, between creating, updating, adopting
## and refusing.
##
## **The observer is a per-distribution driver.** The decision table is
## the same on every base; only the three observations differ. The dpkg
## driver here reads ``/var/lib/dpkg/info/*.list`` and ``*.conffiles``
## (``dpkg-query -S`` semantics), the diversion database
## ``/var/lib/dpkg/diversions`` (``dpkg-divert --list`` semantics) and
## unit provision through ``systemctl show``. The pacman driver (Arch and
## Omarchy, spec §4.3.1) reads package ownership from the local database's
## ``/var/lib/pacman/local/*/files`` ``%FILES%`` and unit provision the
## same way, and has no diversions; it plugs in behind the same
## ``CollisionDriver`` record, and ``detectCollisionDriver`` picks it from
## the base's os-release. It also reads each package's ``%BACKUP%``
## section: a backup file, with the MD5 pacman holds for its packaged
## version, is what ``collision = "takeOver"`` may replace (the
## ``backupTakeover`` class; ``takeover.nim`` restores it).
##
## **It runs twice.** Once at plan time, to decide and to fill the plan's
## collision report; and once more immediately before each write, as the
## apply's ``PreWriteGuard``: the same observation is taken again and a
## difference from what the plan decided on (a package installed in
## between, a link planted on the path, a changed file) refuses that
## write. Nothing is ever written on the strength of a stale observation.
##
## **Links are refused by name.** A target path with a symbolic link
## anywhere in it is refused at plan time, naming the link (threat model
## G29): the write that follows would otherwise land wherever the link
## points, outside the allowlist that checked only the path's text.
##
## Falsifying mutations (``mutations.nim``): ``observer-never-package-owned``
## answers "no package owns it" for every path, so the conffile and
## package-unit rows must go red; ``observer-checks-path-text-only``
## skips the link check, so the symlink gate must go red;
## ``booting-queued-alias-unmatched`` matches a queued start job by the
## profile's name only, so the alias row of
## ``t_addon_base_state_while_booting`` must go red.
## ``observer-ignores-backup`` reads no ``%BACKUP%`` section, so a
## ``takeOver`` of a backup file is refused as an ordinary package file.

import std/[os, posix, sets, strutils, tables]

import repro_elevation
import repro_infra/addon_diagnostics
import repro_infra/host_base
import repro_infra/profile
from repro_infra/carried_state import TemplateObservationInstance, observationInstanceOf

import ./etc_write
import ./fingerprint
import ./md5_hex
import ./host_exec
import ./mutations
import ./pacman_db
import ./static_tree

type
  PackageOwnership* = object
    package*: string      ## "" when no installed package lists the path
    conffile*: bool       ## the package declares it a conffile
    viaUcf*: bool         ## the package manages it through ``ucf`` (Debian:
                          ## registered in ``/var/lib/ucf/registry``, in no
                          ## dpkg record), the fourth ownership record
    backup*: bool         ## pacman: a backup file of the package (its
                          ## ``%BACKUP%`` section lists the path)
    backupMd5*: string    ## pacman: the MD5 ``%BACKUP%`` holds for it, the
                          ## installed package's version; "" otherwise

  DiversionRecord* = object
    present*: bool
    divertTo*: string
    package*: string      ## ":" for a local diversion

  UnitProvision* = object
    loadState*: string      ## loaded / not-found / masked / ...
    fragmentPath*: string   ## the unit file systemd loads, "" if none
    dropInPaths*: seq[string]
    unitFileState*: string  ## enabled / disabled / static / ... / ""
    activeState*: string    ## active / inactive / failed / ...
    needDaemonReload*: bool
      ## systemd's loaded definition is older than the unit's files on disk
      ## (``NeedDaemonReload``). Read fail-safe: anything but an explicit
      ## ``no`` counts as stale, because the one consumer (an adopted unit's
      ## restart decision) must restart when it cannot tell.
    names*: seq[string]
      ## Every name systemd knows the unit by: its ``Id`` (the primary
      ## name, the one ``list-jobs`` prints) and its ``Names`` (aliases
      ## such as Debian's ``sshd.service`` for ``ssh.service``). Empty when
      ## systemd did not say.

  HostBootState* = object
    ## What systemd says about the boot, read once per switch (spec §7.1,
    ## §13 decision 201).
    systemState*: string
      ## ``systemctl is-system-running``'s answer: ``initializing`` and
      ## ``starting`` mean the boot transaction still has jobs to run
      ## (systemctl(1), "is-system-running"); anything else is not a boot.
    startQueued*: HashSet[string]
      ## Units with a queued job that will start them (``systemctl
      ## list-jobs``: types ``start``, ``restart``, ``reload-or-start``).

  CollisionDriver* = ref object
    ## The per-distribution observations (spec §4.3, §4.3.1).
    name*: string
    bootState*: proc(): HostBootState {.gcsafe.}
      ## The live host's boot state; ``nil`` for a driver over a fixture
      ## tree or an image, where no boot is observed and no switch is
      ## refused for one.
    packageOwner*: proc(path: string): PackageOwnership {.gcsafe.}
    diversion*: proc(path: string): DiversionRecord {.gcsafe.}
    unitProvision*: proc(unit: string): UnitProvision {.gcsafe.}
    dropInHint*: proc(path: string): string {.gcsafe.}
      ## A drop-in directory the program behind ``path`` is known to
      ## read, or "".
    diversionTarget*: proc(path: string): string {.gcsafe.}
      ## Where this distribution's diversion of ``path`` sends the
      ## package's copy (dpkg: ``<path>.distrib``). "" on a base without
      ## diversions.
    supportsDiversions*: bool
      ## dpkg has ``dpkg-divert``; pacman does not, and the plan says so
      ## by name when the ``divert`` opt-in is asked for.
    supportsTakeOver*: bool
      ## pacman keeps a locally replaced backup file across upgrades (spec
      ## §4.3.1), so ``collision = "takeOver"`` exists there; dpkg's
      ## counterpart is the diversion, and a ``takeOver`` on a dpkg base is
      ## refused by name.
    hasBaseLayers*: bool
      ## A configuration layer above the distribution can sit on this base
      ## (Omarchy on pacman, spec §4.3.2), so ``collision =
      ## "overrideBaseLayer"`` means something here; on a dpkg base it is
      ## refused by name.

  AddonCollisionError* = object of CatchableError
    ## ``EAddOnCollision`` (``adCollision``): a refusal of the decision
    ## table that has no more specific diagnostic -- a symlink component,
    ## a foreign diversion, a diversion opt-in on a base without
    ## diversions. Its message starts with the diagnostic's name, like
    ## every add-on refusal's. It is deliberately not an ``EAddOn``: the
    ## switch undoes a fresh switch refused by an ``EAddOn`` before its
    ## flip, while a collision the before-each-write re-check finds takes
    ## the failed-switch path, and that difference is kept.

  AddonDriftError* = object of CatchableError
    ## ``EDrift``: an object the add-on does not own differs from what the
    ## profile declares (or one it owns changed since it was written).
    ## Nothing was written.

  CollisionVerdict* = enum
    cvCreate = "create"       ## absent, unowned: write it
    cvUpdate = "update"       ## the ledger owns it, digest matches
    cvNoOp = "no-op"          ## the ledger owns it and it already matches
    cvAdopt = "adopt"         ## unowned, identical (or claimed): record only
    cvDivert = "divert"       ## package-owned, diverted first (opt-in)
    cvDropIn = "drop-in"      ## package unit, changed by a drop-in (opt-in)
    cvReplace = "replace"     ## package unit, shadowed by an /etc unit (opt-in)
    cvReconcile = "reconcile" ## differing unowned bytes replaced, preserved
    cvTakeOver = "take-over"  ## a pacman backup file replaced by a copy, its
                              ## packaged bytes preserved (opt-in, Arch)

  CollisionDecision* = object
    verdict*: CollisionVerdict
    observation*: string
      ## The package-ownership observation, as the ledger records it:
      ## ``absent``, ``unowned``, ``package:<pkg>``, ``conffile:<pkg>``,
      ## ``backup:<pkg>`` (a pacman backup file), ``unit:<fragmentPath>``,
      ## ``diversion:<pkg>``.
    observedSha256*: string
      ## The target's content digest when it exists, else "".
    preWriteBytes*: string
      ## The bytes the write will replace, when the verdict preserves
      ## them (adopt, reconcile): the ledger keeps them.
    reason*: string
      ## One line for the collision report.
    acceptedOutOfBand*: bool
      ## A ledger-owned target changed out of band to exactly the desired
      ## bytes: a no-op (nothing is written), which the apply still reports
      ## (``accepted-out-of-band`` in the ledger diff), so the out-of-band
      ## write does not vanish from the record.
    takesOverUnowned*: bool
      ## An update of a file the ledger does not own: its bytes are the
      ## profile's but its mode or group is not (``attributeMismatch``).
      ## The apply keeps the bytes, sets the attributes, and takes the file
      ## over with its bytes before preserved (``preWriteBytes``).

  CollisionLine* = object
    address*: string
    target*: string
    observation*: string
    verdict*: string
    reason*: string

const
  DpkgInfoDir* = "/var/lib/dpkg/info"
  UcfRegistry* = "/var/lib/ucf/registry"
    ## ``ucf``'s registry: one ``<package> <path>`` line per file a
    ## package's maintainer scripts manage through ``ucf`` (openssh-server's
    ## ``/etc/ssh/sshd_config`` on Debian 13 and Ubuntu 24.04). Such a file
    ## is package-owned without being in any dpkg record.
  PackageUnitDirs* = ["/usr/lib/systemd/system/", "/lib/systemd/system/"]
    ## Where a package's unit lives. A ``FragmentPath`` below one of
    ## these, with no ``/etc`` unit of the same name, is the
    ## ``EAddOnUnitShadows`` row. ``/usr/local/lib/systemd/system`` is the
    ## local administrator's, not a package's: a unit there is refused
    ## with no opt-in, like a transient or generated one (see
    ## ``classifyUnit``).

type
  UnitClass* = enum
    ## Where systemd loads a unit from, as the decision table sees it.
    ucNone = "none"           ## no unit of that name is loaded
    ucEtc = "etc"             ## ``/etc/systemd/system``: the add-on's or a hand-written one
    ucPackage = "package"     ## a package unit directory
    ucMasked = "masked"       ## masked (permanently or at runtime)
    ucElsewhere = "elsewhere" ## transient (``/run/systemd/system``), generated, or local
                              ## (``/usr/local/lib``): shadowing it silently is wrong,
                              ## and no opt-in covers it

proc newAddonCollisionError*(detail: string): ref AddonCollisionError =
  ## An ``EAddOnCollision`` refusal; ``detail`` says what was refused and
  ## why (``"refusing <address>: ..."``).
  newException(AddonCollisionError, diagnosticMessage(adCollision, detail))

proc classifyUnit*(u: UnitProvision): UnitClass =
  if u.loadState.startsWith("masked"):
    return ucMasked
  if u.fragmentPath.len == 0:
    return ucNone
  if u.fragmentPath.startsWith(SystemdSystemUnitDir & "/"):
    return ucEtc
  for d in PackageUnitDirs:
    if u.fragmentPath.startsWith(d): return ucPackage
  ucElsewhere

proc isPackageUnit*(u: UnitProvision): bool =
  ## Does a package provide the unit (its fragment is under a package
  ## unit directory)?
  for d in PackageUnitDirs:
    if u.fragmentPath.startsWith(d): return true
  false

proc dropInPath*(unit, dropInName: string): string =
  ## ``/etc/systemd/system/<unit>.d/50-repro-<name>.conf`` (spec §4.1).
  let name = if dropInName.len > 0: dropInName else: "addon"
  SystemdSystemUnitDir & "/" & unit & ".d/50-repro-" & name & ".conf"

# ---------------------------------------------------------------------------
# The dpkg driver.
# ---------------------------------------------------------------------------

type
  DpkgIndex = ref object
    owner: Table[string, string]     ## path -> package
    conffiles: HashSet[string]
    ucf: Table[string, string]       ## path -> package, from ucf's registry
    loaded: bool
    stamp: string                    ## ``indexStamp`` the tables were read at

proc parseUcfRegistry*(text: string): Table[string, string] =
  ## ``<package> <path>`` lines of ``/var/lib/ucf/registry`` -> path ->
  ## package. Blank lines and lines without an absolute path are skipped.
  for line in text.splitLines():
    let f = line.splitWhitespace()
    if f.len >= 2 and f[1].len > 1 and f[1][0] == '/':
      result[f[1]] = f[0]

proc packageNameOfInfoFile(fileName: string): string =
  ## ``bash.list`` -> ``bash``; ``libc6:amd64.list`` -> ``libc6`` (the
  ## architecture qualifier names an instance, not the package).
  var n = fileName
  n = n[0 ..< n.rfind('.')]
  let colon = n.find(':')
  if colon > 0: n = n[0 ..< colon]
  n

proc statStamp(path: string): string =
  ## Inode, size, modification and status-change times of ``path``
  ## (nanoseconds), or ``absent``.
  var st: Stat
  if lstat(path.cstring, st) != 0:
    return "absent"
  $st.st_ino & ":" & $st.st_size & ":" & $int64(st.st_mtim.tv_sec) & "." &
    $st.st_mtim.tv_nsec & ":" & $int64(st.st_ctim.tv_sec) & "." & $st.st_ctim.tv_nsec

proc indexStamp*(root: string): string =
  ## What the package index depends on, cheaply: the stamp of the
  ## ``info`` directory and of ucf's registry.
  ##
  ## Why the directory's stamp covers every ``*.list`` and ``*.conffiles``
  ## file: dpkg never rewrites one of them in place. A file list is
  ## written to ``<pkg>.list-new`` and renamed over ``<pkg>.list``
  ## (dpkg's atomic-file writer), control files such as ``*.conffiles``
  ## are unpacked to ``/var/lib/dpkg/tmp.ci`` and renamed into ``info``,
  ## and a removal unlinks them -- each of which changes the directory's
  ## entries and so its modification and status-change times
  ## (rename(2), unlink(2)). ucf's ``ucfr`` replaces its registry by
  ## writing a temporary file and renaming it, which changes the
  ## registry's inode. dpkg's ``status`` file (rewritten by rename on
  ## every package state change) and the diversion database are stamped
  ## too, so a package operation is seen even where a filesystem's
  ## coarse timestamps (one-second or worse) could leave the directory's
  ## times unchanged across two renames within the same tick: the status
  ## file's inode changes with every rewrite. Known limit (spec §4.3): an
  ## in-place edit of a ``*.list`` file that changes neither its inode,
  ## its size nor any of the stamped times is not seen until the next
  ## change of one of them; dpkg never edits a list in place.
  statStamp(root / DpkgInfoDir) & "|" & statStamp(root / UcfRegistry) &
    "|" & statStamp(root / "/var/lib/dpkg/status") & "|" &
    statStamp(root / DpkgDiversionsDb)

proc loadDpkgIndex(root: string; idx: DpkgIndex) =
  ## Every installed package's file list. The lists name the paths as
  ## installed (dpkg strips nothing), so a lookup is an exact match on the
  ## path text -- which is why every target path is canonical before it
  ## gets here (``nonCanonicalPathError``).
  ##
  ## The tables are read again whenever ``indexStamp`` changed since they
  ## were read, so the observer the apply keeps for its whole run still
  ## sees a package installed between the plan and a write (the guard's
  ## per-operation freshness) without re-reading every list for every
  ## operation.
  ##
  ## A missing ``info`` directory refuses (fail closed): with no file
  ## lists every path would read as unowned, and the add-on would write
  ## over package files believing nobody owns them.
  let stamp = indexStamp(root)
  if idx.loaded and stamp == idx.stamp: return
  let dir = root / DpkgInfoDir
  if not dirExists(dir):
    raise newAddonCollisionError("the dpkg package database " &
      "is incomplete: " & dir & " does not exist, so package ownership " &
      "cannot be observed; nothing is decided without it")
  idx.owner = initTable[string, string]()
  idx.conffiles = initHashSet[string]()
  idx.ucf = initTable[string, string]()
  idx.loaded = true
  idx.stamp = stamp
  for f in walkFiles(dir / "*.list"):
    let pkg = packageNameOfInfoFile(extractFilename(f))
    for line in readFile(f).splitLines():
      if line.len > 1 and line[0] == '/':
        idx.owner[line] = pkg
  for f in walkFiles(dir / "*.conffiles"):
    for raw in readFile(f).splitLines():
      # A conffile line is the path, optionally preceded by a flag such as
      # ``remove-on-upgrade`` (dpkg >= 1.20) or followed by ``obsolete``.
      for tok in raw.splitWhitespace():
        if tok.len > 1 and tok[0] == '/':
          idx.conffiles.incl(tok)
          break
  let registry = root / UcfRegistry
  if fileExists(registry):
    idx.ucf = parseUcfRegistry(readFile(registry))

const AcceptedOutOfBandReason* = "owned by the ledger, changed out of " &
  "band to the profile's content; recorded as it is"

proc parseSystemctlShow*(text: string): Table[string, string] =
  ## ``Key=Value`` lines of ``systemctl show``.
  for line in text.splitLines():
    let eq = line.find('=')
    if eq > 0:
      result[line[0 ..< eq]] = line[eq + 1 .. ^1]

proc unitProvisionFromShow*(text: string): UnitProvision =
  let kv = parseSystemctlShow(text)
  result.loadState = kv.getOrDefault("LoadState")
  result.fragmentPath = kv.getOrDefault("FragmentPath")
  for p in kv.getOrDefault("DropInPaths").splitWhitespace():
    result.dropInPaths.add(p)
  result.unitFileState = kv.getOrDefault("UnitFileState")
  result.activeState = kv.getOrDefault("ActiveState")
  result.needDaemonReload = kv.getOrDefault("NeedDaemonReload") != "no"
  for n in (kv.getOrDefault("Id") & " " & kv.getOrDefault("Names")).
      splitWhitespace():
    if n notin result.names: result.names.add(n)

proc isBooting*(b: HostBootState): bool =
  ## The host is still booting: systemd's boot transaction has jobs left
  ## (``initializing``: before the default target's transaction is queued;
  ## ``starting``: while its jobs run). §13 decision 201.
  b.systemState in ["initializing", "starting"]

proc startQueuedFromListJobs*(text: string): HashSet[string] =
  ## The units ``systemctl list-jobs --no-legend --plain --full`` lists
  ## with a job that will start them. Each line is ``JOB UNIT TYPE
  ## STATE``; the job types are systemd's ``job_type_to_string`` names
  ## (``start``, ``verify-active``, ``stop``, ``reload``,
  ## ``reload-or-start``, ``restart``, ``try-restart``, ``try-reload``,
  ## ``nop``). A ``restart`` of an inactive unit starts it; ``try-*`` and
  ## ``verify-active`` never start anything.
  for line in text.splitLines():
    let f = line.splitWhitespace()
    if f.len < 4: continue
    if f[2] in ["start", "restart", "reload-or-start"]:
      result.incl(f[1])

proc startQueuedFor*(boot: HostBootState; name: string;
                     u: UnitProvision): bool =
  ## Whether the boot has a queued job that will start the unit a profile
  ## names ``name``, observed as ``u``. ``list-jobs`` prints a unit by its
  ## primary name (``Id``), which a profile may not use: an alias (Debian's
  ## ``sshd.service`` for ``ssh.service``) has a job queued under the name
  ## it aliases, so every name systemd knows the unit by is matched
  ## (§13 decision 201).
  if name in boot.startQueued: return true
  when not mutated("booting-queued-alias-unmatched"):
    for n in u.names:
      if n in boot.startQueued: return true
  false

proc readHostBootState*(): HostBootState =
  ## The live host's ``HostBootState``. Fails closed: if systemd cannot be
  ## asked, the switch cannot tell a boot from a settled host, and the
  ## observation of every unit would fail the same way
  ## (``readUnitProvision``).
  var r: HostToolResult
  try:
    # is-system-running exits non-zero for every state but ``running``;
    # its answer is the first line either way.
    r = runSystemctl(["is-system-running"])
  except HostToolMissing as e:
    raise newAddonCollisionError("cannot ask systemd whether the host is " &
      "still booting: " & e.msg)
  result.systemState = r.output.strip().splitLines()[0].strip()
  if result.systemState.len == 0:
    raise newAddonCollisionError("cannot ask systemd whether the host is " &
      "still booting: systemctl is-system-running printed nothing (exit " &
      $r.exitCode & ")")
  if result.isBooting:
    let j = runSystemctl(["list-jobs", "--no-legend", "--plain", "--full"])
    if j.exitCode != 0:
      raise newAddonCollisionError("cannot list systemd's queued jobs: " &
        "systemctl list-jobs exited " & $j.exitCode & ": " & j.output.strip())
    result.startQueued = startQueuedFromListJobs(j.output)

proc recordedBaseActiveState*(u: UnitProvision; startQueued, counting: bool):
    string =
  ## The ``ActiveState`` a switch records as the base's (``baseActiveState``,
  ## spec §4.2), which a hand-back re-asserts: it restarts a unit recorded
  ## ``active`` and stops one recorded otherwise that is running then
  ## (``restoreUnitState``).
  ##
  ## - ``reloading`` is a running unit reloading its configuration: it is
  ##   recorded ``active`` (systemd's ``UNIT_RELOADING`` is an active
  ##   state, ``UNIT_IS_ACTIVE_OR_RELOADING``).
  ## - With ``counting`` (``--accept-booting``, or a recovery while the
  ##   host boots), a unit that is starting (``activating``) or has a queued
  ##   start job (``startQueued``) is recorded ``active``: the boot is about
  ##   to run it, so a hand-back must not stop it (§13 decision 201).
  ## - Anything else as systemd reported it.
  if u.activeState == "reloading": return "active"
  when not mutated("booting-queued-recorded-inactive"):
    if counting and (u.activeState == "activating" or startQueued):
      return "active"
  u.activeState

const TemplateProbeInstance* = TemplateObservationInstance
  ## The instance a template is observed through (``readUnitProvision``).

proc templateObservationName*(unit: string): string =
  ## ``unit`` itself, or for a template ``foo@.service`` its probe instance
  ## ``foo@repro-addon-observe.service``.
  when mutated("template-observed-by-name"):
    # Falsifying build: the template shown by its own name, which systemd
    # refuses -- no floored template can be applied (finding 4's vector
    # never reaches the switch, so nothing about it is tested).
    return unit
  # The one rule, shared with the carried-state live check.
  observationInstanceOf(unit)

proc readUnitProvision*(unit: string): UnitProvision =
  ## ``systemctl show`` for one unit. Fails closed: a missing systemctl,
  ## a non-zero exit (no bus, systemd not answering) or an answer without
  ## ``LoadState`` raises ``AddonCollisionError`` instead of reading as
  ## "no unit of that name" -- which the decision table would take for
  ## permission to create an /etc unit over whatever really provides it.
  ## (A unit that does not exist is not an error: systemctl answers 0
  ## with ``LoadState=not-found``.)
  ##
  ## A template (``foo@.service``) cannot be shown: systemctl refuses the
  ## name ("neither a valid invocation ID nor unit name"). It is observed
  ## through an instance nothing else names (``TemplateProbeInstance``),
  ## which systemd loads from the template's own fragment, with the
  ## template's drop-ins and its mask: what provides the template is what
  ## provides that instance.
  var r: HostToolResult
  try:
    r = runSystemctl(["show", "-p",
      "LoadState,FragmentPath,DropInPaths,UnitFileState,ActiveState," &
        "NeedDaemonReload,Id,Names",
      "--", templateObservationName(unit)])
  except HostToolMissing as e:
    raise newAddonCollisionError("cannot observe unit " & unit &
      ": " & e.msg)
  if r.exitCode != 0:
    raise newAddonCollisionError("cannot observe unit " & unit &
      ": systemctl show exited " & $r.exitCode & ": " & r.output.strip())
  result = unitProvisionFromShow(r.output)
  if result.loadState.len == 0:
    raise newAddonCollisionError("cannot observe unit " & unit &
      ": systemctl show reported no LoadState: " & r.output.strip())

proc installCommonObservations(d: CollisionDriver; rootDir: string;
    unitProvision: proc(unit: string): UnitProvision {.gcsafe.}) =
  ## The observations every driver makes the same way (spec §4.3.1 item 3):
  ## unit provision through ``systemctl show`` (or the test's replacement)
  ## and the drop-in directory hint; and, in the falsifying build, the
  ## package provenance of units removed as it is for paths.
  if unitProvision != nil:
    d.unitProvision = unitProvision
  else:
    d.unitProvision = proc(unit: string): UnitProvision =
      readUnitProvision(unit)
    # Only the live host boots: a fixture tree's driver observes no boot.
    if rootDir == "/":
      d.bootState = proc(): HostBootState = readHostBootState()
  when mutated("observer-never-package-owned"):
    # FALSIFYING MUTATION: no package provenance at all -- a unit a package
    # provides is reported as provided by nobody.
    let real = d.unitProvision
    d.unitProvision = proc(unit: string): UnitProvision =
      var u = real(unit)
      if isPackageUnit(u):
        u.fragmentPath = ""
        u.loadState = "not-found"
      u
  d.dropInHint = proc(path: string): string =
    # Programs that read a `.d` directory beside their file (sshd's
    # `Include /etc/ssh/sshd_config.d/*.conf`, sudoers, ...) ship it.
    if dirExists(path & ".d"): path & ".d/" else: ""

proc newDpkgDriver*(root = "/"; unitProvision: proc(unit: string):
                    UnitProvision {.gcsafe.} = nil): CollisionDriver =
  ## The Debian/Ubuntu observer. ``root`` relocates the dpkg database for
  ## tests over a fixture tree; ``unitProvision`` replaces the
  ## ``systemctl`` query there (the build host has no guest's systemd).
  let idx = DpkgIndex()
  let rootDir = root
  result = CollisionDriver(name: "dpkg", supportsDiversions: true)
  result.packageOwner = proc(path: string): PackageOwnership =
    when mutated("observer-never-package-owned"):
      return PackageOwnership()
    else:
      loadDpkgIndex(rootDir, idx)
      if path in idx.owner:
        PackageOwnership(package: idx.owner[path],
                         conffile: path in idx.conffiles)
      elif path in idx.ucf:
        PackageOwnership(package: idx.ucf[path], conffile: true, viaUcf: true)
      else:
        PackageOwnership()
  result.diversion = proc(path: string): DiversionRecord =
    let db = rootDir / DpkgDiversionsDb
    if not fileExists(db): return DiversionRecord()
    let d = readDpkgDiversion(readFile(db), path)
    DiversionRecord(present: d.present, divertTo: d.divertTo, package: d.package)
  result.diversionTarget = proc(path: string): string =
    dpkgDiversionTarget(path)
  installCommonObservations(result, rootDir, unitProvision)

# ---------------------------------------------------------------------------
# The pacman driver (spec §4.3.1).
# ---------------------------------------------------------------------------

type
  PacmanIndex = ref object
    owner: Table[string, string]     ## absolute path -> package
    backup: Table[string, string]    ## absolute path -> packaged MD5
    loaded: bool
    stamp: string

proc pacmanIndexStamp*(root: string): string =
  ## What the pacman index depends on: the local database directory (an
  ## install, an upgrade or a removal adds or removes a package directory)
  ## and every package's ``files`` entry. libalpm writes an entry in place
  ## (``_alpm_local_db_write``), so a reinstall of the same version changes
  ## no directory: each entry's own inode, size and times are stamped too.
  result = statStamp(root / PacmanLocalDir)
  for d in pacmanPackageDirs(root):
    result.add("|" & statStamp(d / "files"))

proc loadPacmanIndex(root: string; idx: PacmanIndex) =
  ## Every installed package's ``%FILES%``, re-read whenever
  ## ``pacmanIndexStamp`` changed (the per-operation freshness the dpkg
  ## driver has). Fails closed: a database with no ``ALPM_DB_VERSION``, no
  ## package, or an entry without a name or a files list would read paths
  ## as unowned that a package owns.
  let stamp = pacmanIndexStamp(root)
  if idx.loaded and stamp == idx.stamp: return
  let dir = root / PacmanLocalDir
  if not pacmanDbPresent(root):
    raise newException(AddonCollisionError, "the pacman package database " &
      "is incomplete: " & dir / PacmanDbVersionFile & " does not exist, " &
      "so package ownership cannot be observed; nothing is decided without it")
  let pkgs = pacmanInstalledPackages(root)
  if pkgs.len == 0:
    raise newException(AddonCollisionError, "the pacman package database " &
      dir & " lists no installed package; package ownership cannot be " &
      "observed")
  var owner = initTable[string, string]()
  var backup = initTable[string, string]()
  for p in pkgs:
    if p.name.len == 0:
      raise newException(AddonCollisionError, "the pacman package " &
        "database entry " & p.dir & " has no desc or no %NAME% (a package " &
        "being installed, or a damaged entry); package ownership cannot be " &
        "observed while it is so")
    if not fileExists(p.dir / "files"):
      raise newException(AddonCollisionError, "the pacman package " &
        "database entry " & p.dir & " has no files list")
    let entry = readFile(p.dir / "files")
    for path in pacmanFilesPaths(entry):
      # Relative to pacman's root, which is ``root``.
      owner[if root == "/" or root.len == 0: path else: root & path] = p.name
    var backups: seq[PacmanBackupFile]
    try: backups = pacmanBackupFiles(entry)
    except ValueError as e:
      raise newException(AddonCollisionError, "the pacman package " &
        "database entry " & p.dir & " has a damaged %BACKUP% section (" &
        e.msg & "); whether a file is a backup file cannot be observed")
    for b in backups:
      backup[if root == "/" or root.len == 0: b.path else: root & b.path] = b.md5
  idx.owner = owner
  idx.backup = backup
  idx.loaded = true
  idx.stamp = stamp

proc newPacmanDriver*(root = "/"; unitProvision: proc(unit: string):
                      UnitProvision {.gcsafe.} = nil): CollisionDriver =
  ## The Arch observer (spec §4.3.1 items 1 and 3): package ownership from
  ## the local database's ``%FILES%``, unit provision through ``systemctl
  ## show`` as on Debian, and no diversions (item 2: pacman has none, so
  ## ``supportsDiversions`` is false and the decision table refuses a
  ## ``divert`` opt-in by name). ``root`` and ``unitProvision`` as for
  ## ``newDpkgDriver``.
  let idx = PacmanIndex()
  let rootDir = root
  result = CollisionDriver(name: "pacman", supportsDiversions: false,
                           supportsTakeOver: true, hasBaseLayers: true)
  result.packageOwner = proc(path: string): PackageOwnership =
    when mutated("observer-never-package-owned"):
      return PackageOwnership()
    else:
      loadPacmanIndex(rootDir, idx)
      result = PackageOwnership(package: idx.owner.getOrDefault(path))
      # A backup file is one a package both lists and backs up: a
      # ``%BACKUP%`` line for a path no ``%FILES%`` names is not pacman's
      # and is ignored.
      if result.package.len > 0 and path in idx.backup:
        when not mutated("observer-ignores-backup"):
          result.backup = true
          result.backupMd5 = idx.backup[path]
  result.diversion = proc(path: string): DiversionRecord =
    DiversionRecord()
  result.diversionTarget = proc(path: string): string = ""
  installCommonObservations(result, rootDir, unitProvision)

proc distributionFamily(root: string): string =
  ## ``arch``, ``debian`` or "" from ``root``'s os-release(5) ``ID`` and
  ## ``ID_LIKE`` (Omarchy is ``ID=omarchy``, ``ID_LIKE=arch``), read by
  ## ``repro_infra/host_base`` as ``pacman_db.isArchFamilyRoot`` reads it.
  let b = observeHostBaseAt(root)
  if b.isArchFamily(): "arch"
  elif b.isDebianFamily(): "debian"
  else: ""

proc detectCollisionDriver*(root = "/"): CollisionDriver =
  ## The driver for the host's distribution: pacman on an Arch-family base
  ## (os-release), else dpkg where its database is. The family decides
  ## first because either database can exist on the other base (Debian
  ## packages pacman, the AUR packages dpkg). A status file without the
  ## ``info`` directory, and an Arch base without a pacman database, are
  ## damaged databases, refused rather than read as "nothing is owned".
  if distributionFamily(root) == "arch":
    if not pacmanDbPresent(root):
      raise newException(AddonCollisionError, "the base is Arch-family " &
        "but has no pacman package database (" & root / PacmanLocalDir /
        PacmanDbVersionFile & " does not exist); package ownership cannot " &
        "be observed")
    return newPacmanDriver(root)
  if fileExists(root / "/var/lib/dpkg/status"):
    if not dirExists(root / DpkgInfoDir):
      raise newAddonCollisionError("the dpkg package database " &
        "is incomplete: " & root / DpkgInfoDir & " does not exist")
    return newDpkgDriver(root)
  raise newAddOnUnsupportedBase("unknown",
    "no package database the collision observer can read (dpkg at " &
    "/var/lib/dpkg/status on a Debian-family base, pacman at " &
    PacmanLocalDir & " on an Arch-family base)")

# ---------------------------------------------------------------------------
# Observing one target.
# ---------------------------------------------------------------------------

type
  TargetKind* = enum
    tkFile, tkUnit, tkDiversion

  TargetObservation* = object
    ## Everything the decision table looks at for one target path.
    path*: string
    linkComponent*: string     ## a symlink on the path, or ""
    ownLink*: bool             ## the leaf is the add-on's own link into
                               ## the static tree (`/etc/X ->
                               ## /etc/repro/static/X`, spec §7.2): not a
                               ## foreign link, and observed through it
    exists*: bool
    isRegular*: bool
    sha256*: string            ## of the file, when a regular file
    etcValue*: string          ## the fingerprint ``etc`` value, "" if absent
    ownership*: PackageOwnership
    diversion*: DiversionRecord
    unit*: UnitProvision       ## units only
    mode*: string              ## the leaf's permission bits (four octal
                               ## digits), ``link`` for a link, "" if absent
    group*: string             ## the leaf's group name (``#<gid>`` when it
                               ## has none), ``link`` for a link, "" if absent

proc observeTarget*(d: CollisionDriver; path: string;
                    unit = ""): TargetObservation =
  ## Read-only. ``unit`` names the systemd unit a ``tkUnit`` target is.
  result.path = path
  when not mutated("observer-checks-path-text-only"):
    result.linkComponent = symlinkComponent(path)
  # The add-on's own materialisation of this very path is not a foreign
  # link: a leaf link whose target is exactly `/etc/repro/static/<rel>`
  # is the previous generation's link-form object, read through (its
  # content is what the consumer sees) and never refused. Any other
  # target, or a link on a parent component, stays a refusal.
  if result.linkComponent == path and
      isStaticLinkTarget(path, readLinkNoFollow(path)):
    result.linkComponent = ""
    result.ownLink = true
  if result.ownLink:
    result.exists = true
    if fileExists(path):
      result.isRegular = true
      result.sha256 = sha256OfFile(path)
  elif symlinkExists(path):
    result.exists = true
  elif fileExists(path):
    result.exists = true
    result.isRegular = true
    result.sha256 = sha256OfFile(path)
  elif dirExists(path):
    result.exists = true
  if result.exists:
    result.etcValue = etcEntryValue(path)
    # The mode and group an `fs.systemFile` may declare are compared
    # against these (``attributeMismatch``); a link reads as `link`.
    var st: Stat
    if lstat(path.cstring, st) == 0:
      if S_ISLNK(st.st_mode):
        result.mode = "link"
        result.group = "link"
      else:
        result.mode = toOct(int(st.st_mode) and 0o7777, 4)
        let g = getgrgid(st.st_gid)
        result.group = if g != nil and g.gr_name != nil: $g.gr_name
                       else: "#" & $int(st.st_gid)
  result.ownership = d.packageOwner(path)
  result.diversion = d.diversion(path)
  if unit.len > 0:
    result.unit = d.unitProvision(unit)

proc packageOfObservation*(observation: string): string =
  ## The package an ownership observation names (``package:``,
  ## ``conffile:``, ``backup:``, ``ucf:``, ``diversion:``), or "".
  for pfx in ["package:", "conffile:", "backup:", "ucf:", "diversion:"]:
    if observation.startsWith(pfx): return observation[pfx.len .. ^1]
  ""

proc observationText*(o: TargetObservation; kind: TargetKind): string =
  ## The ledger's one-word summary of who owns the target.
  if o.diversion.present and o.diversion.package != ":":
    return "diversion:" & o.diversion.package
  if o.ownership.package.len > 0:
    return (if o.ownership.viaUcf: "ucf:"
            elif o.ownership.conffile: "conffile:"
            elif o.ownership.backup: "backup:"
            else: "package:") & o.ownership.package
  if kind == tkUnit and o.unit.fragmentPath.len > 0 and
      not o.unit.fragmentPath.startsWith(SystemdSystemUnitDir & "/"):
    return "unit:" & o.unit.fragmentPath
  if o.exists: "unowned" else: "absent"

# ---------------------------------------------------------------------------
# The decision table (spec §4.3).
# ---------------------------------------------------------------------------

type
  DecisionInputs* = object
    address*: string
    kind*: TargetKind
    unit*: string              ## tkUnit: the unit name
    desiredSha256*: string     ## digest of the bytes the profile wants
    desiredContent*: string    ## the bytes themselves (for preservation)
    ledgerSha256*: string      ## the current ledger's digest, "" if unowned
    ledgerOwns*: bool
    ledgerObservation*: string ## the ledger entry's plan-time ownership
                               ## observation (``absent``, ``conffile:<pkg>``,
                               ## ...), "" if unowned
    ledgerOwnsDiversion*: bool ## the ledger lists a diversion of the path
    collision*: string         ## the resource's opt-in, "" for none
    divertedByProfile*: bool   ## a `linux.dpkgDiversion` of the path is declared
    reconcileDrift*: bool
    adopt*: bool               ## `repro system adopt` named this address
    desiredMode*: string       ## an `fs.systemFile`'s declared `mode`, ""
    desiredGroup*: string      ## an `fs.systemFile`'s declared `group`, ""
    stanza*: proc (bytes: string): string {.closure.}
      ## The resource as the profile would declare it with ``bytes`` as
      ## its content (an ``fs.systemFile``), for a refusal to print; nil
      ## where there is none.

proc refuseLink(o: TargetObservation; address: string) =
  if o.linkComponent.len > 0:
    raise newAddonCollisionError("refusing " & address & ": " &
      o.linkComponent & " is a symbolic link on the target path " & o.path &
      "; the add-on never writes through a link (threat model G29)")

proc refuseForeignDiversion(o: TargetObservation; address: string;
                            ownedByLedger: bool) =
  ## Someone else's diversion of the path: no opt-in exists. A diversion
  ## the ledger does not list is someone else's whatever its target is
  ## called -- a local diversion to ``<path>.distrib`` made by hand is not
  ## the add-on's because it spells its name the way the add-on would.
  if not o.diversion.present or ownedByLedger: return
  raise newAddonCollisionError("refusing " & address & ": " &
    o.path & " is already diverted to " & o.diversion.divertTo & " by " &
    (if o.diversion.package == ":": "a local diversion the ledger does not list"
     else: "package " & o.diversion.package) &
    "; an existing diversion by someone else has no opt-in")

proc refuseUcfDivert(d: CollisionDriver; o: TargetObservation;
                     address: string) =
  ## A file a package manages through ucf cannot be diverted (owner
  ## decision 2026-10-30). ucf follows dpkg's diversions but keys its own
  ## records by the original path, so on the package's next upgrade it
  ## cannot tell the diverted copy is unmodified and withholds the new
  ## maintainer version as `<path>.distrib.ucf-dist`; undoing that on
  ## removal would mean writing ucf's private state (its hashfile and
  ## cache), which the add-on does not do. The plan refuses instead and
  ## names what does work: the program's drop-in directory when it reads
  ## one.
  if not o.ownership.viaUcf: return
  let hint = d.dropInHint(o.path)
  raise newAddonCollisionError("refusing " & address & ": " &
    o.path & " is managed by package " & o.ownership.package &
    " through ucf (/var/lib/ucf/registry), and a ucf-managed file cannot " &
    "be diverted: ucf would withhold the package's next version of it " &
    "and the add-on does not write ucf's records to undo that. " &
    (if hint.len > 0: "Put the change in a drop-in under " & hint & " instead."
     else: "Change it through a drop-in or configuration directory the " &
           "program reads, or leave it to the package."))

proc attributeMismatch*(o: TargetObservation; inp: DecisionInputs): string =
  ## "" when the file at the target has the mode and group the resource
  ## declares (or it declares neither); otherwise what differs, e.g.
  ## `mode 0644 (declared 0640)`. Such a file is not as declared even when
  ## its bytes are: the apply changes its attributes, so the decision says
  ## so (an update), never a silent chmod under `adopt` or `no-op`
  ## (System-Profile-And-Infra-Apply.md, `fs.systemFile`, amended
  ## 2026-11-16).
  var parts: seq[string]
  if inp.desiredMode.len > 0 and o.mode != inp.desiredMode:
    parts.add("mode " & o.mode & " (declared " & inp.desiredMode & ")")
  if inp.desiredGroup.len > 0 and o.group != inp.desiredGroup:
    parts.add("group " & o.group & " (declared " & inp.desiredGroup & ")")
  parts.join(", ")
const DivertUnavailableOnArch* = "`divert` is unavailable on Arch"
  ## The phrase spec §4.3.1 item 2 and §8.4 have the refusal name.

proc refuseOptInForBase*(d: CollisionDriver; address, collision: string;
                         field = "fs.systemFile.collision") =
  ## An opt-in the base cannot honour, refused by name before anything is
  ## observed (spec §4.3.1, §4.3.2, §8.4): ``divert`` on a base without
  ## diversions (pacman: "`divert` is unavailable on Arch"), ``takeOver``
  ## on a base whose package manager would not keep a locally replaced
  ## file (dpkg, whose counterpart is the diversion), and
  ## ``overrideBaseLayer`` -- a file's or a unit's (``field``) -- on a base
  ## no configuration layer sits on (dpkg).
  if collision == "divert" and not d.supportsDiversions:
    raise newAddOnOutOfScope("fs.systemFile.collision", "", address,
      DivertUnavailableOnArch & ": pacman has no diversions (no " &
      "`dpkg-divert`); a backup file is taken over with " &
      "`collision = \"takeOver\"`, and any other package file has no opt-in " &
      "(spec §4.3.1)")
  if collision == "takeOver" and not d.supportsTakeOver:
    raise newAddOnOutOfScope("fs.systemFile.collision", "", address,
      "`takeOver` is for pacman backup files (Arch); on the " & d.name &
      " base a package-owned file is replaced through `collision = " &
      "\"divert\"` (spec §4.3, §4.3.1)")
  if collision == OverrideBaseLayerCollision and not d.hasBaseLayers:
    raise newAddOnOutOfScope(field, "", address,
      "`overrideBaseLayer` acknowledges a path or unit a configuration " &
      "layer above the distribution writes, and the only such layer the " &
      "add-on observes is Omarchy, on Arch (spec §4.3.2); the " & d.name &
      " base has none to override")

proc md5OfFile*(path: string): string =
  ## Lower-case hex MD5 of ``path``'s bytes: the kind of digest pacman's
  ## ``%BACKUP%`` holds for a backup file's packaged version.
  md5Hex(readFile(path))

proc decidePacmanPackageFile(d: CollisionDriver; o: TargetObservation;
                             inp: DecisionInputs): CollisionDecision =
  ## The package-owned rows on a pacman base (spec §4.3.1). A backup file
  ## may be taken over with ``collision = "takeOver"``: pacman then keeps
  ## the add-on's copy on upgrade (writing ``<path>.pacnew`` when its own
  ## version changes) and moves it to ``<path>.pacsave`` on removal. Any
  ## other package file is overwritten by its package's next upgrade, so it
  ## has no opt-in. A backup file pacman reports ``[modified]`` (its bytes
  ## differ from the ``%BACKUP%`` MD5) or ``[missing]`` is refused for
  ## ``takeOver`` too (§13 decisions 99 and 108): the bytes the ledger
  ## would preserve would not be the packaged version, so no removal could
  ## put back a file pacman recognises.
  result.observation = observationText(o, tkFile)
  result.observedSha256 = o.sha256
  let pkg = o.ownership.package
  if not o.ownership.backup:
    raise newAddOnPackageOwnedOnArch(o.path, pkg, d.dropInHint(o.path),
      "it is not a backup file of the package (no %BACKUP% entry), so " &
      "pacman overwrites it on every upgrade of " & pkg & " and it has no " &
      "opt-in" & (if inp.collision == "takeOver":
                    "; `collision = \"takeOver\"` applies only to a backup file"
                  else: ""))
  if inp.collision != "takeOver":
    raise newAddOnPackageOwnedOnArch(o.path, pkg, d.dropInHint(o.path),
      "it is a backup file of the package; declare `collision = " &
      "\"takeOver\"` on the resource to replace it with the add-on's copy " &
      "(pacman then keeps that copy and writes its own versions beside it " &
      "as " & o.path & ".pacnew)")
  if o.ownership.backupMd5.len == 0:
    # pacman lists it as a backup file but recorded no packaged digest
    # (``pacman_db.PacmanNoDigest``): no packaged version can be named, so
    # no removal could ever restore one.
    raise newAddOnPackageOwnedOnArch(o.path, pkg, d.dropInHint(o.path),
      "it is a backup file for which pacman's database records no packaged " &
      "MD5 (" & PacmanNoDigest & "), so no removal could restore a version " &
      "pacman recognises; it has no opt-in")
  if not o.exists:
    raise newAddOnPackageOwnedOnArch(o.path, pkg, "",
      "it is a backup file pacman reports [missing] (absent from disk), so " &
      "the packaged bytes a removal would restore are not there to " &
      "preserve; reinstall " & pkg & " (or restore the file) first " &
      "(spec §4.3.1, §13 decision 108)")
  let md5 = md5OfFile(o.path)
  if md5 != o.ownership.backupMd5:
    raise newAddOnPackageOwnedOnArch(o.path, pkg, "",
      "it is a backup file pacman reports [modified]: its MD5 " & md5 &
      " differs from the packaged " & o.ownership.backupMd5 &
      " %BACKUP% holds, so the bytes the ledger would preserve are a " &
      "local edit, not the packaged version; restore the packaged file " &
      "(or take the edit into the profile) first (spec §4.3.1, §13 " &
      "decision 99)")
  result.verdict = cvTakeOver
  result.preWriteBytes = readFile(o.path)
  result.reason = "backup file of package " & pkg & " (packaged MD5 " &
    md5 & "); taken over by opt-in: the add-on writes a copy and the " &
    "ledger keeps the packaged bytes"

proc decideFile(d: CollisionDriver; o: TargetObservation;
                inp: DecisionInputs): CollisionDecision =
  ## The file rows of the table, shared by ``etcFile`` targets and the
  ## drop-in file a ``collision = dropIn`` unit becomes.
  result.observation = observationText(o, tkFile)
  result.observedSha256 = o.sha256
  refuseLink(o, inp.address)
  refuseForeignDiversion(o, inp.address, inp.ledgerOwnsDiversion)
  let ownDangling = o.exists and not o.isRegular and o.ownLink and
    inp.ledgerOwns
  if o.exists and not o.isRegular and not ownDangling:
    raise newAddonCollisionError("refusing " & inp.address &
      ": " & o.path & " exists and is not a regular file")
  # Row 2: the ledger owns it -- unless a package came to own the path
  # since (spec §4.3, §7.6, §7.8): that is a package-owned path, refused by
  # name until the operator resolves it, never absorbed by rewriting the
  # ledger's observation to the package's name. Removing the resource
  # hands the path back to the package (``handback.nim``).
  if inp.ledgerOwns and o.ownership.package.len > 0 and
      packageOfObservation(inp.ledgerObservation) != o.ownership.package:
    when not mutated("package-owner-absorbed"):
      var e = newAddOnPackageOwned(o.path, o.ownership.package,
                                   o.ownership.conffile, d.dropInHint(o.path))
      if inp.ledgerObservation.startsWith("backup:"):
        # A taken-over backup file is never handed back (spec §4.3.1): its
        # removal restores the version the new owner's %BACKUP% names.
        e.msg.add(" -- package " & o.ownership.package & " now owns this " &
          "backup file, which the add-on took over from " &
          packageOfObservation(inp.ledgerObservation) & " (" & inp.address &
          "). Removing the resource restores the version " &
          o.ownership.package & "'s %BACKUP% names (its .pacnew, by " &
          "pacman's rule); declare it again with `collision = " &
          "\"takeOver\"` afterwards if the add-on should still own its " &
          "content")
      else:
        e.msg.add(" -- package " & o.ownership.package & " came to own this " &
          "ledger path after the add-on took it (" & inp.address &
          "). Remove the resource to hand the path back to the package, " &
          "then declare it again with " &
          (if d.supportsDiversions: "`collision = \"divert\"`"
           else: "`collision = \"takeOver\"` (a backup file only)") &
          " if the add-on should still own its content")
      raise e
  let attrs = if o.exists and o.isRegular: attributeMismatch(o, inp) else: ""
  if ownDangling:
    # The add-on's own link (exactly `/etc/X -> /etc/repro/static/X`) of a
    # path the ledger owns, dangling: the static tree was flipped to one
    # without the file -- what a failed link-to-copy switch leaves for its
    # revert, and what the revert of a copy-to-link switch finds. It is the add-on's own
    # object; it is materialised again (a link the reverted tree resolves,
    # or a copy renamed over exactly this link), never refused as a
    # foreign non-file.
    result.verdict = cvUpdate
    result.reason = "the add-on's own link, dangling after the static " &
      "tree was flipped; materialised again"
    return
  if inp.ledgerOwns:
    if o.exists and o.sha256 == inp.ledgerSha256:
      if o.sha256 == inp.desiredSha256 and attrs.len > 0:
        result.verdict = cvUpdate
        result.reason = "owned by the ledger, bytes as declared; " & attrs &
          ": the apply sets the declared mode and group"
        return
      result.verdict = (if o.sha256 == inp.desiredSha256: cvNoOp else: cvUpdate)
      result.reason = "owned by the ledger, digest matches"
      return
    if not o.exists:
      result.verdict = cvCreate
      result.reason = "owned by the ledger but missing; recreated"
      return
    if o.sha256 == inp.desiredSha256:
      # Changed out of band to exactly what this apply wants (a writer
      # outside the switch applied the same profile: the deploy agent
      # before it applied through the switch, §9 "Migration"). Nothing
      # conflicts and nothing is written; the ledger records the bytes.
      # (Unless its mode or group is not the declared one: then the apply
      # changes those, and says so.)
      result.verdict = (if attrs.len > 0: cvUpdate else: cvNoOp)
      result.acceptedOutOfBand = true
      result.reason = AcceptedOutOfBandReason &
        (if attrs.len > 0: "; " & attrs & ": the apply sets the declared " &
           "mode and group" else: "")
      return
    if inp.adopt and not mutated("owned-drift-not-adoptable"):
      when mutated("adopt-without-profile"):
        # FALSIFYING MUTATION: decision 50's first amendment -- the current
        # bytes become the ledger's while the profile still declares the
        # old ones, so the next switch writes the old bytes back.
        result.verdict = cvAdopt
        result.preWriteBytes = readFile(o.path)
        result.reason = "owned by the ledger, changed out of band, claimed " &
          "again by `repro system adopt`: its current bytes become the ledger's"
        return
      else:
        # Owned, changed out of band, and named by `repro system adopt`
        # while the profile declares other bytes (§13 decision 61, decided
        # 2026-11-07 by the owner): refused. The profile is the source of
        # truth: once it declares the edited bytes, the adopt (and any
        # switch) accepts them (the branch above), and no later switch
        # writes the old bytes back over the edit. The refusal prints the
        # resource to put in the profile.
        let current = readFile(o.path)
        let ready = if inp.stanza != nil: inp.stanza(current) else: ""
        raise newException(AddonDriftError, "EDrift: " & o.path & " (" &
          inp.address & ") changed out of band (sha256 " &
          o.sha256[0 ..< 12] & "), and the profile still declares other " &
          "bytes (sha256 " & inp.desiredSha256[0 ..< min(12,
          inp.desiredSha256.len)] & "); `repro system adopt` keeps an edit " &
          "only once the profile declares it (spec §13 decision 61). " &
          (if ready.len > 0:
             "Replace the resource in the profile with:\n" & ready & "\n" &
             "then run `repro system adopt " & inp.address & "` again"
           else:
             "Declare the file's current bytes in the profile, then run " &
             "`repro system adopt " & inp.address & "` again") &
          "; or replace the file with the profile's bytes with " &
          "--reconcile-drift")
    if inp.reconcileDrift:
      result.verdict = cvReconcile
      result.preWriteBytes = readFile(o.path)
      result.reason = "owned by the ledger but changed out of band; " &
        "--reconcile-drift replaces it and preserves the current bytes"
      return
    # A package that unpacked its own file over the add-on's names
    # itself here (spec §7.6: "the next plan shows actionable drift with
    # the package named").
    let byPackage =
      if o.ownership.package.len > 0: "; package " & o.ownership.package &
        " now ships this path" & (if o.ownership.conffile: " (conffile)"
                                  else: "")
      else: ""
    raise newException(AddonDriftError, "EDrift: " & o.path &
      " (" & inp.address & ") is owned by the ledger but its content " &
      "changed out of band" & byPackage & " (sha256 " & o.sha256[0 ..< 12] & ", ledger " &
      inp.ledgerSha256[0 ..< min(12, inp.ledgerSha256.len)] & "); " &
      "review it, then either keep the edit by declaring its bytes in the " &
      "profile and running `repro system adopt " &
      inp.address & " --profile <file>` (the ledger records the current " &
      "bytes; spec §13 decision 61) or re-run with --reconcile-drift to replace it with the " &
      "profile's (the current bytes are kept in the ledger)")
  # Package-owned rows.
  if o.ownership.package.len > 0:
    if d.supportsTakeOver:
      return decidePacmanPackageFile(d, o, inp)
    let optIn = inp.collision == "divert" or inp.divertedByProfile
    if not optIn:
      raise newAddOnPackageOwned(o.path, o.ownership.package,
                                 o.ownership.conffile, d.dropInHint(o.path))
    if not d.supportsDiversions:
      raise newAddonCollisionError("refusing " & inp.address &
        ": " & o.path & " is owned by package " & o.ownership.package &
        " and the " & d.name & " base has no diversions; `collision = " &
        "\"divert\"` is unavailable here")
    refuseUcfDivert(d, o, inp.address)
    result.verdict = cvDivert
    result.reason = "owned by package " & o.ownership.package &
      (if o.ownership.conffile: " (conffile)" else: "") &
      "; diverted to " & d.diversionTarget(o.path) & " by opt-in"
    return
  # Unowned rows.
  if not o.exists:
    result.verdict = cvCreate
    result.reason = "absent, no package owns it"
    return
  if o.sha256 == inp.desiredSha256:
    if attrs.len > 0:
      # The bytes are the profile's, the mode or group is not: an update
      # that keeps the bytes and changes the attributes. The bytes before
      # are preserved (``preWriteBytes``), as for an adoption, so removing
      # the resource gives back the file as it was.
      result.verdict = cvUpdate
      result.takesOverUnowned = true
      result.preWriteBytes = readFile(o.path)
      result.reason = "present, unowned, bytes identical to the profile; " &
        attrs & ": updated in place, the bytes kept and the declared mode " &
        "and group set (the file before is preserved)"
      return
    result.verdict = cvAdopt
    result.preWriteBytes = readFile(o.path)
    result.reason = "present, unowned, identical to the profile: adopted " &
      "without writing"
    return
  if inp.adopt:
    result.verdict = cvAdopt
    result.preWriteBytes = readFile(o.path)
    result.reason = "present, unowned, claimed by `repro system adopt`: " &
      "its current bytes become the add-on's" &
      (if attrs.len > 0: "; " & attrs & ": the apply sets the declared " &
         "mode and group" else: "")
    return
  if inp.reconcileDrift:
    result.verdict = cvReconcile
    result.preWriteBytes = readFile(o.path)
    result.reason = "present, unowned, differs; --reconcile-drift replaces " &
      "it and preserves the current bytes"
    return
  raise newException(AddonDriftError, "EDrift: " & o.path & " (" &
    inp.address & ") exists, no package owns it and the ledger does not " &
    "list it, and its content differs from the profile (sha256 " &
    o.sha256[0 ..< 12] & "); `repro system adopt " & inp.address &
    "` claims it as it is, or --reconcile-drift replaces it and keeps " &
    "the old bytes in the ledger")

proc decide*(d: CollisionDriver; inp: DecisionInputs;
             path: string): tuple[decision: CollisionDecision,
                                  observed: TargetObservation] =
  ## Observe ``path`` for the resource ``inp`` describes and decide. Raises
  ## a typed refusal; nothing is written by this proc or on its account.
  case inp.kind
  of tkFile:
    refuseOptInForBase(d, inp.address, inp.collision)
    let o = observeTarget(d, path)
    (decideFile(d, o, inp), o)
  of tkDiversion:
    let o = observeTarget(d, path)
    var dec = CollisionDecision(observation: observationText(o, tkFile),
                                observedSha256: o.sha256)
    refuseLink(o, inp.address)
    refuseForeignDiversion(o, inp.address, inp.ledgerOwns)
    if not d.supportsDiversions:
      raise newAddonCollisionError("refusing " & inp.address &
        ": the " & d.name & " base has no diversions")
    if o.ownership.package.len == 0:
      raise newAddonCollisionError("refusing " & inp.address &
        ": no installed package owns " & path & "; a diversion is only " &
        "for a package-owned path (declare the file as an fs.systemFile)")
    refuseUcfDivert(d, o, inp.address)
    if o.diversion.present:
      # Only reachable when the ledger owns it (a foreign one was refused).
      dec.verdict = cvNoOp
      dec.reason = "the add-on's diversion to " & o.diversion.divertTo
    else:
      dec.verdict = cvCreate
      dec.reason = "owned by package " & o.ownership.package & "; diverted"
    (dec, o)
  of tkUnit:
    let o = observeTarget(d, path, inp.unit)
    var dec = CollisionDecision(observation: observationText(o, tkUnit),
                                observedSha256: o.sha256)
    refuseLink(o, inp.address)
    # Someone else's diversion of the /etc unit path refuses it whether or
    # not a file is there now (a diversion of an absent path is still
    # dpkg's promise to put the package's file elsewhere).
    refuseForeignDiversion(o, inp.address, inp.ledgerOwnsDiversion)
    if o.ownership.package.len > 0:
      raise newAddOnPackageOwned(o.path, o.ownership.package,
                                 o.ownership.conffile, "")
    let cls = classifyUnit(o.unit)
    let packageUnit = cls == ucPackage
    case cls
    of ucMasked:
      raise newAddonCollisionError("refusing " & inp.address &
        ": " & inp.unit & " is masked (" & o.unit.loadState &
        "); the add-on does not write over a mask")
    of ucElsewhere:
      raise newAddonCollisionError("refusing " & inp.address &
        ": " & inp.unit & " is loaded from " & o.unit.fragmentPath &
        ", a transient, generated or local unit outside the package and " &
        "/etc directories; an /etc unit would shadow it silently and no " &
        "opt-in covers that")
    else:
      discard
    if inp.collision == "dropIn":
      # The unit itself is not written; the drop-in file is decided by
      # the file rows. Here: what the drop-in modifies, which must exist.
      if cls == ucNone:
        raise newAddonCollisionError("refusing " & inp.address &
          ": nothing provides " & inp.unit & ", so a drop-in has nothing " &
          "to modify; declare the unit itself")
      dec.verdict = cvDropIn
      dec.reason =
        if packageUnit: "package unit at " & o.unit.fragmentPath &
          "; changed by a drop-in"
        else: "unit at " & o.unit.fragmentPath & "; changed by a drop-in"
      return (dec, o)
    if o.exists:
      # An /etc unit of that name exists: the file rows apply to it.
      var fileInp = inp
      fileInp.kind = tkFile
      var fdec = decideFile(d, o, fileInp)
      fdec.observation = dec.observation
      if inp.collision == "replace" and packageUnit and
          fdec.verdict in {cvCreate, cvUpdate, cvNoOp, cvAdopt, cvReconcile}:
        fdec.reason.add("; shadows the package unit at " & o.unit.fragmentPath)
      return (fdec, o)
    if packageUnit:
      if inp.collision != "replace":
        raise newAddOnUnitShadows(inp.unit, o.unit.fragmentPath)
      dec.verdict = cvReplace
      dec.reason = "package unit at " & o.unit.fragmentPath &
        "; shadowed by an /etc unit by opt-in"
      return (dec, o)
    dec.verdict = cvCreate
    dec.reason = "absent, no package provides the unit"
    (dec, o)

proc renderCollisionReport*(lines: seq[CollisionLine]): string =
  ## The plan's collision report (spec §7.1): one line per target with
  ## the observation that justifies its verdict.
  if lines.len == 0:
    return "collision report: no targets\n"
  result = "collision report:\n"
  for l in lines:
    result.add("  " & l.verdict & "\t" & l.target & "\t" & l.observation &
               "\t" & l.address & "\n    " & l.reason & "\n")

# ---------------------------------------------------------------------------
# The before-each-write re-check.
# ---------------------------------------------------------------------------

proc diversionText*(d: DiversionRecord): string =
  ## A diversion as the guard compares it: "" when there is none, else
  ## ``<diverted to> <by>`` (``:`` for a local diversion).
  if d.present: d.divertTo & " " & d.package else: ""

type
  PlannedTarget* = object
    ## What the plan decided for one privileged operation, kept so the
    ## guard can compare. An operation may carry more than one: a drop-in
    ## also carries the unit it modifies.
    address*: string
    path*: string
    kind*: TargetKind
    unit*: string
    observation*: string
    observedSha256*: string
    desiredSha256*: string
      ## What the switch's flip (step 3, between the plan and this
      ## guard) legitimately puts behind the add-on's own link.
    verdict*: CollisionVerdict
    diversion*: string
      ## ``diversionText`` of the path at plan time. The ledger's
      ## observation text leaves a local diversion out (the add-on's own
      ## diversion must not change how the file it fills is recorded), so
      ## the guard compares the diversion itself: a local diversion made
      ## by hand between the plan and the write is a change like any other.
    unitClass*: UnitClass
      ## tkUnit: where systemd loaded the unit from at plan time; a unit
      ## masked, or moved to a transient or package fragment, since then
      ## refuses the write (a drop-in's unit included).
    replay*: bool
      ## The plan is an interrupted switch's, replayed (spec §7.7): the
      ## switch may already have written this target before it stopped.
    replacesOwnLink*: bool
      ## The previous generation materialised this resource as the
      ## add-on's own link (``/etc/X -> /etc/repro/static/X``, recorded in
      ## the ledger as a link for this resource) and this one writes a
      ## copy (an ``fs.systemFile`` that came to declare ``form = "copy"``,
      ## ``mode`` or ``group``; ReproOS-Add-On-Mode §7.2 step 5). Step 3's
      ## flip leaves that link dangling (the new tree does not carry the
      ## file), so the guard judges it by the plan's observation of it, not
      ## by what the new tree resolves it to (``preWriteRefusal``).

proc plannedTarget*(address: string; inp: DecisionInputs; path: string;
                    dec: CollisionDecision; o: TargetObservation):
    PlannedTarget =
  ## The guard's record of one decision.
  PlannedTarget(address: address, path: path, kind: inp.kind,
    unit: inp.unit, observation: dec.observation,
    observedSha256: dec.observedSha256, desiredSha256: inp.desiredSha256,
    verdict: dec.verdict, diversion: diversionText(o.diversion),
    unitClass: (if inp.kind == tkUnit: classifyUnit(o.unit) else: ucNone))

proc preWriteRefusal*(d: CollisionDriver; t: PlannedTarget): string =
  ## Re-observe ``t`` and return the reason to refuse the write, or "".
  ## The plan's decision stands only while the host still matches what
  ## it was decided on.
  let o = observeTarget(d, t.path, t.unit)
  if o.linkComponent.len > 0:
    return "refusing " & t.address & " at write time: " & o.linkComponent &
      " is now a symbolic link on " & t.path
  let kind = if t.kind == tkDiversion: tkFile else: t.kind
  if t.replay and t.kind != tkDiversion and o.exists and
      o.sha256 == t.desiredSha256 and o.ownership.package.len == 0 and
      not o.diversion.present:
    # The interrupted switch already wrote exactly the planned bytes here
    # (a copy, or the add-on's own link reading through the new tree), on
    # a path no package claims: its own work, not a change under the plan.
    return ""
  let obsNow = observationText(o, kind)
  if obsNow != t.observation:
    return "refusing " & t.address & " at write time: the ownership " &
      "observation changed since the plan (" & t.observation & " -> " &
      obsNow & ")"
  if t.kind == tkUnit:
    let cls = classifyUnit(o.unit)
    if cls != t.unitClass:
      return "refusing " & t.address & " at write time: " & t.unit &
        " is now " & $cls & " (" & o.unit.loadState & ", " &
        (if o.unit.fragmentPath.len > 0: o.unit.fragmentPath else: "no fragment") &
        "), planned " & $t.unitClass
  # The diversion of the path. The one change the plan itself makes is
  # the add-on's own diversion that a `divert` verdict depends on: the
  # diversion operation ran first (the file depends on it) and moved the
  # package's copy to the diversion target, so the path is now absent.
  var expectedSha = t.observedSha256
  let divNow = diversionText(o.diversion)
  if divNow != t.diversion:
    let ownDiversionAppeared = t.verdict == cvDivert and
      t.diversion.len == 0 and o.diversion.package == ":" and
      o.diversion.divertTo == d.diversionTarget(t.path)
    if not ownDiversionAppeared:
      return "refusing " & t.address & " at write time: the diversion of " &
        t.path & " changed since the plan (" &
        (if t.diversion.len > 0: t.diversion else: "none") & " -> " &
        (if divNow.len > 0: divNow else: "none") & ")"
    expectedSha = ""
  elif t.verdict == cvDivert and t.diversion.len == 0:
    return "refusing " & t.address & " at write time: the diversion the " &
      "plan decided for " & t.path & " is not in place"
  if o.ownLink and o.sha256 == t.desiredSha256:
    # The static tree was flipped after the plan: the add-on's own link
    # now shows the planned bytes. That is the switch, not a change.
    return ""
  if o.ownLink and t.replacesOwnLink:
    # Exactly the add-on's own link, which the plan observed (with the
    # previous tree's bytes behind it) and decided to replace with a copy.
    # The flip has since pointed `/etc/repro/static` at a tree without the
    # file, so it may dangle: what it resolves to now is the switch's own
    # doing, not a change under the plan. The copy is renamed over exactly
    # this link (`AddOnMaterialisation.replacingLinkTo`); any other link
    # was refused above (``linkComponent``, threat model G29).
    return ""
  if o.sha256 != expectedSha:
    return "refusing " & t.address & " at write time: " & t.path &
      " changed since the plan (sha256 " &
      (if o.sha256.len > 0: o.sha256[0 ..< 12] else: "absent") & ", planned " &
      (if expectedSha.len > 0: expectedSha[0 ..< 12] else: "absent") & ")"
  ""

type
  DriverFactory* = proc(): CollisionDriver {.gcsafe.}
    ## The observer the guard uses for an operation. The dpkg driver
    ## re-reads its package index whenever the database changed since it
    ## was read (``indexStamp``), so one driver kept for the whole apply
    ## still sees a package installed between the plan and the write; a
    ## factory may hand out that one driver.

  DestroyCheck* = proc(op: PrivilegedOperation): string {.gcsafe.}
    ## Re-observe what a destroy would remove, immediately before it is
    ## dispatched: "" to let it go, or why the object must be left as it
    ## is (it changed since the plan decided to remove it).

proc isDestroy*(op: PrivilegedOperation): bool =
  ## The destroy direction of the kinds an add-on generation carries.
  case op.kind
  of pokFsSystemFile: op.sfDestroy
  of pokSystemdSystemUnit: op.suDestroy
  of pokLinuxDpkgDiversion: op.ddDestroy
  of pokSystemdSystemDropIn: op.diDestroy
  of pokLinuxSysctl: op.sysctlDestroy
  of pokLinuxTmpfilesRule: op.tmpfilesDestroy
  of pokLinuxSysusersEntry: op.seDestroy
  else: false

proc makePreWriteGuard*(newDriver: DriverFactory;
                        targets: seq[PlannedTarget];
                        destroyCheck: DestroyCheck = nil): PreWriteGuard =
  ## The apply's ``PreWriteGuard`` over the plan's targets. Every
  ## operation of an add-on apply was decided on at plan time; one the
  ## plan did not decide on is refused, never let through. A destroy is
  ## not a plan target: ``destroyCheck`` re-observes the object it would
  ## remove, and an object changed since the plan is left in place
  ## (answered with ``PreWriteKeepPrefix``: drift, not a failure; spec
  ## §4.2 rule 1). With no ``destroyCheck`` a destroy is let through.
  var byAddress = initTable[string, seq[PlannedTarget]]()
  for t in targets: byAddress.mgetOrPut(t.address, @[]).add(t)
  result = proc(op: PrivilegedOperation): string =
    if isDestroy(op):
      if destroyCheck == nil: return ""
      let why = destroyCheck(op)
      return (if why.len > 0: PreWriteKeepPrefix & why else: "")
    if op.address notin byAddress:
      return "refusing " & op.address & ": the plan decided nothing about " &
        "it, so it cannot be written"
    let d = newDriver()
    for t in byAddress[op.address]:
      let why = preWriteRefusal(d, t)
      if why.len > 0: return why
    ""
