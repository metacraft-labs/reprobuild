## The start stamp of a process and the identity of the boot it runs under:
## what lets a record name one process exactly for as long as it exists, so a
## later reader can prove that process gone without being fooled by pid reuse.
##
## Shared by the daemon's session-writer identity
## (`repro_daemon_core/writer_identity`) and the canonical work tree's
## process-tree record (`canonical_work_dir`). Moved here from
## `writer_identity` so both layers use one prober.
##
## Every probe answers `pssUnknown` when it cannot answer exactly; only an
## authoritative kernel answer is `pssAbsent`. Callers treat unknown as
## present, because declaring a live process dead is the dangerous direction.

import std/[options, strutils]

when defined(posix):
  import std/posix

type
  ProcessStartStatus* = enum
    pssPresent, pssAbsent, pssUnknown

  ProcessStartProbe* = object
    ## Absence is an authoritative kernel answer, never a failed read.
    status*: ProcessStartStatus
    stamp*: string

proc decodeProcStatStartTime*(raw: string): Option[string] =
  ## Field 22 (`starttime`) of one Linux `/proc/<pid>/stat` record, or none
  ## when the record is incomplete or malformed. Pure, so the record format
  ## is checked on every platform, not only where `/proc` exists.
  ##
  ## Only a record ending in the newline that Linux's `do_task_stat` emits
  ## after its last field is complete. A short read cut inside field 22
  ## leaves a numeric prefix ("809" of "8097736") that otherwise reads as a
  ## different start time, i.e. as false proof of pid reuse. None is an
  ## unknown probe, never evidence of death.
  if not raw.endsWith('\n'): return none(string)
  # comm can contain spaces and parentheses: field 22 is counted from
  # its final closing parenthesis, not from whitespace in the whole line.
  let close = raw.rfind(')')
  if close < 0: return none(string)
  let rest = raw[close + 1 .. ^1].strip().splitWhitespace()
  if rest.len < 20 or rest[19].len == 0 or
      not rest[19].allCharsInSet({'0' .. '9'}):
    return none(string)
  try:
    discard parseBiggestUInt(rest[19])
  except ValueError:
    return none(string)
  some(rest[19])

when defined(macosx):
  # `sysctl(CTL_KERN, KERN_PROC, KERN_PROC_PID, pid)` yields `kinfo_proc`, whose
  # `kp_proc.p_starttime` is the process's own start time to microsecond
  # resolution. An absent pid returns success with a ZERO-LENGTH result, which
  # is how "no such process" is told apart from an error.
  #
  # Bound directly because `std/posix` exposes neither `kinfo_proc` nor the
  # KERN_PROC_PID mib. Only the two `timeval` fields are read, through a
  # helper compiled against the real header, so no struct layout is restated
  # here -- restating it is how a binding silently reads the wrong offsets
  # after an SDK bump.
  {.emit: """
#include <sys/types.h>
#include <sys/sysctl.h>
#include <sys/proc.h>

static int repro_proc_start_time(int pid, long long *sec, long long *usec) {
  struct kinfo_proc kp;
  size_t len = sizeof(kp);
  int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, pid };
  if (sysctl(mib, 4, &kp, &len, NULL, 0) != 0) return -1;  /* error */
  if (len == 0) return 1;                                  /* no such process */
  if (len != sizeof(kp)) return -1;
  *sec = (long long)kp.kp_proc.p_starttime.tv_sec;
  *usec = (long long)kp.kp_proc.p_starttime.tv_usec;
  return 0;
}
""".}
  proc reproProcStartTime(pid: cint; sec, usec: ptr int64): cint
    {.importc: "repro_proc_start_time", nodecl.}

  proc probeProcessStart*(pid: int): ProcessStartProbe =
    if pid <= 0 or pid > int(high(int32)):
      return ProcessStartProbe(status: pssUnknown)
    var sec, usec: int64
    case reproProcStartTime(cint(pid), addr sec, addr usec)
    of 1: return ProcessStartProbe(status: pssAbsent)
    of 0:
      if sec > 0 and usec >= 0 and usec < 1_000_000:
        return ProcessStartProbe(status: pssPresent, stamp: $sec & "." & $usec)
    else: discard
    ProcessStartProbe(status: pssUnknown)

elif defined(linux):
  proc probeProcessStart*(pid: int): ProcessStartProbe =
    if pid <= 0 or pid > int(high(int32)):
      return ProcessStartProbe(status: pssUnknown)
    let path = "/proc/" & $pid & "/stat"
    try:
      let stamp = decodeProcStatStartTime(readFile(path))
      if stamp.isNone: return ProcessStartProbe(status: pssUnknown)
      ProcessStartProbe(status: pssPresent, stamp: stamp.get())
    except CatchableError:
      # ENOENT is also possible under hidepid=2. Only ESRCH from kill proves
      # absence; EPERM, malformed data, and failed reads remain uncertainty.
      if kill(Pid(pid), 0) != 0 and errno == ESRCH:
        return ProcessStartProbe(status: pssAbsent)
      ProcessStartProbe(status: pssUnknown)

else:
  proc probeProcessStart*(pid: int): ProcessStartProbe =
    discard pid
    ProcessStartProbe(status: pssUnknown)

proc processStartStamp*(pid: int): string =
  ## Convenience for recording a stamp. Liveness uses the structured probe
  ## so an unavailable stamp is never mistaken for confirmed absence.
  probeProcessStart(pid).stamp

proc exactBootId*(): Option[uint64] =
  ## An id of the running boot, or none when it cannot be read exactly. Only
  ## Linux's (a hash of `/proc/sys/kernel/random/boot_id`) proves a reboot
  ## when it differs: Darwin's is `kern.boottime`, which XNU adjusts on
  ## calendar corrections within one boot, so a caller on Darwin interrogates
  ## the process instead of comparing boots.
  ##
  ## Match shm_gset's authoritative encoding, but never its wall-clock
  ## fallback. Shard warm-up tolerates a drifting id; reclaiming a LIVE
  ## session cannot. Keep this encoding aligned with shm_gset/platform.
  when defined(macosx):
    proc sysctlbyname(name: cstring; oldp: pointer; oldlenp: ptr csize_t;
        newp: pointer; newlen: csize_t): cint
      {.importc, header: "<sys/sysctl.h>".}
    var tv: Timeval
    var size = csize_t(sizeof(tv))
    if sysctlbyname("kern.boottime", addr tv, addr size, nil, 0) == 0 and
        size == csize_t(sizeof(tv)) and int64(tv.tv_sec) > 0 and
        tv.tv_usec >= 0 and tv.tv_usec < 1_000_000:
      return some((uint64(tv.tv_sec) * 1_000_000'u64 +
        uint64(tv.tv_usec)) or 1'u64)
  elif defined(linux):
    try:
      let raw = readFile("/proc/sys/kernel/random/boot_id")
      let uuid = raw.strip()
      if uuid.len != 36: return none(uint64)
      for i, ch in uuid:
        if i in [8, 13, 18, 23]:
          if ch != '-': return none(uint64)
        elif ch notin {'0' .. '9', 'a' .. 'f', 'A' .. 'F'}:
          return none(uint64)
      var h = 1469598103934665603'u64
      for ch in raw:
        if ch != '-' and ch != '\n':
          h = (h xor uint64(ord(ch))) * 1099511628211'u64
      return some(h or 1'u64)
    except CatchableError: discard
  none(uint64)
