## The desktop session a consent surface runs in (spec §"Parties", host
## row: one host per user; every session records the desktop it was
## created from, and a surface shows and cancels only its own desktop's
## sessions).
##
## The host learns a consent peer's desktop from its pid, which the
## transport takes from the kernel at accept:
##
## * Linux: the logind session, as `sd_pid_get_session(3)` derives it, from
##   the `session-<id>.scope` unit in `/proc/<pid>/cgroup`.
## * Windows: the terminal-services session, `ProcessIdToSessionId`. The
##   pipe's client pid is advisory (§"The Windows transport"), so on
##   Windows the desktop is too.
## * Elsewhere (macOS reports no peer pid through `getpeereid`), and for a
##   process outside any session: "", the unknown desktop. Sessions of the
##   unknown desktop are seen by every surface that is also of it, which
##   is the one-desktop case.

import std/strutils

proc desktopOfCgroup*(cgroup: string): string =
  ## The logind session id named by a `/proc/<pid>/cgroup` text, "" when
  ## the process is in no session scope (a user service, a system unit).
  for line in cgroup.splitLines:
    # `<hierarchy>:<controllers>:<path>`; the path may itself contain ':'.
    let parts = line.split(':', maxsplit = 2)
    if parts.len < 3: continue
    for comp in parts[2].split('/'):
      if comp.startsWith("session-") and comp.endsWith(".scope"):
        let id = comp["session-".len ..< comp.len - ".scope".len]
        if id.len > 0 and id.allCharsInSet(IdentChars):
          return id
  ""

when defined(windows):
  proc processIdToSessionId(pid: uint32; session: var uint32): int32 {.
    stdcall, dynlib: "kernel32", importc: "ProcessIdToSessionId".}

proc desktopOfPid*(pid: int): string =
  ## The desktop of process `pid`, "" when unknown (see the module
  ## comment).
  if pid <= 0:
    return ""
  when defined(linux):
    try:
      desktopOfCgroup(readFile("/proc/" & $pid & "/cgroup"))
    except IOError, OSError:
      ""
  elif defined(windows):
    var session: uint32
    if processIdToSessionId(uint32(pid), session) != 0:
      "ts-" & $session
    else:
      ""
  else:
    ""
