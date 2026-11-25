## The add-on's ownership ledger.
##
## The ledger is the only answer to "does the add-on own this?". It lists
## every object an add-on generation put on the host -- the roots bootstrap
## created, every file and unit a generation applied, the links ``systemctl
## enable`` made for those units, the directories created to hold them, the
## mounts their units establish and the dpkg diversions they hold -- with
## enough recorded about each one to remove it again, to tell whether it
## changed since, and to restore what it replaced.
##
## Three consumers read it:
##
## - **removal**: an object that leaves the profile is removed only if the
##   ledger lists it and it still has the recorded digest (``observeDrift``);
## - **uninstall**: reverses every entry, in the order the add-on's
##   specification fixes;
## - **the do-no-harm gates**: ``expectedRecords`` turns a ledger into the
##   fingerprint records its objects produce, and ``expectedDelta`` turns two
##   ledgers into the exact fingerprint diff an apply between them may
##   cause. "The add-on changed only what the ledger says" is then checked
##   mechanically: ``fingerprint(after) - fingerprint(before) ==
##   expectedDelta(ledgerBefore, ledgerAfter)``.
##
## A copy of the current ledger is kept beside ``current`` in the system
## state directory, so uninstall and verify work even when the store is
## damaged.

import std/[algorithm, os, posix, sets, strutils, tables]

import ./etc_write
import ./fingerprint
import ./host_exec
import ./mutations
import ./nft_tables
import ./omarchy_hook

type
  LedgerClass* = enum
    lcRoot = "root"
      ## A directory bootstrap created as one of the add-on's own roots
      ## (``/repro``, ``/repro/store``, ``/var/lib/repro``, ``/etc/repro``,
      ## …), or took over as a pre-bootstrap input (spec §6.1: then
      ## ``collision`` is ``adopt``, ``resource`` is empty and ``replaced``
      ## holds the fingerprint value the directory had before). ``kindHint``
      ## is ``dir``, ``btrfs-dir`` or ``btrfs-subvolume``.
    lcDir = "dir"
      ## A directory an apply created to hold an object (a missing parent
      ## of a file, a ``<target>.wants`` directory).
    lcEtcFile = "etcFile"
      ## A regular file a generation wrote (always a copy in this
      ## milestone). ``replaced`` holds the pre-write value when the path
      ## existed before the add-on touched it.
    lcUnit = "unit"
      ## A unit file under ``/etc/systemd/system``.
    lcDropIn = "dropIn"
      ## A drop-in of a distribution unit,
      ## ``/etc/systemd/system/<unit>.d/50-repro-<name>.conf``; ``unit``
      ## names the unit it modifies.
    lcInstallLink = "installLink"
      ## A symlink ``systemctl enable`` created from a unit's
      ## ``[Install]`` section. ``linkTarget`` is what it points at.
    lcMount = "mount"
      ## A mount point a ``.mount`` unit of the add-on establishes.
    lcDiversion = "diversion"
      ## A local dpkg diversion. ``replaced`` holds the value of the
      ## package's file, now at ``<path>.distrib``.
    lcKey = "key"
      ## Key material bootstrap created (the recipient key pair).
    lcLateKey = "lateKey"
      ## Key material the host creates for itself AFTER generation 0: the
      ## secrets recipient key pair of a host bootstrapped with
      ## ``--defer-recipient-key`` (an image's assembly boot, spec §6.5.2),
      ## which its first real boot's re-assert generates. Content UNPINNED
      ## (every device has its own key) and absent until then; when present
      ## it must be a root-owned regular file with the entry's mode. Not a
      ## pre-bootstrap input: uninstall removes it.
    lcStorePrefix = "storePrefix"
      ## A store prefix the add-on realised into ``/repro/store``.
    lcKept = "kept"
      ## A pre-bootstrap input kept with its content UNPINNED: one of the
      ## deploy agent's own records (the sequence floor, the tick files),
      ## which the agent rewrites at every tick. Never drift, never
      ## restored from preserved bytes: uninstall captures it live before
      ## anything is removed and puts those bytes back (spec §6.1, §6.4).
      ## Always ``collision = adopt`` with no resource.
    lcStaticLink = "staticLink"
      ## The generation's static tree link, ``/etc/repro/static ->
      ## /repro/store/<...>-etc`` (spec §7.2); ``linkTarget`` is the tree.
    lcSysctl = "sysctl"
      ## A kernel parameter a generation set through a sysctl fragment:
      ## ``path`` is the key, ``value`` the value applied, ``replaced``
      ## the value observed before the add-on first set it (restored
      ## when the resource leaves the profile).
    lcAccount = "account"
      ## An account or group a sysusers fragment created: ``path`` is the
      ## fingerprint key (``user:<name>`` / ``group:<name>``), ``value``
      ## its fingerprint value. Never removed (spec §6.4): the entry stays
      ## in every later ledger so the retained account is accounted for.
    lcUnitState = "unitState"
      ## The enablement and activity a ``systemd.unitState`` requirement
      ## converged on a distribution unit the add-on does not own (``unit``
      ## names it; ``unitState`` / ``activeState`` what systemd reports,
      ## ``baseUnitState`` / ``baseActiveState`` what it reported before).
      ## A removed requirement changes nothing on the host (spec §4.1), so
      ## the entry then stays, resource-less, accounting for the state.
    lcNftTable = "nftTable"
      ## The add-on's own nftables table (``inet repro_addon_egress``, the
      ## egress observer; owner decision 2026-11-04): ``path`` is
      ## ``<family> <name>``. Created by generation 0's observer unit,
      ## removed by uninstall; no other table is ever the add-on's.
    lcRevertHold = "revertHold"
      ## A revert's persistent hold (spec §10.1, §13 decision 133),
      ## ``/etc/systemd/system/<unit>.d/zz-repro-addon-revert-hold.conf``
      ## holding exactly the revert's hold text; ``unit`` names the unit
      ## (a template's, for its instances) it keeps from starting. Not a
      ## profile resource: every ledger written while the hold is on the
      ## host records it (``resource`` is ``revert-hold``), the passing
      ## switch that removes it records it no longer, and uninstall
      ## removes it with the drop-ins (spec §6.4 step 2). The
      ## ``<unit>.d`` directory a revert created for it is an ``lcDir``
      ## entry of the same resource. Recorded so that no hold outlives the
      ## add-on and keeps an operator's own unit of that name from ever
      ## starting (issue 2026-11-14-floor-a-revert-hold-is-in-no-ledger-
      ## so-uninstall-leaves-it).
    lcNetwork = "network"
      ## A NetworkManager keyfile a `linux.networkLink` generation wrote
      ## (spec §4.5): ``path`` is
      ## ``/etc/NetworkManager/system-connections/repro-<name>.nmconnection``,
      ## a root-owned 0600 copy; ``unit`` is the link's interface name,
      ## ``value`` the connection's UUID, ``kindHint`` the link kind. Its
      ## bytes are kept under the state directory (``preserved``), so the
      ## network guard restores it without the store (§13 decision 127).
    lcGuardBinary = "guardBinary"
      ## The out-of-store copy of the static add-on ``repro`` the network
      ## guard's transient units run, ``/var/lib/repro/bin/repro`` (spec
      ## §4.5 step 1, §5.3; §13 decisions 127-129): ``sha256`` is the
      ## digest of the add-on binary it was last written from. Never drift
      ## (decision 128): every apply, recovery and revert verifies it
      ## against the store's current add-on binary and repairs it. Removed
      ## with ``/var/lib/repro`` by uninstall.
    lcOmarchyHook = "omarchyHook"
      ## Generation 0's Omarchy post-update hook in the ``omarchyAccount``'s
      ## home (spec §4.3.2; AR6): ``unit`` names the account, ``kindHint``
      ## is ``file`` (the hook: root-owned, ``mode`` 0644, ``sha256``) or
      ## ``dir`` (a ``post-update.d`` bootstrap created, owned by the
      ## account). Written, observed and removed only through
      ## ``omarchy_hook.nim`` (no link followed, every component below the
      ## home owner-checked), never by the infra drivers. A difference is
      ## drift for ``verify`` and the re-assert unit, and a note in every
      ## plan and apply (no apply rewrites the account's directory);
      ## removed by uninstall, the directory only while empty.

  LedgerEntry* = object
    class*: LedgerClass
    path*: string          ## absolute path (mount point for lcMount)
    unit*: string          ## owning unit, for unit / installLink / mount
    sha256*: string        ## content digest of a file the add-on wrote
    mode*: string          ## four octal digits
    owner*: string         ## ``uid:gid``
    linkTarget*: string    ## installLink only
    kindHint*: string      ## root only: ``dir`` / ``btrfs-subvolume``
    enabled*: bool         ## unit only: enabled from its [Install] section
    started*: bool         ## unit only: left active by the apply
    hasInstall*: bool      ## unit only: has an [Install] section at all
    replaced*: string      ## fingerprint ``etc`` value the path had before
                           ## the add-on wrote it; "" when it was absent
    resource*: string      ## infra resource address that produced it
    observation*: string   ## the package-ownership observation made at
                           ## plan time (``absent``, ``unowned``,
                           ## ``package:<pkg>``, ``conffile:<pkg>``,
                           ## ``unit:<fragmentPath>``); "" for objects
                           ## the observer does not cover
    collision*: string     ## how a collision was resolved: "" (none),
                           ## ``adopt``, ``divert``, ``dropIn``,
                           ## ``replace``, ``reconcile``, ``supersede``
                           ## (a profile resource that took over one of
                           ## generation 0's objects, spec §9). ``adopt`` with an
                           ## empty ``resource`` marks a pre-bootstrap input
                           ## bootstrap took over (spec §6.1): carried
                           ## forward by every apply, and left in place by
                           ## uninstall, which puts back only the mode and
                           ## owner it had before the add-on (§13 decision
                           ## 166; ``isPreBootstrapInput``)
    preserved*: string     ## where the pre-write bytes of an adopted,
                           ## replaced or reconciled file are kept
                           ## (``<state>/addon/preserved/<sha256>``), or ""
    unitState*: string     ## unit only: UnitFileState observed after the
                           ## apply ("" when not observed)
    activeState*: string   ## unit only: ActiveState observed after the apply
    baseUnitState*: string ## unit only: UnitFileState before the add-on
                           ## first touched the unit name ("" when none)
    baseActiveState*: string ## unit only: ActiveState before, likewise
    form*: string          ## etcFile / unit / dropIn: ``copy`` (a regular
                           ## file) or ``link`` (a symlink into the
                           ## generation's static tree, ``linkTarget`` its
                           ## target; spec §7.2); "" reads as ``copy``
    value*: string         ## sysctl: the value applied; account: the
                           ## fingerprint value of the account;
                           ## etcFile/dropIn copy of an ``fs.systemFile``:
                           ## the attributes it declares (``mode``,
                           ## ``group``, ``mode group``; spec §7.2), which
                           ## ``observeDrift`` compares with ``mode`` and
                           ## ``owner``'s gid (``declaredAttributes``);
                           ## storePrefix: its realisation digest
                           ## (``tree-v2:<hex>``, spec §10.2), the digest
                           ## store verification expects -- kept here,
                           ## outside the store, so the path cannot vouch
                           ## for itself; "" for a prefix realised before
                           ## the ledger carried one
    displaced*: string     ## where the bytes the MOST RECENT reconcile of
                           ## this object displaced are kept; ``preserved``
                           ## keeps the first-touch bytes removal restores.
                           ## "" when nothing was reconciled since

  Ledger* = object
    generation*: string
    entries*: seq[LedgerEntry]

  LedgerError* = object of CatchableError

const
  LedgerHeader* = "# repro-addon-ledger v4"
  LedgerHeaderV3* = "# repro-addon-ledger v3"
  LedgerHeaderV2* = "# repro-addon-ledger v2"
  LedgerHeaderV1* = "# repro-addon-ledger v1"
    ## Written by the A2 bootstrap (``552e2af5d6``): thirteen fields, up to
    ## ``resource``. A host bootstrapped by that release carries one.
  LedgerFields = 23
  LedgerFieldsV3 = 22
  LedgerFieldsV2 = 20
  LedgerFieldsV1 = 13
  FileClasses* = {lcEtcFile, lcUnit, lcDropIn}
    ## The classes a generation materialises as a link or a copy.

proc isLink*(e: LedgerEntry): bool =
  ## The object is a symlink into the static tree (``form = link``).
  e.class in FileClasses and e.form == "link"

const PriorCapturedBeforeTakeover* = "prior-captured-before-takeover"
  ## The ``observation`` of a root entry bootstrap took over, written since
  ## the fix of the A11 round-16 review: its ``replaced`` value was read
  ## before ``takeOverRootDir`` changed the directory, so it is the mode and
  ## owner the directory had before the add-on. A takeover entry without it
  ## was written by an earlier bootstrap, which read four of them (the
  ## ``/run/repro`` directories and the deploy agent's state directories)
  ## after the takeover (§13 decision 167).

proc isPreBootstrapInput*(e: LedgerEntry): bool =
  ## A pre-bootstrap input bootstrap took over (spec §6.1): adopted, and
  ## produced by no resource.
  e.collision == "adopt" and e.resource.len == 0

proc flag(b: bool): string = (if b: "1" else: "0")

proc render*(l: Ledger): string =
  ## Canonical text. Entries keep the order they were recorded in: removal
  ## and uninstall walk it backwards, so order is meaning, not noise.
  result = LedgerHeader & "\n"
  result.add("generation\t" & escapeField(l.generation) & "\n")
  for e in l.entries:
    let fields = [$e.class, e.path, e.unit, e.sha256, e.mode, e.owner,
                  e.linkTarget, e.kindHint, flag(e.enabled), flag(e.started),
                  flag(e.hasInstall), e.replaced, e.resource, e.observation,
                  e.collision, e.preserved, e.unitState, e.activeState,
                  e.baseUnitState, e.baseActiveState, e.form, e.value,
                  e.displaced]
    var line = ""
    for i, f in fields:
      if i > 0: line.add('\t')
      line.add(escapeField(f))
    result.add(line & "\n")

proc classFromString(s: string): LedgerClass =
  for c in LedgerClass:
    if $c == s: return c
  raise newException(LedgerError, "unknown ledger class: " & s)

proc parseLedger*(text: string): Ledger =
  ## Strict inverse of ``render``. Older versions are read too, so a host
  ## bootstrapped by an earlier release upgrades in place (the next apply
  ## writes the current version): a v1 ledger (A2's bootstrap: no
  ## observation, collision, preserved bytes or unit states -- it only
  ## ever recorded what bootstrap created, so nothing was adopted or
  ## observed), a v2 one (no ``form`` and ``value`` fields: every file it
  ## lists is a copy, which is what v2 always wrote) and a v3 one (no
  ## ``displaced``: nothing reconciled since).
  let lines = text.splitLines()
  if lines.len < 2 or lines[0] notin [LedgerHeader, LedgerHeaderV3,
                                      LedgerHeaderV2, LedgerHeaderV1]:
    raise newException(LedgerError, "not a repro-addon ledger")
  let fieldCount = if lines[0] == LedgerHeaderV1: LedgerFieldsV1
                   elif lines[0] == LedgerHeaderV2: LedgerFieldsV2
                   elif lines[0] == LedgerHeaderV3: LedgerFieldsV3
                   else: LedgerFields
  let g = lines[1].split('\t')
  if g.len != 2 or g[0] != "generation":
    raise newException(LedgerError, "ledger has no generation line")
  result.generation = unescapeField(g[1])
  for i in 2 ..< lines.len:
    if lines[i].len == 0: continue
    let f = lines[i].split('\t')
    if f.len != fieldCount:
      raise newException(LedgerError, "malformed ledger line " & $(i + 1))
    var u: seq[string]
    for x in f: u.add(unescapeField(x))
    var e = LedgerEntry(class: classFromString(u[0]), path: u[1],
      unit: u[2], sha256: u[3], mode: u[4], owner: u[5], linkTarget: u[6],
      kindHint: u[7], enabled: u[8] == "1", started: u[9] == "1",
      hasInstall: u[10] == "1", replaced: u[11], resource: u[12])
    if fieldCount >= LedgerFieldsV2:
      e.observation = u[13]
      e.collision = u[14]
      e.preserved = u[15]
      e.unitState = u[16]
      e.activeState = u[17]
      e.baseUnitState = u[18]
      e.baseActiveState = u[19]
    if fieldCount >= LedgerFieldsV3:
      e.form = u[20]
      e.value = u[21]
    if fieldCount == LedgerFields:
      e.displaced = u[22]
    result.entries.add(e)

proc readLedger*(path: string): Ledger =
  if not fileExists(path):
    raise newException(LedgerError, "no add-on ledger at " & path)
  parseLedger(readFile(path))

proc writeFileAtomic*(path, content: string; mode = 0o644) =
  ## Write to a temporary file in the same directory, fsync, then rename:
  ## a crash leaves either the old or the new file, never a torn one. The
  ## write never follows a link on the path (``etc_write``).
  writeFileNoFollow(path, content, mode)

proc writeLedger*(path: string; l: Ledger) =
  writeFileAtomic(path, l.render(), 0o600)

# ---------------------------------------------------------------------------
# Observing the objects an entry describes.
# ---------------------------------------------------------------------------

proc statOwner*(path: string): tuple[ok: bool; mode, owner: string] =
  var st: Stat
  if lstat(path.cstring, st) != 0:
    return (false, "", "")
  (true, toOct(int(st.st_mode) and 0o7777, 4), $st.st_uid & ":" & $st.st_gid)

proc readLiveSysctl*(key: string): string =
  ## The host's current value of ``key`` as the fingerprint spells it,
  ## read from the host's namespaces (``readHostSysctl``): a ``net.*`` key
  ## read from inside the apply unit's own network namespace is not the
  ## host's (spec §7.2 step 6, threat model G35). "" when unreadable.
  readHostSysctl(key)

proc declaredAttributes*(mode, group: string): string =
  ## An ``fs.systemFile`` copy's ``value``: which of ``mode`` and ``group``
  ## it declares (spec §7.2, "Copy materialisation").
  var parts: seq[string]
  if mode.len > 0: parts.add("mode")
  if group.len > 0: parts.add("group")
  parts.join(" ")

proc declaredAttributeDrift*(e: LedgerEntry): string =
  ## "" when a copy has the mode and group it declares, as the apply
  ## recorded them; otherwise what differs. An attribute it does not
  ## declare is compared by nothing: an operator's own ``chmod`` of an
  ## undeclared copy is not drift (spec §7.2, "Copy materialisation"; A13
  ## review round 17). Removal does not call it: it compares content only.
  when mutated("verify-skips-declared-attributes"):
    return ""
  if e.class notin {lcEtcFile, lcDropIn} or e.isLink: return ""
  let declared = e.value.splitWhitespace()
  if declared.len == 0: return ""
  let st = statOwner(e.path)
  if not st.ok: return ""
  var parts: seq[string]
  if "mode" in declared and st.mode != e.mode:
    parts.add("mode " & st.mode & " (declared " & e.mode & ")")
  if "group" in declared:
    let live = st.owner.split(':')
    let want = e.owner.split(':')
    if live.len != 2 or want.len != 2 or live[1] != want[1]:
      parts.add("group " & (if live.len == 2: live[1] else: st.owner) &
                " (declared " & (if want.len == 2: want[1] else: e.owner) &
                ")")
  parts.join(", ")

proc hookObjectOf*(e: LedgerEntry): OmarchyHookObject =
  ## The ``omarchy_hook`` view of an ``lcOmarchyHook`` entry.
  OmarchyHookObject(path: e.path, account: e.unit, kindHint: e.kindHint,
                    sha256: e.sha256, mode: e.mode, owner: e.owner)

proc toLedgerEntry*(o: OmarchyHookObject): LedgerEntry =
  ## The ledger entry of an object ``omarchy_hook.writeOmarchyHook`` wrote.
  LedgerEntry(class: lcOmarchyHook, path: o.path, unit: o.account,
              kindHint: o.kindHint, sha256: o.sha256, mode: o.mode,
              owner: o.owner)

proc observeDrift*(e: LedgerEntry; declared = false): string =
  ## "" when the object is exactly as the ledger recorded it, otherwise a
  ## one-line description of the difference. Used before every removal and
  ## by ``verify``. Classes whose state is not a file (mounts, diversions,
  ## store prefixes, retained accounts) are checked by their own owners and
  ## report "" here. ``declared`` (``verify``): a copy's declared mode and
  ## group are compared too (``declaredAttributeDrift``).
  if declared:
    let content = observeDrift(e)
    if content.len > 0: return content
    let attrs = declaredAttributeDrift(e)
    if attrs.len > 0:
      return attrs & ": the copy's bytes are unchanged, its declared " &
        "attributes are not"
    return ""
  case e.class
  of lcEtcFile, lcUnit, lcDropIn, lcRevertHold:
    if e.isLink:
      if not symlinkExists(e.path):
        if fileExists(e.path):
          # Something replaced the add-on's link with a file of its own:
          # drift, to be left in place, never "gone".
          return "replaced by a regular file (sha256 " &
                 sha256OfFile(e.path)[0 ..< 12] & "), ledger link to " &
                 e.linkTarget
        if dirExists(e.path):
          return "replaced by a directory, ledger link to " & e.linkTarget
        return "missing"
      let t = expandSymlink(e.path)
      if t != e.linkTarget:
        return "points at " & t & ", ledger " & e.linkTarget
      if not fileExists(e.path):
        return "dangling: " & e.linkTarget & " is unreadable (the static " &
               "tree or the store is unavailable)"
      let digest = sha256OfFile(e.path)
      if digest != e.sha256:
        return "content behind the link changed (sha256 " & digest[0 ..< 12] &
               ", ledger " & e.sha256[0 ..< min(12, e.sha256.len)] & ")"
      return ""
    if symlinkExists(e.path):
      # Someone put a link where the add-on's copy was: the link is
      # theirs, never "gone" -- removal would otherwise unlink it.
      var target = ""
      try: target = expandSymlink(e.path)
      except OSError: discard
      return "replaced by a symbolic link to " & target &
             " (ledger: a regular file)"
    if dirExists(e.path):
      return "replaced by a directory (ledger: a regular file)"
    if not fileExists(e.path):
      return "missing"
    let digest = sha256OfFile(e.path)
    if digest != e.sha256:
      return "content changed (sha256 " & digest[0 ..< 12] & ", ledger " &
             e.sha256[0 ..< min(12, e.sha256.len)] & ")"
    ""
  of lcOmarchyHook:
    observeOmarchyHook(hookObjectOf(e))
  of lcKey:
    if not fileExists(e.path) or symlinkExists(e.path):
      return "missing (or no longer a regular file)"
    let digest = sha256OfFile(e.path)
    if digest != e.sha256:
      return "content changed (sha256 " & digest[0 ..< 12] & ", ledger " &
             e.sha256[0 ..< min(12, e.sha256.len)] & ")"
    ""
  of lcStaticLink:
    if not symlinkExists(e.path):
      return "missing (or no longer a symlink)"
    let t = expandSymlink(e.path)
    if t != e.linkTarget:
      return "points at " & t & ", ledger " & e.linkTarget
    if not dirExists(e.path):
      return "dangling: the static tree " & e.linkTarget & " is unavailable"
    ""
  of lcSysctl:
    let live = readLiveSysctl(e.path)
    if live.len > 0 and live != e.value:
      return "value is " & live & ", ledger " & e.value
    ""
  of lcInstallLink:
    if not symlinkExists(e.path):
      # A file or directory put where the add-on's link was is someone
      # else's: drift, never "missing" (which removal would clean up).
      if dirExists(e.path):
        return "replaced by a directory, ledger link to " & e.linkTarget
      if fileExists(e.path):
        return "replaced by a regular file, ledger link to " & e.linkTarget
      return "missing"
    let t = expandSymlink(e.path)
    if t != e.linkTarget:
      return "points at " & t & ", ledger " & e.linkTarget
    ""
  of lcRoot, lcDir:
    if not dirExists(e.path) or symlinkExists(e.path):
      return "missing (or no longer a directory)"
    ""
  of lcKept:
    # Content unpinned by definition: the agent owns the bytes. Even a
    # missing record is not drift -- the agent may rotate its files.
    ""
  of lcLateKey:
    # Absent until the host's first real boot creates it; then only its
    # shape is the ledger's (each device has its own bytes).
    if symlinkExists(e.path) or dirExists(e.path):
      return "not a regular file"
    if not fileExists(e.path): return ""
    let st = statOwner(e.path)
    if st.mode != e.mode or st.owner != e.owner:
      return "mode " & st.mode & " owner " & st.owner & ", ledger " &
             e.mode & " " & e.owner
    ""
  of lcNftTable:
    # Through PID 1, in the host's network namespace: the units that walk
    # the ledger run with a private one (A11 audit session 2, G4).
    let l = when mutated("reassert-nft-in-own-netns"): listTableNames()
            else: listTableNames(hostNamespaces = true)
    if not l.ok: return "unreadable: " & l.why
    if e.path notin l.tables: return "missing"
    ""
  of lcNetwork:
    # A copy NetworkManager reads: a regular file, root-owned, 0600.
    if symlinkExists(e.path):
      return "replaced by a symbolic link (ledger: a regular file)"
    if dirExists(e.path):
      return "replaced by a directory (ledger: a regular file)"
    if not fileExists(e.path):
      return "missing"
    let digest = sha256OfFile(e.path)
    if digest != e.sha256:
      return "content changed (sha256 " & digest[0 ..< 12] & ", ledger " &
             e.sha256[0 ..< min(12, e.sha256.len)] & ")"
    let st = statOwner(e.path)
    if st.mode != e.mode or st.owner != e.owner:
      return "mode " & st.mode & " owner " & st.owner & ", ledger " &
             e.mode & " " & e.owner
    ""
  of lcGuardBinary:
    # Repaired, never drift (spec §13 decision 128): the guard's own
    # verification rewrites it from the store before every arm.
    ""
  of lcMount, lcDiversion, lcStorePrefix, lcAccount, lcUnitState:
    ""

# ---------------------------------------------------------------------------
# Ledger -> fingerprint expectations.
# ---------------------------------------------------------------------------

type
  ExpectedRecord* = object
    component*: FingerprintComponent
    key*: string
    value*: string          ## "*" when the add-on cannot predict it
    baseValue*: string      ## the value before the add-on, "" when absent
    anyChange*: bool        ## the record MAY change (to some value) when
                            ## the entry enters or leaves the ledger, and
                            ## is left alone otherwise: the account
                            ## database files a sysusers entry rewrites
    coupled*: bool          ## the record MAY change whenever the entry is
                            ## in either ledger: a kernel parameter the
                            ## kernel itself moves with the one the entry
                            ## sets; ``key`` may be a glob

const
  AccountDatabaseFiles* = ["/etc/passwd", "/etc/group", "/etc/shadow",
                           "/etc/gshadow", "/etc/passwd-", "/etc/group-",
                           "/etc/shadow-", "/etc/gshadow-"]
    ## What creating an account or a group may rewrite (their ``accounts``
    ## records are expected by content; these are the ``etc`` records of
    ## the files themselves and their ``-`` backups).

proc coupledSysctlKeys*(key: string): seq[string] =
  ## Kernel parameters the kernel moves together with ``key`` (globs over
  ## the fingerprint's keys). ``net.ipv4.ip_forward`` is an alias of
  ## ``net.ipv4.conf.all.forwarding``, and writing it makes
  ## ``inet_forward_change()`` set every interface's and the default
  ## ``forwarding`` and flip ``conf.all.accept_redirects`` to its
  ## negation (net/ipv4/devinet.c); IPv6's ``conf.all.forwarding`` is
  ## propagated the same way (``addrconf_forward_change()``).
  case key
  of "net.ipv4.ip_forward", "net.ipv4.conf.all.forwarding":
    @["net.ipv4.ip_forward", "net.ipv4.conf.*.forwarding",
      "net.ipv4.conf.all.accept_redirects"]
  of "net.ipv6.conf.all.forwarding":
    @["net.ipv6.conf.*.forwarding"]
  else:
    @[]

proc fileValue(e: LedgerEntry): string =
  ## The fingerprint ``etc`` value of a file-class entry: a link records
  ## its target (its mode is always 0777 and its owner root), a copy its
  ## mode, owner and content digest.
  if e.isLink: "l 0777 0:0 -> " & e.linkTarget
  else: "f " & e.mode & " " & e.owner & " sha256:" & e.sha256

proc isEtcPath(p: string): bool = p == "/etc" or p.startsWith("/etc/")

proc isLiveState(s: string): bool = s == "active" or s == "failed"
  ## The ``active-units`` component records units in these states.

proc expectedRecords*(l: Ledger): seq[ExpectedRecord] =
  ## The fingerprint records the ledger's objects account for.
  var etcFiles = initHashSet[string]()
  for e in l.entries:
    if e.class == lcEtcFile: etcFiles.incl(e.path)
  for e in l.entries:
    case e.class
    of lcRoot:
      # A root bootstrap created was absent before; one it took over had
      # the value ``replaced`` records (spec §6.1).
      if isEtcPath(e.path):
        result.add(ExpectedRecord(component: fcEtc, key: e.path,
          value: "d " & e.mode & " " & e.owner, baseValue: e.replaced))
      elif e.path in AddonRootPaths:
        result.add(ExpectedRecord(component: fcAddonRoots, key: e.path,
          value: e.kindHint & " " & e.mode & " " & e.owner,
          baseValue: (if e.replaced.len > 0: e.replaced else: "absent")))
    of lcDir:
      if isEtcPath(e.path):
        result.add(ExpectedRecord(component: fcEtc, key: e.path,
          value: "d " & e.mode & " " & e.owner))
    of lcEtcFile, lcDropIn, lcRevertHold:
      result.add(ExpectedRecord(component: fcEtc, key: e.path,
        value: fileValue(e), baseValue: e.replaced))
    of lcUnit:
      result.add(ExpectedRecord(component: fcEtc, key: e.path,
        value: fileValue(e), baseValue: e.replaced))
      # A slice (the egress observer's) is a runtime unit type the
      # fingerprint does not record (``VolatileUnitSuffixes``): its file is
      # the whole of what it accounts for.
      var volatile = false
      for suffix in VolatileUnitSuffixes:
        if e.unit.endsWith(suffix): volatile = true
      if volatile: continue
      # Unit states are what systemd reported after the apply, when the
      # apply recorded them; a ledger written without that observation
      # (generation 0 of an older binary) derives them from the flags.
      let state =
        if e.unitState.len > 0: e.unitState
        elif e.enabled: "enabled"
        elif e.hasInstall: "disabled"
        else: "static"
      result.add(ExpectedRecord(component: fcUnitFiles, key: e.unit,
        value: state, baseValue: e.baseUnitState))
      let live =
        if e.activeState.len > 0: (if isLiveState(e.activeState): e.activeState
                                   else: "")
        elif e.started: "active"
        else: ""
      let baseLive = if isLiveState(e.baseActiveState): e.baseActiveState
                     else: ""
      if live.len > 0 or baseLive.len > 0:
        result.add(ExpectedRecord(component: fcActiveUnits, key: e.unit,
          value: live, baseValue: baseLive))
    of lcInstallLink:
      result.add(ExpectedRecord(component: fcEtc, key: e.path,
        value: "l 0777 0:0 -> " & e.linkTarget))
      if parentDir(e.path) == "/etc/systemd/system":
        # An `Alias=` link is itself a unit file name: systemd lists it
        # with the state `alias` (`systemctl list-unit-files`).
        result.add(ExpectedRecord(component: fcUnitFiles,
          key: extractFilename(e.path), value: "alias"))
    of lcMount:
      result.add(ExpectedRecord(component: fcMounts, key: e.path, value: "*"))
    of lcDiversion:
      result.add(ExpectedRecord(component: fcDiversions, key: e.path,
        value: e.path & ".distrib :"))
      # The package's file moved aside...
      result.add(ExpectedRecord(component: fcEtc, key: e.path & ".distrib",
        value: e.replaced))
      # ...and, unless a generation put its own file there, the path itself
      # is gone.
      if e.path notin etcFiles:
        result.add(ExpectedRecord(component: fcEtc, key: e.path, value: "",
          baseValue: e.replaced))
    of lcStaticLink:
      result.add(ExpectedRecord(component: fcEtc, key: e.path,
        value: "l 0777 0:0 -> " & e.linkTarget))
    of lcUnitState:
      if e.unitState.len > 0 or e.baseUnitState.len > 0:
        result.add(ExpectedRecord(component: fcUnitFiles, key: e.unit,
          value: e.unitState, baseValue: e.baseUnitState))
      let live = if isLiveState(e.activeState): e.activeState else: ""
      let baseLive = if isLiveState(e.baseActiveState): e.baseActiveState
                     else: ""
      if live.len > 0 or baseLive.len > 0:
        result.add(ExpectedRecord(component: fcActiveUnits, key: e.unit,
          value: live, baseValue: baseLive))
    of lcAccount:
      result.add(ExpectedRecord(component: fcAccounts, key: e.path,
        value: e.value, baseValue: e.replaced))
      for f in AccountDatabaseFiles:
        result.add(ExpectedRecord(component: fcEtc, key: f, value: "*",
                                  anyChange: true))
    of lcOmarchyHook:
      # ``omarchy-hooks`` records every inode under the account's hook
      # directory as ``etcEntryValue`` does (spec §12.2).
      result.add(ExpectedRecord(component: fcOmarchyHooks, key: e.path,
        value: (if e.kindHint == KindDir: "d " & e.mode & " " & e.owner
                else: "f " & e.mode & " " & e.owner & " sha256:" & e.sha256)))
    of lcSysctl:
      # The fingerprint spells a key by its /proc/sys path components
      # joined with dots, whichever separator form the profile used.
      # The fields the kernel sizes from memory are not in the fingerprint
      # (``MemoryDerivedSysctlFields``), so they are not expected either.
      let fk = sysctlFingerprintKey(e.path)
      if not isMemoryDerivedSysctl(fk):
        result.add(ExpectedRecord(component: fcSysctl, key: fk,
          value: e.value, baseValue: e.replaced))
      else:
        let v = withoutMemoryDerived(fk, e.value.splitWhitespace().join(" "))
        let bv = withoutMemoryDerived(fk, e.replaced.splitWhitespace().join(" "))
        if v.keep:
          result.add(ExpectedRecord(component: fcSysctl, key: fk, value: v.value,
            baseValue: (if e.replaced.len == 0: "" else: bv.value)))
      for k in coupledSysctlKeys(sysctlFingerprintKey(e.path)):
        if k != sysctlFingerprintKey(e.path):
          result.add(ExpectedRecord(component: fcSysctl, key: k, value: "*",
                                    coupled: true))
    of lcNftTable:
      result.add(ExpectedRecord(component: fcNftables, key: e.path,
        value: "table"))
      # The table's ``log`` statement binds the kernel's packet loggers
      # (``nf_log_syslog``) to their families: ``net.netfilter.nf_log.<n>``
      # change from NONE when the table is loaded, and the binding (a module
      # load) is not undone when it is deleted.
      result.add(ExpectedRecord(component: fcSysctl,
        key: "net.netfilter.nf_log.*", value: "*", coupled: true))
    of lcNetwork:
      result.add(ExpectedRecord(component: fcEtc, key: e.path,
        value: fileValue(e), baseValue: e.replaced))
      # The link the connection creates brings its own kernel parameters
      # (``/proc/sys/net/<family>/{conf,neigh}/<link>/``), present while
      # the link exists and gone with it.
      for k in ["net.ipv4.conf." & e.unit & ".*",
                "net.ipv6.conf." & e.unit & ".*",
                "net.ipv4.neigh." & e.unit & ".*",
                "net.ipv6.neigh." & e.unit & ".*"]:
        result.add(ExpectedRecord(component: fcSysctl, key: k, value: "*",
                                  coupled: true))
    of lcKey, lcStorePrefix, lcKept, lcLateKey, lcGuardBinary:
      discard  # under /var/lib/repro and /repro: not fingerprinted

proc expectedDelta*(before, after: Ledger): seq[Expectation] =
  ## The exact fingerprint diff an apply from ``before`` to ``after`` may
  ## cause.
  ##
  ## For every record either ledger accounts for, the value it had before
  ## the apply is the ``before`` ledger's value, or -- when ``before`` did
  ## not own it -- the base's (``baseValue``); the value after is the
  ## ``after`` ledger's, or the base's again when ``after`` released it.
  ## "" means "no such record" (the path does not exist); ``addon-roots``
  ## records always exist, with ``absent`` as the value of a missing root.
  ## "*" (a value the add-on cannot predict, such as a mount's source
  ## device) matches any value.
  var a = initOrderedTable[(FingerprintComponent, string), ExpectedRecord]()
  var b = initOrderedTable[(FingerprintComponent, string), ExpectedRecord]()
  for r in expectedRecords(before): a[(r.component, r.key)] = r
  for r in expectedRecords(after): b[(r.component, r.key)] = r
  var keys: seq[(FingerprintComponent, string)]
  for k in a.keys: keys.add(k)
  for k in b.keys:
    if k notin a: keys.add(k)
  for k in keys:
    let inA = k in a
    let inB = k in b
    if (inA and a[k].coupled) or (inB and b[k].coupled):
      # Moved by the kernel with a parameter the ledger sets: allowed to
      # change, never required to.
      result.add(Expectation(op: doChanged, component: k[0], key: k[1],
                             value: "*", optional: true))
      continue
    if (inA and a[k].anyChange) or (inB and b[k].anyChange):
      # The record may be rewritten when such an entry enters or leaves
      # the ledger (an account created: the database files change to a
      # value nobody predicts), and is untouched while the entries stay.
      if inA != inB:
        result.add(Expectation(op: doChanged, component: k[0], key: k[1],
                               value: "*", optional: true))
      continue
    let base = if k in b: b[k].baseValue else: a[k].baseValue
    let fromV = if k in a: a[k].value else: base
    let toV = if k in b: b[k].value else: base
    if fromV == toV and toV != "*": continue
    if fromV == "*" and toV == "*": continue
    let comp = k[0]
    if comp == fcAddonRoots:
      result.add(Expectation(op: doChanged, component: comp, key: k[1],
                             value: toV))
    elif fromV.len == 0:
      result.add(Expectation(op: doAdded, component: comp, key: k[1],
                             value: toV))
    elif toV.len == 0:
      result.add(Expectation(op: doRemoved, component: comp, key: k[1],
                             value: fromV))
    else:
      result.add(Expectation(op: doChanged, component: comp, key: k[1],
                             value: toV))
  # ``btrfs-subvolumes`` (spec §12.2): ``/repro`` created as a subvolume
  # on a btrfs root is exactly one more subvolume, listed by its path from
  # the filesystem's top (``repro`` on a root that is the top-level
  # subvolume, ``@/repro`` under Omarchy's ``@``), whose leading part the
  # ledger cannot name: one created (or, on removal, one removed) record
  # whose path ends at the ``repro`` segment, required, with its op
  # checked; its id and parent are the kernel's (value ``*``).
  proc reproIsSubvolume(l: Ledger): bool =
    for e in l.entries:
      if e.class == lcRoot and e.path == "/repro" and
          e.kindHint == "btrfs-subvolume":
        return true
    false
  let subBefore = reproIsSubvolume(before)
  let subAfter = reproIsSubvolume(after)
  if subBefore != subAfter:
    result.add(Expectation(op: (if subAfter: doAdded else: doRemoved),
      component: fcBtrfsSubvolumes, key: "repro", value: "*",
      pathSuffix: true))
  result.sort(proc(x, y: Expectation): int =
    result = cmp(ord(x.component), ord(y.component))
    if result == 0: result = cmp(x.key, y.key))
