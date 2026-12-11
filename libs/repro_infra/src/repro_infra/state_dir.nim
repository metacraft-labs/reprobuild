## Per-host SYSTEM state directory resolution (M69 —
## System-Profile-And-Infra-Apply.md "State Directory").
##
## The privileged sibling of the M62 home state dir
## (`repro_home_generations/state_dir.nim`). The system state
## directory is owned by root/Administrator and is per-host (never
## synced through the user's dotfiles).
##
## Precedence:
##
##   1. `$REPRO_INFRA_STATE_DIR` (operator / test override, always wins)
##   2. CLI `--state-dir` override
##   3. OS default:
##        - Linux:   `/var/lib/repro/system/`
##        - macOS:   `/Library/Application Support/repro/system/`
##        - Windows: `%PROGRAMDATA%\repro\system\`
##
## On-disk layout (mirrors home scope, plus the M69-specific
## `plans/` and per-generation `log/`):
##
##   <system-state-dir>/
##     generations/<gen-id>/
##       pointer.bin
##       log/apply.log              # RBSL append-only audit log
##     plans/<plan-id>.rbip         # RBIP plan envelopes
##     current / current.txt
##     locks/apply.lock
##     keys/generation.key          # `generation_key`
##     system.nim                   # Windows intent layer lives here
##
## Who may change it: on POSIX the state directory and its layout are 0700
## (`ensureSystemStateDir`). On Windows they are created owned by
## Administrators with a protected DACL that gives SYSTEM and Administrators
## full control and no one else anything (`ProtectedStateDirSddl`; the
## default location's parent, `%PROGRAMDATA%\repro`, also lets Users read:
## `ProtectedReproRootSddl`), and an existing one is used only while that
## still holds (`requireProtectedSystemState`): `%PROGRAMDATA%` lets every
## user create files and folders in what is created below it. A state
## directory named by override is the operator's to protect.

import std/[os]
when defined(posix):
  import std/posix
from repro_core/paths import extendedPath
from repro_core/private_state import ensurePrivateStateDir
from repro_core/windows_acl import PathAcl, PathAclReader, adminOnlyReason,
  AdminOnlyDirSddl, AdminOwnedUsersReadDirSddl
when defined(windows):
  from repro_core/windows_acl import readPathAcl, createDirWithSddl
  from repro_core/process_privilege import processIsPrivileged,
    EPrivilegeQuery
when defined(windows):
  # POSIX writes these markers itself, with temp names add-on recovery knows.
  from repro_core/durable_replace import replaceFileDurably,
    removeStaleDurableTemps

import ./errors
from ./generation_key import GenerationKeyDirName, generationKeyPath

const
  StateDirEnvVar* = "REPRO_INFRA_STATE_DIR"
  GenerationsDirName* = "generations"
  PlansDirName* = "plans"
  LocksDirName* = "locks"
  LogDirName* = "log"
  ApplyLockName* = "apply.lock"
  ApplyLogName* = "apply.log"
  CurrentSymlinkName* = "current"
  CurrentFileNameWindows* = "current.txt"
  PointerFileName* = "pointer.bin"
  PlanFileSuffix* = ".rbip"
  SystemProfileName* = "system.nim"
  ProtectedStateDirSddl* = AdminOnlyDirSddl
    ## The owner and DACL the Windows system state directory and each
    ## directory of its layout are created with: owned by Administrators,
    ## full control for SYSTEM and Administrators, handed down to whatever is
    ## created in it, and nothing for anyone else. Protected (`P`), so the
    ## right to create files and folders `%PROGRAMDATA%` hands every user is
    ## not inherited.
  ProtectedReproRootSddl* = AdminOwnedUsersReadDirSddl
    ## `%PROGRAMDATA%\repro`, which holds the default state directory and
    ## host-wide configuration: as `ProtectedStateDirSddl`, and Users may
    ## read and traverse it.

var cliStateDirOverride: string

proc setStateDirOverride*(path: string) =
  ## CLI-side setter for `--state-dir <path>`. Empty string clears.
  cliStateDirOverride = path

proc clearStateDirOverride*() =
  cliStateDirOverride = ""

proc osDefaultSystemStateDir*(): string =
  when defined(windows):
    let programData = getEnv("PROGRAMDATA")
    if programData.len > 0:
      return programData / "repro" / "system"
    raiseSystemStateDirInvalid(
      "PROGRAMDATA is not set; cannot resolve the per-host system " &
      "state directory on Windows")
  elif defined(macosx):
    return "/Library/Application Support/repro/system"
  else:
    return "/var/lib/repro/system"

proc resolveSystemStateDir*(): string =
  ## Resolve the system state directory in the documented precedence.
  if cliStateDirOverride.len > 0:
    return cliStateDirOverride
  let env = getEnv(StateDirEnvVar)
  if env.len > 0:
    return env
  result = osDefaultSystemStateDir()

# ---------------------------------------------------------------------------
# Sub-path helpers.
# ---------------------------------------------------------------------------

proc generationsRoot*(stateDir: string): string =
  stateDir / GenerationsDirName

proc generationDir*(stateDir, generationId: string): string =
  stateDir / GenerationsDirName / generationId

proc generationDirExists*(stateDir, generationId: string): bool =
  ## True when `generationId` names a directory under
  ## `<state-dir>/generations/`: a committed generation, or an attempt an
  ## uncommitted apply left on disk for audit. The id is compared, byte for
  ## byte, with the names of the directory's entries rather than handed to
  ## the filesystem as a path: so `..`, `a/b`, a differently-cased spelling
  ## on a case-insensitive volume (NTFS, default APFS) or an NTFS stream
  ## suffix (`id::$INDEX_ALLOCATION`) names no generation, even where the
  ## path it would form resolves to a directory.
  ## A dot-prefixed entry is a temporary, not a generation, as
  ## `enumerateSystemGenerations` also treats it.
  if generationId.len == 0 or generationId[0] == '.':
    return false
  let root = extendedPath(generationsRoot(stateDir))
  if not dirExists(root):
    return false
  for kind, name in walkDir(root, relative = true):
    if kind in {pcDir, pcLinkToDir} and name == generationId:
      return true
  false

proc pointerPath*(stateDir, generationId: string): string =
  generationDir(stateDir, generationId) / PointerFileName

proc generationLogDir*(stateDir, generationId: string): string =
  generationDir(stateDir, generationId) / LogDirName

proc applyLogPath*(stateDir, generationId: string): string =
  generationLogDir(stateDir, generationId) / ApplyLogName

proc plansRoot*(stateDir: string): string =
  stateDir / PlansDirName

proc planPath*(stateDir, planId: string): string =
  plansRoot(stateDir) / (planId & PlanFileSuffix)

proc locksDir*(stateDir: string): string =
  stateDir / LocksDirName

proc applyLockPath*(stateDir: string): string =
  locksDir(stateDir) / ApplyLockName

proc systemProfilePath*(stateDir: string): string =
  ## The Windows intent layer (`system.nim`) lives in the system
  ## state dir; on POSIX it lives at `/etc/repro/system.nim` (the
  ## POSIX surface is deferred — Phase A is Windows-first).
  when defined(windows):
    stateDir / SystemProfileName
  else:
    "/etc/repro" / SystemProfileName

proc currentPath*(stateDir: string): string =
  when defined(windows):
    stateDir / CurrentFileNameWindows
  else:
    stateDir / CurrentSymlinkName

var stateAclReader*: PathAclReader = nil
  ## A stand-in for `readPathAcl` that a test sets, to run the Windows check
  ## (`requireSystemStateProtected`) on any platform and for any directory.
  ## Nil in production, where Windows reads the default location's owners
  ## and DACLs with `readPathAcl`.

proc reproRootOf*(stateDir: string): string =
  ## `%PROGRAMDATA%\repro` when `stateDir` is the default Windows state
  ## directory below it, so it is held to the rule too; "" otherwise (an
  ## override's parents are the operator's to choose).
  when defined(windows):
    try:
      let default = osDefaultSystemStateDir()
      if cmpPaths(normalizePathEnd(absolutePath(stateDir)),
          normalizePathEnd(default)) == 0:
        return parentDir(default)
    except ESystemStateDirInvalid:
      discard
  ""

proc protectedStateEntries*(stateDir: string; reproRoot = ""): seq[string] =
  ## What `requireProtectedSystemState` examines, each parent before what is
  ## in it: `reproRoot` when given, the state directory, the directories of
  ## its layout, and the files whose contents decide what is applied or who
  ## holds the apply (`current`, the generation key, the apply lock). A
  ## generation's own files are not listed: what is in a directory only
  ## administrators can change was written by an administrator, and a
  ## generation is used only when its tag verifies (`gen_envelope`).
  if reproRoot.len > 0:
    result.add reproRoot
  result.add stateDir
  result.add generationsRoot(stateDir)
  result.add plansRoot(stateDir)
  result.add locksDir(stateDir)
  result.add stateDir / GenerationKeyDirName
  result.add currentPath(stateDir)
  result.add generationKeyPath(stateDir)
  result.add applyLockPath(stateDir)

proc protectedStateRemedy(path: string; isRoot: bool): string =
  ## How an administrator puts an entry right. `repro` repairs nothing
  ## itself (SPIA-AREQ4), and the commands printed change only the entry
  ## named, never recursively: re-owning a tree's contents would make a
  ## file another account planted in it (a `home.nim`, a Nim module or
  ## configuration file, a generation key with generations tagged by it)
  ## look like an administrator's, and every later check would trust it.
  ## What is left owned by another account stays refused, so the
  ## administrator removes it.
  let isDir = dirExists(path) or path.splitFile.ext.len == 0
  let grants =
    if isDir:
      "*S-1-5-18:(OI)(CI)F *S-1-5-32-544:(OI)(CI)F" &
        (if isRoot: " *S-1-5-32-545:(OI)(CI)RX" else: "")
    else:
      "*S-1-5-18:F *S-1-5-32-544:F"
  let removeFirst =
    if isDir:
      "first remove from it everything no administrator placed there " &
        "(in the state directory, anything but system.nim and what this " &
        "host's applies wrote; when in doubt also remove " &
        "keys\\generation.key, so no earlier generation counts as one " &
        "this host recorded), then "
    else:
      ""
  "repro does not repair this. If no administrator made it so, remove " &
    "it; otherwise, from an elevated shell, " & removeFirst &
    "give this entry alone to Administrators and remove every other " &
    "account's access (icacls \"" & path & "\" /setowner *S-1-5-32-544 " &
    "/C, then icacls \"" & path & "\" /inheritance:r /grant:r " & grants &
    " /C), and run again"

proc requireProtectedSystemState*(stateDir: string; reader: PathAclReader;
                                  reproRoot = "") =
  ## Refuse the system state directory `stateDir` when an entry of
  ## `protectedStateEntries` that exists is owned by, or can be changed by,
  ## an account other than SYSTEM, Administrators or TrustedInstaller, or is
  ## a junction or symbolic link (`adminOnlyReason`): what is in it decides
  ## what an elevated apply does. Raises `ESystemStateDirInvalid` naming the
  ## entry, why, and how an administrator puts it right; nothing is changed
  ## here. `reader` is `readPathAcl` in production
  ## (`requireSystemStateProtected`); a test passes stand-in facts.
  for path in protectedStateEntries(stateDir, reproRoot):
    var facts: PathAcl
    try:
      facts = reader(path)
    except OSError as e:
      raiseSystemStateDirInvalid("refusing to use the system state " &
        "directory " & stateDir & ": cannot read who owns " & path &
        " and who may change it (" & e.msg & "); the system state is " &
        "kept for administrators, so run this command from an elevated " &
        "shell")
    if not facts.exists:
      continue
    let why = adminOnlyReason(facts)
    if why.len > 0:
      raiseSystemStateDirInvalid("refusing to use the system state " &
        "directory " & stateDir & ": " & path & ": " & why & ", and only " &
        "SYSTEM and Administrators may own or change the system state; " &
        protectedStateRemedy(path, isRoot = path == reproRoot))

proc requireSystemStateProtected*(stateDir: string) =
  ## `requireProtectedSystemState`, for a command about to read the system
  ## state (the host registry beside the system profile, the generations)
  ## or write it. On Windows it judges the default location,
  ## `%PROGRAMDATA%\repro\system`, and `%PROGRAMDATA%\repro` above it; a
  ## state directory named by override (`$REPRO_INFRA_STATE_DIR`,
  ## `--state-dir`) is a place the operator chose, and its access is theirs
  ## to set. On POSIX the modes `ensureSystemStateDir` sets say the same.
  ## With `stateAclReader` set, that reader judges any directory.
  let reader = stateAclReader
  if reader != nil:
    requireProtectedSystemState(stateDir, reader, reproRootOf(stateDir))
  else:
    when defined(windows):
      let root = reproRootOf(stateDir)
      if root.len > 0:
        requireProtectedSystemState(stateDir, readPathAcl, root)

type
  ProtectedDirCreator* = proc (path, sddl: string): bool {.gcsafe.}
    ## Create `path` with the security descriptor `sddl` when it is absent
    ## (true), or leave an existing entry as it is (false): `createDirWithSddl`
    ## in production.
  PrivilegeProbe* = proc (): bool {.gcsafe.}
    ## Whether this process holds an elevated token: `processIsPrivileged`
    ## in production.

var
  stateDirCreator*: ProtectedDirCreator = nil
    ## A stand-in for `createDirWithSddl` that a test sets, with
    ## `stateAclReader`, to run `prepareSystemState` on any platform.
  statePrivilegeProbe*: PrivilegeProbe = nil
    ## A stand-in for `processIsPrivileged` that a test sets.
  stateReproRootOverride*: string = ""
    ## A test names the directory that plays `%PROGRAMDATA%\repro`, so a
    ## temporary state directory below it is judged as the default one.

proc protectedLayoutDirs(stateDir, root: string): seq[(string, string)] =
  ## The directories of the default layout, parents first, with the
  ## security descriptor each is created with.
  @[(root, ProtectedReproRootSddl),
    (stateDir, ProtectedStateDirSddl),
    (generationsRoot(stateDir), ProtectedStateDirSddl),
    (plansRoot(stateDir), ProtectedStateDirSddl),
    (locksDir(stateDir), ProtectedStateDirSddl)]

proc prepareProtectedSystemState*(stateDir, root: string;
                                  reader: PathAclReader;
                                  creator: ProtectedDirCreator;
                                  elevated, create: bool) =
  ## Make the machine-scope state at the default location fit to use, before
  ## the command reads, creates or compiles anything below it
  ## (System-Profile-And-Infra-Apply.md SPIA-AREQ1, SPIA-AREQ2):
  ##
  ## 1. Without an elevated token, refuse: the state is kept for
  ##    administrators and a non-elevated process can neither read it nor
  ##    create it protected. Nothing has been read or created.
  ## 2. Judge what exists (`requireProtectedSystemState`), so nothing is
  ##    created below an entry another account controls, a planted junction
  ##    included.
  ## 3. With `create`, create what is missing of the layout, parents first,
  ##    each with its protected security descriptor, so no other code can
  ##    make one of them first with the DACL `%PROGRAMDATA%` hands down.
  ## 4. Judge again: an entry another account created between 2 and 3 is
  ##    refused, not adopted.
  ##
  ## Raises `ESystemStateDirInvalid`. Pure over `reader` and `creator`, so a
  ## test runs it on every platform.
  if not elevated:
    raiseSystemStateDirInvalid("refusing to use the system state " &
      "directory " & stateDir & " without an elevated token: the machine " &
      "scope is kept for administrators, so run this command from an " &
      "elevated shell. A user's own profile (repro home) needs no " &
      "elevation. Nothing was read or created")
  requireProtectedSystemState(stateDir, reader, root)
  if create:
    for (dir, sddl) in protectedLayoutDirs(stateDir, root):
      try:
        discard creator(dir, sddl)
      except OSError as e:
        raiseSystemStateDirInvalid("cannot create the system state " &
          "directory " & dir & ": " & e.msg & "; the system state is " &
          "kept for administrators, so run this command from an elevated " &
          "shell")
    requireProtectedSystemState(stateDir, reader, root)

proc prepareSystemState*(stateDir: string; create = true) =
  ## The first thing a machine-scope command does with the system state
  ## directory `stateDir`, before it reads, creates or compiles anything
  ## below it. On Windows, at the default location `%PROGRAMDATA%\repro\system`
  ## (`reproRootOf`), it runs `prepareProtectedSystemState`: an elevated
  ## token is required, and what is missing of the layout is created owned
  ## by Administrators with protected DACLs before anything else can create
  ## it. `create` is false for a command that only reads the state (list,
  ## history, why, audit). A state directory named by override is the
  ## operator's to protect; it and POSIX get `requireSystemStateProtected`,
  ## and `ensureSystemStateDir` creates their layout as before.
  ## The `state*` stand-ins let a test run the Windows path anywhere.
  let root =
    if stateReproRootOverride.len > 0: stateReproRootOverride
    else: reproRootOf(stateDir)
  if root.len == 0:
    requireSystemStateProtected(stateDir)
    return
  var reader = stateAclReader
  var creator = stateDirCreator
  var probe = statePrivilegeProbe
  when defined(windows):
    if reader == nil: reader = readPathAcl
    if creator == nil:
      creator = proc (path, sddl: string): bool {.gcsafe.} =
        createDirWithSddl(extendedPath(path), sddl)
    if probe == nil:
      probe = proc (): bool {.gcsafe.} =
        try: processIsPrivileged()
        except EPrivilegeQuery: false
  if reader == nil or creator == nil or probe == nil:
    raiseSystemStateDirInvalid("internal: the protected system state " &
      "is prepared only on Windows or with every stand-in set")
  prepareProtectedSystemState(stateDir, root, reader, creator, probe(),
    create)

when defined(windows):
  proc createProtectedStateDirs(stateDir, root: string) =
    ## Create what is missing of the default layout with
    ## `ProtectedStateDirSddl` (`%PROGRAMDATA%\repro`, `root`, with
    ## `ProtectedReproRootSddl`); what exists is left for
    ## `requireProtectedSystemState` to judge.
    try:
      discard createDirWithSddl(extendedPath(root), ProtectedReproRootSddl)
      for dir in [stateDir, generationsRoot(stateDir), plansRoot(stateDir),
                  locksDir(stateDir)]:
        discard createDirWithSddl(extendedPath(dir), ProtectedStateDirSddl)
    except OSError as e:
      raiseSystemStateDirInvalid("cannot create the system state " &
        "directory " & stateDir & ": " & e.msg & "; the system state is " &
        "kept for administrators, so run this command from an elevated " &
        "shell")

proc ensureSystemStateDir*(stateDir: string) =
  ## Create the on-disk layout if missing, then require that only
  ## administrators can change it (`requireSystemStateProtected`). On POSIX
  ## the state directory and each directory of the layout are private to
  ## the account that owns them (0700, set explicitly; an existing state
  ## directory left wider by an earlier `repro` is narrowed): they hold the
  ## applied profile text, which can carry the bytes of files the host keeps
  ## from ordinary accounts (`repro_core/private_state`). On Windows what is
  ## missing of the default location is created owned by Administrators
  ## with `ProtectedStateDirSddl`; an override is created as before.
  when defined(windows):
    let root = reproRootOf(stateDir)
    if root.len > 0:
      createProtectedStateDirs(stateDir, root)
    else:
      for dir in [stateDir, generationsRoot(stateDir), plansRoot(stateDir),
                  locksDir(stateDir)]:
        createDir(extendedPath(dir))
  else:
    ensurePrivateStateDir(extendedPath(stateDir))
    ensurePrivateStateDir(extendedPath(generationsRoot(stateDir)))
    ensurePrivateStateDir(extendedPath(plansRoot(stateDir)))
    ensurePrivateStateDir(extendedPath(locksDir(stateDir)))
  requireSystemStateProtected(stateDir)

# ---------------------------------------------------------------------------
# `current` reader / writer (file form on Windows, symlink on POSIX).
# ---------------------------------------------------------------------------

proc readCurrentGenerationId*(stateDir: string): string =
  let p = currentPath(stateDir)
  when defined(windows):
    if not fileExists(extendedPath(p)):
      return ""
    var raw = readFile(extendedPath(p))
    while raw.len > 0 and raw[^1] in {'\r', '\n', ' ', '\t'}:
      raw.setLen(raw.len - 1)
    return raw
  else:
    if not symlinkExists(extendedPath(p)) and not fileExists(extendedPath(p)):
      return ""
    try:
      return extractFilename(expandSymlink(extendedPath(p)))
    except OSError:
      if fileExists(extendedPath(p)):
        var raw = readFile(extendedPath(p))
        while raw.len > 0 and raw[^1] in {'\r', '\n', ' ', '\t'}:
          raw.setLen(raw.len - 1)
        return raw
      return ""

const InfraMutation {.strdefine: "reproAddonMutation".} = ""
  ## The add-on's compile-time falsifying mutations
  ## (``repro_addon/mutations``); ``current-remove-then-create`` is the one
  ## that lives here. A build without the define contains none of it.

when defined(posix):
  var ODirectory {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint

  proc fsyncDirPath*(dir: string) =
    ## Make a rename or unlink in ``dir`` durable: a rename is atomic but
    ## not durable until its directory is synced.
    let fd = posix.open(dir.cstring, O_RDONLY or ODirectory or O_CLOEXEC)
    if fd < 0:
      raiseOSError(osLastError(), "open directory " & dir)
    try:
      if fsync(fd) != 0:
        raiseOSError(osLastError(), "fsync directory " & dir)
    finally:
      discard posix.close(fd)

proc writeCurrentGenerationId*(stateDir, generationId: string;
                               onPoint: proc(point: string) = nil) =
  ## Move `current` to ``generationId`` -- the commit point of a system
  ## generation. On POSIX it is one ``rename(2)`` of a fresh symlink over
  ## the old one, followed by an fsync of the state directory: a crash
  ## leaves the old `current` or the new one, never none, and once this
  ## returns the new one survives a power cut. ``onPoint`` is a test seam
  ## (the add-on's crash gate); production callers pass nothing.
  ensureSystemStateDir(stateDir)
  let p = currentPath(stateDir)
  when defined(windows):
    # A synced `current.txt` replaces the old one with a write-through
    # rename; the old marker is never removed first.
    discard removeStaleDurableTemps(p)
    replaceFileDurably(p, generationId)
  else:
    let target = generationDir(stateDir, generationId)
    when InfraMutation == "current-remove-then-create":
      # The falsifying mutation: the pre-A5 commit, which removed the old
      # link (durably) before creating the new one -- a crash between leaves
      # no `current` at all, whatever the writeback.
      if symlinkExists(extendedPath(p)) or fileExists(extendedPath(p)):
        try: (removeFile(extendedPath(p)); fsyncDirPath(stateDir)) except OSError: discard
      if onPoint != nil: onPoint("commit-current-removed")
      createSymlink(extendedPath(target), extendedPath(p))
      fsyncDirPath(stateDir)
    else:
      let tmp = p & ".tmp-" & $getCurrentProcessId()
      if symlinkExists(tmp) or fileExists(tmp): removeFile(tmp)
      createSymlink(extendedPath(target), extendedPath(tmp))
      moveFile(tmp, p)              # rename(2): atomic replacement
      fsyncDirPath(stateDir)
