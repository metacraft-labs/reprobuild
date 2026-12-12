## The full engine's deploy agent on an add-on host: its ``--secrets-dir`` is
## a ramfs sink (ReproOS Add-On Mode §10.3, *Legacy delivery*; §13 decision
## 199; milestone A20; threat model T17, deviation D8).
##
## Three things live here.
##
## * The **kept envelope**. Plaintext in a ramfs is gone after a reboot, and
##   the agent re-opens a sealed section only for a new sequence. So the
##   verified envelope of the sequence it applied last is kept, sealed, in
##   its state directory (``<state>/deploy-agent/<target>.secrets.rdm``,
##   ``0600`` root): a boot re-materialises from it with no network. Only
##   the recipient key opens it; it is no more secret at rest than the
##   envelope the producer publishes.
## * ``ensureSecretsSink``, the body of ``repro deploy-agent secrets-sink``:
##   make the directory a ramfs mount and fill it. A host whose directory
##   is still on disk (rpi2's ``/var/lib/repro/agent/secrets`` before A20)
##   is **migrated** in an order that never leaves a consumer without its
##   file: a fresh ramfs is mounted at a private staging point, the disk
##   files are copied into it, the staging mount is bound over the
##   directory in one step (a consumer that starts reads either the old
##   disk file or the new ramfs copy, never an empty directory), the copy
##   is compared byte for byte through PID 1's view, and only then are the
##   disk copies overwritten and removed -- from a private mount namespace
##   in which the ramfs is detached, so the covered directory is reached
##   (a crash between the bind and the removal leaves them for the next
##   run, which finds and removes them). Then the kept envelope is opened
##   into the ramfs, and every failed unit that loads a credential from
##   the directory is started again.
## * ``restartCredentialConsumers``: the units that failed because a
##   ``LoadCredential=`` source under the directory was missing (a boot
##   that started them before the sink was filled) are started again.
##
## The agent's own tick never mounts anything: it refuses to open a sealed
## section into a directory that is not a ramfs mount
## (``agent_record.legacySecretsSinkError``). Mounting, migrating and the
## boot are this verb's, which a host runs before the agent's ticks (its
## unit's ``ExecStartPre=``, or a boot unit of its own).

import std/[algorithm, json, os, posix, strutils, times]

import repro_deploy_agent/agent
import repro_deploy_agent/manifest
import repro_deploy_agent/secrets
import repro_peer_cache/auth as peerAuth
import repro_infra/host_exec

import ./addon_secrets
import ./agent_record
import ./ledger
import ./locked_buffer

var
  CloneNewNs {.importc: "CLONE_NEWNS", header: "<sched.h>".}: cint
  MsRec {.importc: "MS_REC", header: "<sys/mount.h>".}: culong
  MsPrivate {.importc: "MS_PRIVATE", header: "<sys/mount.h>".}: culong
  MntDetach {.importc: "MNT_DETACH", header: "<sys/mount.h>".}: cint
  ONoFollowS {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
  ODirectoryS {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint
  OCloExecS {.importc: "O_CLOEXEC", header: "<fcntl.h>".}: cint
  ONonBlockS {.importc: "O_NONBLOCK", header: "<fcntl.h>".}: cint
  AtRemoveDirS {.importc: "AT_REMOVEDIR", header: "<fcntl.h>".}: cint
  AtSymlinkNoFollowS {.importc: "AT_SYMLINK_NOFOLLOW", header: "<fcntl.h>".}: cint

proc c_unshare(flags: cint): cint {.importc: "unshare", header: "<sched.h>".}
proc c_mount(source, target, fstype: cstring; flags: culong;
             data: pointer): cint {.importc: "mount", header: "<sys/mount.h>".}
proc c_umount2(target: cstring; flags: cint): cint
  {.importc: "umount2", header: "<sys/mount.h>".}
proc c_openat(dirfd: cint; path: cstring; flags: cint; mode: Mode): cint
  {.importc: "openat", header: "<fcntl.h>", varargs.}
proc c_unlinkat(dirfd: cint; path: cstring; flags: cint): cint
  {.importc: "unlinkat", header: "<fcntl.h>".}
proc c_fstatat(dirfd: cint; path: cstring; st: var Stat; flags: cint): cint
  {.importc: "fstatat", header: "<sys/stat.h>".}
proc c_fdopendir(fd: cint): ptr DIR {.importc: "fdopendir", header: "<dirent.h>".}
proc c_renameat(olddirfd: cint; oldpath: cstring; newdirfd: cint;
                newpath: cstring): cint {.importc: "renameat", header: "<stdio.h>".}

type
  EngineSinkError* = object of CatchableError

  SinkOptions* = object
    ## One ``repro deploy-agent secrets-sink`` run.
    secretsDir*: string      ## the agent's ``--secrets-dir``
    secretsKey*: string      ## its ``--secrets-key``
    stateDir*: string        ## its ``--state-dir`` (the kept envelope)
    target*: string          ## its ``--target``
    anchors*: peerAuth.TrustAnchors
      ## its ``--allowed-signers``: the kept envelope is verified again
      ## before it is opened.
    hostRoot*: string
      ## The prefix PID 1's view is read and written through
      ## (``hostView("")``: ``/proc/1/root`` as root). A test names "".
    stagingMount*: string
      ## Where the fresh ramfs is mounted before it is bound over the
      ## directory (default ``StagingMountPoint``).
    quiesced*: bool
      ## The host is contained by an operator (decision 51) or its agent
      ## paused by a rollback (§9.3): the sink is still made safe -- the
      ## mount and the scrub only move plaintext off the disk -- but
      ## nothing is written from the kept envelope and no unit is started.
    scrubber*: string
      ## The engine to scrub the covered disk directory with, as a
      ## transient unit of PID 1 (``secrets-sink --scrub-covered``): the
      ## caller may run in a sandbox whose ``/var/lib`` is read-only. ""
      ## scrubs in this process.

  SinkReport* = object
    mounted*: bool                ## this run made the directory a ramfs mount
    migrated*: seq[string]        ## files copied from the disk directory
    scrubbed*: seq[string]        ## disk copies overwritten and removed
    rematerialised*: int          ## files written from the kept envelope
    restarted*: seq[string]       ## failed consumers started again
    notes*: seq[string]

const
  StagingMountPoint* = "/run/repro/engine-secrets-sink"
    ## The fresh ramfs's first mount point, in the host's namespace.
  KeptEnvelopeSuffix* = ".secrets.rdm"
  MaxMigratedBytes* = 64'i64 * 1024 * 1024
    ## The most plaintext a migration copies (the bound A7 puts on one
    ## envelope's payload, ``MaxPlaintextBytes``); more is refused.
  MaxMigratedDepth = 8
  ScrubChunk = 65536
  ScrubTombstonePrefix* = ".repro-scrub-"
    ## A disk copy is renamed to this prefix before it is zeroed, so a
    ## crash between the zeroing and the unlink leaves a name no migration
    ## takes for a secret (a zero-filled credential would otherwise be
    ## copied into the ramfs and served).

# ---------------------------------------------------------------------------
# The kept envelope.
# ---------------------------------------------------------------------------

proc keptEnvelopePath*(stateDir, target: string): string =
  stateDir / "deploy-agent" / (safeTargetName(target) & KeptEnvelopeSuffix)

proc keepSealedEnvelope*(stateDir, target: string; envelope: seq[byte]) =
  ## Keep ``envelope`` (a verified RDMF manifest carrying a sealed
  ## section) as the one a boot re-materialises from: written whole or not
  ## at all, ``0600``. Best-effort: a failure is reported, never raised,
  ## because the apply it follows has already happened.
  try:
    var s = newString(envelope.len)
    for i, b in envelope: s[i] = char(b)
    let path = keptEnvelopePath(stateDir, target)
    # Unchanged on a converged tick: not written again (on an SD card every
    # write wears it).
    if fileExists(path) and getFileSize(path) == s.len and readFile(path) == s:
      return
    createDir(parentDir(path))
    writeFileAtomic(path, s, 0o600)
  except CatchableError as e:
    stderr.writeLine("repro deploy-agent: could not keep the sealed " &
      "envelope for a boot to re-materialise from: " & e.msg)

# ---------------------------------------------------------------------------
# Small descriptor helpers.
# ---------------------------------------------------------------------------

proc errText(): string = osErrorMsg(osLastError())

proc openDirNoFollow(dirfd: cint; name: string): cint =
  c_openat(dirfd, name.cstring,
    O_RDONLY or ODirectoryS or ONoFollowS or OCloExecS, 0.Mode)

proc listAt(fd: cint): seq[string] =
  let dup = posix.dup(fd)
  let d = c_fdopendir(dup)
  if d == nil:
    discard posix.close(dup)
    raise newException(EngineSinkError, "cannot list a directory: " & errText())
  defer: discard closedir(d)
  while true:
    let ent = readdir(d)
    if ent == nil: break
    let name = $cast[cstring](addr ent.d_name)
    if name notin [".", ".."]: result.add(name)
  result.sort()

proc readLockedAt(dirfd: cint; name: string; budget: var int64):
    tuple[data: LockedBytes; mode: int] =
  ## The regular file ``name`` under ``dirfd`` (never followed), read into
  ## a buffer locked in RAM and never dumped (``locked_buffer``): its bytes
  ## are a secret's plaintext.
  let fd = c_openat(dirfd, name.cstring,
    O_RDONLY or ONoFollowS or OCloExecS or ONonBlockS, 0.Mode)
  if fd < 0:
    raise newException(EngineSinkError, "cannot open " & name & ": " & errText())
  defer: discard posix.close(fd)
  var st: Stat
  if fstat(fd, st) != 0 or not S_ISREG(st.st_mode):
    raise newException(EngineSinkError, name & " is not a regular file")
  let size = int64(st.st_size)
  budget -= size
  if budget < 0:
    raise newException(EngineSinkError, "the directory holds more than " &
      $MaxMigratedBytes & " bytes; refusing to migrate it")
  result.mode = int(st.st_mode) and 0o777
  result.data = newLockedBytes(int(size), requireLock = true)
  var off = 0
  while off < int(size):
    let n = posix.read(fd, result.data.toPtr(off), int(size) - off)
    if n < 0: raise newException(EngineSinkError, "read " & name & ": " & errText())
    if n == 0:
      raise newException(EngineSinkError, name & " shrank while it was read")
    off += n

# ---------------------------------------------------------------------------
# Reading the disk directory, writing the ramfs.
# ---------------------------------------------------------------------------

type LegacyFile = object
  rel: string
  mode: int
  data: LockedBytes

proc collectFiles(fd: cint; prefix: string; depth: int; budget: var int64;
                  into: var seq[LegacyFile]) =
  ## Every regular file under the directory ``fd``, in locked buffers.
  ## Anything else (a link, a FIFO, a device) refuses the migration: the
  ## directory is root's, so nothing but the agent put it there, and a copy
  ## that followed it could read anything. A scrub's tombstone
  ## (``ScrubTombstonePrefix``) is no secret and is skipped.
  if depth > MaxMigratedDepth:
    raise newException(EngineSinkError, "nested deeper than " &
      $MaxMigratedDepth & " directories")
  for name in listAt(fd):
    if name.startsWith(ScrubTombstonePrefix): continue
    var st: Stat
    if c_fstatat(fd, name.cstring, st, AtSymlinkNoFollowS) != 0:
      raise newException(EngineSinkError, "cannot stat " & prefix & name &
        ": " & errText())
    if S_ISDIR(st.st_mode):
      let sub = openDirNoFollow(fd, name)
      if sub < 0:
        raise newException(EngineSinkError, "cannot open " & prefix & name &
          ": " & errText())
      try: collectFiles(sub, prefix & name & "/", depth + 1, budget, into)
      finally: discard posix.close(sub)
    elif S_ISREG(st.st_mode):
      var r = readLockedAt(fd, name, budget)
      into.add(LegacyFile(rel: prefix & name, mode: r.mode,
                          data: move(r.data)))
    else:
      raise newException(EngineSinkError, prefix & name & " is neither a " &
        "regular file nor a directory; refusing to migrate past it")

proc writeIntoRamfs(root: string; files: seq[LegacyFile]) =
  ## Write ``files`` under ``root`` (a fresh ramfs) straight from their
  ## locked buffers, each created with its final mode, never through a
  ## link, and checked to be on the ramfs before a byte is written
  ## (``materialiseSecretFromPtr``).
  createDir(root)
  for f in files:
    discard materialiseSecretFromPtr(root, f.rel, uint32(f.mode),
      (if f.data.len > 0: f.data.toPtr else: nil), f.data.len,
      requireRamfs = true)

proc sameContent(root: string; files: seq[LegacyFile]): string =
  ## "" when every file reads back from ``root`` (never followed) with
  ## exactly its bytes.
  let fd = posix.open(root.cstring, O_RDONLY or ODirectoryS or ONoFollowS or
                                    OCloExecS)
  if fd < 0: return root & " cannot be opened: " & errText()
  defer: discard posix.close(fd)
  for f in files:
    var budget = MaxMigratedBytes
    var cur = fd
    var opened: seq[cint]
    var ok = true
    let parts = f.rel.split('/')
    for i in 0 ..< parts.len - 1:
      let sub = openDirNoFollow(cur, parts[i])
      if sub < 0:
        ok = false
        break
      opened.add(sub)
      cur = sub
    var why = ""
    if not ok:
      why = root / f.rel & " is missing"
    else:
      try:
        let back = readLockedAt(cur, parts[^1], budget)
        if back.data.len != f.data.len or (f.data.len > 0 and
            not equalMem(back.data.toPtr, f.data.toPtr, f.data.len)):
          why = root / f.rel & " differs from the disk copy"
      except CatchableError as e:
        why = root / f.rel & " cannot be read back: " & e.msg
    for x in opened: discard posix.close(x)
    if why.len > 0: return why
  ""

# ---------------------------------------------------------------------------
# Mounting, in the host's mount namespace.
# ---------------------------------------------------------------------------

proc hostTool(candidates: openArray[string]; what: string): string =
  result = resolveHostTool(candidates)
  if result.len == 0:
    raise newException(EngineSinkError, what & " is not installed (" &
      candidates.join(" or ") & ")")

proc inHost(argv: openArray[string]; what: string) =
  ## Run ``argv`` as a transient unit of PID 1 (its namespaces, whatever
  ## this process's are) and raise when it fails.
  let r = runInHostNamespaces(argv, timeoutSec = 60)
  if r.exitCode != 0:
    raise newException(EngineSinkError, what & " failed (exit " &
      $r.exitCode & "): " & r.output.strip())

proc mountFreshRamfs(o: SinkOptions; at: string) =
  ## A new, empty ramfs at ``at`` (host namespace), ``0700`` root, with no
  ## set-id, device or exec.
  let mnt = hostTool(["/usr/bin/mount", "/bin/mount"], "mount(8)")
  let umnt = hostTool(["/usr/bin/umount", "/bin/umount"], "umount(8)")
  let mkdirExe = hostTool(["/usr/bin/mkdir", "/bin/mkdir"], "mkdir(1)")
  inHost([mkdirExe, "-p", "-m", "0700", at], "creating " & at)
  # A staging mount a killed run left behind: taken off, never reused.
  for _ in 0 ..< 4:
    if ramfsMountError(o.hostRoot & at).len > 0: break
    let r = runInHostNamespaces([umnt, at], timeoutSec = 60)
    if r.exitCode != 0:
      raise newException(EngineSinkError, "cannot unmount a staging mount " &
        "a killed run left at " & at & " (exit " & $r.exitCode & "): " &
        r.output.strip() & "; a fresh ramfs is not mounted over it")
  if ramfsMountError(o.hostRoot & at).len == 0:
    raise newException(EngineSinkError, at & " is still a ramfs mount " &
      "after four unmounts; a fresh ramfs is not mounted over it")
  inHost([mnt, "-t", "ramfs", "-o",
          "mode=0700,uid=0,gid=0,nosuid,nodev,noexec",
          "repro-engine-secrets", at], "mounting a ramfs on " & at)
  let why = ramfsMountError(o.hostRoot & at)
  if why.len > 0:
    raise newException(EngineSinkError, at & " " & why & " after the mount")

proc takeStagingMountAway*(o: SinkOptions; at: string) =
  ## Unmount the staging point ``at`` -- a second mount of the live sink
  ## once it is bound over the directory -- and remove its (then empty,
  ## on-disk) mount point. Never a recursive removal: while ``at`` is
  ## still a mount, removing what it holds would remove the live secrets.
  let umnt = hostTool(["/usr/bin/umount", "/bin/umount"], "umount(8)")
  for _ in 0 ..< 4:
    if ramfsMountError(o.hostRoot & at).len > 0: break
    let r = runInHostNamespaces([umnt, at], timeoutSec = 60)
    if r.exitCode != 0:
      raise newException(EngineSinkError, "cannot unmount the staging " &
        "mount " & at & " (exit " & $r.exitCode & "): " & r.output.strip() &
        "; it is a second mount of the live secrets and is left in place")
  if ramfsMountError(o.hostRoot & at).len == 0:
    raise newException(EngineSinkError, "the staging point " & at & " is " &
      "still a ramfs mount after four unmounts; it is a second mount of " &
      "the live secrets and is left in place")
  if dirExists(o.hostRoot & at):
    discard posix.rmdir(cstring(o.hostRoot & at))

proc bindOver(o: SinkOptions; src, dst: string) =
  ## Bind the mount at ``src`` over ``dst`` (one step: a reader of ``dst``
  ## sees the old directory or the new mount, nothing between) and take
  ## the staging mount away.
  let mnt = hostTool(["/usr/bin/mount", "/bin/mount"], "mount(8)")
  let umnt = hostTool(["/usr/bin/umount", "/bin/umount"], "umount(8)")
  inHost([mnt, "--bind", src, dst], "binding the ramfs over " & dst)
  takeStagingMountAway(o, src)

# ---------------------------------------------------------------------------
# Scrubbing the disk copies under the mount.
# ---------------------------------------------------------------------------

proc scrubFd(fd: cint; prefix: string; depth: int; into: var seq[string]) =
  ## Overwrite every regular file under ``fd`` with zeros, ``fsync`` it and
  ## remove it; then remove the emptied directories. A best effort against
  ## the flash translation layer (add-on spec §10.3, *Rotation*'s residual
  ## applies): the blocks the filesystem wrote are overwritten in place
  ## before they are freed.
  if depth > MaxMigratedDepth: return
  for name in listAt(fd):
    var st: Stat
    if c_fstatat(fd, name.cstring, st, AtSymlinkNoFollowS) != 0: continue
    if S_ISDIR(st.st_mode):
      let sub = openDirNoFollow(fd, name)
      if sub < 0: continue
      try: scrubFd(sub, prefix & name & "/", depth + 1, into)
      finally: discard posix.close(sub)
      discard c_unlinkat(fd, name.cstring, AtRemoveDirS)
    elif S_ISREG(st.st_mode):
      # Renamed to a tombstone first: a crash after the zeroing leaves a
      # name no later migration copies as a secret.
      var victim = name
      if not name.startsWith(ScrubTombstonePrefix):
        let tomb = ScrubTombstonePrefix & name
        if c_renameat(fd, name.cstring, fd, tomb.cstring) == 0:
          victim = tomb
          discard fsync(fd)
      let f = c_openat(fd, victim.cstring,
        O_WRONLY or ONoFollowS or OCloExecS or ONonBlockS, 0.Mode)
      if f >= 0:
        var st2: Stat
        # A file with another hard link is not zeroed: the other name's
        # bytes are not this directory's to destroy.
        if fstat(f, st2) == 0 and S_ISREG(st2.st_mode) and st2.st_nlink == 1:
          var zeros = newString(ScrubChunk)
          var left = int64(st2.st_size)
          while left > 0:
            let n = int(min(left, ScrubChunk.int64))
            if posix.write(f, addr zeros[0], n) != n: break
            left -= n.int64
          discard fsync(f)
        discard posix.close(f)
      if c_unlinkat(fd, victim.cstring, 0) == 0:
        into.add(prefix & name)
    else:
      # A link or a special file is removed, never followed or written.
      if c_unlinkat(fd, name.cstring, 0) == 0:
        into.add(prefix & name)
  discard fsync(fd)

proc scrubDirectory*(dir: string): tuple[scrubbed: seq[string]; error: string] =
  ## ``scrubFd`` over the directory ``dir`` as this process sees it,
  ## refusing a ramfs (the plaintext the units read is never what is
  ## removed). ``scrubUnderMount`` calls it once the mount is detached.
  let fd = posix.open(dir.cstring, O_RDONLY or ODirectoryS or ONoFollowS or
                                   OCloExecS)
  if fd < 0: return (@[], "cannot open " & dir & ": " & errText())
  defer: discard posix.close(fd)
  if fdFsType(fd) == RamfsMagic:
    return (@[], dir & " is a ramfs; nothing was scrubbed")
  scrubFd(fd, "", 0, result.scrubbed)
  let left = listAt(fd)
  if left.len > 0:
    result.error = dir & " still holds " & left.join(", ") & " after the scrub"

proc scrubUnderMount*(dir: string): tuple[scrubbed: seq[string]; error: string] =
  ## Remove what the disk directory ``dir`` holds UNDER the ramfs mounted
  ## over it. This thread enters a private mount namespace (its ``/``
  ## made private first, so nothing propagates out), detaches the mounts
  ## at ``dir`` there until ``dir`` is no longer a ramfs, and scrubs the
  ## directory that was covered. PID 1's namespace, where the units read
  ## their credentials, keeps the ramfs. Paths to the host's view go
  ## through ``/proc/1/root`` afterwards (``hostView``), which this does
  ## not change. Refuses, scrubbing nothing, when ``dir`` cannot be made
  ## to show something other than a ramfs: the plaintext the units read
  ## must never be the thing removed.
  # Only a directory a ramfs already serves has a covered disk copy to
  # remove. Anything else is the live directory itself, whose files may be
  # the only copy a unit loads: refused, nothing touched.
  let served = ramfsMountError(dir)
  if served.len > 0:
    return (@[], dir & " " & served & "; nothing was scrubbed")
  if c_unshare(CloneNewNs) != 0:
    return (@[], "unshare(CLONE_NEWNS): " & errText())
  if c_mount(nil, "/", nil, MsRec or MsPrivate, nil) != 0:
    return (@[], "making / private: " & errText())
  for _ in 0 ..< 4:
    let fd = posix.open(dir.cstring, O_RDONLY or ODirectoryS or ONoFollowS or
                                     OCloExecS)
    if fd < 0: return (@[], "cannot open " & dir & ": " & errText())
    let onRamfs = fdFsType(fd) == RamfsMagic
    discard posix.close(fd)
    if not onRamfs: break
    if c_umount2(dir.cstring, MntDetach) != 0:
      return (@[], "cannot detach the ramfs at " & dir & " in a private " &
        "namespace: " & errText())
  scrubDirectory(dir)

const ScrubbedPrefix* = "scrubbed: "
const ScrubErrorPrefix* = "scrub-error: "

proc scrubInHost*(engineExe, dir: string):
    tuple[scrubbed: seq[string]; error: string] =
  ## ``scrubUnderMount`` run by ``engineExe`` as a transient unit of PID 1,
  ## in the host's namespaces with no sandbox of the caller's.
  let r = runInHostNamespaces([engineExe, "deploy-agent", "secrets-sink",
    "--scrub-covered", "--secrets-dir", dir], timeoutSec = 300)
  for line in r.output.splitLines():
    if line.startsWith(ScrubbedPrefix):
      result.scrubbed.add(line[ScrubbedPrefix.len .. ^1])
    elif line.startsWith(ScrubErrorPrefix):
      result.error = line[ScrubErrorPrefix.len .. ^1]
  if r.exitCode != 0 and result.error.len == 0:
    result.error = "the scrub exited " & $r.exitCode & ": " & r.output.strip()

# ---------------------------------------------------------------------------
# Consumers that failed for a missing credential.
# ---------------------------------------------------------------------------

proc credentialSourcesUnder*(busctlJson, dir: string): bool =
  ## Whether a unit's ``LoadCredential=`` property, as
  ## ``busctl --json=short get-property`` prints it
  ## (``{"type":"a(ss)","data":[["id","/path"],...]}``), names ``dir``
  ## itself (a directory credential) or a source under it. The property is read over D-Bus because
  ## ``systemctl show`` cannot print an ``a(ss)`` value: it prints
  ## ``LoadCredential=[unprintable]`` (measured with systemd 260), so a
  ## match on its output never succeeds. Anything that does not parse as
  ## that shape names no source.
  ## https://www.freedesktop.org/software/systemd/man/latest/org.freedesktop.systemd1.html
  ## (``Service`` interface, ``LoadCredential``, ``a(ss)``). The switch
  ## accepts only ``LoadCredential=ID:PATH`` for a legacy directory (spec
  ## §10.3), so ``LoadCredentialEncrypted=`` is not read.
  if busctlJson.strip().len == 0: return false
  var node: JsonNode
  try: node = parseJson(busctlJson)
  except CatchableError: return false
  if node.kind != JObject or not node.hasKey("data") or
      node["data"].kind != JArray:
    return false
  for pair in node["data"]:
    if pair.kind != JArray or pair.len != 2 or pair[1].kind != JString:
      continue
    let src = pair[1].getStr()
    if src == dir or src.startsWith(dir & "/"): return true
  false

proc unitObjectPath*(busctlJson: string): string =
  ## The object path in ``busctl --json=short call ... GetUnit`` output
  ## (``{"type":"o","data":["/org/freedesktop/systemd1/unit/..."]}``), or
  ## "" when it is not that shape.
  try:
    let node = parseJson(busctlJson)
    if node.kind == JObject and node.hasKey("data") and
        node["data"].kind == JArray and node["data"].len == 1 and
        node["data"][0].kind == JString and
        node["data"][0].getStr().startsWith("/"):
      return node["data"][0].getStr()
  except CatchableError:
    discard
  ""

proc failedServiceUnits*(listUnits: string): seq[string] =
  ## The service names of ``systemctl list-units --state=failed --plain
  ## --no-legend`` output: on each line the first field that names a
  ## ``.service`` -- a failed unit's line starts with a ``●`` marker on
  ## the bases measured (Debian 13, systemd 257), so the name is not always
  ## the first field.
  for line in listUnits.splitLines():
    for f in line.splitWhitespace():
      if f.endsWith(".service"):
        if f notin result: result.add(f)
        break

const
  ExitCredentials* = 243
    ## systemd's ``EXIT_CREDENTIALS``: the service manager could not set up
    ## a unit's credentials, so its main process never ran (systemd.exec(5),
    ## *Process Exit Codes*;
    ## https://www.freedesktop.org/software/systemd/man/latest/systemd.exec.html#Process%20Exit%20Codes).
  RestartBudgetSec* = 60
    ## The whole restart pass, every unit included: it runs inside the
    ## agent unit's ``ExecStartPre=``, whose start timeout it must not use up.

proc failedForMissingCredential*(showOutput: string): bool =
  ## Whether a ``failed`` unit's ``Result`` and ``ExecMainStatus``, as
  ## ``systemctl show -p Result -p ExecMainStatus`` prints them
  ## (``Key=Value`` lines, in systemd's order, not the arguments'), say it
  ## failed setting up its credentials: status 243, ended as ``exit-code``
  ## or, after repeated attempts, ``start-limit-hit``. Anything else -- an operator's stop
  ## that ended in a non-zero exit, a crash, a bad configuration -- is not
  ## this sink's to undo (spec §10.3, *A consumer that failed is started
  ## again*: an operator's stop is kept).
  var unitResult, status = ""
  for line in showOutput.splitLines():
    let eq = line.find('=')
    if eq <= 0: continue
    case line[0 ..< eq]
    of "Result": unitResult = line[eq + 1 .. ^1].strip()
    of "ExecMainStatus": status = line[eq + 1 .. ^1].strip()
    else: discard
  unitResult in ["exit-code", "start-limit-hit"] and
    status == $ExitCredentials

proc restartCredentialConsumers*(dir: string): seq[string] =
  ## Start again every failed service that failed setting up its
  ## credentials (``failedForMissingCredential``) and whose
  ## ``LoadCredential=`` reads ``dir`` or a source under it: a boot started
  ## it before the sink was filled. Queued, not waited for. The pass stops
  ## at ``RestartBudgetSec``; a unit it did not reach is started by the next
  ## run.
  let systemctl = resolveHostTool(["/usr/bin/systemctl", "/bin/systemctl"])
  let busctl = resolveHostTool(["/usr/bin/busctl", "/bin/busctl"])
  if systemctl.len == 0 or busctl.len == 0: return
  let deadline = epochTime() + RestartBudgetSec.float
  proc left(): int = max(0, int(deadline - epochTime()))
  let failed = runHostTool([systemctl, "list-units", "--state=failed",
    "--type=service", "--plain", "--no-legend", "--no-pager"],
    mergeStderr = false, timeoutSec = 30)
  if failed.exitCode != 0: return
  const Systemd = "org.freedesktop.systemd1"
  for unit in failedServiceUnits(failed.output):
    if left() < 5: break
    let why = runHostTool([systemctl, "show", "-p", "Result", "-p",
      "ExecMainStatus", "--", unit], mergeStderr = false, timeoutSec = left())
    if why.exitCode != 0 or not failedForMissingCredential(why.output):
      continue
    let obj = runHostTool([busctl, "--json=short", "call", "--", Systemd,
      "/org/freedesktop/systemd1", Systemd & ".Manager", "GetUnit", "s", unit],
      mergeStderr = false, timeoutSec = left())
    let path = if obj.exitCode == 0: unitObjectPath(obj.output) else: ""
    if path.len == 0: continue
    let lc = runHostTool([busctl, "--json=short", "get-property", "--",
      Systemd, path, Systemd & ".Service", "LoadCredential"],
      mergeStderr = false, timeoutSec = left())
    if lc.exitCode != 0 or not credentialSourcesUnder(lc.output, dir):
      continue
    if left() < 2: break
    discard runHostTool([systemctl, "reset-failed", "--", unit],
                        timeoutSec = left())
    let r = runHostTool([systemctl, "start", "--no-block", "--", unit],
                        timeoutSec = max(1, left()))
    if r.exitCode == 0: result.add(unit)

# ---------------------------------------------------------------------------
# The kept envelope, opened into the sink.
# ---------------------------------------------------------------------------

proc openSealedLocked*(keyPath, target: string; sealed: SealedSecrets;
                       destDir: string; requireRamfs = true): int =
  ## Open ``sealed`` with the recipient key at ``keyPath`` and write each
  ## entry under ``destDir`` with the plaintext only ever in a buffer locked
  ## in RAM, marked not to be dumped, in a process that writes no core file
  ## and cannot be attached to (``hardenProcessForSecrets``; add-on spec
  ## §10.3, *Plaintext in memory*, decision 25). An entry already holding
  ## its bytes is not written again. Returns the files written.
  hardenProcessForSecrets()
  raiseMemlockLimit()
  if sealed.ciphertext.len > MaxPlaintextBytes:
    raise newException(EngineSinkError, "the sealed section holds " &
      $sealed.ciphertext.len & " bytes, more than the " & $MaxPlaintextBytes &
      " locked in RAM at once")
  let key = peerAuth.loadPrivateKeyFile(keyPath)
  var buf = newLockedBytes(sealed.ciphertext.len, requireLock = true)
  openSecretsInPlace(key, target, sealed, (if buf.len > 0: buf.toPtr else: nil),
                     buf.len)
  createDir(destDir)
  for e in parseEntries(buf):
    let w = materialiseSecretFromPtr(destDir, e.path, e.mode,
      (if e.len > 0: buf.toPtr(e.off) else: nil), e.len, requireRamfs,
      skipIfSame = true)
    if w.written: inc result

proc rematerialiseKept*(o: SinkOptions; notes: var seq[string]): int =
  ## Open the kept envelope into the sink (which the caller has checked):
  ## only when it verifies against ``o.anchors``, names ``o.target`` and
  ## its sequence is the one the agent applied last. Returns the files
  ## written.
  let path = keptEnvelopePath(o.stateDir, o.target)
  if not fileExists(path):
    notes.add("no kept envelope (" & path & "): the next tick writes the " &
      "secrets of the deployment it converges on")
    return 0
  let raw = readFile(path)
  let m = decodeManifest(cast[seq[byte]](raw))
  if o.anchors.isNil or not verifyTrusted(m, o.anchors):
    raise newException(EngineSinkError, "the kept envelope " & path &
      " is not signed by an allowed signer; not opened")
  if m.target != o.target:
    raise newException(EngineSinkError, "the kept envelope names target " &
      m.target & ", not " & o.target)
  let applied = readLastAppliedSequence(AgentConfig(target: o.target,
                                                    stateDir: o.stateDir))
  if m.sequence != applied:
    notes.add("the kept envelope is for sequence " & $m.sequence &
      ", not the applied " & $applied & "; not opened")
    return 0
  if not m.hasSecrets:
    return 0
  openSealedLocked(o.secretsKey, m.target, m.secrets,
                   o.hostRoot & o.secretsDir)

# ---------------------------------------------------------------------------
# The verb.
# ---------------------------------------------------------------------------

proc ensureSecretsSink*(o: SinkOptions): SinkReport =
  ## ``repro deploy-agent secrets-sink``: see the module header. Raises
  ## ``EngineSinkError`` (or an ``OSError``) when the sink cannot be made
  ## safe; nothing on disk is removed unless the ramfs serves its copy.
  let dir = o.secretsDir
  let textRule = legacySecretsDirError(dir)
  if textRule.len > 0:
    raise newException(EngineSinkError, "--secrets-dir " & textRule)
  if geteuid() != 0:
    raise newException(EngineSinkError, "only root may mount the secrets " &
      "sink")
  let host = o.hostRoot & dir
  if not dirExists(host):
    # A host that never had the directory: created 0700 root, below the
    # chain the trust rule checks.
    createDir(host)
    setFilePermissions(host, {fpUserRead, fpUserWrite, fpUserExec})
  let trust = legacySecretsDirTrustError(dir, proc(p: string): LegacyStat =
    lstatLegacy(o.hostRoot & p))
  if trust.len > 0:
    raise newException(EngineSinkError, trust)
  hardenProcessForSecrets()
  raiseMemlockLimit()
  let staging = if o.stagingMount.len > 0: o.stagingMount
                else: StagingMountPoint
  var files: seq[LegacyFile]
  if ramfsMountError(host).len > 0:
    # Not a sink yet: whatever plaintext the directory holds on disk is
    # copied into a fresh ramfs, which then replaces it in one step.
    var budget = MaxMigratedBytes
    let fd = posix.open(host.cstring, O_RDONLY or ODirectoryS or ONoFollowS or
                                      OCloExecS)
    if fd < 0:
      raise newException(EngineSinkError, "cannot open " & dir & ": " & errText())
    try: collectFiles(fd, "", 0, budget, files)
    finally: discard posix.close(fd)
    mountFreshRamfs(o, staging)
    writeIntoRamfs(o.hostRoot & staging, files)
    let same = sameContent(o.hostRoot & staging, files)
    if same.len > 0:
      raise newException(EngineSinkError, "the ramfs copy is wrong (" & same &
        "); the directory was left on disk as it was")
    bindOver(o, staging, dir)
    result.mounted = true
    for f in files: result.migrated.add(f.rel)
  else:
    # A run a crash cut off between the bind and the unmount left the
    # staging point as a second mount of the live sink: taken away (an
    # unmount, never a removal of what it holds).
    takeStagingMountAway(o, staging)
  let now = legacySecretsSinkError(dir, o.hostRoot)
  if now.len > 0:
    raise newException(EngineSinkError, "after the mount, " & now)
  # The units read what PID 1 sees: every migrated file must be there,
  # with its bytes, before a disk copy is touched.
  let served = sameContent(host, files)
  if served.len > 0:
    raise newException(EngineSinkError, "the ramfs over " & dir & " does " &
      "not serve the migrated files in PID 1's view (" & served & "); the " &
      "disk copies are kept")
  # The disk copies under the mount -- this run's, or those of a run a
  # crash cut off before it removed them -- go next, whatever the kept
  # envelope below does.
  let scrub = if o.scrubber.len > 0: scrubInHost(o.scrubber, dir)
              else: scrubUnderMount(dir)
  result.scrubbed = scrub.scrubbed
  var failure = ""
  if scrub.error.len > 0:
    failure = "the sink serves " & dir & ", but its disk copies could not " &
      "all be removed: " & scrub.error
  if o.quiesced:
    result.notes.add("the host is contained or its agent paused: nothing " &
      "was written from the kept envelope and no unit was started")
  else:
    try:
      result.rematerialised = rematerialiseKept(o, result.notes)
    except CatchableError as e:
      if failure.len == 0:
        failure = "the kept envelope could not be opened into " & dir & ": " &
          e.msg
    result.restarted = restartCredentialConsumers(dir)
  if failure.len > 0:
    raise newException(EngineSinkError, failure)
