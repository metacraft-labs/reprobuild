## The generation's static tree and the switch's recoverable state.
##
## Each add-on generation materialises its link-form objects as one store
## object, a tree mirroring the managed ``/etc`` paths
## (``<tree>/systemd/system/foo.service`` for ``/etc/systemd/system/
## foo.service``). ``/etc/repro/static`` is a symlink to the current
## generation's tree, and every link-form object on the host is a link
## ``/etc/X -> /etc/repro/static/X``; so replacing the one link
## ``/etc/repro/static`` is the switch for all of them at once, in one
## ``rename(2)`` (ReproOS Add-On Mode §7.2 step 3). The tree is
## content-addressed: two generations with the same link-form objects
## share it, and a flip to the same tree is a no-op.
##
## The **pending marker** is the switch's crash record (§7.2: "written
## before step 2 and removed at step 9"). It names the generation being
## left, the tree being switched to and the one being left, the step the
## switch reached, and the units step 2 stopped, so the re-assert unit
## (milestone A5) can finish or undo an interrupted switch from it. It is
## rewritten atomically at every step boundary; a host that reboots
## mid-switch finds exactly the last step completed.

import std/[algorithm, os, posix, strutils, tables, times]

import repro_core
import repro_local_store/store
from repro_dsl_stdlib/packages/apt_closure import
  adoptLegacyAptClosurePrefixes, adoptUnverifiedPrefix, LegacyAptAdoption,
  LegacyAptPrefix
from repro_infra/apply_lock import currentBootId, processAlive
from repro_infra/start_holds import writeHoldFile

import ./etc_write
import ./fingerprint
import ./generation0
import ./guard_lock
import ./ledger
import ./mutations
import ./seams
import ./store_custody
import ./store_root

type
  StaticTreeError* = object of CatchableError

  StaticFile* = object
    ## One link-form object of a generation: its ``/etc`` path and bytes.
    path*: string          ## absolute, below /etc
    content*: string

  SwitchStep* = enum
    ## The nine steps of the switch (spec §7.2), in order. The pending
    ## marker records the last one COMPLETED.
    ssNone = "0-none"
    ssRealise = "1-realise"
    ssPreStop = "2-pre-stop"
    ssFlip = "3-flip"
    ssReconcileLinks = "4-reconcile-links"
    ssCopies = "5-copies"
    ssFragmentTools = "6-fragment-tools"
    ssStart = "7-start"
    ssConfirm = "8-confirm"
    ssCommit = "9-commit"

  PendingMarker* = object
    fromGeneration*: string   ## `current` when the switch began
    planId*: string           ## the infra plan being applied
    newStatic*: string        ## the tree being switched to
    previousStatic*: string   ## the tree `/etc/repro/static` pointed at
    step*: SwitchStep         ## the last step completed
    status*: string           ## in-progress | failed
    stopped*: seq[string]     ## units step 2 stopped (and may need restarting
                              ## by a recovery that undoes the switch).
                              ## Each is recorded BEFORE it is stopped, so a
                              ## crash or a refusal in the middle of step 2
                              ## never leaves a stopped unit unrecorded.
    disabled*: seq[string]    ## units step 2 disabled, recorded the same way
    detail*: string           ## why it failed, when it did
    attempt*: string          ## the generation id the infra apply allocated
                              ## for this switch (known from step 4 on); the
                              ## switch committed iff `current` names it
    purpose*: string          ## apply | revert | rollback | replay: what
                              ## started this switch
    revertOf*: string         ## a revert: the failed attempt's generation id
                              ## ("" when it failed before it had one)
    revertReason*: string     ## a revert: why the attempt failed
    ownerPid*: int            ## the process running the switch: the one
                              ## that wrote the marker last (stamped by
                              ## `writePendingMarker`); 0 for a marker an
                              ## older build wrote
    ownerBoot*: string        ## the kernel boot id when it was written
    rootSnapshot*: string     ## the key of the root snapshot this attempt
                              ## took (``root_snapshot``, spec §7.2); ""
                              ## when it took none. The attempt owns it
                              ## while the marker is present; a replay
                              ## carries it forward
    revertSnapshot*: string   ## a revert: the key of the snapshot the
                              ## attempt it reverts took, which the actor
                              ## completing the revert deletes (§13
                              ## decision 105)
    # The network guard (spec §4.5 step 4; §13 decisions 87, 102-110,
    # 116-129). Set only for a switch that adds, changes or removes a
    # `network` object, and carried by the revert that undoes it. The
    # guard fields move only forward -- armed, then disarmed (and the
    # commit) or reverting / fired (and the revert) -- and only through
    # `transitionGuard` / `recordGuardTimer`, under the guard lock;
    # `writePendingMarker` keeps whatever the marker on disk says of them.
    guard*: string            ## "" (no guard) | armed | disarmed |
                              ## reverting | fired
    guardAttempt*: string     ## the attempt id (32 hex digits) the guard's
                              ## timers were armed for
    guardTimer*: string       ## the attempt's current timer unit (the
                              ## original, a successor or a fresh one)
    guardReason*: string      ## reverting / fired: why
    guardPrevious*: string    ## the generation a revert goes back to
    guardBoot*: string        ## the kernel boot id when the guard was armed
    guardTimeout*: int        ## networkGuard.timeout, seconds
    guardStartRealtime*: int64 ## CLOCK_REALTIME µs when the switch began:
                              ## the guard's timeout runs from here
    guardStartMono*: int64    ## CLOCK_MONOTONIC µs, likewise
    guardWrittenRealtime*: int64 ## CLOCK_REALTIME µs once the switch has
                              ## written its last network object (and read
                              ## the guard after it): an SSH session counts
                              ## only from here; 0 until then (spec §4.5
                              ## step 3, amended 2026-11-22)
    guardWrittenMono*: int64  ## CLOCK_MONOTONIC µs, likewise (logind's
                              ## session creation time is compared with it)

const
  StaticLinkPath* = "/etc/repro/static"
  StaticTreePackage* = StaticTreePackageName
  PendingMarkerHeader* = "# repro-addon-pending v1"
  PendingRootId* = "addon-pending"
    ## The store root that holds the tree being switched to until the
    ## generation that owns it is committed and registered.
  HandBackRootId* = "addon-hand-back"
    ## The store root that holds every prefix a file on the host names
    ## outside any generation's static tree: a unit or launcher manifest on
    ## disk (``LiveReferenceDirs``), or a hand-back record the switch
    ## preserved when it relocated one from an older realiser's prefix
    ## (ReproOS Add-On Mode §5.2, §9 "Migration"). Recomputed by every
    ## ``migrateLegacyAptClosures``.

const SystemStateDir* = "/var/lib/repro/system"
  ## The add-on's state directory (``addon_apply.DefaultStateDir``).

proc preservedDir*(stateDir = SystemStateDir): string =
  ## Where the switch keeps the bytes it displaced (hand-back records,
  ## content-addressed): what a removal or a rollback restores.
  stateDir / "addon" / "preserved"

proc staticRelPath*(etcPath: string): string =
  ## ``/etc/X`` -> ``X``: the path's location in the tree.
  if not etcPath.startsWith("/etc/") or etcPath.len <= 5:
    raise newException(StaticTreeError, "not a path below /etc: " & etcPath)
  etcPath[5 .. ^1]

proc staticLinkTargetFor*(etcPath: string): string =
  ## The target of the link materialising ``etcPath``:
  ## ``/etc/repro/static/<rel>``.
  StaticLinkPath & "/" & staticRelPath(etcPath)

proc isStaticLinkTarget*(etcPath, target: string): bool =
  ## Is ``target`` exactly the link the add-on would install at
  ## ``etcPath``? (The collision observer's "this link is ours".)
  etcPath.startsWith("/etc/") and etcPath.len > 5 and
    target == staticLinkTargetFor(etcPath)

proc treeManifest*(files: seq[StaticFile]): string =
  ## The canonical description of a tree: one line per file, sorted by
  ## path, ``<rel>\t<sha256>``. Its digest is the tree's identity.
  var lines: seq[string]
  for f in files:
    lines.add(staticRelPath(f.path) & "\t" & sha256Hex(f.content))
  lines.sort()
  lines.join("\n") & "\n"

proc staticTreePath*(files: seq[StaticFile]; storeRoot = StoreRoot): string =
  ## Where the store places the tree for ``files``, named without writing so
  ## a plan can print it: the store's own answer for its id on this host
  ## (``resolvePrefixAbsolutePath``), the 40-hex name or the 16-hex name an
  ## older add-on realized this very tree under.
  let id = computeRealizationHash(StaticTreePackage, ReprobuildVersion,
    "addon-switch", "", "",
    provenanceChecksum = "tree:" & sha256Hex(treeManifest(files)))
  resolvePrefixAbsolutePath(storeRoot, StaticTreePackage, ReprobuildVersion,
                            id)

proc treeTorn(path: string; files: seq[StaticFile]): bool =
  ## The tree at ``path`` is what a crash leaves of these files: nothing
  ## but declared files (and their directories), each missing or a prefix
  ## of its planned bytes (written only in part). Anything else -- an extra
  ## entry, other bytes -- is an alteration.
  var planned = initTable[string, string]()
  for f in files: planned[staticRelPath(f.path)] = f.content
  for rel in walkDirRec(path, yieldFilter = {pcFile, pcLinkToFile,
                                              pcLinkToDir},
                        followFilter = {pcDir}, relative = true):
    if rel == ReceiptFileName: continue
    if rel notin planned or symlinkExists(path / rel): return false
    let bytes = try: readFile(path / rel) except IOError, OSError: return false
    if not planned[rel].startsWith(bytes): return false
  true

proc syncTree*(root: string; storeRoot = StoreRoot) =
  ## Make a realised tree durable: every file and directory in it, and the
  ## directories its name lives in. The store writes a prefix without
  ## syncing it (a build cache can recompute what a crash loses), but the
  ## static tree is what `/etc` reads through once the flip happens: a
  ## power cut after the flip must not bring the tree back empty.
  for path in walkDirRec(root, yieldFilter = {pcFile, pcDir}):
    fsyncPath(path)
  var d = root
  while d.len > storeRoot.len and d.startsWith(storeRoot):
    fsyncPath(d)
    d = parentDir(d)
  fsyncPath(storeRoot)

proc treeRealisingMarker*(site: CustodySite): string =
  ## The crash marker of a static-tree write: it names the tree from before
  ## its first byte is written until it is synced and recorded. Only a tree
  ## it names can have been torn by a crash (A11 review finding 5).
  site.stateDir / "addon" / "tree-realising"

proc realiseStaticTree*(files: seq[StaticFile];
                        site = custodySite(SystemStateDir)):
    tuple[path: string; prefixId: PrefixIdBytes; digest: string] =
  ## Step 1 of the switch: put the tree into the store (an existing
  ## identical tree is reused), verify every file in it against the bytes
  ## it was built from, and hold it with the ``addon-pending`` root until
  ## the generation is committed. Every file is 0644; a secret never
  ## travels this way (the ``secret`` class is tmpfs-only, §10.3).
  ##
  ## Its realisation digest is the canonical tree digest of the bytes
  ## staged here (spec §10.2), recorded in the realisation index and, by
  ## the switch, in the ledger. A tree already at the planned path that
  ## holds other bytes is:
  ##
  ## * a crash tear only when the tree-write crash marker names it (an
  ##   interrupted write of exactly that tree) and its shape is one -- every
  ##   entry a declared file, missing or a prefix of its bytes. It is
  ##   removed and written again, silently;
  ## * otherwise an alteration (a committed, synced tree a store writer
  ##   deleted from or truncated is one too): its replacement's bytes are
  ##   staged and hashed first, the altered tree is renamed aside within the
  ##   store and the replacement published at once; only once the
  ##   replacement is verified is the altered tree filed in the evidence
  ##   directory and the DET-AO-5 ``store-recovered`` record written (§13
  ##   decision 47; A11 review finding 10). A failed publish puts the altered
  ##   tree back and raises.
  let storeRoot = site.storeRoot
  if storeRoot == StoreRoot: enterWritableStoreView()
  fileLeftoverAsides(site)
  let staging = storeRoot / "tmp" / ("addon-etc-" & $getCurrentProcessId())
  removeDir(staging)
  createDir(staging)
  defer: removeDir(staging)
  for f in files:
    let dest = staging / staticRelPath(f.path)
    createDir(parentDir(dest))
    writeFile(dest, f.content)
    setFilePermissions(dest, {fpUserRead, fpUserWrite, fpGroupRead,
                              fpOthersRead})
  result.digest = storeTreeDigest(staging)
  let planned = staticTreePath(files, storeRoot)
  let marker = treeRealisingMarker(site)
  let markerNames = try: readFile(marker).strip() == planned
                    except CatchableError: false
  var aside, observed = ""
  if dirExists(planned):
    observed = storeTreeDigest(planned)
    if observed != result.digest:
      # A tear only of a write the marker names AND that never completed:
      # a tree the realisation index records was written whole and synced,
      # so whatever it lost since is an alteration, marker or not (A11
      # review round 2: a marker a crash left named a committed tree).
      let crashTear = when mutated("tree-tear-by-shape"): treeTorn(planned, files)
                      elif mutated("tree-marker-on-reuse"):
                        markerNames and treeTorn(planned, files)
                      else: markerNames and treeTorn(planned, files) and
                            planned notin readRealised(site)
      if crashTear:
        removeDir(planned)
      else:
        aside = moveAside(site, planned)
        seamPause(site.stateDir, "tree-after-move-aside")
  # The marker names a tree whose first byte this switch is about to
  # write -- only when the planned tree is not there (new, removed as a
  # tear, or moved aside). A reused tree is not being written. It is
  # removed on every path out, success or failure.
  let writing = when mutated("tree-marker-on-reuse"): true
                else: not dirExists(planned)
  if writing:
    createDir(parentDir(marker))
    writeFileAtomic(marker, planned & "\n", 0o600)
  elif markerNames and planned in readRealised(site):
    try: removeFile(marker) except OSError: discard   # stale, harmless
  var s = openStore(storeRoot)
  defer: s.close()
  try:
    let res = s.realizeDirectoryAsPrefix(staging,
      StoreReceiptHint(adapter: "addon-switch", packageName: StaticTreePackage,
        version: ReprobuildVersion,
        provenanceChecksum: "tree:" & sha256Hex(treeManifest(files))))
    result.path = res.absolutePath
    result.prefixId = res.prefixId
    if result.path != planned:
      raise newException(StaticTreeError, "store placed the static tree at " &
        result.path & ", not at the planned " & planned)
    # Verify: the bytes that will be linked are the bytes that were planned.
    for f in files:
      let at = result.path / staticRelPath(f.path)
      if not fileExists(at) or sha256OfFile(at) != sha256Hex(f.content):
        raise newException(StaticTreeError, "static tree file " & at &
          " does not carry the planned bytes")
    if storeTreeDigest(result.path) != result.digest:
      raise newException(StaticTreeError, "static tree " & result.path &
        " does not hold the bytes staged for it")
  except CatchableError:
    if aside.len > 0 and not dirExists(planned):
      # The host keeps what it ran from (quarantined), not a dangling link.
      try: moveDir(aside, planned) except CatchableError: discard
      quarantineStorePath(planned, site.quarantinePath)
    when not mutated("tree-marker-on-reuse"):
      if writing:
        try: removeFile(marker) except OSError: discard
    raise
  try:
    syncTree(result.path, storeRoot)
    recordRealised(site, result.path, result.digest)
  except CatchableError:
    when not mutated("tree-marker-on-reuse"):
      if writing:
        try: removeFile(marker) except OSError: discard
    raise
  if writing:
    try: removeFile(marker) except OSError: discard
  if aside.len > 0:
    let entry = fileEvidence(site, aside, planned, result.digest, observed,
      "holds other bytes than the plan's")
    seamPause(site.stateDir, "tree-before-record")
    recordRecovered(site, StoreObjectRef(path: planned, kind: sokStaticTree,
      referrer: "static-tree"), result.digest, observed, entry,
      "the switch's plan")
    markRecorded(entry)
  s.registerRoot(PendingRootId, rkProfile)
  s.attachPrefixToRoot(PendingRootId, result.prefixId)

proc holdOnPendingRoot*(prefixIds: openArray[PrefixIdBytes]) =
  ## Attach more of the generation's closure (its units' realised package
  ## closures) to the ``addon-pending`` root, so ``repro store gc`` can
  ## collect none of what the switch is about to run from -- before the
  ## commit, and after a crash until recovery promotes or releases it
  ## (spec §7.2 step 1: the root is registered at realise). Called after
  ## ``realiseStaticTree``, which registered the root: it is not registered
  ## again here, because re-registering replaces the root's row.
  if prefixIds.len == 0: return
  enterWritableStoreView()
  var s = openStore(StoreRoot)
  defer: s.close()
  for p in prefixIds:
    s.attachPrefixToRoot(PendingRootId, p)

proc promotePendingRoot*(generationId: string;
                         extra: openArray[PrefixIdBytes] = []) =
  ## Step 9: the committed generation's ``profile`` root takes over every
  ## prefix the ``addon-pending`` root held (the static tree and the units'
  ## closures, rooted at realise) plus ``extra`` (the prefixes its ledger
  ## names), then the pending root goes. The generation root holds all of
  ## them before the pending root lets any go, so nothing is collectable
  ## in between. Idempotent: a recovery that finishes a committed switch
  ## calls it again.
  if not dirExists(StoreRoot): return
  enterWritableStoreView()
  var s = openStore(StoreRoot)
  defer: s.close()
  var held = s.prefixesHeldByRoot(PendingRootId)
  for p in extra: held.add(p)
  let rootId = RootIdPrefix & generationId
  var exists = false
  for r in s.listRoots():
    if r.rootId == rootId: exists = true
  if not exists:
    s.registerRoot(rootId, rkProfile)
  for p in held:
    s.attachPrefixToRoot(rootId, p)
  s.deleteRoot(PendingRootId)

proc releasePendingRoot*() =
  ## Drop the ``addon-pending`` root once the generation holds the tree.
  if not dirExists(StoreRoot): return
  enterWritableStoreView()
  var s = openStore(StoreRoot)
  defer: s.close()
  s.deleteRoot(PendingRootId)

proc closureBindings(treeRoot: string): seq[string] =
  ## The closure prefixes a generation's units bind: the source of every
  ## ``BindReadOnlyPaths=<prefix>/usr:/usr`` line in a unit file or drop-in
  ## of its static tree (``<tree>/systemd/system``), as
  ## ``aptClosureUnitDirectives`` renders them.
  let units = treeRoot / "systemd" / "system"
  if not dirExists(units): return
  for path in walkDirRec(units, yieldFilter = {pcFile},
                         followFilter = {pcDir}):
    var text = ""
    try: text = readFile(path)
    except IOError: continue
    for raw in text.splitLines():
      let line = raw.strip()
      if not line.startsWith("BindReadOnlyPaths="): continue
      for entry in line["BindReadOnlyPaths=".len .. ^1].splitWhitespace():
        let src = entry.strip(trailing = false, chars = {'-', '+'}).split(':')[0]
        if src.endsWith("/usr"):
          result.add(src[0 ..< src.len - "/usr".len])

const LiveReferenceDirs* = @["/etc/systemd/system", "/run/systemd/system",
                             "/etc/repro/bin"]
  ## Where the files are that name store prefixes the host runs from right
  ## now, whatever wrote them: unit files (`BindReadOnlyPaths=`, or an
  ## `ExecStart=` of a store binary such as generation 0's
  ## `repro-addon-reassert.service`), their drop-ins (`<unit>.d/*.conf`),
  ## transient and runtime units, and launcher manifests.

proc referenceText*(dirs: seq[string]): string =
  ## What the files in ``dirs`` say, concatenated: every regular file
  ## directly in each directory and in its ``*.d`` drop-in directories. For
  ## a symbolic link there (a unit file linked from elsewhere, maybe from
  ## the store, or a Debian alias) its link text and that text resolved
  ## against the link's directory -- read with `readlink`, never followed
  ## to the end -- and, when it leads to a file, that file's text. A link
  ## that dangles or loops names its target and nothing more: it is a
  ## common, harmless state (an alias left by a removed package), and
  ## refusing over it would stop every collection and every switch.
  ## Raises ``StaticTreeError`` only when a file that exists cannot be read
  ## (or a link's own text cannot): then nothing can say what it binds, and
  ## a collection that went ahead could take a prefix a unit runs from.
  proc fail(f, why: string) {.noreturn.} =
    raise newException(StaticTreeError, "cannot read " & f & " (" & why &
      "), so what it binds in the store cannot be held")
  proc addFile(f: string; acc: var string) =
    if symlinkExists(f):
      var target = ""
      try: target = expandSymlink(f)
      except OSError as e: fail(f, e.msg)
      acc.add(target & "\n")
      if not target.isAbsolute: target = parentDir(f) / target
      acc.add(os.normalizedPath(target) & "\n")
      # The whole chain resolved, when it resolves: a link to a link into
      # the store (/etc/systemd/system/x -> /usr/lib/.../x -> a store
      # prefix) names that prefix only at its last hop. A chain that
      # dangles or loops has no end, and names what its first hop names.
      try:
        if fileExists(f): acc.add(expandFilename(f) & "\n")
      except OSError:
        discard
      if not fileExists(f): return
    try:
      acc.add(readFile(f))
      acc.add("\n")
    except IOError, OSError:
      fail(f, getCurrentExceptionMsg())
  for d in dirs:
    if not dirExists(d): continue
    for kind, f in walkDir(d):
      case kind
      of pcFile, pcLinkToFile: addFile(f, result)
      of pcDir:
        if f.endsWith(".d"):
          for k2, g in walkDir(f):
            if k2 in {pcFile, pcLinkToFile}: addFile(g, result)
      else: discard

proc liveReferenceRefusal*(handBack: seq[string];
                           live: seq[string] = LiveReferenceDirs): string =
  ## Why the store's hold could not be computed now (``referenceText``), or
  ## "". A plan runs it, so that a plan is never clean while the switch's
  ## step 1 (which recomputes the hold) would refuse.
  try:
    discard referenceText(handBack & live)
    ""
  except StaticTreeError as e:
    e.msg

proc names(text, path: string): bool =
  ## Whether ``text`` names the prefix ``path``: followed by `/` (a bind of
  ## its `usr`, a binary in its `bin`) or by an end of the path (a line
  ## end, a space, a `:`, a quote).
  for sep in ["/", "\n", " ", ":", "\"", "'", "\t"]:
    if (path & sep) in text: return true

proc migrateLegacyAptClosures*(storeRoot = StoreRoot;
                               handBack: seq[string] = @[];
                               live: seq[string] = LiveReferenceDirs):
    LegacyAptAdoption =
  ## Adopt the apt closure prefixes a realiser before version 3 wrote (no
  ## receipt, no index row; ``adoptLegacyAptClosurePrefixes``) and root
  ## them:
  ##
  ## * each adopted closure -- its union and its members -- to every
  ##   generation root (and the pending root) whose static tree has a unit
  ##   binding it;
  ## * to ``HandBackRootId``, every indexed prefix (adopted or the store's
  ##   own; a closure with its members) that a file names, in the
  ##   ``handBack`` directories (the add-on's preserved bytes) or the
  ##   ``live`` ones (``LiveReferenceDirs``): before the first add-on switch
  ##   of an upgraded host, rpi2's 22 closure units, its tool manifests and
  ##   generation 0's reassert unit (which runs the add-on's own
  ##   `repro` from the store) are bound by no generation's static tree;
  ##   after it, a relocated service still runs from its older prefix
  ##   until it restarts, and a rollback or a removal writes the older
  ##   binding back.
  ##
  ## A file under those directories that cannot be read raises
  ## ``StaticTreeError`` before anything is adopted or released (the caller
  ## refuses its collection or recovery). An older realiser's directory
  ## that does not verify but that a file names is adopted unverified (``adoptUnverifiedPrefix``) and held, and
  ## reported (``heldUnverified``): recovery would otherwise quarantine it
  ## under the unit. The hand-back hold is recomputed from scratch on each
  ## run, so a prefix no file names any more is released and collected by
  ## the next gc. Runs under the caller's host apply lock (every add-on
  ## store writer holds it), in one store session, before anything
  ## collects. Idempotent. ``storeRoot`` is the add-on's system store;
  ## another root is for tests.
  if not dirExists(storeRoot / "prefixes"): return
  if storeRoot == StoreRoot: enterWritableStoreView()
  var s = openStore(storeRoot)
  defer: s.close()
  let refs = referenceText(handBack & live)
  result = adoptLegacyAptClosurePrefixes(s, storeRoot)
  # Directories that did not verify but that a file names: held anyway.
  var stillRefused: seq[tuple[path, reason: string]]
  for r in result.refused:
    if names(refs, r.path):
      try:
        discard adoptUnverifiedPrefix(s, storeRoot, r.path)
        result.heldUnverified.add(r)
      except CatchableError as e:
        stillRefused.add((r.path, r.reason & "; adopting it unverified " &
          "failed: " & e.msg))
    else:
      stillRefused.add(r)
  result.refused = stillRefused
  var byPath = initTable[string, seq[PrefixIdBytes]]()
  var debIds = initTable[string, PrefixIdBytes]()
  for a in result.adopted:
    if not a.closure: debIds[a.path] = a.prefixId
  for a in result.adopted:
    if a.closure:
      var ids = @[a.prefixId]
      for m in a.members:
        if m in debIds: ids.add(debIds[m])
      byPath[a.path] = ids
  s.deleteRoot(HandBackRootId)
  var held = false
  for row in s.listPrefixes():
    let path = storeRoot / row.realizedPath
    let legacy = path in byPath
    if not names(refs, path):
      continue
    if not held:
      s.registerRoot(HandBackRootId, rkProfile)
      held = true
    s.attachPrefixToRoot(HandBackRootId, row.prefixId)
    if legacy:
      for id in byPath[path]: s.attachPrefixToRoot(HandBackRootId, id)
  if byPath.len == 0: return
  for r in s.listRoots():
    if not (r.rootId.startsWith(RootIdPrefix) or r.rootId == PendingRootId):
      continue
    for held in s.prefixesHeldByRoot(r.rootId):
      let row = s.lookupPrefix(held)
      if not row.found or row.row.packageName != StaticTreePackage: continue
      for bound in closureBindings(storeRoot / row.row.realizedPath):
        if bound in byPath:
          for id in byPath[bound]:
            s.attachPrefixToRoot(r.rootId, id)

proc readStaticTarget*(): string =
  ## What ``/etc/repro/static`` points at now, "" when absent.
  if symlinkExists(StaticLinkPath): expandSymlink(StaticLinkPath) else: ""

proc flipStatic*(treePath: string) =
  ## Step 3: make ``/etc/repro/static`` point at ``treePath`` in one
  ## rename (a temporary link beside it, then ``renameat``), never through
  ## a link on the way. A flip to the tree already current is a no-op.
  if readStaticTarget() == treePath:
    return
  replaceWithLinkNoFollow(StaticLinkPath, treePath)

proc removeStaticLink*() =
  ## Uninstall: drop the static tree link.
  discard removeLeafNoFollow(StaticLinkPath)

# ---------------------------------------------------------------------------
# The pending marker.
# ---------------------------------------------------------------------------

proc pendingMarkerPath*(stateDir: string): string =
  stateDir / "addon" / "pending"

proc render*(m: PendingMarker): string =
  result = PendingMarkerHeader & "\n"
  result.add("from\t" & escapeField(m.fromGeneration) & "\n")
  result.add("plan\t" & escapeField(m.planId) & "\n")
  result.add("static\t" & escapeField(m.newStatic) & "\n")
  result.add("previous-static\t" & escapeField(m.previousStatic) & "\n")
  result.add("step\t" & $m.step & "\n")
  result.add("status\t" & escapeField(m.status) & "\n")
  result.add("stopped\t" & escapeField(m.stopped.join(" ")) & "\n")
  result.add("detail\t" & escapeField(m.detail) & "\n")
  result.add("disabled\t" & escapeField(m.disabled.join(" ")) & "\n")
  result.add("attempt\t" & escapeField(m.attempt) & "\n")
  result.add("purpose\t" & escapeField(m.purpose) & "\n")
  result.add("revert-of\t" & escapeField(m.revertOf) & "\n")
  result.add("revert-reason\t" & escapeField(m.revertReason) & "\n")
  result.add("owner-pid\t" & $m.ownerPid & "\n")
  result.add("owner-boot\t" & escapeField(m.ownerBoot) & "\n")
  # Only when set, so a marker of a switch that took no snapshot reads
  # exactly as before.
  if m.rootSnapshot.len > 0:
    result.add("root-snapshot\t" & escapeField(m.rootSnapshot) & "\n")
  if m.revertSnapshot.len > 0:
    result.add("revert-snapshot\t" & escapeField(m.revertSnapshot) & "\n")
  # The guard, only for a network switch, so every other marker reads as
  # before.
  if m.guardAttempt.len > 0:
    result.add("guard\t" & escapeField(m.guard) & "\n")
    result.add("guard-attempt\t" & escapeField(m.guardAttempt) & "\n")
    result.add("guard-timer\t" & escapeField(m.guardTimer) & "\n")
    result.add("guard-reason\t" & escapeField(m.guardReason) & "\n")
    result.add("guard-previous\t" & escapeField(m.guardPrevious) & "\n")
    result.add("guard-boot\t" & escapeField(m.guardBoot) & "\n")
    result.add("guard-timeout\t" & $m.guardTimeout & "\n")
    result.add("guard-start-realtime\t" & $m.guardStartRealtime & "\n")
    result.add("guard-start-mono\t" & $m.guardStartMono & "\n")
    if m.guardWrittenMono != 0 or m.guardWrittenRealtime != 0:
      result.add("guard-written-realtime\t" & $m.guardWrittenRealtime & "\n")
      result.add("guard-written-mono\t" & $m.guardWrittenMono & "\n")

proc parsePendingMarker*(text: string): PendingMarker =
  let lines = text.splitLines()
  if lines.len == 0 or lines[0] != PendingMarkerHeader:
    raise newException(StaticTreeError, "not a repro-addon pending marker")
  for i in 1 ..< lines.len:
    if lines[i].len == 0: continue
    let f = lines[i].split('\t', 1)
    if f.len != 2:
      raise newException(StaticTreeError, "malformed pending marker line " &
        $(i + 1))
    let v = unescapeField(f[1])
    case f[0]
    of "from": result.fromGeneration = v
    of "plan": result.planId = v
    of "static": result.newStatic = v
    of "previous-static": result.previousStatic = v
    of "step":
      var found = false
      for s in SwitchStep:
        if $s == v:
          result.step = s
          found = true
      if not found:
        raise newException(StaticTreeError, "unknown switch step " & v)
    of "status": result.status = v
    of "stopped":
      if v.len > 0: result.stopped = v.split(' ')
    of "detail": result.detail = v
    of "disabled":
      if v.len > 0: result.disabled = v.split(' ')
    of "attempt": result.attempt = v
    of "purpose": result.purpose = v
    of "revert-of": result.revertOf = v
    of "revert-reason": result.revertReason = v
    of "owner-pid":
      try: result.ownerPid = parseInt(v)
      except ValueError:
        raise newException(StaticTreeError, "malformed owner-pid " & v)
    of "owner-boot": result.ownerBoot = v
    of "root-snapshot": result.rootSnapshot = v
    of "revert-snapshot": result.revertSnapshot = v
    of "guard":
      if v notin ["", "armed", "disarmed", "reverting", "fired"]:
        raise newException(StaticTreeError, "unknown guard state " & v)
      result.guard = v
    of "guard-attempt": result.guardAttempt = v
    of "guard-timer": result.guardTimer = v
    of "guard-reason": result.guardReason = v
    of "guard-previous": result.guardPrevious = v
    of "guard-boot": result.guardBoot = v
    of "guard-timeout", "guard-start-realtime", "guard-start-mono",
       "guard-written-realtime", "guard-written-mono":
      var n: BiggestInt
      try: n = parseBiggestInt(v)
      except ValueError:
        raise newException(StaticTreeError, "malformed " & f[0] & " " & v)
      case f[0]
      of "guard-timeout": result.guardTimeout = int(n)
      of "guard-start-realtime": result.guardStartRealtime = int64(n)
      of "guard-start-mono": result.guardStartMono = int64(n)
      of "guard-written-realtime": result.guardWrittenRealtime = int64(n)
      else: result.guardWrittenMono = int64(n)
    else:
      raise newException(StaticTreeError, "unknown pending marker field " & f[0])

proc ensureBootHoldRecord*(stateDir: string)
  ## (Forward: defined beside the record's path below.)
proc writeMarkerBytes(stateDir: string; m: PendingMarker) =
  createDir(parentDir(pendingMarkerPath(stateDir)))
  writeFileNoFollow(pendingMarkerPath(stateDir), m.render(), 0o600)

proc writePendingMarker*(stateDir: string; m: PendingMarker) =
  ## Atomic: a crash leaves the previous marker or this one. The writer is
  ## the switch, so the marker is stamped with this process and this boot:
  ## that is how recovery and the apply guard tell the switch that owns a
  ## marker from any other holder of the host apply lock.
  ##
  ## A guarded marker (spec §4.5 step 4) is written under the guard lock,
  ## and its guard state, timer and reason are the ones on disk whenever
  ## the marker there is of the same attempt: only `transitionGuard` and
  ## `recordGuardTimer` change them, so a step boundary the owner records
  ## can never undo a `fired` the timer wrote meanwhile. A marker with no
  ## guard on disk yet (the switch's first write, or a revert's first one
  ## over a marker of another attempt) is written as given.
  var stamped = m
  stamped.ownerPid = getCurrentProcessId()
  stamped.ownerBoot = currentBootId()
  # The record of the switch's start holds is there first, if only as a
  # record of none (A9 review round 20).
  when not mutated("boot-hold-marker-without-record"):
    ensureBootHoldRecord(stateDir)
  if stamped.guardAttempt.len == 0:
    writeMarkerBytes(stateDir, stamped)
    return
  withGuardLock:
    if fileExists(pendingMarkerPath(stateDir)):
      var disk: PendingMarker
      var ok = true
      try: disk = parsePendingMarker(readFile(pendingMarkerPath(stateDir)))
      except CatchableError: ok = false
      if ok and disk.guardAttempt == stamped.guardAttempt:
        stamped.guard = disk.guard
        stamped.guardTimer = disk.guardTimer
        stamped.guardReason = disk.guardReason
        # The end of the network writes is recorded once, under the lock
        # (``recordNetworkWritesDone``); a later step boundary keeps it.
        if disk.guardWrittenMono != 0:
          stamped.guardWrittenRealtime = disk.guardWrittenRealtime
          stamped.guardWrittenMono = disk.guardWrittenMono
    writeMarkerBytes(stateDir, stamped)

proc guardRank(state: string): int =
  ## The guard's forward order: armed, then one of the three it ends in.
  case state
  of "armed": 1
  of "disarmed", "reverting", "fired": 2
  else: 0

type
  GuardTransition* = object
    found*: bool        ## a marker of the attempt was there
    before*: string     ## its guard state, as read under the lock
    after*: string      ## its guard state once this call was done
    marker*: PendingMarker

proc updateGuardedMarker*(stateDir, attempt: string;
                          change: proc (m: var PendingMarker): bool):
    tuple[found: bool; marker: PendingMarker] =
  ## Under the guard lock: re-read the marker; when it is of ``attempt``,
  ## let ``change`` look at it and, when ``change`` returns true, write it
  ## back as changed -- without restamping its owner (spec §4.5 step 4:
  ## a guard actor's rewrite does not make it the owner).
  withGuardLock:
    if not fileExists(pendingMarkerPath(stateDir)): return
    var m: PendingMarker
    try: m = parsePendingMarker(readFile(pendingMarkerPath(stateDir)))
    except CatchableError: return
    if m.guardAttempt != attempt or attempt.len == 0: return
    if change(m):
      writeMarkerBytes(stateDir, m)
    result = (true, m)

proc transitionGuard*(stateDir, attempt, to, reason: string;
                      timer = ""): GuardTransition =
  ## Under the guard lock, re-read the marker and move its guard from
  ## ``armed`` to ``to`` (``disarmed``, ``reverting`` or ``fired``) with
  ## ``reason``, or -- when it has left ``armed`` already -- leave state and
  ## reason as they are. A non-empty ``timer`` becomes the marker's current
  ## timer either way (a fresh timer an actor armed, spec §4.5 step 4).
  ## The marker's owner is not changed: this is not the switch writing.
  ## ``found`` is false when no marker of ``attempt`` is there.
  doAssert to in ["disarmed", "reverting", "fired"]
  withGuardLock:
    if not fileExists(pendingMarkerPath(stateDir)): return
    var m: PendingMarker
    try: m = parsePendingMarker(readFile(pendingMarkerPath(stateDir)))
    except CatchableError: return
    if m.guardAttempt != attempt or attempt.len == 0: return
    result.found = true
    result.before = m.guard
    if guardRank(m.guard) <= 1:
      m.guard = to
      m.guardReason = reason
    if timer.len > 0: m.guardTimer = timer
    writeMarkerBytes(stateDir, m)
    result.after = m.guard
    result.marker = m

proc recordGuardTimer*(stateDir, attempt, timer: string): bool =
  ## Under the guard lock, name ``timer`` as the attempt's current timer
  ## (a successor ``revert-network`` armed). False when no marker of the
  ## attempt is there.
  withGuardLock:
    if not fileExists(pendingMarkerPath(stateDir)): return false
    var m: PendingMarker
    try: m = parsePendingMarker(readFile(pendingMarkerPath(stateDir)))
    except CatchableError: return false
    if m.guardAttempt != attempt or attempt.len == 0: return false
    m.guardTimer = timer
    writeMarkerBytes(stateDir, m)
    result = true

proc recordNetworkWritesDone*(stateDir, attempt: string;
                              realtimeUs, monoUs: int64): bool =
  ## Under the guard lock, record on the ``armed`` marker of ``attempt``
  ## that the switch has written its last network object: the moment from
  ## which an SSH session or a confirm counts (spec §4.5 step 3). Recorded
  ## once; false when no armed marker of the attempt is there (a ``fired``
  ## guard needs no evidence any more).
  withGuardLock:
    if not fileExists(pendingMarkerPath(stateDir)): return false
    var m: PendingMarker
    try: m = parsePendingMarker(readFile(pendingMarkerPath(stateDir)))
    except CatchableError: return false
    if m.guardAttempt != attempt or attempt.len == 0 or m.guard != "armed":
      return false
    if m.guardWrittenMono == 0:
      m.guardWrittenRealtime = realtimeUs
      m.guardWrittenMono = monoUs
      writeMarkerBytes(stateDir, m)
    result = true

proc readGuardedMarker*(stateDir: string): tuple[present: bool;
                                                  marker: PendingMarker] =
  ## The marker as it is under the guard lock (``present`` false when
  ## there is none or it does not parse).
  withGuardLock:
    if not fileExists(pendingMarkerPath(stateDir)): return
    try:
      result = (true, parsePendingMarker(readFile(pendingMarkerPath(stateDir))))
    except CatchableError:
      discard

proc markerOwnedByCaller*(m: PendingMarker; pid: int; bootId: string): bool =
  ## Pure: the marker was written by process ``pid`` in the boot
  ## ``bootId``. A caller holding the host apply lock exclusively asks
  ## this, not "is the owner alive": the only switch that can be live
  ## while the caller holds the lock is the caller itself, and an
  ## unrelated process that reused a dead owner's PID (pid_max is 32768
  ## on armv7) is alive too. Where the kernel has no boot id (macOS,
  ## Windows) both sides are "" and the PID alone decides.
  m.ownerPid > 0 and m.ownerPid == pid and m.ownerBoot == bootId

const AddonStateDirPointer* = "/var/lib/repro/addon-state-dir"
  ## Where bootstrap records the add-on's state directory (one line). It
  ## lives under the add-on root ``/var/lib/repro``, which uninstall removes
  ## whole and the fingerprint records only as a root, so it is part of the
  ## add-on's own state, like the state directory itself. A process that is
  ## not given the add-on's ``--state-dir`` -- a deploy-agent tick runs with
  ## its own -- finds the add-on's pending marker through it.

proc writeAddonStateDirPointer*(stateDir: string;
                                path = AddonStateDirPointer) =
  createDir(parentDir(path))
  writeFileNoFollow(path, stateDir & "\n", 0o644)

when defined(posix):
  var PointerOpenNoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint

proc readAddonStateDirPointerChecked*(path = AddonStateDirPointer;
                                      owner = 0):
    tuple[dir: string; why: string] =
  ## The recorded add-on state directory, or ``dir`` "" and ``why`` the
  ## reason the pointer is not trusted ("" too when there is none). The
  ## pointer decides where an apply looks for an interrupted switch to
  ## recover, so it is trusted only as bootstrap writes it: a regular file,
  ## opened without following a symbolic link, owned by ``owner`` (root on
  ## a host; a test passes its own uid) and not writable by group or
  ## others, naming an absolute, normalised path to an existing directory.
  when defined(posix):
    let fd = posix.open(path.cstring, O_RDONLY or PointerOpenNoFollow or O_CLOEXEC)
    if fd < 0:
      let err = osLastError()
      if err.int32 == ENOENT: return ("", "")
      return ("", path & " is not opened (" & osErrorMsg(err) &
        "; a symbolic link is refused)")
    var content = ""
    try:
      var st: Stat
      if fstat(fd, st) != 0:
        return ("", path & ": fstat failed")
      if not S_ISREG(st.st_mode):
        return ("", path & " is not a regular file")
      if int(st.st_uid) != owner:
        return ("", path & " is owned by uid " & $st.st_uid & ", not " &
          $owner)
      if (int(st.st_mode) and 0o022) != 0:
        return ("", path & " is writable by group or others")
      var buf = newString(4096)
      let n = posix.read(fd, addr buf[0], buf.len)
      if n < 0: return ("", path & ": read failed")
      content = buf[0 ..< n].strip()
    finally:
      discard posix.close(fd)
    if content.len == 0 or not content.isAbsolute or
        os.normalizedPath(content) != content or content.endsWith("/"):
      return ("", path & " does not hold an absolute, normalised path")
    if not dirExists(content) or symlinkExists(content):
      return ("", path & " names " & content & ", which is not an " &
        "existing directory")
    (content, "")
  else:
    discard owner
    ("", "")

proc readAddonStateDirPointer*(path = AddonStateDirPointer;
                               owner = 0): string =
  ## The recorded add-on state directory, "" when there is none or it is
  ## not trusted (see ``readAddonStateDirPointerChecked``; the reason goes
  ## to stderr).
  let r = readAddonStateDirPointerChecked(path, owner)
  if r.why.len > 0:
    stderr.writeLine("repro-addon: ignoring the add-on state-directory " &
      "pointer: " & r.why)
  r.dir

proc hostHandBackDirs*(pointer = AddonStateDirPointer; owner = 0):
    seq[string] =
  ## The hand-back record directory of the add-on's real state directory:
  ## the one bootstrap recorded in its trusted pointer
  ## (``readAddonStateDirPointerChecked``), else the default. What a
  ## collection or a recovery of the store must hold is named there; a
  ## `store gc` that read the default directory of a host bootstrapped
  ## with another one rebuilt the hold without those records, and collected
  ## the older prefixes relocated services still run from. A pointer that
  ## is not trusted cannot say where they are: raises ``StaticTreeError``,
  ## and nothing is collected or recovered.
  let r = readAddonStateDirPointerChecked(pointer, owner)
  if r.why.len > 0:
    raise newException(StaticTreeError, "the add-on's state-directory " &
      "pointer is not trusted (" & r.why & "), so the hand-back records " &
      "the store must keep cannot be found; nothing was collected or " &
      "recovered")
  @[preservedDir(if r.dir.len > 0: r.dir else: SystemStateDir)]

proc markerOwnerLive*(m: PendingMarker): bool =
  ## True when the process that owns the switch is still running it: the
  ## recorded PID exists and the marker was written in this boot (a PID
  ## from an earlier boot names some unrelated process now).
  m.ownerPid > 0 and m.ownerBoot.len > 0 and
    m.ownerBoot == currentBootId() and processAlive(m.ownerPid)

proc readPendingMarker*(stateDir: string): PendingMarker =
  parsePendingMarker(readFile(pendingMarkerPath(stateDir)))

proc hasPendingMarker*(stateDir: string): bool =
  fileExists(pendingMarkerPath(stateDir))

proc bootHoldRecordPath*(stateDir: string): string =
  ## The start holds of the pending switch, one drop-in directory name per
  ## line (``boot_holds``; §13 decision 159): written before its marker,
  ## removed with it.
  stateDir / "addon" / "boot-holds"

proc bootHoldTextPath*(stateDir: string): string =
  ## The start hold's text beside the record. The boot-hold unit's shell
  ## no longer reads it -- it writes the minimal hold straight away (A9
  ## review round 20) -- but a boot-hold unit an earlier engine rendered,
  ## still on a host until its next apply, does.
  stateDir / "addon" / "boot-hold.conf"

proc bootConfirmFlagPath*(stateDir: string): string =
  ## Left by a boot re-assertion that leaves a pending switch to the
  ## boot-confirm unit (§13 decision 157); the unit removes it.
  stateDir / "addon" / "boot-confirm"

proc ensureBootHoldRecord*(stateDir: string) =
  ## A record of no start hold, written durably unless one is there: the
  ## pending marker is never on disk without the record (A9 review round
  ## 20; §13 decision 172 as amended 2026-11-17). The boot-hold unit holds
  ## conservatively when it finds a marker with no record, so a missing
  ## record holds every activator; an empty one holds nothing, which is
  ## the truth for a switch that has written no start hold yet.
  let p = bootHoldRecordPath(stateDir)
  if symlinkExists(p) or fileExists(p) or dirExists(p): return
  createDir(parentDir(p))
  writeHoldFile(p, "")

proc clearBootHoldRecord*(stateDir: string) =
  ## The switch's start holds are lifted: a boot then puts back nothing.
  ## While its marker stays, the record stays too, listing no hold
  ## (``ensureBootHoldRecord``); without a marker it goes.
  ##
  ## With a marker the record of none replaces the old one in one rename
  ## (``writeHoldFile``), so there is no moment at which the marker is on
  ## disk without a record (A9 review round 21, L1): a crash between a
  ## removal and a rewrite would leave exactly that, and the boot-hold unit
  ## would hold every activator for a switch that had lifted its holds.
  let p = bootHoldRecordPath(stateDir)
  let marked = fileExists(pendingMarkerPath(stateDir)) or
               symlinkExists(pendingMarkerPath(stateDir))
  when mutated("boot-hold-marker-without-record"):
    discard removeLeafNoFollow(p)
  elif mutated("boot-hold-clear-record-two-step"):
    # Falsifying build: round 20's remove-then-rewrite.
    discard removeLeafNoFollow(p)
    if marked: ensureBootHoldRecord(stateDir)
  else:
    if marked:
      # A symlink or directory in the record's place is not ours to
      # follow: the rename replaces a symlink itself, and a directory
      # makes it fail, which raises.
      createDir(parentDir(p))
      writeHoldFile(p, "")
    else:
      discard removeLeafNoFollow(p)

proc clearPendingMarker*(stateDir: string) =
  ## Step 9's last act. The marker goes first, then the record of its
  ## start holds: a record without a marker is never read, and a marker
  ## is never left without its record (A9 review round 20).
  discard removeLeafNoFollow(pendingMarkerPath(stateDir))
  clearBootHoldRecord(stateDir)
