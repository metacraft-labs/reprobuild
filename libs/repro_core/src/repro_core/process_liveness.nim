## Whether a process id names a running process, and when that process
## started (`processStartTime`), so that a recorded owner can be told from
## a later process that was given the same id.
##
## Shared by every owner-liveness rule that reclaims something a dead
## process left behind: the ``repro infra apply`` lock and the static-tree
## markers (``repro_infra/apply_lock``), and the git pack temporaries an
## interrupted repack leaves in a shared clone pool
## (``repro_workspace_vcs/shared_clones``).

import std/strutils
when defined(windows):
  import std/winlean
else:
  import std/posix

when defined(windows):
  const
    StillActive: DWORD = 259
    ProcessQueryLimitedInformation: DWORD = 0x1000
    # Win32 code returned by OpenProcess for a pid that does not exist.
    # Declared here because std/winlean does not export it.
    ErrorInvalidParameter: int32 = 87

  proc openProcessK32(desiredAccess: DWORD; inheritHandle: WINBOOL;
                      processId: DWORD): Handle
    {.importc: "OpenProcess", stdcall, dynlib: "kernel32".}

  proc getExitCodeProcessK32(process: Handle; exitCode: ptr DWORD): WINBOOL
    {.importc: "GetExitCodeProcess", stdcall, dynlib: "kernel32".}

proc processAlive*(pid: int): bool =
  ## True when a process with `pid` currently exists.
  ##
  ## Deliberately conservative: anything we cannot positively establish as
  ## dead is reported ALIVE, so an unexpected probe failure preserves what
  ## the process owns (a lock, a temporary file) rather than reclaiming it
  ## from under a running owner. A reused pid errs the same way.
  if pid <= 0:
    return false
  when defined(windows):
    let h = openProcessK32(ProcessQueryLimitedInformation, 0, DWORD(pid))
    if h == 0:
      # Cannot open: the process is gone (ERROR_INVALID_PARAMETER) or we
      # lack rights to it (ERROR_ACCESS_DENIED). Access-denied implies it
      # EXISTS, so only treat "not found" as dead.
      return getLastError() != ErrorInvalidParameter
    defer: discard closeHandle(h)
    var code: DWORD = 0
    if getExitCodeProcessK32(h, addr code) == 0:
      return true
    code == StillActive
  else:
    # kill(pid, 0) performs the permission + existence checks without
    # sending a signal: ESRCH means gone, EPERM means it exists but is
    # owned by another user.
    if posix.kill(Pid(pid), cint(0)) == 0:
      return true
    errno != ESRCH

when defined(windows):
  proc getProcessTimesK32(process: Handle; creation, exit, kernel,
                          user: var FILETIME): WINBOOL
    {.importc: "GetProcessTimes", stdcall, dynlib: "kernel32".}

proc parseProcStatStartTime*(stat: string): int64 =
  ## Pure: the start time (field 22, clock ticks after boot) in the text of
  ## a Linux ``/proc/<pid>/stat``; 0 when it cannot be read. The command
  ## name (field 2) is in parentheses and may itself hold spaces and
  ## parentheses, so the fields are counted after its LAST ``)``.
  let close = stat.rfind(')')
  if close < 0:
    return 0
  let fields = stat[close + 1 .. ^1].splitWhitespace()
  # fields[0] is field 3 (state), so field 22 is fields[19].
  if fields.len < 20:
    return 0
  try:
    result = int64(parseBiggestInt(fields[19]))
  except ValueError:
    result = 0

proc processStartTime*(pid: int): int64 =
  ## When process `pid` started, in the platform's own unit -- Linux: clock
  ## ticks after boot (``/proc/<pid>/stat``); Windows: the creation time
  ## (``GetProcessTimes``) -- or 0 when no such process runs or this
  ## platform cannot tell. Two readings for one process are equal; a later
  ## process given the same id has another value.
  if pid <= 0:
    return 0
  when defined(windows):
    let h = openProcessK32(ProcessQueryLimitedInformation, 0, DWORD(pid))
    if h == 0:
      return 0
    defer: discard closeHandle(h)
    var creation, exit, kernel, user: FILETIME
    if getProcessTimesK32(h, creation, exit, kernel, user) == 0:
      return 0
    if exit.dwLowDateTime != 0 or exit.dwHighDateTime != 0:
      return 0
    (int64(cast[uint32](creation.dwHighDateTime)) shl 32) or
      int64(cast[uint32](creation.dwLowDateTime))
  elif defined(linux):
    try:
      parseProcStatStartTime(readFile("/proc/" & $pid & "/stat"))
    except IOError, OSError:
      0
  else:
    0
