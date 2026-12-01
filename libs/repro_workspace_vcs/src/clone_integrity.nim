## Workspace VCS — clone integrity: a stale multi-pack-index and refs whose
## object is missing.
##
## Both states are what a git object store is left in when pack files are
## removed behind git's back. They were found together in a full workspace
## clone on 2026-11-24, where they cost an unpushed commit that was never
## pushed anywhere. Stock git keeps a multi-pack-index consistent through its
## own ``repack``, ``gc`` and ``maintenance`` (checked with git 2.39 and
## 2.54), so an index naming a missing pack means packs were deleted outside
## git, and anything that repacks on top of it compounds the loss instead of
## reporting it. Three behaviours rest on this module: ``repro health``'s
## ``clone-integrity`` row reports both states, ``repro branch`` reports a
## fetch that failed from such a clone as ``clone_corrupt`` rather than a
## network failure, and every gc or repack Reprobuild runs rewrites a stale
## index first (and does not run when it cannot).
##
## This module is the ONE probe and the ONE repair all three use:
##
##   - ``readMultiPackIndexes`` parses the store's multi-pack-index files
##     directly (the ``PNAM`` chunk of each, per
##     https://git-scm.com/docs/gitformat-pack#_multi_pack_index_midx_files_have_the_following_format
##     and the chain layout of
##     https://git-scm.com/docs/multi-pack-index#_incremental_multi_pack_indexes)
##     and names every pack an index lists that is not on disk. It does not
##     run ``git multi-pack-index verify``, which checksums every object and
##     takes minutes on a large clone.
##   - ``probeCloneIntegrity`` adds the ref sweep: every ref and every
##     detached worktree ``HEAD`` is looked up with ``git cat-file
##     --batch-check``, with lazy fetching off and the multi-pack-index
##     ignored, so the answer is what the packs, the loose objects and the
##     alternates actually hold.
##   - ``rewriteStaleMultiPackIndex`` keeps the stale index as evidence and
##     rebuilds it from the packs present. It never touches a ref.
##
## Locking is the caller's: ``repro health --fix`` holds the checkout's VCS
## lock around the rewrite, and the gc/repack sites in ``shared_clones`` and
## ``git_actions`` already hold the store's lock when they call
## ``refuseOnStaleMultiPackIndex``. This module imports neither, so both can
## import it.

import std/[os, strtabs, strutils, tempfiles, times]

import git_tool

const
  MultiPackIndexName* = "multi-pack-index"
    ## The single (non-incremental) index, in ``objects/pack/``.
  MultiPackIndexChainDir* = "multi-pack-index.d"
    ## The directory of an incremental index's layers, in ``objects/pack/``.
  MultiPackIndexChainName* = "multi-pack-index-chain"
    ## The chain file listing the layers' checksums, oldest first.
  RepairsDirName* = "repro-repairs"
    ## Where a repair keeps what it replaced, under the store's git
    ## directory: ``<git-dir>/repro-repairs/<UTC timestamp>/``.

type
  MultiPackIndexFormatError* = object of ValueError
    ## A multi-pack-index file that does not parse as the documented format.

  StaleMultiPackIndex* = object
    ## One index file that names a pack which is not on disk, or a chain
    ## that names a layer file which is not there.
    path*: string
      ## The index file (or the chain file, for a missing layer).
    missingPacks*: seq[string]
      ## The ``PNAM`` names (``pack-<hash>.idx``) whose ``.idx`` or ``.pack``
      ## is absent; for a missing layer, the layer's file name.

  MultiPackIndexState* = object
    ## What the multi-pack-index files of one object store say.
    readable*: bool
      ## Every index file present could be read and parsed.
    diagnostic*: string
      ## Why not, when ``readable`` is false.
    indexFiles*: seq[string]
      ## Every index file found: the single index, the chain file and each
      ## layer.
    stale*: seq[StaleMultiPackIndex]

  BrokenRefKind* = enum
    brkRefetchable  ## ``refs/remotes/**``: delete it and fetch to restore it
    brkLostCommit   ## a local branch (``refs/heads/**``) or a detached
                    ## ``HEAD``: names a commit this clone does not hold
    brkMissingObject ## any other ref (a tag, notes, tool-owned refs): names
                     ## an object this clone does not hold, which may or may
                     ## not exist elsewhere

  BrokenRef* = object
    ## A ref (or detached worktree ``HEAD``) whose object is missing.
    name*: string
      ## ``refs/heads/<b>`` and the like, or ``HEAD`` for the main worktree,
      ## or ``HEAD (worktree <path>)`` for a linked one.
    objectId*: string
    kind*: BrokenRefKind
    reflogMessage*: string
      ## The message of the ref's last reflog entry ("" when there is none),
      ## read from the reflog file, which does not need the object: it is
      ## how a lost commit's subject can still be shown.

  CloneIntegrityReport* = object
    ## The probe's answer for one checkout or store.
    checkout*: string
    commonDir*: string
      ## The git common directory: what is examined for a linked worktree.
    checked*: bool
      ## Every probe completed. False means "could not be checked", which a
      ## caller must never report as "intact".
    diagnostics*: seq[string]
      ## Why a probe could not complete.
    index*: MultiPackIndexState
    brokenRefs*: seq[BrokenRef]

  MultiPackIndexRewrite* = object
    ## The outcome of ``rewriteStaleMultiPackIndex``.
    ok*: bool
      ## The store's indexes are consistent afterwards.
    rewritten*: bool
      ## A stale index was found and replaced.
    evidenceDir*: string
      ## Where the stale index files were copied, when ``rewritten``.
    diagnostic*: string

# ---- multi-pack-index parsing ----------------------------------------------

proc beUint32(data: string; offset: int): uint32 =
  for i in 0 .. 3:
    result = (result shl 8) or uint32(ord(data[offset + i]))

proc beUint64(data: string; offset: int): uint64 =
  for i in 0 .. 7:
    result = (result shl 8) or uint64(ord(data[offset + i]))

const
  MidxHeaderLen = 12
    ## ``MIDX``, version, object-id version, chunk count, base-index count,
    ## and a 4-byte pack count.
  MidxLookupEntryLen = 12
    ## A 4-byte chunk id and an 8-byte offset.

type MidxLayout = object
  packCount, tableEnd, pnamStart, pnamStop: int

proc checkedOffset(value: uint64): int =
  ## An 8-byte chunk offset as an ``int``. A damaged index can carry any
  ## value there, and converting one past ``high(int)`` raises a Defect,
  ## which no caller catches; this is a format error instead.
  if value > uint64(high(int)):
    raise newException(MultiPackIndexFormatError,
      "multi-pack-index chunk offset " & $value & " is out of range")
  int(value)

proc midxLayout(prefix: string; totalLen: int): MidxLayout =
  ## Validate the header and chunk table in ``prefix`` (the first bytes of
  ## an index file of ``totalLen`` bytes) and locate ``PNAM``. ``prefix``
  ## must hold at least the header; the caller reads the rest of the table
  ## once the chunk count is known (``midxTableLen``).
  if prefix.len < MidxHeaderLen or prefix[0 ..< 4] != "MIDX":
    raise newException(MultiPackIndexFormatError,
      "not a multi-pack-index (no MIDX signature)")
  let version = ord(prefix[4])
  if version notin [1, 2]:
    raise newException(MultiPackIndexFormatError,
      "unsupported multi-pack-index version " & $version)
  let chunks = ord(prefix[6])
  result.packCount = int(beUint32(prefix, 8))
  result.tableEnd = MidxHeaderLen + (chunks + 1) * MidxLookupEntryLen
  if prefix.len < result.tableEnd or totalLen < result.tableEnd:
    raise newException(MultiPackIndexFormatError,
      "multi-pack-index chunk table is truncated")
  result.pnamStart = -1
  for i in 0 ..< chunks:
    let entry = MidxHeaderLen + i * MidxLookupEntryLen
    if prefix[entry ..< entry + 4] == "PNAM":
      # The next entry's offset ends this chunk; the table carries a final
      # terminating entry, so there is always a next one.
      result.pnamStart = checkedOffset(beUint64(prefix, entry + 4))
      result.pnamStop = checkedOffset(beUint64(prefix,
        entry + 4 + MidxLookupEntryLen))
  if result.pnamStart < 0:
    raise newException(MultiPackIndexFormatError,
      "multi-pack-index has no PNAM chunk")
  if result.pnamStart < result.tableEnd or
      result.pnamStop < result.pnamStart or result.pnamStop > totalLen:
    raise newException(MultiPackIndexFormatError,
      "multi-pack-index PNAM chunk lies outside the file")

proc midxTableLen(header: string): int =
  ## How many bytes the header and chunk table take, from the header alone.
  if header.len < MidxHeaderLen:
    raise newException(MultiPackIndexFormatError,
      "multi-pack-index header is truncated")
  MidxHeaderLen + (ord(header[6]) + 1) * MidxLookupEntryLen

proc packNamesOf(pnam: string; packCount: int): seq[string] =
  ## ``PNAM`` holds the pack names NUL-terminated, padded with NULs to a
  ## 4-byte boundary.
  for name in pnam.split('\0'):
    if name.len > 0:
      result.add(name)
  if result.len != packCount:
    raise newException(MultiPackIndexFormatError,
      "multi-pack-index header counts " & $packCount & " pack(s) but PNAM " &
      "names " & $result.len)

proc parseMultiPackIndexPackNames*(data: string): seq[string] =
  ## The pack names a multi-pack-index file's bytes list, in ``PNAM`` order.
  ##
  ## Layout (gitformat-pack, "multi-pack-index (MIDX) files have the
  ## following format"): a 12-byte header -- ``MIDX``, a version byte (1 or
  ## 2), an object-id version byte, the chunk count C, the base-index count
  ## and a 4-byte pack count P, all big-endian -- then C+1 lookup entries of
  ## a 4-byte chunk id and an 8-byte offset, the last of which marks the end
  ## of the final chunk. ``PNAM`` holds P NUL-terminated names. Only the
  ## header, the lookup table and ``PNAM`` are read; the object tables are
  ## not needed to know which packs the index relies on.
  ##
  ## Raises ``MultiPackIndexFormatError`` for anything that is not that
  ## format, so an unreadable index is never mistaken for one naming no
  ## packs.
  let layout = midxLayout(data, data.len)
  packNamesOf(data[layout.pnamStart ..< layout.pnamStop], layout.packCount)

proc readMultiPackIndexPackNames*(path: string): seq[string] =
  ## ``parseMultiPackIndexPackNames`` for the index file at ``path``,
  ## reading only its header, chunk table and ``PNAM`` chunk. An index
  ## costs about 32 bytes per object (a few hundred MB for a large clone),
  ## and the row that calls this runs on every ``repro health``, so the
  ## object tables are never read. Raises ``MultiPackIndexFormatError``,
  ## ``IOError`` or ``OSError``.
  var f = open(path)
  defer: f.close()
  let size = int(getFileSize(f))
  proc readExactly(f: File; count: int): string =
    result = newString(count)
    if count > 0 and f.readBuffer(addr result[0], count) != count:
      raise newException(MultiPackIndexFormatError,
        "multi-pack-index " & path & " is truncated")
  var prefix = readExactly(f, min(size, MidxHeaderLen))
  let tableLen = midxTableLen(prefix)
  if size < tableLen:
    raise newException(MultiPackIndexFormatError,
      "multi-pack-index chunk table is truncated")
  prefix.add(readExactly(f, tableLen - prefix.len))
  let layout = midxLayout(prefix, size)
  f.setFilePos(layout.pnamStart)
  packNamesOf(readExactly(f, layout.pnamStop - layout.pnamStart),
    layout.packCount)

proc missingPacksOf(packDir: string; names: seq[string]): seq[string] =
  ## The names whose ``.idx`` or ``.pack`` is absent from ``packDir``. Git
  ## needs both to read an object through the index.
  for name in names:
    let idx = packDir / name
    if not fileExists(idx) or not fileExists(idx.changeFileExt("pack")):
      result.add(name)

proc readMultiPackIndexes*(objectsDir: string): MultiPackIndexState =
  ## Read every multi-pack-index of the object store at ``objectsDir`` (the
  ## ``objects`` directory) and name each one that lists a pack not on disk.
  ## A store with no index is readable and has nothing stale.
  result.readable = true
  let packDir = objectsDir / "pack"
  let single = packDir / MultiPackIndexName
  try:
    if fileExists(single):
      result.indexFiles.add(single)
      let missing = missingPacksOf(packDir,
        readMultiPackIndexPackNames(single))
      if missing.len > 0:
        result.stale.add(StaleMultiPackIndex(path: single,
          missingPacks: missing))
    let chainDir = packDir / MultiPackIndexChainDir
    let chain = chainDir / MultiPackIndexChainName
    if fileExists(chain):
      result.indexFiles.add(chain)
      for line in readFile(chain).splitLines():
        let checksum = line.strip()
        if checksum.len == 0: continue
        let layer = chainDir / ("multi-pack-index-" & checksum & ".midx")
        if not fileExists(layer):
          result.stale.add(StaleMultiPackIndex(path: chain,
            missingPacks: @[extractFilename(layer)]))
          continue
        result.indexFiles.add(layer)
        let missing = missingPacksOf(packDir,
          readMultiPackIndexPackNames(layer))
        if missing.len > 0:
          result.stale.add(StaleMultiPackIndex(path: layer,
            missingPacks: missing))
  except MultiPackIndexFormatError, IOError, OSError:
    result.readable = false
    result.diagnostic = "cannot read the multi-pack-index in " & packDir &
      ": " & getCurrentExceptionMsg()

# ---- git ---------------------------------------------------------------------

proc probeEnv(): StringTableRef =
  ## The environment every probe and repair runs git under: no inherited
  ## repository bindings, and lazy fetching OFF. A presence probe that
  ## lazily fetched would heal what it measures (and reach the network); a
  ## partial-clone leaf's promised objects are judged by what is present.
  ## ``GIT_NO_LAZY_FETCH`` is honoured by git 2.44 and later; an older git
  ## may still fetch a promised object it is asked about, which can only
  ## turn a finding into a non-finding, never invent one.
  result = scrubbedGitRepositoryEnv()
  result["GIT_NO_LAZY_FETCH"] = "1"

proc runProbeGit(gitBin: string; args: openArray[string]; inputFile = ""):
    tuple[code: int; output: string; diagnostic: string] =
  if inputFile.len == 0:
    return gitRunSeparated(gitBin, args, probeEnv(), exactStdout = true)
  # Stdin from a file, never a pipe (see ``gitInputFileCommand``).
  let command =
    try: gitInputFileCommand(gitBin, args, inputFile)
    except IOError as error:
      return (code: -1, output: "", diagnostic: error.msg)
  gitRunSeparated(command.program, command.argv, probeEnv(),
    exactStdout = true)

proc lastReflogMessage(logFile: string): string =
  ## The message of the last entry of a reflog file, or "" when there is no
  ## file or no message. An entry is ``<old> <new> <ident> <time> <tz>`` then
  ## a TAB and the message (gitrepository-layout, ``logs/refs/heads/``);
  ## only the tail is read, because a HEAD reflog can be large.
  const TailBytes = 65536
  if not fileExists(logFile):
    return ""
  try:
    var f = open(logFile)
    defer: f.close()
    let size = getFileSize(f)
    if size > TailBytes:
      f.setFilePos(size - TailBytes)
    let text = f.readAll()
    var lines = text.splitLines()
    while lines.len > 0 and lines[^1].strip().len == 0:
      discard lines.pop()
    if lines.len == 0:
      return ""
    let tab = lines[^1].find('\t')
    if tab >= 0: lines[^1][tab + 1 .. ^1].strip() else: ""
  except IOError, OSError:
    ""

proc linkedWorktreeGitDir(worktree, commonDir: string): string =
  ## The private git directory of the worktree at ``worktree``: the common
  ## directory for the main worktree, ``<common>/worktrees/<id>`` for a
  ## linked one (named by its ``.git`` file).
  let dotGit = worktree / ".git"
  if dirExists(dotGit):
    return dotGit
  try:
    let text = readFile(dotGit).strip()
    if text.startsWith("gitdir:"):
      let named = text["gitdir:".len .. ^1].strip()
      return (if named.isAbsolute: named else: worktree / named)
  except IOError, OSError:
    discard
  commonDir

proc classifyBrokenRef*(name: string): BrokenRefKind =
  ## Which kind of loss a ref naming a missing object is
  ## (CLI/health.md, **Clone integrity**).
  if name.startsWith("refs/remotes/"): brkRefetchable
  elif name.startsWith("refs/heads/") or name.startsWith("HEAD"): brkLostCommit
  else: brkMissingObject

proc probeCloneIntegrity*(gitBin, checkout: string): CloneIntegrityReport =
  ## Examine the checkout (or bare store) at ``checkout`` for a stale
  ## multi-pack-index and for refs whose object is missing. Never raises and
  ## never changes anything: a failed step is recorded in ``diagnostics``
  ## and leaves ``checked`` false.
  result.checkout = checkout
  result.checked = true
  let common = runProbeGit(gitBin, ["-C", checkout, "rev-parse",
    "--path-format=absolute", "--git-common-dir"])
  if common.code != 0 or common.output.strip().len == 0:
    result.checked = false
    result.diagnostics.add("cannot find the git directory of " & checkout &
      ": " & common.diagnostic)
    return
  result.commonDir = common.output.strip()
  result.index = readMultiPackIndexes(result.commonDir / "objects")
  if not result.index.readable:
    result.checked = false
    result.diagnostics.add(result.index.diagnostic)

  # Every ref, by name and id: ``%(objectname)`` does not read the object, so
  # the listing works when the object is gone (``%(objecttype)`` would abort
  # on the first missing one).
  var names, ids, logs: seq[string]
  let refs = runProbeGit(gitBin, ["-C", checkout, "for-each-ref",
    "--format=%(objectname) %(refname)"])
  if refs.code != 0:
    result.checked = false
    result.diagnostics.add("cannot list the refs of " & checkout & ": " &
      refs.diagnostic)
    return
  for line in refs.output.splitLines():
    let space = line.find(' ')
    if space <= 0: continue
    ids.add(line[0 ..< space])
    names.add(line[space + 1 .. ^1])
    logs.add(result.commonDir / "logs" / line[space + 1 .. ^1])
  # A worktree's HEAD that is on a branch is that branch's ref, already
  # listed; a DETACHED one is a root no ref names, so it is probed too.
  let worktrees = runProbeGit(gitBin, ["-C", checkout, "worktree", "list",
    "--porcelain"])
  if worktrees.code != 0:
    result.checked = false
    result.diagnostics.add("cannot list the worktrees of " & checkout &
      ": " & worktrees.diagnostic)
  else:
    # Porcelain records are blank-line separated; the first is the main
    # worktree (git-worktree(1), "Porcelain Format").
    var path, head = ""
    var detached = false
    var first = true
    for line in worktrees.output.splitLines() & @[""]:
      if line.len == 0:
        if path.len > 0:
          if detached and head.len > 0:
            ids.add(head)
            names.add(if first: "HEAD" else: "HEAD (worktree " & path & ")")
            logs.add(linkedWorktreeGitDir(path, result.commonDir) / "logs" /
              "HEAD")
          first = false
        path = ""
        head = ""
        detached = false
      elif line.startsWith("worktree "):
        path = line["worktree ".len .. ^1]
      elif line.startsWith("HEAD "):
        head = line["HEAD ".len .. ^1]
      elif line == "detached":
        detached = true
  if ids.len == 0:
    return
  let idsFile = createTempFile("clone-integrity-", ".ids")
  defer:
    try: removeFile(idsFile.path)
    except OSError: discard
  try:
    idsFile.cfile.write(ids.join("\n") & "\n")
  finally:
    idsFile.cfile.close()
  # ``core.multiPackIndex=false``: an object present in a surviving pack but
  # indexed by a stale index under a deleted one must not read as missing.
  let presence = runProbeGit(gitBin, ["--no-replace-objects", "-C", checkout,
    "-c", "core.multiPackIndex=false", "cat-file",
    "--batch-check=%(objectname)"], inputFile = idsFile.path)
  let rows = presence.output.strip().splitLines()
  if presence.code != 0 or rows.len != ids.len:
    result.checked = false
    result.diagnostics.add("cannot look up the objects the refs of " &
      checkout & " name: " &
      (if presence.code != 0: presence.diagnostic
       else: "expected " & $ids.len & " answers, got " & $rows.len))
    return
  for i, row in rows:
    if row.strip() != ids[i] & " missing":
      continue
    result.brokenRefs.add(BrokenRef(name: names[i], objectId: ids[i],
      kind: classifyBrokenRef(names[i]),
      reflogMessage: lastReflogMessage(logs[i])))

proc hasFindings*(r: CloneIntegrityReport): bool =
  ## Anything at all was found, refetchable remote-tracking refs included.
  r.index.stale.len > 0 or r.brokenRefs.len > 0

proc isCorrupt*(r: CloneIntegrityReport): bool =
  ## The clone has lost something a fetch cannot restore, or trusts an index
  ## naming packs that are gone: the states ``repro health`` fails on and
  ## ``repro branch`` reports as ``clone_corrupt``. Remote-tracking refs
  ## naming missing objects alone are not this: deleting them and fetching
  ## restores them (and in a shared-clone leaf, ``shared-clone-leaves``
  ## already owns that repair).
  if r.index.stale.len > 0: return true
  for b in r.brokenRefs:
    if b.kind != brkRefetchable: return true
  false

proc lostCommits*(r: CloneIntegrityReport): seq[BrokenRef] =
  for b in r.brokenRefs:
    if b.kind == brkLostCommit: result.add(b)

proc refetchableRefs*(r: CloneIntegrityReport): seq[BrokenRef] =
  for b in r.brokenRefs:
    if b.kind == brkRefetchable: result.add(b)

proc otherMissingRefs*(r: CloneIntegrityReport): seq[BrokenRef] =
  for b in r.brokenRefs:
    if b.kind == brkMissingObject: result.add(b)

proc reflogNote(b: BrokenRef): string =
  if b.reflogMessage.len > 0:
    " (last reflog entry: \"" & b.reflogMessage & "\")"
  else: " (no reflog entry)"

proc describeLostCommits*(r: CloneIntegrityReport; shownPath: string):
    seq[string] =
  ## One line per lost local commit and per other ref naming a missing
  ## object: the data loss, which the operator must read first.
  for b in r.lostCommits:
    result.add(shownPath & ": lost commit " & b.name & " at " & b.objectId &
      reflogNote(b) & ": the commit could not be found in this clone")
  for b in r.otherMissingRefs:
    result.add(shownPath & ": ref " & b.name & " at " & b.objectId &
      reflogNote(b) & " names an object that could not be found in this " &
      "clone")

proc describeStaleIndex*(r: CloneIntegrityReport; shownPath: string):
    seq[string] =
  for s in r.index.stale:
    result.add(shownPath & ": multi-pack-index " & s.path & " names " &
      $s.missingPacks.len & " missing pack(s): " & s.missingPacks.join(", "))

proc describeRefetchable*(r: CloneIntegrityReport; shownPath: string):
    seq[string] =
  let refetchable = r.refetchableRefs
  if refetchable.len > 0:
    result.add(shownPath & ": " & $refetchable.len &
      " remote-tracking ref(s) name missing objects (refetchable)")

proc describeFindings*(r: CloneIntegrityReport; shownPath: string):
    seq[string] =
  ## One line per finding, in the order the operator must read them: lost
  ## local commits first (data loss), then the stale index, then the count
  ## of refetchable remote-tracking refs. Shared by ``repro health``'s
  ## ``clone-integrity`` row and ``repro branch``'s ``clone_corrupt``.
  describeLostCommits(r, shownPath) & describeStaleIndex(r, shownPath) &
    describeRefetchable(r, shownPath)

proc repairCommands*(r: CloneIntegrityReport; shownPath, remote: string;
                     reproCommand = "repro"): seq[string] =
  ## The repair that worked on 2026-11-24, spelled with ``shownPath`` (a
  ## word the shell reads as one argument): rewrite the index, record each
  ## lost commit and look for it elsewhere before deleting its ref, delete
  ## the refetchable refs, fetch.
  let p = shownPath
  if r.index.stale.len > 0:
    result.add("`" & reproCommand & " health --fix` (or move the stale " &
      "multi-pack-index files out of " & p & "'s objects/pack and run " &
      "`git -C " & p & " multi-pack-index write`)")
  for b in r.lostCommits & r.otherMissingRefs:
    if b.name.startsWith("refs/"):
      result.add("record " & b.name & " " & b.objectId & ", look for it in " &
        "sibling workspaces' clones (`git -C <other> cat-file -e " &
        b.objectId & "`), then `git -C " & p & " update-ref -d " & b.name & "`")
    else:
      result.add("record " & b.name & " " & b.objectId & ", look for it in " &
        "sibling workspaces' clones (`git -C <other> cat-file -e " &
        b.objectId & "`), then check out a branch in that worktree")
  for b in r.refetchableRefs:
    result.add("`git -C " & p & " update-ref -d " & b.name & "`")
  if r.brokenRefs.len > 0:
    result.add("`git -C " & p & " fetch " & remote & "`")

# ---- the rewrite ----------------------------------------------------------

proc multiPackIndexArtifacts(packDir: string): seq[string] =
  ## Every file or directory of ``packDir`` that belongs to a
  ## multi-pack-index: the index, its chain directory, and the
  ## ``multi-pack-index-<checksum>.bitmap`` / ``.rev`` beside it.
  if fileExists(packDir / MultiPackIndexName):
    result.add(packDir / MultiPackIndexName)
  if dirExists(packDir / MultiPackIndexChainDir):
    result.add(packDir / MultiPackIndexChainDir)
  for kind, path in walkDir(packDir):
    if kind != pcFile: continue
    let name = extractFilename(path)
    if name.startsWith("multi-pack-index-") and
        (name.endsWith(".bitmap") or name.endsWith(".rev")):
      result.add(path)

proc freshEvidenceDir(gitDir: string; now: Time): string =
  let base = gitDir / RepairsDirName /
    now.utc.format("yyyyMMdd'T'HHmmss'Z'")
  result = base
  createDir(gitDir / RepairsDirName)
  var n = 1
  # ``existsOrCreateDir`` creates the directory unless it already exists, in
  # one step, so two repairs in the same second never share one.
  while fileExists(result) or existsOrCreateDir(result):
    result = base & "-" & $n
    inc n

proc rewriteStaleMultiPackIndex*(gitBin, gitDir: string;
                                 now = getTime()): MultiPackIndexRewrite =
  ## When the multi-pack-index of the store whose git directory is
  ## ``gitDir`` (a bare repository, or a checkout's common directory) names a
  ## pack that is not on disk, rebuild it from the packs present.
  ##
  ## Order, each step only after the previous one succeeded:
  ##   1. copy every multi-pack-index file (the index, the chain directory,
  ##      their bitmaps and reverse indexes) to
  ##      ``<gitDir>/repro-repairs/<UTC timestamp>/`` as evidence;
  ##   2. remove them from ``objects/pack``. Git cannot do this itself:
  ##      measured with git 2.54.0, ``multi-pack-index write`` over a stale
  ##      index exits 255 ("could not load pack"), and ``write
  ##      --incremental`` over a stale chain exits 0 leaving the chain
  ##      stale;
  ##   3. ``git multi-pack-index write`` (non-incremental) over the packs
  ##      present, then read the result back.
  ##
  ## A store without an index is always consistent for git, so a failure
  ## in step 3 still leaves a store git reads correctly; it is reported as
  ## not ``ok`` all the same, and the gc/repack callers stop on it. A
  ## failure in steps 1-2 changes nothing that was not already copied.
  ## Never touches a ref, and never runs gc, prune or repack. Never raises.
  ##
  ## Concurrency: the caller's VCS lock excludes Reprobuild's own writers,
  ## not a ``git maintenance`` started outside it. Git's
  ## ``multi-pack-index.lock`` is not taken, because the ``git
  ## multi-pack-index write`` in step 3 needs it. If such a writer replaces
  ## the index between steps 1 and 3, the result is still an index git
  ## wrote over the packs present, and step 3 re-reads it to confirm.
  let objectsDir = gitDir / "objects"
  let packDir = objectsDir / "pack"
  let before = readMultiPackIndexes(objectsDir)
  if not before.readable:
    result.diagnostic = before.diagnostic
    return
  if before.stale.len == 0:
    result.ok = true
    return
  try:
    result.evidenceDir = freshEvidenceDir(gitDir, now)
    let artifacts = multiPackIndexArtifacts(packDir)
    for path in artifacts:
      let dest = result.evidenceDir / extractFilename(path)
      if dirExists(path): copyDir(path, dest)
      else: copyFile(path, dest)
    for path in artifacts:
      if dirExists(path): removeDir(path)
      else: removeFile(path)
  except CatchableError as error:
    result.diagnostic = "could not set the stale multi-pack-index of " &
      gitDir & " aside: " & error.msg
    return
  result.rewritten = true
  let written = runProbeGit(gitBin, ["--git-dir=" & gitDir, "-c",
    "core.multiPackIndex=true", "multi-pack-index", "write"])
  if written.code != 0:
    result.diagnostic = "the stale multi-pack-index of " & gitDir &
      " was moved to " & result.evidenceDir & ", but `git multi-pack-index " &
      "write` failed (" & $written.code & "): " & written.diagnostic
    return
  let after = readMultiPackIndexes(objectsDir)
  if not after.readable or after.stale.len > 0:
    result.diagnostic = "the multi-pack-index of " & gitDir &
      " is still inconsistent after the rewrite: " &
      (if not after.readable: after.diagnostic
       else: after.stale[0].path & " names " &
         after.stale[0].missingPacks.join(", "))
    return
  result.ok = true

proc refuseOnStaleMultiPackIndex*(gitBin, gitDir: string): string =
  ## For a caller about to run ``git gc`` or ``git repack`` in the store at
  ## ``gitDir``: rewrite a stale index first (an index is rewritten, never
  ## trusted, because repacking over one compounds a loss), and return
  ## "" when the store is consistent, or a diagnostic naming the store when
  ## it is not, in which case the gc or repack must not run. An index that
  ## cannot be parsed is a refusal too: a repack over an index nobody can
  ## read is exactly what this rule exists to stop.
  let rewrite = rewriteStaleMultiPackIndex(gitBin, gitDir)
  if rewrite.ok:
    return ""
  "refusing to gc or repack " & gitDir & ": its multi-pack-index names " &
    "packs that are not there and could not be rewritten (" &
    rewrite.diagnostic & ")"
