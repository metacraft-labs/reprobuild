## The host's RunQuota daemon, reached from a build a test runs in a user and
## mount namespace of its own.
##
## WHY THE HOST ENDPOINT CANNOT BE USED AS IT IS. A test that needs a private
## mount (`unshare -rm`, then a nested user namespace mapping back to the real
## uid) runs `repro build` in a user namespace that maps only the caller's
## uid and gid. Every other owner reads as the overflow uid and gid (65534)
## there, the `runquota` account that owns the host's rendezvous directory
## (`/run/runquota`) among them. The client's rendezvous check is right to
## refuse that directory: from inside the namespace an unmapped owner cannot
## be told apart from any other user, and a rendezvous another user controls
## is one another user can replace. So the build fails before any action runs:
##
##   RunQuota endpoint /run/runquota/runquotad.sock exists but cannot be used:
##   runquota endpoint directory /run/runquota: refusing a path owned by uid
##   65534 with mode 0750; configured daemon owner uid ...
##
## Turning RunQuota off for those builds (`REPROBUILD_NO_RUNQUOTA=1`) is no
## answer either: the namespaced build then runs under a different admission
## path than every other build of the test, which compares their run counts.
##
## WHAT THIS DOES INSTEAD. The same thing a sandbox that shares the host's
## kernel does to reach the host daemon from its own user namespace: as root of
## the outer namespace, it binds the host socket's INODE to a holder file
## outside the directory, mounts a private tmpfs over the rendezvous
## directory (mode `0750`, owned by the caller's own uid and gid, which is
## what the outer namespace's root maps to), binds the socket inode into
## it under its own name, and seals the directory read-only, so the build
## can neither replace the socket nor create anything beside it (the socket
## itself cannot be unlinked either: it is a mount point). The build then
## names the caller's own uid and gid as the rendezvous owner
## (`RUNQUOTA_ENDPOINT_OWNER_UID`, `RUNQUOTA_ENDPOINT_GROUP`, both numeric).
## The client's check passes on a
## directory the caller really owns, the kernel still checks the `connect`
## against the socket inode's host owner, group and mode, and the daemon sees
## the real peer credentials. Nothing about the check is relaxed; the same
## daemon admits the build as admits every other build of the test.
##
## WHEN IT DOES NOTHING. The rendezvous only has to move when its directory
## is owned by somebody else. When the endpoint does not exist (no host
## daemon: `repro` starts the caller's per-user one, under a directory the
## caller owns), when it cannot be looked at (the caller is not in the
## `runquota` group: the build reports that inside the namespace exactly as
## it would outside), or when its directory is the caller's own (a private
## `RUNQUOTA_SOCKET` a test runner exported), the namespace sees what the
## host sees and needs no help.
##
## NO MOCKS: the host's real daemon and socket, real mounts in a real
## namespace.

import std/[os, strutils]

when defined(linux):
  import std/posix
  import runquota_ipc

type NamespacedRunQuota* = object
  mounts*: string
    ## Shell commands to run as root of the outer namespace, before the
    ## nested `unshare` maps back to the real uid; "" when none are needed.
    ## Joined with `&&`, so a failure aborts the build with the mount's own
    ## error.
  env*: string
    ## `NAME=value ` assignments to put before the build command; "" when
    ## none are needed. Ends in a space when not empty.

proc runquotaReachInNamespace*(holderDir: string): NamespacedRunQuota =
  ## How a build in the test's namespace reaches the endpoint `repro` would
  ## use outside it (`RUNQUOTA_SOCKET`, else the host-wide default).
  ## `holderDir` is an existing directory of the caller's, outside every
  ## path the namespace mounts over; the socket inode is held in a file
  ## there while the rendezvous directory is replaced. The directory is
  ## replaced WHOLE, so everything else in it is hidden from the build: it
  ## must be a directory of RunQuota's own (`/run/runquota`, or the
  ## directory of a `RUNQUOTA_SOCKET`), as the client's rendezvous rules
  ## already expect.
  when defined(linux):
    let endpoint = defaultEndpoint()
    if endpoint.kind != endpointUnixSocket:
      return
    let slash = endpoint.path.rfind('/')
    if slash <= 0:
      return
    let dir = endpoint.path[0 ..< slash]
    let name = endpoint.path[slash + 1 .. ^1]
    var socketStat, dirStat: Stat
    if lstat(endpoint.path.cstring, socketStat) != 0 or
        not S_ISSOCK(socketStat.st_mode):
      return
    if stat(dir.cstring, dirStat) != 0 or dirStat.st_uid == getuid():
      return
    let holder = holderDir / "runquota-endpoint-holder"
    let socket = dir / name
    result.mounts = "touch " & quoteShell(holder) &
      " && mount --bind " & quoteShell(endpoint.path) & " " &
        quoteShell(holder) &
      " && mount -t tmpfs -o mode=0750 tmpfs " & quoteShell(dir) &
      " && touch " & quoteShell(socket) &
      " && mount --bind " & quoteShell(holder) & " " & quoteShell(socket) &
      # A bind remount changes only this mount's flags: a plain tmpfs remount
      # re-parses the uid the mount was made with, which the namespace's
      # root cannot name, and fails.
      " && mount -o remount,bind,ro " & quoteShell(dir)
    result.env = "RUNQUOTA_ENDPOINT_OWNER_UID=" & $getuid() &
      " RUNQUOTA_ENDPOINT_GROUP=" & $getgid() & " "
  else:
    discard holderDir

proc withMounts*(reach: NamespacedRunQuota; mounts: string): string =
  ## `mounts` (the test's own, possibly "") followed by the rendezvous
  ## mounts, as one `&&` chain for the outer namespace's shell. Never
  ## empty: `true` stands in when there is nothing to mount, so the caller
  ## can always append `&& exec unshare ...`.
  var parts: seq[string]
  if mounts.len > 0:
    parts.add(mounts)
  if reach.mounts.len > 0:
    parts.add(reach.mounts)
  if parts.len == 0:
    "true"
  else:
    parts.join(" && ")
