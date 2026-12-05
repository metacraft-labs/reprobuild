## Who wrote a session record, and is that writer still running?
##
## A session record left non-terminal by a crashed or killed `repro build` is
## indistinguishable, to everything that reads it, from a build still in
## flight. On the machine this was found on, 19 records sat in `state=running`
## with writers dead for up to three weeks; `restartCandidateReady` counted
## them as live work and the dev self-restart was PERMANENTLY DEFERRED,
## logging about it 949,394 times.
##
## The question "is that writer still running" has to be answered EXACTLY,
## not approximated, and the two obvious approximations both fail:
##
## * **"the pid is not alive"** is defeated by pid reuse. A recycled pid makes
##   a dead writer look live, which leaves the bug in place, and on a busy
##   machine pid reuse is not rare.
## * **"the record predates the current daemon"** misclassifies a long-running
##   build that legitimately spans a daemon restart -- a real and ordinary
##   thing for a large build -- as abandoned.
##
## So the writer records a triple that pins its own identity for as long as it
## exists: the boot it is running under, its pid, and its own start time. A
## recycled pid fails the start-time comparison. Linux's boot UUID also proves
## a reboot; Darwin's calendar-based boot stamp can change within one boot.
##
## THE FAILURE DIRECTION IS ASYMMETRIC AND THE CODE LEANS THE SAFE WAY.
## Declaring a LIVE writer dead is far worse than the reverse: two builds
## would believe they own one session. So every path that cannot establish
## identity exactly -- an unparsable stamp, a platform with no start time, a
## probe that errors -- answers `wlUnknown`, and the caller treats unknown as
## LIVE and never reclaims. A record that lingers costs a deferred restart; a
## record reclaimed out from under its writer corrupts a build.
##
## Boot provenance is part of new identities. Legacy triples used boot sources
## that changed across releases (including a wall-clock fallback on Darwin),
## so their boot values cannot prove death. They require process interrogation.
## Only a recognized version and Linux's native boot UUID permit a boot-only
## shortcut. Darwin always requires process interrogation, independently of
## current boot-probe availability, because calendar corrections adjust
## `kern.boottime` while live writers retain their recorded boot stamps.

import std/[options, strutils]

import repro_core/process_start
export process_start

when defined(posix):
  import std/posix

type
  WriterIdentity* = object
    ## Enough to recognise one process for as long as it runs. Empty
    ## `startStamp` means "not established"; see `wlUnknown`.
    bootSource*: string  ## Empty for an unversioned legacy triple.
    bootId*: uint64
    pid*: int
    startStamp*: string

  WriterLiveness* = enum
    wlLive        ## the recorded writer is running right now
    wlDead        ## provably gone: comparable boot differs, absent or reused pid
    wlUnknown     ## identity could not be established; callers MUST assume live

const WriterIdentityFieldSep = ':'
const NativeWriterBootSource =
  when defined(macosx): "darwin-kern-boottime-us-or1"
  elif defined(linux): "linux-boot-uuid-fnv1a64-or1"
  else: "unsupported"

proc currentWriterIdentity*(): WriterIdentity =
  ## The identity of THIS process, to be written into a session record.
  let pid = when defined(posix): int(getpid()) else: 0
  let boot = exactBootId()
  if boot.isNone: return WriterIdentity()
  WriterIdentity(bootSource: NativeWriterBootSource, bootId: boot.get(),
    pid: pid, startStamp: processStartStamp(pid))

proc encodeWriterIdentity*(identity: WriterIdentity): string =
  ## `v1:<source>:<bootId>:<pid>:<startStamp>` for a current identity;
  ## preserve legacy triples when encoding a decoded legacy identity.
  ## "" when the start stamp is unknown, so an
  ## unestablished identity is stored as absent rather than as a partial
  ## triple that later reads as authoritative.
  if identity.startStamp.len == 0:
    return ""
  let prefix = if identity.bootSource.len > 0:
    "v1:" & identity.bootSource & ":"
  else: ""
  prefix & $identity.bootId & WriterIdentityFieldSep & $identity.pid &
    WriterIdentityFieldSep & identity.startStamp

proc canonicalDecimalInRange(text: string; minimum, maximum: uint64): bool =
  # Native probes emit unpadded unsigned decimal components. Accepting another
  # spelling would make string inequality falsely prove that a live pid was
  # reused. Check the spelling and the native range before any comparison.
  if text.len == 0 or not text.allCharsInSet({'0' .. '9'}) or
      (text.len > 1 and text[0] == '0'):
    return false
  try:
    let value = parseBiggestUInt(text)
    value >= minimum and value <= maximum
  except ValueError:
    false

proc canonicalStartStamp(stamp: string): bool =
  when defined(macosx):
    let parts = stamp.split('.')
    parts.len == 2 and
      canonicalDecimalInRange(parts[0], 1'u64, uint64(high(int64))) and
      canonicalDecimalInRange(parts[1], 0'u64, 999_999'u64)
  elif defined(linux):
    canonicalDecimalInRange(stamp, 0'u64, high(uint64))
  else:
    false

proc decodeWriterIdentity*(encoded: string): Option[WriterIdentity] =
  ## Accept a recognized v1 record or a legacy triple with a canonical native
  ## start stamp. A partially parsable
  ## value is NOT repaired into a usable identity: half an identity answers
  ## the liveness question wrongly, and `none` answers it `wlUnknown`.
  if encoded.len == 0:
    return none(WriterIdentity)
  var parts = encoded.split(WriterIdentityFieldSep)
  var source = ""
  if parts.len == 5:
    # Unknown versions or sources cannot borrow this version's comparison
    # rules. Older daemons similarly reject v1 rather than reclaiming it.
    if parts[0] != "v1" or parts[1] != NativeWriterBootSource:
      return none(WriterIdentity)
    source = parts[1]
    parts = parts[2 .. 4]
  if parts.len != 3 or not canonicalStartStamp(parts[2]):
    return none(WriterIdentity)
  try:
    some(WriterIdentity(bootSource: source, bootId: parseBiggestUInt(parts[0]),
      pid: parseInt(parts[1]), startStamp: parts[2]))
  except ValueError:
    none(WriterIdentity)

proc writerLiveness*(encoded: string): WriterLiveness =
  ## Is the writer named by `encoded` still running?
  ##
  ## Every uncertain answer is `wlUnknown`, which callers treat as live. The
  ## only `wlDead` is a proven different Linux boot, absent pid, or reused pid.
  let parsed = decodeWriterIdentity(encoded)
  if parsed.isNone:
    return wlUnknown
  let identity = parsed.get()
  when not defined(macosx):
    if identity.bootSource == NativeWriterBootSource:
      let currentBoot = exactBootId()
      if currentBoot.isNone: return wlUnknown
      if identity.bootId != currentBoot.get():
        # Linux's native UUID is stable for a boot; a legacy mismatch might
        # only mean that a different release chose a different source.
        return wlDead
  # Neither legacy boot values nor Darwin's calendar-based boot stamp can
  # prove death. In particular, XNU adjusts kern.boottime on calendar changes:
  # https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/osfmk/kern/clock.c
  # Interrogate the process even if the current boot probe is unavailable.
  let probe = probeProcessStart(identity.pid)
  case probe.status
  of pssUnknown: wlUnknown
  of pssAbsent: wlDead
  of pssPresent:
    if probe.stamp == identity.startStamp: wlLive
    else: wlDead  # Successful interrogation proves this pid was reused.
