## Keeping this process's descriptors above 2 out of a child it starts.
##
## THE PROBLEM. A POSIX child inherits every descriptor its parent holds
## without ``FD_CLOEXEC``, and Nim's ``osproc`` -- like plenty of other code --
## creates descriptors without it. Its ``startProcess`` builds its pipes with
## plain ``pipe()`` and ``dup2``s them onto the child's 0/1/2 WITHOUT closing
## the originals, so a process started that way holds extra copies of its own
## stdio pipe ends at numbers above 2, and passes them on to everything it
## starts. A descendant holding a copy of a pipe's write end keeps that pipe
## open: a caller reading the process's output to end of file then waits for
## the descendant to exit, not for the process it started.
##
## THE RULE this module implements is RunQuota's (``closeInheritedChildFds``
## in ``runquota_process.nim``): a child starts with 0, 1 and 2 and nothing
## else. ``osproc``'s spawn offers no hook between ``fork`` and ``exec`` in
## which to close descriptors, so the rule is applied from the PARENT side
## instead: every descriptor above 2 is marked close-on-exec across the spawn,
## and the flags are put back afterwards. Only the flag moves; no descriptor is
## closed, so nothing the process itself is using changes under it.
##
## WHO USES IT. The build engine around io-mon's in-process spawn
## (``beginMonitorSpawnContext``), and ``repro_cli_support`` around the spawn of
## the ``runquotad`` an invocation owns (``startAutoRunQuotaIfNeeded``),
## around the detached post-commit cache push (``spawnAsyncCachePush``) and
## around the detached dev-session supervisor (``startBackgroundSupervisor``).
##
## THE WINDOW IS PROCESS-WIDE. Between the mark and the restore, a spawn made
## by ANOTHER thread also loses every descriptor above 2 it did not ``dup2``
## into place (``dup2`` clears ``FD_CLOEXEC`` on its target, so stdio set up
## through spawn file actions is unaffected). Callers keep the window to the
## one spawn, and state why no other thread of theirs passes a descriptor
## above 2 to a child during it.
##
## THE ONE EXCEPTION: AN ATTESTED RUNQUOTA ENDPOINT. A sandbox creator may run
## the namespace's first process under ``runquota endpoint attest --fd``, which
## leaves an ``O_PATH`` descriptor of the RunQuota socket open and names it in
## ``RUNQUOTA_ENDPOINT_ATTESTED=fd=<n>;path=<path>;sockid=<st_dev>:<st_ino>``.
## A RunQuota client deeper in the tree connects through that descriptor
## instead of resolving the socket path, which inside the namespace may be
## owned by an id the namespace cannot name, or absent. Every launcher between
## the two must therefore pass that one descriptor on, and only when it really
## is the attested socket: ``attestedEndpointDescriptor`` decides, from the
## descriptor as received (``fstat``: it is a socket, and its device and inode
## are the ``sockid`` the variable names), and the launcher hands the result to
## ``markInheritableDescriptorsCloseOnExec`` as its explicit ``keep`` list.
## Anything else keeps NOTHING extra: a malformed value, a missing ``sockid``,
## a closed descriptor, a directory (a directory descriptor would hand the
## child a view of the creator's file system), or an inode mismatch (a reused
## descriptor number). The descriptor is never created, duplicated or
## renumbered here, and the variable is left as it is: a client that finds no
## usable descriptor refuses cleanly by itself. RunQuota's launchers apply the
## same rule in ``closeInheritedChildFds``.
##
## THIS MODULE STARTS NOTHING, so the build engine -- whose imports
## ``t_every_launch_path_is_monitored`` audits for ways to spawn a child --
## can import it.

const AttestedEndpointEnvVar* = "RUNQUOTA_ENDPOINT_ATTESTED"
  ## The variable ``runquota endpoint attest`` sets. Its grammar: ``key=value``
  ## fields separated by ``;``, each key at most once, the keys ``fd``
  ## (decimal), ``path`` (an absolute path, every byte outside
  ## ``A-Z a-z 0-9 . _ - /`` percent-encoded as ``%XX`` with upper-case hex)
  ## and ``sockid`` (two decimals joined by ``:``).

when defined(posix):
  import std/[os, strutils]
  from std/posix import fcntl, F_GETFD, F_SETFD, FD_CLOEXEC, fstat, Stat,
    S_ISSOCK

  proc isAttestationPath(value: string): bool =
    ## ``path`` as the grammar writes it: absolute, and every byte either in
    ## the unreserved set or a ``%XX`` escape with upper-case hex digits.
    if value.len == 0 or value[0] != '/':
      return false
    var i = 0
    while i < value.len:
      let c = value[i]
      if c in {'A'..'Z', 'a'..'z', '0'..'9', '.', '_', '-', '/'}:
        inc i
      elif c == '%' and i + 2 < value.len and
          value[i + 1] in {'0'..'9', 'A'..'F'} and
          value[i + 2] in {'0'..'9', 'A'..'F'}:
        inc i, 3
      else:
        return false
    true

  proc parseDecimal(value: string; parsed: var uint64): bool =
    ## A non-empty run of ASCII digits that fits in 64 bits; nothing else (no
    ## sign, no spaces, no ``0x``).
    if value.len == 0 or value.len > 20 or not value.allCharsInSet(Digits):
      return false
    try:
      parsed = parseBiggestUInt(value)
    except ValueError:
      return false
    true

  proc attestedEndpointDescriptor*(attestation: string): cint =
    ## The descriptor a launcher keeps inheritable for its child because of
    ## ``RUNQUOTA_ENDPOINT_ATTESTED`` (value ``attestation``), or ``-1`` for
    ## none. It is the ``fd`` field's descriptor ONLY when the value is well
    ## formed and carries ``fd``, ``path`` and ``sockid``, the descriptor is
    ## above 2 and open (``fstat`` succeeds), it is a SOCKET, and its
    ## ``st_dev:st_ino`` equal ``sockid``. The check reads the descriptor as
    ## received, whatever its flags; it never changes them.
    result = -1
    if attestation.len == 0:
      return
    var fdText, pathText, sockidText: string
    var seenFd, seenPath, seenSockid = false
    for field in attestation.split(';'):
      let eq = field.find('=')
      if eq <= 0:
        return
      let value = field[eq + 1 .. ^1]
      case field[0 ..< eq]
      of "fd":
        if seenFd: return
        seenFd = true
        fdText = value
      of "path":
        if seenPath: return
        seenPath = true
        pathText = value
      of "sockid":
        if seenSockid: return
        seenSockid = true
        sockidText = value
      else:
        return
    if not (seenFd and seenPath and seenSockid):
      return
    if not isAttestationPath(pathText):
      return
    var fdNumber, dev, ino: uint64
    if not parseDecimal(fdText, fdNumber) or fdNumber <= 2'u64 or
        fdNumber > uint64(high(cint)):
      return
    let colon = sockidText.find(':')
    if colon <= 0 or
        not parseDecimal(sockidText[0 ..< colon], dev) or
        not parseDecimal(sockidText[colon + 1 .. ^1], ino):
      return
    var info: Stat
    if fstat(cint(fdNumber), info) != 0 or not S_ISSOCK(info.st_mode):
      return
    if uint64(info.st_dev) != dev or uint64(info.st_ino) != ino:
      return
    result = cint(fdNumber)

  proc inheritedAttestedEndpoint*(): seq[cint] =
    ## The ``keep`` list for a launcher whose child must be able to lease from
    ## inside a sandbox: the attested endpoint descriptor this process holds,
    ## when ``RUNQUOTA_ENDPOINT_ATTESTED`` names a usable one, else empty.
    let fd = attestedEndpointDescriptor(getEnv(AttestedEndpointEnvVar))
    if fd >= 0:
      result.add(fd)

  proc markInheritableDescriptorsCloseOnExec*(
      keep: openArray[cint] = []): seq[cint] =
    ## Every descriptor above 2 that THIS process holds without
    ## ``FD_CLOEXEC`` is given it, except exactly the descriptors in
    ## ``keep`` (the launcher's explicit allow-list, see
    ## ``inheritedAttestedEndpoint``), and the ones changed are returned so
    ## ``restoreInheritableDescriptors`` can put them back exactly as they
    ## were.
    ##
    ## The descriptor table is ENUMERATED (``/proc/self/fd`` on Linux,
    ## ``/dev/fd`` elsewhere) rather than scanned numerically, for the reason
    ## ``runquota_process.nim`` gives: a loop bounded by ``RLIMIT_NOFILE`` is
    ## a million ``fcntl`` calls on hosts that raise it. A descriptor that
    ## vanishes between the listing and the ``fcntl`` (the listing's own
    ## directory handle, for one) fails the ``F_GETFD`` and is skipped.
    let listing = when defined(linux): "/proc/self/fd" else: "/dev/fd"
    var candidates: seq[cint] = @[]
    try:
      for kind, path in walkDir(listing, relative = true):
        try:
          let fd = parseInt(path)
          if fd > 2:
            candidates.add(cint(fd))
        except ValueError:
          discard
    except OSError:
      return
    for fd in candidates:
      if fd in keep:
        continue
      let flags = fcntl(fd, F_GETFD)
      if flags < 0 or (flags and FD_CLOEXEC) != 0:
        continue
      if fcntl(fd, F_SETFD, flags or FD_CLOEXEC) == 0:
        result.add(fd)

  proc restoreInheritableDescriptors*(changed: openArray[cint]) =
    ## Undoes ``markInheritableDescriptorsCloseOnExec``: clears
    ## ``FD_CLOEXEC`` on exactly the descriptors it changed. A descriptor
    ## closed in between fails the ``F_GETFD`` and is left alone.
    for fd in changed:
      let flags = fcntl(fd, F_GETFD)
      if flags >= 0:
        discard fcntl(fd, F_SETFD, flags and not FD_CLOEXEC)

  proc setCloseOnExec*(fd: cint): bool {.discardable.} =
    ## Marks one descriptor close-on-exec for good -- for a descriptor this
    ## process created and no child of it should ever hold, such as its own
    ## end of a pipe to a child. ``false`` when the descriptor is not open.
    let flags = fcntl(fd, F_GETFD)
    if flags < 0:
      return false
    if (flags and FD_CLOEXEC) != 0:
      return true
    fcntl(fd, F_SETFD, flags or FD_CLOEXEC) == 0
else:
  proc inheritedAttestedEndpoint*(): seq[cint] =
    ## No descriptor attestation off POSIX: a Windows child inherits only the
    ## handles its launcher lists, and none is kept for this.
    @[]
