## The host-wide apply lock: at most one system apply changes a host at a time.
##
## The per-state-directory apply lock (``repro_infra/apply_lock``) serialises
## applies that share a state directory, and only those. Two applies with
## different state directories -- a deploy-agent tick and an operator's
## ``repro infra apply``, or two agents started with different
## ``--state-dir`` -- would otherwise change the same host at once. On rpi2
## (2026-10-30, reprobuild d7c86107b) exactly that happened: a timer-driven
## tick with a mis-rendered ``--state-dir`` ran beside a manual tick, and the
## two corrupted each other's closure realisations. The deploy agent took no
## apply lock at all.
##
## Rules (System-Profile-And-Infra-Apply.md, validation criteria):
##
## * **One path per host**: ``/run/repro-apply.lock`` on Linux and macOS,
##   ``%ProgramData%\repro\locks\host-apply.lock`` on Windows. It is
##   deliberately NOT under ``/run/repro``: that directory is an add-on root,
##   and the add-on preflight refuses anything in it but ``secrets``. A lock
##   file there made every preflight after the first apply incompatible.
## * **Only administrators can touch it.** On Windows the lock lives in a
##   directory created owned by Administrators that SYSTEM and
##   Administrators alone may use (``AdminOnlyDirSddl``), and the file is
##   created the same way (``AdminOnlyFileSddl``); not in ``%ProgramData%``
##   itself, where every user may create files. A lock, or a directory above
##   it, that another account owns or can change is refused
##   (``requireHostLockAdminOnly``). The holder records itself
##   beside the lock (``HostLockHolder``), so a refusal at the deadline names
##   it on Windows too.
## * **Every privileged mutation runs under it**: ``runInfraApply`` and the
##   in-process privileged set, the privileged broker session (Windows), the
##   infra and add-on rollbacks, the add-on apply, bootstrap and switch
##   recovery, and the ReproOS system apply and rollback. Each takes it
##   FIRST, before any state directory's own lock.
## * **Only a privileged process takes it.** The file is created ``0600``
##   by root, so an unprivileged process can neither create nor open it, and
##   no local user can hold it to stall the host's applies. An unprivileged
##   process cannot change the host through ``repro`` either: on Linux and
##   macOS a non-root apply has no broker and is refused before the
##   privileged set, and on Windows its elevated broker takes the lock
##   itself. So a non-privileged acquisition is a no-op.
## * It is an ``flock``, re-entrant within a process (a reference count),
##   and the kernel drops it when the holder dies: there is nothing to
##   reclaim. A second apply waits up to a deadline, then refuses naming the
##   holder's PID. Switch recovery first tries without waiting
##   (``tryAcquireHostApplyLock``): when the holder is the switch that owns
##   the pending marker, that switch started the recovery unit and recovery
##   defers to it; any other holder (a deploy-agent tick) is waited for.
##
## ``REPRO_HOST_APPLY_LOCK`` names another lock file for tests. An
## unprivileged process honours it (and then does lock); root honours it only
## in a binary built with ``-d:reproHostApplyLockTestOverride``, so a
## production root apply can never be pointed at a private lock.

import std/[os, strutils]
import ./file_lock
import ./process_privilege
from ./windows_acl import PathAcl, PathAclReader, adminOnlyReason,
  AdminOnlyFileSddl, AdminOnlyDirSddl, AdminOwnedUsersReadDirSddl
when defined(windows):
  from ./windows_acl import readPathAcl, createDirWithSddl
  from ./process_liveness import processStartTime

export process_privilege.processIsPrivileged

const
  HostApplyLockEnvVar* = "REPRO_HOST_APPLY_LOCK"
  HostApplyLockWaitEnvVar* = "REPRO_HOST_APPLY_LOCK_WAIT_SECONDS"
  SystemHostApplyLockPath* = "/run/repro-apply.lock"
  WindowsHostApplyLockName* = "host-apply.lock"
  HostLockHolderSuffix* = ".holder"
    ## The holder's record, beside the lock (Windows).
  DefaultHostApplyLockWaitSeconds* = 600
    ## A deploy-agent tick that meets an operator apply waits this long,
    ## then refuses (the next tick retries).
  RootMayOverrideHostLock* = defined(reproHostApplyLockTestOverride)

type
  HostApplyLock* = object
    held: bool

  EHostApplyLockRefused* = object of IOError
    ## The host apply lock, or a directory above it, is owned or can be
    ## changed by an account other than SYSTEM or an administrator.

  HostLockHolder* = object
    ## What the holder of the host apply lock records beside it.
    pid*: int
    started*: int64   ## the holder's process start time, as the OS reports it
    what*: string     ## the command holding it

var
  hostLock: ReproFileLock
  hostLockDepth = 0
  hostLockAclReader*: PathAclReader = nil
    ## A stand-in for `readPathAcl` a test sets, to run the check
    ## (`requireHostLockAdminOnly`) on any platform and for any lock path.
    ## Nil in production, where Windows reads the host lock's own.

proc windowsHostApplyLockPath*(programData: string): string =
  ## Pure: the Windows host apply lock,
  ## ``%ProgramData%\repro\locks\host-apply.lock``.
  (if programData.len > 0: programData else: "C:\\ProgramData") / "repro" /
    "locks" / WindowsHostApplyLockName

proc hostLockEntries*(lockPath: string; reproRoot = ""): seq[string] =
  ## What `requireHostLockAdminOnly` examines, each parent before what is in
  ## it: `reproRoot` when given, the lock's directory, the lock.
  if reproRoot.len > 0:
    result.add reproRoot
  result.add parentDir(lockPath)
  result.add lockPath

proc requireHostLockAdminOnly*(lockPath, what: string; reader: PathAclReader;
                               reproRoot = "") =
  ## Refuse the host apply lock at `lockPath` when it, its directory or
  ## `reproRoot` exists and is owned by, or can be changed by, an account
  ## other than SYSTEM or an administrator, or is a junction or symbolic
  ## link (`adminOnlyReason`). Raises `EHostApplyLockRefused` naming the
  ## entry and why; nothing is changed.
  for path in hostLockEntries(lockPath, reproRoot):
    var facts: PathAcl
    try:
      facts = reader(path)
    except OSError as e:
      raise newException(EHostApplyLockRefused, what &
        ": refusing to take the host apply lock " & lockPath &
        ": cannot read who owns " & path & " (" & e.msg & ")")
    if not facts.exists:
      continue
    let why = adminOnlyReason(facts)
    if why.len > 0:
      raise newException(EHostApplyLockRefused, what &
        ": refusing to take the host apply lock " & lockPath & ": " & path &
        ": " & why & ", and only SYSTEM and Administrators may own or " &
        "change it; if no administrator made it so, remove it and run again")

proc formatHostLockHolder*(h: HostLockHolder): string =
  "pid=" & $h.pid & "\nstarted=" & $h.started & "\nwhat=" &
    h.what.replace('\n', ' ').replace('\r', ' ') & "\n"

proc parseHostLockHolder*(text: string): HostLockHolder =
  ## The record `formatHostLockHolder` wrote; pid 0 when `text` holds none.
  for line in text.splitLines():
    let eq = line.find('=')
    if eq <= 0:
      continue
    let value = line[eq + 1 .. ^1]
    case line[0 ..< eq]
    of "pid":
      try: result.pid = parseInt(value)
      except ValueError: return HostLockHolder()
    of "started":
      try: result.started = parseBiggestInt(value)
      except ValueError: return HostLockHolder()
    of "what":
      result.what = value
    else:
      discard

proc describeHostLockHolder*(h: HostLockHolder; liveStart: int64): string =
  ## Who holds the lock, for the refusal at the deadline: `liveStart` is the
  ## start time process `h.pid` has now (0 when no such process runs). A
  ## different start time means the pid now names another process, so the
  ## recorded holder has exited.
  if h.pid <= 0:
    return "its holder recorded nothing"
  if liveStart != 0 and liveStart == h.started:
    return "held by process " & $h.pid & " (" & h.what & ")"
  "the last recorded holder, process " & $h.pid & " (" & h.what &
    "), has exited; the holder now is a process that did not record itself"

when defined(windows):
  proc recordHostLockHolder(lockPath, what: string) =
    let pid = getCurrentProcessId()
    try:
      writeFile(lockPath & HostLockHolderSuffix, formatHostLockHolder(
        HostLockHolder(pid: pid, started: processStartTime(pid), what: what)))
    except IOError, OSError:
      discard   # the record only names the holder; the lock is held

  proc recordedHolder(lockPath: string): string =
    var h: HostLockHolder
    try:
      h = parseHostLockHolder(readFile(lockPath & HostLockHolderSuffix))
    except IOError, OSError:
      discard
    describeHostLockHolder(h, if h.pid > 0: processStartTime(h.pid) else: 0)

  proc prepareWindowsHostLockDir(lockPath: string) =
    ## Create ``%ProgramData%\repro`` and its ``locks`` owned by
    ## Administrators when missing; what exists is judged, not changed.
    let locks = parentDir(lockPath)
    discard createDirWithSddl(parentDir(locks), AdminOwnedUsersReadDirSddl)
    discard createDirWithSddl(locks, AdminOnlyDirSddl)


proc hostApplyLockPathFor*(privileged: bool; env: string;
                           programData = ""): string =
  ## Pure: the lock file for a process, given ``REPRO_HOST_APPLY_LOCK``.
  if env.len > 0 and (not privileged or RootMayOverrideHostLock):
    return env
  when defined(windows):
    windowsHostApplyLockPath(programData)
  else:
    discard programData
    SystemHostApplyLockPath

proc hostApplyLockPath*(privileged = processIsPrivileged()): string =
  hostApplyLockPathFor(privileged, getEnv(HostApplyLockEnvVar),
    getEnv("ProgramData"))

proc hostApplyLockWaitMs*(): int =
  let raw = getEnv(HostApplyLockWaitEnvVar).strip()
  var seconds = DefaultHostApplyLockWaitSeconds
  if raw.len > 0:
    try: seconds = max(0, parseInt(raw))
    except ValueError: discard
  seconds * 1000

proc acquireHostApplyLock*(what: string; waitMs = hostApplyLockWaitMs();
                           privileged = processIsPrivileged()):
    HostApplyLock =
  ## Take the host-wide apply lock for ``what`` (named in the refusal).
  ## Re-entrant within the process. A process that is not ``privileged``
  ## takes nothing (see the module header) unless a test lock is named.
  ## Raises ``ELockTimeout`` when another process still holds it after
  ## ``waitMs``.
  if hostLockDepth > 0:
    inc hostLockDepth
    return HostApplyLock(held: true)
  let override = getEnv(HostApplyLockEnvVar)
  if not privileged and override.len == 0:
    return HostApplyLock(held: false)
  let path = hostApplyLockPathFor(privileged, override, getEnv("ProgramData"))
  let isHostLock = override.len == 0 or path != override
  if hostLockAclReader != nil:
    requireHostLockAdminOnly(path, what, hostLockAclReader)
  else:
    when defined(windows):
      if isHostLock:
        prepareWindowsHostLockDir(path)
        requireHostLockAdminOnly(path, what, readPathAcl,
          parentDir(parentDir(path)))
  try:
    hostLock = acquireExclusiveLockWithin(path, waitMs, mode = 0o600,
      windowsSddl = AdminOnlyFileSddl)
  except ELockTimeout as e:
    var holder = ""
    when defined(windows):
      holder = "; " & recordedHolder(path)
    e.msg = what & ": another apply is changing this host (" & e.msg &
      holder & ")"
    raise
  when defined(windows):
    recordHostLockHolder(path, what)
  discard isHostLock
  hostLockDepth = 1
  HostApplyLock(held: true)

proc tryAcquireHostApplyLock*(what: string;
                              privileged = processIsPrivileged()):
    tuple[lock: HostApplyLock; holder: string; holderPids: seq[int]] =
  ## Zero-wait form: ``lock.held`` false, ``holder`` describing who has it
  ## and ``holderPids`` naming them (from /proc/locks) when another process
  ## holds it now.
  try:
    result.lock = acquireHostApplyLock(what, 0, privileged)
  except ELockTimeout as e:
    result.holder = e.msg
    result.holderPids = e.holderPids

proc release*(lock: var HostApplyLock) =
  ## Release one reference; the flock is dropped with the last.
  if not lock.held: return
  lock.held = false
  dec hostLockDepth
  if hostLockDepth == 0:
    releaseExclusiveFileLock(hostLock)

proc hostApplyLockHeldHere*(): bool =
  hostLockDepth > 0
