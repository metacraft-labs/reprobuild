## The shell rc and profile files `repro hooks` writes managed blocks into,
## and the guard every such write goes through.
##
## A shell rc file is often not the user's to edit in place: on a host whose
## home directory is managed by Home Manager or a dotfiles tool, `~/.bashrc`
## is a symlink into the Nix store, read-only, or a chain of links into a
## dotfiles checkout, and replacing a link with a regular file would silently
## detach it from the configuration that produces it. So the writers (the
## native shell hooks and shell completion) plan every write here first
## (`planRcWrite`) and then read, write and remove only through the plan.
##
## Planning follows the whole chain of links that starts at the rc path, up
## to `MaxRcLinks` of them, and checks every link's target against the Nix
## store; the write goes to the file at the end of the chain. A chain that
## ends at nothing is refused, as are a Nix-store or read-only end. The
## end's directory is then resolved once, one component at a time as the
## kernel resolves it, so the plan names a path with no link left on it,
## and the deepest directory of it that exists (the *anchor*) is recorded
## with its identity (device and inode). On POSIX every link the plan
## follows, in the chain or on a directory's path, is judged first
## (`linkDecision`): a link is followed only when its owner, its
## directory's owner and that directory's mode pass that check; any other
## is refused.
##
## Writing never resolves a path again. On POSIX the anchor is opened from
## `/` one component at a time with `O_NOFOLLOW|O_DIRECTORY` and must still
## be the directory the plan saw; the directories below it are created and
## opened relative to it the same way. On Linux a directory on the way is
## opened for search only (`O_PATH`), so one that grants search but not read
## (a `0711` home) is passed through; the file's own directory is opened for
## reading, and for search only when it grants no read. The file is read
## through `openat` with `O_NOFOLLOW`; a new version is written to a
## temporary file created `O_CREAT|O_EXCL|O_NOFOLLOW` beside it, under a
## random name (`.<name>.repro-<16 hex digits>.tmp`; another is tried when
## one is taken, up to `RcTempNames`), open to the writer alone (`0600`)
## until its text is written and synced, then given the file's group and,
## last, its mode (so its text never sits in a file more open than the one
## it replaces), synced again, and `renameat`ed over it in the same
## directory descriptor; a
## removal is an `unlinkat` there. The read and the write share one
## directory descriptor (`rewriteRcFile`). Just before the rename or the
## removal the file is read again: the name must still hold the file that
## was judged, with the bytes that were judged (device and inode,
## `fstatat(AT_SYMLINK_NOFOLLOW)` just before a rename), or nothing. A new
## file is renamed
## exclusively (`RENAME_NOREPLACE` on Linux, `RENAME_EXCL` on macOS), and
## where that is not available a plain rename follows the re-check; an
## exclusive rename that is refused (`EPERM`) refuses the write. A
## replacement keeps the file's group, given to the temporary file before its
## mode; a group the writer cannot give is refused, naming it.
##
## The owner rule: the writer must own the file's directory and the file it
## replaces or removes (the anchor stands for a directory not created yet).
## It is checked before anything is created and again just before the rename
## or the removal. A write as another user (`sudo` into a user's home, or
## root into a directory another account owns, such as Homebrew's on Intel
## macOS) is refused rather than leaving the file owned by the writer or
## `fchown`ing it as root in a directory another account controls; the error
## names the directory or file, its owner and the way out. The directory is
## synced after a rename or removal (skipped only where it cannot be: an
## `O_PATH` descriptor, or a file system without a directory `fsync`). A path
## that no longer leads to the checked file or directory is refused, never
## followed (`RcWriteError`). A directory that was missing at the plan must
## be the writer's when the write opens it. A temporary file is removed on
## every failure.
##
## The same checks hold the directory closed to other accounts: one every
## account may write (sticky or not) is refused, as is one with an ACL entry
## that may let another account change it (`dirAcl`); a group-writable one
## is accepted only when its group is the writer's private group: its
## primary group, with no other member and no other account's primary group
## (`privateGroup`), as a umask of 002 leaves a user's directories. That is
## decided from a listing of every account and every group line
## (`listAccounts`), taken under this module's lock and used only when both
## listings ended without an error and hold the writer's own account
## (`groupIsPrivate`), on a system whose accounts and groups all come from
## local files (`/etc/nsswitch.conf`). The lock orders this module's own
## lookups; a lookup another library in the same process makes at the same
## moment is outside it.
##
## Removing the block a file held alone removes the file, unless the plan
## reached it through a link: then it is left empty, and the link keeps its
## target.
##
## Windows has no `openat`; there the plan's checks hold, and the write goes
## by path through a temporary file created exclusively (`CREATE_NEW` with
## `FILE_FLAG_OPEN_REPARSE_POINT`, the same random names) and `MoveFileExW`.
## The file's identity (volume serial number and file index) and bytes are
## looked at again just before the move or the removal, and a new file is
## moved without `MOVEFILE_REPLACE_EXISTING`. The owner rule is POSIX only.
##
## Links: `path_resolution(7)` (the kernel's own limit of 40 links,
## https://man7.org/linux/man-pages/man7/path_resolution.7.html), `openat(2)`
## and `renameat(2)` (https://pubs.opengroup.org/onlinepubs/9799919799/).

import std/os
from std/strutils import replace, startsWith, contains, split, rfind, toOct,
  find, splitLines, strip, toLowerAscii, splitWhitespace

from repro_core/paths import extendedPath
import repro_core/link_target
import repro_home_resources/drivers/managed_block
import repro_home_resources/test_home_fence

import std/sysrand

when defined(windows):
  import std/[winlean, widestrs]
else:
  import std/[locks, posix]
  import repro_elevation/nofollow_write
  export SymlinkOnPath, NoFollowError

const MaxRcLinks* = 40
  ## The most links `planRcWrite` follows from an rc path: the kernel's own
  ## limit for one path resolution (`path_resolution(7)`), so a chain the
  ## shell itself can read is never refused for its length.

type
  RcWriteError* = object of ValueError
    ## A write `planRcWrite` refuses, or one whose plan no longer holds.
    ## The message names the rc path and, where there is one, the remedy.

  RcWriteTarget* = object
    ## Where a managed write of one rc file goes (`planRcWrite`).
    requested*: string
      ## The rc path as the caller named it, for messages.
    path*: string
      ## The file the write goes to: the end of the chain of links that
      ## starts at `requested`, with every directory link on it resolved.
    anchor*: string
      ## The deepest existing directory of `path`'s parent when the plan was
      ## made, resolved.
    missing*: seq[string]
      ## The directories below `anchor` on the way to `path` that did not
      ## exist yet; a write creates them.
    anchorDev*, anchorIno*: uint64
      ## The anchor's identity when the plan was made (POSIX; 0 on
      ## Windows). A write refuses an anchor that is no longer this
      ## directory.
    anchorUid*: int
      ## The anchor's owner when the plan was made (POSIX; -1 on Windows):
      ## the owner a new file's writer must run as.
    followedLinks*: int
      ## How many links the plan followed from `requested` to `path`: 0 when
      ## `requested` itself is the file.

proc containsNixStoreSegment*(path: string): bool =
  let normalized = path.replace('\\', '/')
  normalized.startsWith("/nix/store/") or normalized.contains("/nix/store/")

proc resolvedDir(dir: string): string =
  ## `dir` with every link on it followed (`realpath(3)`); `dir` itself
  ## when it cannot be resolved (it then fails where it is used).
  try: expandFilename(dir) except OSError: absolutePath(dir)

proc refuse(msg: string) {.noreturn.} =
  raise newException(RcWriteError, msg)

type
  LinkDecision* = enum
    ## What the trusted-link rule decides for one component on the way.
    ldAccept = "accept"
    ldRefuseDirOpen = "refuse: an account other than its owner or root " &
      "can change the directory holding the link"
    ldRefuseDirOwner = "refuse: another account owns the directory " &
      "holding the link"
    ldRefuseLinkOwner = "refuse: another account owns the link"

func linkDecision*(writer: int; isLink: bool; linkOwner, dirOwner: int;
                  dirIsRoot, dirModeTrusted, dirSticky: bool): LinkDecision =
  ## The trusted-link rule as a decision over the facts of one component on
  ## the way to a write. A component that is not a link is accepted here
  ## (the owner rule judges the directories written in). A link is followed
  ## only when its owner, its directory's owner and that directory's mode
  ## pass these checks:
  ## * the directory that holds it is not open to other writers
  ## (``dirModeTrusted``: not world-writable, not writable by a group other
  ## than root's), unless it is sticky, where an entry can be renamed or
  ## replaced only by its owner (``/tmp``); otherwise any of those writers
  ## could rename another root-owned link into that name;
  ## * root or the writer owns that directory, except ``/`` itself, which
  ## belongs to the operating system (in a user namespace its owner shows
  ## as the overflow uid); and
  ## * root or the writer owns the link (again except in ``/``), so that a
  ## link planted by a group member or in a sticky directory is refused.
  ## Pure, so that the rule is tested by a table on every host.
  # `/` is exempt from the owner checks only when its mode, as read for this
  # decision, lets no one else write it.
  let rootExempt = dirIsRoot and dirModeTrusted
  if not isLink:
    ldAccept
  elif not dirModeTrusted and not dirSticky:
    ldRefuseDirOpen
  elif not rootExempt and dirOwner != 0 and dirOwner != writer:
    ldRefuseDirOwner
  elif not rootExempt and linkOwner != 0 and linkOwner != writer:
    ldRefuseLinkOwner
  else:
    ldAccept

when not defined(windows):
  var
    rDirectory {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint
    rNoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
    rCloExec {.importc: "O_CLOEXEC", header: "<fcntl.h>".}: cint
    rAtNoFollow {.importc: "AT_SYMLINK_NOFOLLOW", header: "<fcntl.h>".}: cint
  when defined(linux):
    var rPath {.importc: "O_PATH", header: "<fcntl.h>".}: cint
  proc r_openat(dirfd: cint; path: cstring; flags: cint; mode: Mode): cint
    {.importc: "openat", header: "<fcntl.h>", varargs.}
  proc r_fstatat(dirfd: cint; path: cstring; st: var Stat; flags: cint): cint
    {.importc: "fstatat", header: "<sys/stat.h>".}
  proc r_readlinkat(dirfd: cint; path: cstring; buf: cstring;
                    size: csize_t): int
    {.importc: "readlinkat", header: "<unistd.h>".}

  proc openDirAt(dirfd: cint; name: string): cint =
    ## The directory ``name`` below ``dirfd``, opened without following a
    ## link: for search only on Linux (``O_PATH``), for reading elsewhere.
    when defined(linux):
      r_openat(dirfd, name.cstring, rPath or rDirectory or rNoFollow or
        rCloExec, Mode(0))
    else:
      r_openat(dirfd, name.cstring, O_RDONLY or rDirectory or rNoFollow or
        rCloExec, Mode(0))

  proc linkAt(dirfd: cint; name: string): string =
    ## The target of the link ``name`` in ``dirfd`` (``readlinkat``).
    var size = 256
    while true:
      result = newString(size)
      let n = r_readlinkat(dirfd, name.cstring, result.cstring, csize_t(size))
      if n < 0:
        raiseOSError(osLastError(), name)
      if n < size:
        result.setLen(n)
        return
      size = size * 2

  proc dirAcl(dirfd: cint): tuple[acl, grants, readable: bool] =
    ## The ACL of the directory open at `dirfd`, read as
    ## `nofollow_write.dirIsTrusted` reads it, through a descriptor opened
    ## for reading: whether it carries a Linux access ACL (its group bits
    ## are then the mask of the named entries) and whether a macOS entry
    ## grants a modifying right. A directory that cannot be opened so
    ## counts as having one: on Linux the mode bits bound a POSIX ACL, and
    ## `acl = true` distrusts a group-write bit; only on macOS does
    ## `aclGrantsModify` read anything beyond the mode, so only there does
    ## an unreadable directory count as granting. `readable` tells the two
    ## apart.
    result = (true, defined(macosx), false)
    let rfd = r_openat(dirfd, ".", O_RDONLY or rDirectory or rCloExec, Mode(0))
    if rfd >= 0:
      result = (hasAccessAcl(rfd), aclGrantsModify(rfd), true)
      discard posix.close(rfd)

  var accountsLock: Lock
    ## Held around every lookup of accounts and groups in the C library
    ## (`getpwent(3)`, `getgrent(3)`, `getgrgid(3)`): their listings share
    ## one cursor and their answers one buffer per process, so two threads
    ## of this module never interleave them.
  initLock(accountsLock)

  proc groupName(gid: int): string =
    ## The group's name and number for a message, or its number alone when
    ## it has no name.
    withLock accountsLock:
      let g = getgrgid(Gid(gid))
      result =
        if g == nil or g.gr_name == nil: "gid " & $gid
        else: $g.gr_name & " (gid " & $gid & ")"

  const NsswitchConf* = "/etc/nsswitch.conf"
    ## The name service switch's configuration (nsswitch.conf(5)).

  func nsswitchListsLocalOnly*(conf: string): bool =
    ## Whether the nsswitch.conf(5) text `conf` takes accounts (`passwd:`)
    ## and groups (`group:`) from no source but `files` and `systemd`, whose
    ## entries can all be listed (`getpwent`): then an account `privateGroup`
    ## did not list does not exist. Any other source (`sss`, `ldap`,
    ## `winbind`, `nis`, `compat`, ...) may hold accounts no listing shows,
    ## and so may a missing line (its default is the C library's). An
    ## `initgroups:` line, when there is one, says where an account's
    ## supplementary groups come from instead of `group:` (glibc's
    ## `initgroups(3)` and `getgrouplist(3)`), so its sources must be local
    ## too; without one nothing changes. An action in brackets
    ## (`[NOTFOUND=return]`, `[success=merge]`) names no source and is
    ## skipped; a bracket left open, closed without being opened, or opened
    ## inside another makes the line malformed, and refused. A `#` starts a
    ## comment.
    var seenPasswd, seenGroup = false
    for raw in conf.splitLines():
      var line = raw
      let hash = line.find('#')
      if hash >= 0:
        line.setLen(hash)
      let colon = line.find(':')
      if colon < 0:
        continue
      let key = line[0 ..< colon].strip().toLowerAscii()
      if key != "passwd" and key != "group" and key != "initgroups":
        continue
      var sources = ""
      var inBracket = false
      for c in line[colon + 1 .. ^1]:
        if c == '[':
          if inBracket:
            return false
          inBracket = true
        elif c == ']':
          if not inBracket:
            return false
          inBracket = false
        elif not inBracket:
          sources.add(c)
      if inBracket:
        return false
      let named = sources.splitWhitespace()
      if named.len == 0:
        return false
      for source in named:
        if source != "files" and source != "systemd":
          return false
      if key == "passwd": seenPasswd = true
      elif key == "group": seenGroup = true
    seenPasswd and seenGroup

  type
    AccountEntry* = tuple[name: string; uid, gid: int]
      ## One account as the C library lists it (`getpwent(3)`).
    GroupEntry* = tuple[name: string; gid: int; members: seq[string]]
      ## One group line as the C library lists it (`getgrent(3)`). A gid may
      ## have more than one line, and every line counts.
    AccountListing* = object
      ## Every account and every group line, copied out of the C library's
      ## listings. `complete` only when both reached their end without an
      ## error.
      complete*: bool
      accounts*: seq[AccountEntry]
      groups*: seq[GroupEntry]
    AccountLister* = proc (): AccountListing {.gcsafe.}
      ## Where `privateGroup` takes its listing from (a test passes its own).

  proc listAccounts*(): AccountListing {.gcsafe.} =
    ## Every account and group line the C library lists, copied out under
    ## `accountsLock`. A listing that ends with an error (`errno` other than
    ## 0 or `ENOENT` when the entry is NULL, getpwent(3)) is not complete.
    withLock accountsLock:
      result.complete = true
      setpwent()
      while true:
        errno = 0
        let p = getpwent()
        if p == nil:
          if errno != 0 and errno != ENOENT:
            result.complete = false
          break
        result.accounts.add(((if p.pw_name == nil: "" else: $p.pw_name),
          int(p.pw_uid), int(p.pw_gid)))
      endpwent()
      setgrent()
      while true:
        errno = 0
        let g = getgrent()
        if g == nil:
          if errno != 0 and errno != ENOENT:
            result.complete = false
          break
        var members: seq[string]
        if g.gr_mem != nil:
          var k = 0
          while g.gr_mem[k] != nil:
            members.add($g.gr_mem[k])
            inc k
        result.groups.add(((if g.gr_name == nil: "" else: $g.gr_name),
          int(g.gr_gid), members))
      endgrent()

  func groupIsPrivate*(gid, uid: int; listing: AccountListing): bool =
    ## Whether `gid` is the private group of the account `uid` in `listing`:
    ## the listing is complete and holds that account, with `gid` as its
    ## primary group; no other account has `gid` as its primary group; and
    ## at least one group line has `gid`, while no line with `gid` lists a
    ## member but that account (under any of its names). A gid's every line
    ## counts, since `initgroups(3)` reads them all. Pure, so both answers
    ## are tested over listings a test builds.
    if not listing.complete:
      return false
    var mine: seq[string]
    var primary = false
    for a in listing.accounts:
      if a.uid == uid:
        mine.add(a.name)
        if a.gid == gid:
          primary = true
      elif a.gid == gid:
        return false
    if not primary:
      return false
    var lined = false
    for g in listing.groups:
      if g.gid == gid:
        lined = true
        for m in g.members:
          if m notin mine:
            return false
    lined

  proc privateGroup*(gid: int; nsswitch = NsswitchConf;
                     listing: AccountLister = listAccounts): bool =
    ## Whether `gid` is this account's own primary group and no other
    ## account can use it (a user-private group, as Debian and Fedora make
    ## one for every user): every account and group can be listed
    ## (`nsswitchListsLocalOnly` over the file `nsswitch`, by default the
    ## system's), and the listing (`listing`, by default `listAccounts`)
    ## shows it as this account's alone (`groupIsPrivate`). Anything that
    ## cannot be read counts as not private: on macOS, which has no
    ## nsswitch.conf, no group is.
    let conf = try: readFile(nsswitch) except CatchableError: ""
    if not nsswitchListsLocalOnly(conf):
      return false
    groupIsPrivate(gid, int(geteuid()), listing())

  type DirOpenness* = enum
    ## How a directory is open to accounts other than its owner (and root).
    doClosed           ## to none of them
    doOpenToEveryone   ## every account may write it
    doAclUnreadable    ## it cannot be read, so its ACL cannot be checked
    doAcl              ## an ACL entry may let another account change it
    doOpenToGroup      ## a group another account can use may write it

  proc dirOpenness*(dirfd: cint; st: Stat): DirOpenness =
    ## How the directory open at `dirfd` (its `fstat` `st`) is open to other
    ## accounts: the one judgement the directory rule (`requireClosedDir`)
    ## and the link rule (`linkJudged`) share. Writable by every account,
    ## sticky or not; an ACL entry that may let another account change it
    ## (`dirAcl`: on Linux the group bits are then the mask of the named
    ## entries, so a group-write bit counts); writable by its group, unless
    ## that group is this account's private group (`privateGroup`).
    let mode = int(st.st_mode) and 0o7777
    if (mode and 0o002) != 0:
      return doOpenToEveryone
    let (acl, grants, readable) = dirAcl(dirfd)
    if grants or (acl and (mode and 0o020) != 0):
      return (if readable: doAcl else: doAclUnreadable)
    if (mode and 0o020) != 0 and not privateGroup(int(st.st_gid)):
      return doOpenToGroup
    doClosed

  proc linkJudged(dirfd: cint; dirIsRoot: bool; link: Stat): LinkDecision =
    ## Whether the link whose ``lstat`` is ``link``, in the directory open at
    ## ``dirfd``, may be followed: ``linkDecision`` over that directory's
    ## ``fstat`` and the link's owner. Judged through the descriptor, so the
    ## directory judged is the one the link was read from.
    var d: Stat
    if fstat(dirfd, d) != 0:
      return ldRefuseDirOpen
    # The directory's ACL (`dirAcl`). On Linux a directory this writer may
    # search but not read (`0711` /home, seen by anyone but its owner) must
    # still pass, as the O_PATH walk lets it.
    let (acl, grants, _) = dirAcl(dirfd)
    let euid = int(geteuid())
    # The link rule's own judgement of the mode (`modeIsTrusted`: no other
    # account, and no group but root's, may write it), and for a writer
    # that is not root the directory rule's (`dirOpenness`), which also
    # takes a directory of the writer's own private group as closed: only
    # the writer can change a link there. Root never follows a link in a
    # directory a group other than root's may write.
    let modeOk = modeIsTrusted(int(d.st_gid), int(d.st_mode), acl, grants) or
      (euid != 0 and dirOpenness(dirfd, d) == doClosed)
    linkDecision(euid, S_ISLNK(link.st_mode), int(link.st_uid),
      int(d.st_uid), dirIsRoot, modeOk, (int(d.st_mode) and 0o1000) != 0)

  proc refuseLink(rcPath, dir, link: string; dirfd: cint; linkOwner: int;
                  why: LinkDecision) {.noreturn.} =
    ## The trusted-link rule's refusal: the link, what about it or its
    ## directory is refused, and the way out.
    var d: Stat
    let known = fstat(dirfd, d) == 0
    let du = if known: $int(d.st_uid) else: "?"
    let euid = int(geteuid())
    let reason =
      case why
      of ldRefuseDirOpen:
        " is a link in " & dir & ", which accounts other than its owner " &
          "and root can change (mode " &
          (if known: toOct(int(d.st_mode) and 0o7777, 4) else: "?") &
          ", group " & (if known: $int(d.st_gid) else: "?") & ", not " &
          "sticky); make it writable by its owner alone (chmod g-w,o-w " &
          dir & ") or replace the link with what it points to"
      of ldRefuseDirOwner:
        " is a link in " & dir & ", which uid " & du & " owns; " &
          (if euid == 0: "run it as that user without sudo, or per user " &
            "without --system"
           else: "replace the link with what it points to, or run it as " &
            "uid " & du)
      else:
        " is a link owned by uid " & $linkOwner & " in " & dir & "; " &
          (if euid == 0: "run it as that user without sudo, or per user " &
            "without --system"
           else: "replace the link with what it points to, or run it as " &
            "uid " & $linkOwner)
    refuse("refusing to write shell rc file " & rcPath & ": " & link &
      reason & "; a link is followed only when root or uid " & $euid &
      " owns it and its directory, and that directory is closed to other " &
      "writers or sticky; nothing written")

  proc resolveTrustedHeld(path, asked: string; dirSt: var Stat;
                          held: var bool): string =
    ## ``path`` (absolute) with every link on it followed as the kernel
    ## follows it, one component at a time from ``/``, each step taken from
    ## the descriptor of the directory before it (``openat`` without
    ## following a link, ``fstatat``, ``readlinkat``), so what is judged is
    ## what is read even when a directory on the way changes meanwhile.
    ## Each link is judged first (``linkJudged``); one that is not trusted
    ## is refused. A component that does not exist ends the resolution, and
    ## the rest is kept as written. At most `MaxRcLinks` links (Linux's own
    ## limit, path_resolution(7)). When the walk ends at a directory it holds
    ## open, ``held`` is set and ``dirSt`` is that descriptor's ``fstat``: the
    ## identity of the directory judged, never of a second lookup by name.
    held = false
    var todo = path.split('/')
    var stack: seq[tuple[fd: cint; path: string]]
    let rootFd = posix.open("/", O_RDONLY or rDirectory or rCloExec)
    if rootFd < 0:
      raiseOSError(osLastError(), "/")
    stack.add((rootFd, "/"))
    defer:
      for e in stack: discard posix.close(e.fd)
    var hops = 0
    var i = 0
    while i < todo.len:
      let c = todo[i]
      inc i
      if c.len == 0 or c == ".":
        continue
      let top = stack[^1]
      if c == "..":
        if stack.len > 1:
          discard posix.close(top.fd)
          stack.setLen(stack.len - 1)
        continue
      let next = if top.path == "/": "/" & c else: top.path & "/" & c
      var st: Stat
      if r_fstatat(top.fd, c.cstring, st, rAtNoFollow) != 0:
        let err = osLastError()
        if err != OSErrorCode(ENOENT) and err != OSErrorCode(ENOTDIR):
          raiseOSError(err, next)
        # Not there yet: the write creates it. The rest stays as written.
        var rest = next
        for k in i ..< todo.len:
          if todo[k].len > 0 and todo[k] != ".": rest = rest / todo[k]
        return normalizedPath(rest)
      if S_ISLNK(st.st_mode):
        inc hops
        if hops > MaxRcLinks:
          refuse("refusing to write shell rc file " & asked & ": more than " &
            $MaxRcLinks & " symlinks on its path; nothing written")
        let why = linkJudged(top.fd, stack.len == 1, st)
        if why != ldAccept:
          refuseLink(asked, top.path, next, top.fd, int(st.st_uid), why)
        let target = linkAt(top.fd, c)
        todo = target.split('/') & todo[i ..< todo.len]
        i = 0
        if target.isAbsolute:
          while stack.len > 1:
            discard posix.close(stack[^1].fd)
            stack.setLen(stack.len - 1)
        continue
      if not S_ISDIR(st.st_mode):
        # A file: the end of the path (its own directory was resolved).
        var rest = next
        for k in i ..< todo.len:
          if todo[k].len > 0 and todo[k] != ".": rest = rest / todo[k]
        return normalizedPath(rest)
      let fd = openDirAt(top.fd, c)
      if fd < 0:
        let err = osLastError()
        if err == OSErrorCode(ELOOP) or err == OSErrorCode(ENOTDIR) or
            err == OSErrorCode(EMLINK):
          refuse("refusing to write shell rc file " & asked & ": " & next &
            " changed while it was checked (a link was put there); " &
            "nothing written")
        raiseOSError(err, next)
      var o: Stat
      if fstat(fd, o) != 0 or o.st_dev != st.st_dev or o.st_ino != st.st_ino:
        discard posix.close(fd)
        refuse("refusing to write shell rc file " & asked & ": " & next &
          " changed while it was checked; nothing written")
      stack.add((fd, next))
    if fstat(stack[^1].fd, dirSt) != 0:
      raiseOSError(osLastError(), "fstat " & stack[^1].path)
    held = true
    stack[^1].path

  proc resolveTrusted(path, asked: string): string =
    ## ``resolveTrustedHeld`` when only the path is needed.
    var st: Stat
    var held: bool
    resolveTrustedHeld(path, asked, st, held)

  proc resolveLinkTarget(dir, raw, asked: string): string =
    ## Where the link in the resolved directory ``dir`` with the target
    ## ``raw`` leads, resolved as the kernel resolves it: a relative target
    ## from ``dir``, its ``..`` taken after the links before it (never by
    ## spelling), every link on the way judged (``resolveTrusted``). The last
    ## component is kept as named, so that the caller follows it as the next
    ## link of the chain or reads it as the file.
    let joined = if raw.isAbsolute: raw else: dir & "/" & raw
    let k = joined.rfind('/')
    let leaf = joined[k + 1 .. ^1]
    if leaf.len == 0 or leaf == "." or leaf == "..":
      return resolveTrusted(joined, asked)
    let parent = if k <= 0: "/" else: joined[0 ..< k]
    resolveTrusted(parent, asked) / leaf

  proc chainHop(link, asked: string;
                storeOwned: proc (p: string): bool): string =
    ## One link of an rc file's chain, read as the kernel reads it: the
    ## directory it is in resolved (``resolveTrusted``) and opened again
    ## from ``/`` without following a link, the link judged through that
    ## descriptor (``linkJudged``) and its target read from it
    ## (``readlinkat``), so the link judged is the link read. Returns where
    ## it leads (``resolveLinkTarget``).
    let dir = resolveTrusted(parentDir(absolutePath(link)), asked)
    var fd = posix.open("/", O_RDONLY or rDirectory or rCloExec)
    if fd < 0:
      raiseOSError(osLastError(), "/")
    for c in dir.split('/'):
      if c.len == 0: continue
      let next = openDirAt(fd, c)
      discard posix.close(fd)
      if next < 0:
        refuse("refusing to write shell rc file " & asked & ": " & dir &
          " changed while it was checked; nothing written")
      fd = next
    defer: discard posix.close(fd)
    let name = extractFilename(link)
    var st: Stat
    if r_fstatat(fd, name.cstring, st, rAtNoFollow) != 0 or
        not S_ISLNK(st.st_mode):
      refuse("refusing to write shell rc file " & asked & ": " & link &
        " changed while it was checked; nothing written")
    let raw = linkAt(fd, name)
    # A link into the Nix store gets the store's refusal and remedy, not
    # the link rule's: that file belongs to the configuration that made it.
    let lexical = normalizedPath(if raw.isAbsolute: raw else: dir / raw)
    if storeOwned(lexical):
      return lexical
    let why = linkJudged(fd, dir == "/", st)
    if why != ldAccept:
      refuseLink(asked, dir, dir / name, fd, int(st.st_uid), why)
    resolveLinkTarget(dir, raw, asked)

proc absoluteSymlinkTarget(linkPath: string): string =
  ## The path the link at `linkPath` names. A relative target is taken
  ## from the directory the link is in as the kernel takes it: that
  ## directory resolved, so a `..` in the target leaves the real directory,
  ## not the spelling of it in `linkPath`.
  let rawTarget = readSymlinkTarget(extendedPath(linkPath))
  if rawTarget.isAbsolute:
    os.normalizedPath(rawTarget)
  else:
    os.normalizedPath(resolvedDir(parentDir(absolutePath(linkPath))) /
      rawTarget)

proc inNixStore(path, root: string): bool =
  ## Whether writing `path` would write into the Nix store. Below a test root
  ## (`--system-root`) a path mirrors a system path (`<root>/nix/store/...`
  ## for a PowerShell installed by Nix) without being in the store, so only
  ## the root itself decides. The root is compared as given and resolved,
  ## because a planned path is resolved (macOS: `/tmp` is `/private/tmp`).
  if root.len > 0:
    for r in [root, resolvedDir(root)]:
      if path == r or path.startsWith(r / ""):
        return r.containsNixStoreSegment()
  path.containsNixStoreSegment()

proc storeRemedy(): string =
  ". Edit the source file in your dotfiles/home-manager configuration " &
    "and rebuild with home-switch."

proc planRcWrite*(rcPath: string; root = "";
                  afterAnchorWalk: proc (anchor: string) = nil): RcWriteTarget =
  ## Plan a managed write of the rc file `rcPath`: see the module header.
  ## Raises `RcWriteError` for a Nix-store, read-only, dangling, overlong or
  ## otherwise unwritable target, naming the remedy. `root` is a test root
  ## the path may lie under (`--system-root`): a path below it is in the Nix
  ## store only when the root is. `afterAnchorWalk`, when given, runs once
  ## the anchor's directory has been walked and judged, before the plan is
  ## complete: a test uses it to change the directory at that moment.
  result.requested = rcPath
  var cur = absolutePath(rcPath)
  if cur.inNixStore(root):
    refuse("refusing to write shell rc file in the Nix store: " & rcPath &
      storeRemedy())
  var hops = 0
  while symlinkExists(extendedPath(cur)):
    if hops >= MaxRcLinks:
      refuse("refusing to write shell rc file " & rcPath & ": more than " &
        $MaxRcLinks & " symlinks lead from it; nothing written")
    when not defined(windows):
      let target = chainHop(cur, rcPath,
        proc (p: string): bool = p.inNixStore(root))
    else:
      let target = absoluteSymlinkTarget(cur)
    if target.inNixStore(root):
      refuse("refusing to write shell rc file " & rcPath &
        ": it is a Nix-managed symlink into the Nix store (" & target & ")" &
        storeRemedy())
    cur = target
    inc hops
  if hops > 0 and not fileExists(extendedPath(cur)):
    if dirExists(extendedPath(cur)):
      refuse("refusing to write shell rc file " & rcPath &
        ": its symlinks end at a directory (" & cur & "); nothing written")
    refuse("refusing to write shell rc file " & rcPath &
      ": its symlinks end at nothing (" & cur & "); create that file or " &
      "remove the dangling link, then run this again")
  if dirExists(extendedPath(cur)):
    refuse("refusing to write shell rc file " & rcPath &
      ": it is a directory; nothing written")
  if fileExists(extendedPath(cur)) and
      fpUserWrite notin getFilePermissions(extendedPath(cur)):
    if hops > 0:
      refuse("refusing to write shell rc file " & rcPath &
        ": it points at a read-only file (" & cur &
        "). Edit the owning source file instead.")
    refuse("refusing to write read-only shell rc file " & rcPath &
      ". Edit the owning source file instead.")
  # The end's directory, resolved once. The deepest part of it that exists
  # is the anchor; the rest is created by the write.
  var probe = parentDir(cur)
  var missing: seq[string]
  while not dirExists(extendedPath(probe)):
    if symlinkExists(extendedPath(probe)) or fileExists(extendedPath(probe)):
      refuse("refusing to write shell rc file " & rcPath & ": " & probe &
        " is on its path and is not a directory; nothing written")
    let parent = parentDir(probe)
    if parent.len == 0 or parent == probe:
      refuse("refusing to write shell rc file " & rcPath &
        ": no directory of its path exists")
    missing.insert(extractFilename(probe), 0)
    probe = parent
  result.followedLinks = hops
  when defined(windows):
    result.anchor = resolvedDir(probe)
    result.anchorUid = -1
  else:
    # Every link on the way judged (`linkJudged`), not only followed; the
    # anchor's identity is the one the walk held open, never a second
    # lookup by name.
    var anchorSt: Stat
    var held: bool
    result.anchor = resolveTrustedHeld(absolutePath(probe), rcPath, anchorSt,
      held)
    if not held:
      refuse("refusing to write shell rc file " & rcPath & ": " & probe &
        " changed while it was checked; nothing written")
    result.anchorDev = uint64(anchorSt.st_dev)
    result.anchorIno = uint64(anchorSt.st_ino)
    result.anchorUid = int(anchorSt.st_uid)
  if afterAnchorWalk != nil:
    afterAnchorWalk(result.anchor)
  result.missing = missing
  var dir = result.anchor
  for seg in missing: dir = dir / seg
  result.path = dir / extractFilename(cur)
  if result.path.inNixStore(root):
    refuse("refusing to write shell rc file " & rcPath &
      ": its directory resolves into the Nix store (" & result.path & ")" &
      storeRemedy())

proc rcFileWritePath*(rcPath: string; root = ""): string =
  ## The file a managed write of `rcPath` goes to (`planRcWrite(...).path`).
  ## For a check or a message; write through the plan, never this path.
  planRcWrite(rcPath, root).path

type
  RcFileState* = object
    ## The planned file as one look at it found it: absent, or a regular
    ## file with this identity (device and inode; on Windows the volume
    ## serial number and file index), mode, owner and group (POSIX; -1 on
    ## Windows).
    exists*: bool
    dev*, ino*: uint64
    mode*, uid*, gid*: int

func sameFile*(a, b: RcFileState): bool =
  ## Whether two looks found the same file, or both found nothing.
  a.exists == b.exists and (not a.exists or (a.dev == b.dev and a.ino == b.ino))

proc changed(t: RcWriteTarget) {.noreturn.} =
  refuse("refusing to write shell rc file " & t.requested & ": " &
    t.path & " changed after it was checked (it is no longer the regular " &
    "file, or the absence, that was read); nothing written")

const RcTempNames* = 8
  ## How many random temporary names a write tries before it refuses.

proc randomTempSuffix*(): string =
  ## 16 hexadecimal digits from the system's random source.
  const digits = "0123456789abcdef"
  for b in urandom(8):
    result.add(digits[int(b) shr 4])
    result.add(digits[int(b) and 15])

proc rcTempName(t: RcWriteTarget; suffix: string): string =
  ## The temporary name beside the planned file: `.`, its name, `.repro-`,
  ## the random suffix and `.tmp`.
  "." & extractFilename(t.path) & ".repro-" & suffix & ".tmp"

when not defined(windows):
  var
    oDirectory {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint
    oNoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
    oCloExec {.importc: "O_CLOEXEC", header: "<fcntl.h>".}: cint
    atSymlinkNoFollow {.importc: "AT_SYMLINK_NOFOLLOW",
      header: "<fcntl.h>".}: cint

  proc c_openat(dirfd: cint; path: cstring; flags: cint; mode: Mode): cint
    {.importc: "openat", header: "<fcntl.h>", varargs.}
  proc c_renameat(olddirfd: cint; oldpath: cstring; newdirfd: cint;
                  newpath: cstring): cint
    {.importc: "renameat", header: "<stdio.h>".}
  proc c_fstatat(dirfd: cint; path: cstring; st: var Stat; flags: cint): cint
    {.importc: "fstatat", header: "<sys/stat.h>".}
  proc c_unlinkat(dirfd: cint; path: cstring; flags: cint): cint
    {.importc: "unlinkat", header: "<unistd.h>".}
  proc c_mkdirat(dirfd: cint; path: cstring; mode: Mode): cint
    {.importc: "mkdirat", header: "<sys/stat.h>".}

  when defined(linux):
    var oPath {.importc: "O_PATH", header: "<fcntl.h>".}: cint

  proc linkMet(err: OSErrorCode): bool =
    ## Whether opening a path without following links met a link (or a
    ## non-directory) on it: `ELOOP`, `EMLINK` (FreeBSD's answer for a link
    ## under `O_NOFOLLOW`) or `ENOTDIR`. A proc, not a func: `std/posix`'s
    ## errno names are C variables.
    err == OSErrorCode(ELOOP) or err == OSErrorCode(EMLINK) or
      err == OSErrorCode(ENOTDIR)

  proc openStep(fd: cint; part: string; final: bool): cint =
    ## The directory `part` below `fd`, opened without following a link. On
    ## Linux a directory on the way is opened for search only (`O_PATH`), so
    ## a directory that grants search but not read (a `0711` home) is
    ## passed through; the file's own directory (`final`) is opened for
    ## reading, so that it can be `fsync`ed, and for search only when it
    ## grants no read (its `fsync` is then skipped, `syncDir`). Elsewhere
    ## every directory is opened `O_RDONLY`.
    when defined(linux):
      if final:
        result = c_openat(fd, part.cstring,
          O_RDONLY or oDirectory or oNoFollow or oCloExec, Mode(0))
        if result >= 0 or osLastError() != OSErrorCode(EACCES):
          return
      result = c_openat(fd, part.cstring,
        oPath or oDirectory or oNoFollow or oCloExec, Mode(0))
    else:
      discard final
      result = c_openat(fd, part.cstring,
        O_RDONLY or oDirectory or oNoFollow or oCloExec, Mode(0))

  proc openAnchor(t: RcWriteTarget): cint =
    ## The anchor, opened from `/` one component at a time without
    ## following a link (`openStep`), and still the directory the plan saw.
    ## A link or a file met on the way is refused (`RcWriteError`).
    var fd = posix.open("/", O_RDONLY or oDirectory or oCloExec)
    if fd < 0:
      raiseOSError(osLastError(), "open /")
    if t.anchor != "/":
      let parts = components(t.anchor)
      var cur = ""
      for i, seg in parts:
        cur.add("/" & seg)
        let next = openStep(fd, seg, t.missing.len == 0 and i == parts.high)
        if next < 0:
          let err = osLastError()
          discard posix.close(fd)
          if linkMet(err) or symlinkExists(cur):
            refuse("refusing to write shell rc file " & t.requested & ": " &
              cur & " is no longer a directory (a link or a file was put " &
              "there after it was checked); nothing written")
          raiseOSError(err, "open directory " & cur)
        discard posix.close(fd)
        fd = next
    var st: Stat
    if fstat(fd, st) != 0:
      let err = osLastError()
      discard posix.close(fd)
      raiseOSError(err, "fstat " & t.anchor)
    if uint64(st.st_dev) != t.anchorDev or uint64(st.st_ino) != t.anchorIno:
      discard posix.close(fd)
      refuse("refusing to write shell rc file " & t.requested & ": " &
        t.anchor & " was replaced after it was checked; nothing written")
    fd

  proc openFileDir(t: RcWriteTarget; create: bool): cint =
    ## The directory `t.path` is in, opened from the anchor without
    ## following a link; its missing directories are created (`0755`) when
    ## `create`, else -1 when one is missing.
    var fd = openAnchor(t)
    var cur = t.anchor
    for i, seg in t.missing:
      cur = cur / seg
      let final = i == t.missing.high
      var next = openStep(fd, seg, final)
      if next < 0 and osLastError() == OSErrorCode(ENOENT) and create:
        if c_mkdirat(fd, seg.cstring, Mode(0o755)) != 0 and
            osLastError() != OSErrorCode(EEXIST):
          let err = osLastError()
          discard posix.close(fd)
          raiseOSError(err, "mkdir " & cur)
        next = openStep(fd, seg, final)
      if next < 0:
        let err = osLastError()
        discard posix.close(fd)
        if err == OSErrorCode(ENOENT) and not create:
          return -1
        if linkMet(err):
          refuse("refusing to write shell rc file " & t.requested & ": " &
            cur & " is no longer a directory (a link or a file was put " &
            "there after it was checked); nothing written")
        raiseOSError(err, "open directory " & cur)
      discard posix.close(fd)
      fd = next
      # It did not exist at the check: whoever made it since must be this
      # writer (this run or another of the same account), or another account
      # could hold a directory on the way and swap the file out later.
      var st: Stat
      if fstat(fd, st) != 0:
        let err = osLastError()
        discard posix.close(fd)
        raiseOSError(err, "fstat " & cur)
      if int(st.st_uid) != int(geteuid()):
        discard posix.close(fd)
        refuse("refusing to write shell rc file " & t.requested & ": " &
          cur & " was made by uid " & $int(st.st_uid) & " after it was " &
          "checked (it did not exist then); nothing written")
    fd

  proc stateOf(st: Stat): RcFileState =
    RcFileState(exists: true, dev: uint64(st.st_dev), ino: uint64(st.st_ino),
      mode: int(st.st_mode) and 0o7777, uid: int(st.st_uid),
      gid: int(st.st_gid))

  proc readIn(dirfd: cint; t: RcWriteTarget): tuple[content: string;
                                                    state: RcFileState] =
    ## The planned file's bytes and state, read through `dirfd` without
    ## following a link; ("", absent) when it does not exist.
    let leaf = extractFilename(t.path)
    # Looked at first, so a name that is not a regular file (a device node,
    # a FIFO) is refused without being opened.
    var seen: Stat
    if r_fstatat(dirfd, leaf.cstring, seen, rAtNoFollow) != 0:
      let err = osLastError()
      if err == OSErrorCode(ENOENT):
        return ("", RcFileState())
      raiseOSError(err, "stat " & t.path)
    if not S_ISREG(seen.st_mode):
      t.changed()
    let fd = c_openat(dirfd, leaf.cstring,
      O_RDONLY or oNoFollow or oCloExec or O_NONBLOCK, Mode(0))
    if fd < 0:
      let err = osLastError()
      if err == OSErrorCode(ENOENT):
        return ("", RcFileState())
      if err == OSErrorCode(ELOOP) or err == OSErrorCode(EMLINK):
        t.changed()
      raiseOSError(err, "open " & t.path)
    defer: discard posix.close(fd)
    var st: Stat
    if fstat(fd, st) != 0:
      raiseOSError(osLastError(), "fstat " & t.path)
    if not S_ISREG(st.st_mode) or st.st_dev != seen.st_dev or
        st.st_ino != seen.st_ino:
      t.changed()
    result.state = stateOf(st)
    var buf = newString(65536)
    while true:
      let n = posix.read(fd, addr buf[0], buf.len)
      if n < 0:
        if osLastError() == OSErrorCode(EINTR): continue
        raiseOSError(osLastError(), "read " & t.path)
      if n == 0: break
      result.content.add(buf[0 ..< n])

  when defined(linux):
    var sysRenameat2 {.importc: "SYS_renameat2",
      header: "<sys/syscall.h>".}: clong
    proc c_syscall(number: clong): clong
      {.importc: "syscall", header: "<unistd.h>", varargs.}
    proc renameNoReplaceAt(dirfd: cint; src, dst: string): OSErrorCode =
      ## `renameat2(RENAME_NOREPLACE)`, through `syscall(2)` as
      ## `repro_elevation/nofollow_write.renameNoReplace` calls it.
      if c_syscall(sysRenameat2, clong(dirfd), src.cstring, clong(dirfd),
          dst.cstring, 1.clong) != 0:
        return osLastError()
      OSErrorCode(0)
  elif defined(macosx):
    proc c_renameatx_np(fromfd: cint; src: cstring; tofd: cint; dst: cstring;
                        flags: cuint): cint
      {.importc: "renameatx_np", header: "<stdio.h>".}
    proc renameNoReplaceAt(dirfd: cint; src, dst: string): OSErrorCode =
      ## `renameatx_np(RENAME_EXCL)` (macOS 10.12 and later).
      if c_renameatx_np(dirfd, src.cstring, dirfd, dst.cstring, 0x4) != 0:
        return osLastError()
      OSErrorCode(0)
  else:
    proc renameNoReplaceAt(dirfd: cint; src, dst: string): OSErrorCode =
      ## No exclusive rename here: the `fstatat` re-check stands alone.
      OSErrorCode(EINVAL)

  proc noExclusiveRename*(err: OSErrorCode): bool =
    ## Whether the exclusive rename is not available here: an old kernel or
    ## file system (`EINVAL`, `ENOSYS`, `ENOTSUP`, `EOPNOTSUPP`). A plain
    ## rename, after the re-check, then takes its place. `EPERM` is not one
    ## of them: the rename was refused, and so is the write.
    err == OSErrorCode(EINVAL) or err == OSErrorCode(ENOSYS) or
      err == OSErrorCode(ENOTSUP) or err == OSErrorCode(EOPNOTSUPP)

  type RenameExclusive* =
    proc (dirfd: cint; src, dst: string): OSErrorCode {.nimcall.}
      ## An exclusive rename in one directory; `OSErrorCode(0)` on success.

  proc renameIntoPlace*(dirfd: cint; tmp: string; t: RcWriteTarget;
                        expected: RcFileState;
                        renameExclusive: RenameExclusive = renameNoReplaceAt) =
    ## Rename `tmp` over the planned file in `dirfd`, after checking again,
    ## just before the rename, that its name holds what the write read
    ## (`expected`): the same regular file, or nothing. A new file is
    ## renamed exclusively (`RENAME_NOREPLACE` / `RENAME_EXCL`), so nothing
    ## that appears after the re-check is replaced; where the exclusive
    ## rename is not available (`noExclusiveRename`) a plain rename follows
    ## the re-check; one that is refused (`EPERM`) refuses the write.
    ## Raises `RcWriteError` when the name changed; the caller removes `tmp`.
    ## `renameExclusive` is the exclusive rename (a test passes its own).
    let leaf = extractFilename(t.path)
    var st: Stat
    let found = c_fstatat(dirfd, leaf.cstring, st, atSymlinkNoFollow) == 0
    if not found and osLastError() != OSErrorCode(ENOENT):
      raiseOSError(osLastError(), "stat " & t.path)
    if expected.exists:
      if not found or not S_ISREG(st.st_mode) or
          uint64(st.st_dev) != expected.dev or
          uint64(st.st_ino) != expected.ino:
        t.changed()
    else:
      if found:
        t.changed()
      let err = renameExclusive(dirfd, tmp, leaf)
      if err == OSErrorCode(0):
        return
      if err == OSErrorCode(EEXIST):
        t.changed()
      if err == OSErrorCode(EPERM):
        refuse("refusing to write shell rc file " & t.requested &
          ": the exclusive rename into " & parentDir(t.path) &
          " was not permitted (EPERM); nothing written")
      if not noExclusiveRename(err):
        raiseOSError(err, "rename " & tmp & " -> " & t.path)
    if c_renameat(dirfd, tmp.cstring, dirfd, leaf.cstring) != 0:
      raiseOSError(osLastError(), "rename " & tmp & " -> " & t.path)

  proc createRcTemp*(dirfd: cint; t: RcWriteTarget; content: string;
                     mode: int;
                     suffix: proc (): string = randomTempSuffix;
                     gid = -1): string =
    ## `content` in a new temporary file beside the planned file (in
    ## `dirfd`), created `O_CREAT|O_EXCL|O_NOFOLLOW` and `0600`, written and
    ## synced, then given the group `gid` (when not -1) and, last, `mode`
    ## (`writeTempBeside`); its name. A group this account may not give is
    ## refused, naming it. A taken name (`EEXIST`) is never opened: another
    ## random name is tried, up to `RcTempNames`, and then the write is
    ## refused. `suffix` gives the random part (a test passes its own).
    let leaf = extractFilename(t.path)
    for _ in 0 ..< RcTempNames:
      let name = rcTempName(t, suffix())
      try:
        return writeTempBeside(dirfd, leaf, t.path, content, mode, -1, gid,
          name)
      except ChownError as e:
        # EPERM: a group this account is not in; EINVAL: a group with no
        # number in this user namespace (it shows as the overflow gid).
        if e.errorCode in [int32(EPERM), int32(EINVAL)]:
          refuse("refusing to write shell rc file " & t.requested & ": " &
            t.path & " belongs to the group " & groupName(gid) &
            ", which this account cannot give the new file; nothing written")
        raise
      except OSError as e:
        if e.errorCode != int32(EEXIST):
          raise
    refuse("refusing to write shell rc file " & t.requested & ": " &
      $RcTempNames & " temporary names beside " & t.path &
      " were all taken; nothing written")

  proc refuseOwner(t: RcWriteTarget; what: string; owner: int) {.noreturn.} =
    ## The owner rule's refusal, naming the path, its owner and the way out.
    let euid = int(geteuid())
    let wayOut =
      if euid == 0:
        "run it as that user without sudo, or per user without --system"
      elif owner == 0:
        "this account cannot write there; run it as uid 0 (a system-wide " &
          "registration: with sudo and --system), or per user"
      else:
        "this account cannot write there; run it as uid " & $owner &
          ", or where this account owns the directory"
    refuse("refusing to write shell rc file " & t.requested & ": " & what &
      " is owned by uid " & $owner & ", and this process runs as uid " &
      $euid & "; " & wayOut & "; nothing written")

  proc requireClosedDir(t: RcWriteTarget; dir: string; dirfd: cint;
                        st: Stat) =
    ## The directory written in (open at `dirfd`, its `fstat` `st`) is
    ## closed to other accounts (`dirOpenness`); each way it is open is
    ## refused with its remedy.
    let mode = int(st.st_mode) and 0o7777
    let gid = int(st.st_gid)
    let bits = toOct(mode, 4)
    case dirOpenness(dirfd, st)
    of doClosed:
      discard
    of doOpenToEveryone:
      refuse("refusing to write shell rc file " & t.requested & ": " & dir &
        " may be written by every account (mode " & bits & "); close it " &
        "(chmod o-w " & dir & "), then run this again; nothing written")
    of doAclUnreadable:
      refuse("refusing to write shell rc file " & t.requested & ": " &
        dir & " cannot be read, so its ACL cannot be checked (mode " &
        bits & "); give it read permission (chmod u+r " & dir &
        "), then run this again; nothing written")
    of doAcl:
      refuse("refusing to write shell rc file " & t.requested & ": " & dir &
        " carries an ACL that may let another account change it; remove " &
        "the entry, then run this again; nothing written")
    of doOpenToGroup:
      refuse("refusing to write shell rc file " & t.requested & ": " & dir &
        " may be written by the group " & groupName(gid) & " (mode " & bits &
        "), which cannot be confirmed as this account's alone; close it " &
        "(chmod g-w " & dir & "), then run this again; nothing written")

  proc requireOwner(t: RcWriteTarget; state: RcFileState; dirfd: cint = -1) =
    ## The owner rule (see the module header): the writer runs as the owner
    ## of the file's directory (`dirfd`, or the anchor while the directory
    ## does not exist yet) and of the file it replaces or removes. Refused
    ## rather than `fchown`ed: only root could, and root writing in a
    ## directory another account owns is what this guards against (that
    ## account can change the directory's entries during the write); the
    ## rename would also make the writer the owner.
    let euid = int(geteuid())
    # The directory judged: the file's own, or, while that does not exist
    # yet, the anchor, opened again (`openAnchor` checks it is the one the
    # plan judged) and judged as it is now.
    let fd = if dirfd >= 0: dirfd else: openAnchor(t)
    defer:
      if dirfd < 0: discard posix.close(fd)
    var st: Stat
    if fstat(fd, st) != 0:
      raiseOSError(osLastError(), "fstat the directory of " & t.path)
    let dirOwner = int(st.st_uid)
    let dirPath = if dirfd >= 0: parentDir(t.path) else: t.anchor
    # A file left by another account in a directory one of the two owns:
    # the two rules would point at each other, so the way out is by hand.
    if state.exists and state.uid != dirOwner and
        (dirOwner == euid or state.uid == euid):
      refuse("refusing to write shell rc file " & t.requested & ": " &
        t.path & " is owned by uid " & $state.uid & " in " & dirPath &
        ", which uid " & $dirOwner & " owns; remove it by hand as uid " &
        $dirOwner & ", then run it as that user; nothing written")
    if dirOwner != euid:
      refuseOwner(t, dirPath, dirOwner)
    if state.exists and state.uid != euid:
      refuseOwner(t, t.path, state.uid)
    requireClosedDir(t, dirPath, fd, st)

  proc syncDir(t: RcWriteTarget; dirfd: cint) =
    ## `fsync` of the file's directory, so a rename or removal survives a
    ## crash. A directory opened for search only (`O_PATH`: it grants no
    ## read) cannot be synced (`EBADF`), and a file system without a
    ## directory `fsync` (`EINVAL`, `ENOTSUP`, `EOPNOTSUPP`: legacy 9p,
    ## vboxsf) cannot either; both are skipped, as PostgreSQL's
    ## `fsync_fname` skips them. Any other failure is an error.
    if fsync(dirfd) != 0:
      let err = osLastError()
      if err notin [OSErrorCode(EBADF), OSErrorCode(EINVAL),
          OSErrorCode(ENOTSUP), OSErrorCode(EOPNOTSUPP)]:
        raiseOSError(err, "fsync the directory of " & t.path)

  proc requireWritable(t: RcWriteTarget; state: RcFileState) =
    ## The plan refused a read-only file; one made read-only since is
    ## refused here, on the file just before it is replaced or removed.
    if state.exists and (state.mode and 0o200) == 0:
      refuse("refusing to write shell rc file " & t.requested & ": " &
        t.path & " is read-only; make it writable, or edit the file it is " &
        "generated from instead; nothing written")

  proc newFileMode(): int =
    ## The mode of a new file nobody named one for: `0644` without the bits
    ## the process's umask takes away. umask(2) can only be read by setting
    ## it, so for a moment it is 077, which can only close another thread's
    ## new file, never open it.
    let old = umask(Mode(0o077))
    discard umask(old)
    0o644 and not int(old)

  proc commitIn(dirfd: cint; t: RcWriteTarget; content: string; mode: int;
                prior: string; expected: RcFileState) =
    ## Replace the planned file in `dirfd` with `content`, if its name still
    ## holds `expected` with the bytes `prior` (what the caller read and
    ## judged). The owner rule is checked before the temporary file is
    ## created and again, with the identity and the bytes, just before the
    ## rename.
    requireOwner(t, expected, dirfd)
    let finalMode =
      if mode >= 0: mode elif expected.exists: expected.mode
      else: newFileMode()
    # A replacement keeps the file's group.
    let tmp = createRcTemp(dirfd, t, content, finalMode,
      gid = (if expected.exists: expected.gid else: -1))
    try:
      let (now, state) = readIn(dirfd, t)
      if not sameFile(state, expected) or now != prior:
        t.changed()
      requireOwner(t, state, dirfd)
      requireWritable(t, state)
      renameIntoPlace(dirfd, tmp, t, expected)
    except CatchableError:
      discard c_unlinkat(dirfd, tmp.cstring, 0)
      raise
    syncDir(t, dirfd)

  proc removeIn(dirfd: cint; t: RcWriteTarget; prior: string;
                expected: RcFileState) =
    ## Remove the planned file from `dirfd`, after checking again, just
    ## before the `unlinkat`, that its name holds `expected` with the bytes
    ## `prior` (what was judged; absent is fine), and that the writer owns it
    ## and its directory.
    if not expected.exists:
      return
    let (now, state) = readIn(dirfd, t)
    if not state.exists:
      return
    if not sameFile(state, expected) or now != prior:
      t.changed()
    requireOwner(t, state, dirfd)
    requireWritable(t, state)
    if c_unlinkat(dirfd, extractFilename(t.path).cstring, 0) != 0 and
        osLastError() != OSErrorCode(ENOENT):
      raiseOSError(osLastError(), "unlink " & t.path)
    syncDir(t, dirfd)

else:
  const
    createNew = 1'i32
      ## `CREATE_NEW`: fails when the name exists, whatever it is.
    fileFlagOpenReparsePoint = 0x00200000'i32
      ## `FILE_FLAG_OPEN_REPARSE_POINT`: a link at the name is the object.
    errorFileExists = 80'i32
    errorAlreadyExists = 183'i32

  proc winState(t: RcWriteTarget; path: string): RcFileState =
    ## The file at `path` as one look finds it, a link not followed:
    ## absent, or its identity (volume serial number and file index). A
    ## link or a directory at the name is a changed path.
    if not fileExists(path) and not symlinkExists(path) and
        not dirExists(path):
      return RcFileState()
    let info = getFileInfo(path, followSymlink = false)
    if info.kind != pcFile:
      t.changed()
    RcFileState(exists: true, dev: cast[uint64](int64(info.id.device)),
      ino: cast[uint64](int64(info.id.file)), mode: -1, uid: -1, gid: -1)

  proc writeNew(path, content: string): bool =
    ## Creates `path` exclusively (`CREATE_NEW`, a link at the name not
    ## followed) and writes and flushes `content`; false, with nothing
    ## opened, when the name exists. The file is removed on any failure.
    let handle = createFileW(newWideCString(path), GENERIC_WRITE, 0, nil,
      createNew, FILE_ATTRIBUTE_NORMAL or fileFlagOpenReparsePoint, 0)
    if handle == INVALID_HANDLE_VALUE:
      let err = osLastError()
      if err == OSErrorCode(errorFileExists) or
          err == OSErrorCode(errorAlreadyExists):
        return false
      raiseOSError(err, "create " & path)
    var ok = false
    try:
      var off = 0
      while off < content.len:
        var written: int32 = 0
        if writeFile(handle, unsafeAddr content[off],
            int32(content.len - off), addr written, nil) == 0:
          raiseOSError(osLastError(), "write " & path)
        off += int(written)
      if flushFileBuffers(handle) == 0:
        raiseOSError(osLastError(), "flush " & path)
      ok = true
    finally:
      discard closeHandle(handle)
      if not ok:
        # The file this call created, by its name: removed on every failure.
        discard tryRemoveFile(path)
    true

  proc createTempWin(t: RcWriteTarget; path, content: string): string =
    ## A new temporary file beside `path` (`rcTempName`) holding `content`,
    ## created exclusively; a taken name is never opened: another random
    ## name is tried, up to `RcTempNames`, and then the write is refused.
    for _ in 0 ..< RcTempNames:
      let tmp = parentDir(path) / rcTempName(t, randomTempSuffix())
      if writeNew(tmp, content):
        return tmp
    refuse("refusing to write shell rc file " & t.requested & ": " &
      $RcTempNames & " temporary names beside " & t.path &
      " were all taken; nothing written")

  proc readWin(t: RcWriteTarget; path: string):
      tuple[content: string; state: RcFileState] =
    ## The file's bytes and identity; ("", absent) when it does not exist.
    let state = winState(t, path)
    if not state.exists:
      return ("", state)
    (readFile(path), state)

  proc commitWin(t: RcWriteTarget; path, content, prior: string;
                 expected: RcFileState) =
    ## Replace (or create) `path` with `content` through an exclusively
    ## created temporary file and `MoveFileExW`, after checking again, just
    ## before the move, that the name holds `expected` with the bytes
    ## `prior`. A new
    ## file is moved without `MOVEFILE_REPLACE_EXISTING`, so a name taken
    ## since the last look is a changed path, as `EEXIST` is on POSIX.
    let tmp = createTempWin(t, path, content)
    var done = false
    try:
      let (now, state) = readWin(t, path)
      if not sameFile(state, expected) or now != prior:
        t.changed()
      let flags =
        if expected.exists: MOVEFILE_REPLACE_EXISTING or MOVEFILE_WRITE_THROUGH
        else: MOVEFILE_WRITE_THROUGH
      if moveFileExW(newWideCString(tmp), newWideCString(path), flags) == 0:
        let err = osLastError()
        if not expected.exists and (err == OSErrorCode(errorFileExists) or
            err == OSErrorCode(errorAlreadyExists)):
          t.changed()
        raiseOSError(err, "move " & tmp & " -> " & t.path)
      done = true
    finally:
      if not done:
        discard tryRemoveFile(tmp)

  proc removeWin(t: RcWriteTarget; path, prior: string;
                 expected: RcFileState) =
    ## Remove `path`, after checking again that it holds `expected` with the
    ## bytes `prior` (absent is fine).
    let (now, state) = readWin(t, path)
    if not state.exists:
      return
    if not sameFile(state, expected) or now != prior:
      t.changed()
    removeFile(path)

type
  RcRewrite* = tuple[write: bool; content: string]
    ## What `rewriteRcFile`'s `compute` decides: whether to write, and the
    ## bytes. Empty bytes with `removeWhenEmpty` remove the file, unless the
    ## plan followed a link to the file itself: that link is the person's,
    ## so its target is left empty and the link keeps it.

proc rewriteRcFile*(t: RcWriteTarget;
                    compute: proc (prior: string; exists: bool): RcRewrite;
                    mode = -1; removeWhenEmpty = false): bool =
  ## Read the planned file, let `compute` decide its new bytes from what it
  ## holds, and write them: one held directory for the read and the write,
  ## and, just before the rename, a check again that the name holds the file
  ## that was read (see the module header). `mode`: -1 keeps an existing
  ## file's mode and gives a new one `0644` less the umask's bits. Returns
  ## whether anything was written or removed. Raises `RcWriteError` when the plan no longer holds.
  when defined(windows):
    let path = extendedPath(t.path)
    let (prior, state) = readWin(t, path)
    let (write, content) = compute(prior, state.exists)
    if not write:
      return false
    if removeWhenEmpty and content.len == 0 and t.followedLinks == 0:
      if state.exists:
        removeWin(t, path, prior, state)
      return state.exists
    createDir(extendedPath(parentDir(t.path)))
    commitWin(t, path, content, prior, state)
    true
  else:
    var dirfd = openFileDir(t, create = false)
    var prior = ""
    var state = RcFileState()
    try:
      if dirfd >= 0:
        (prior, state) = readIn(dirfd, t)
      let (write, content) = compute(prior, state.exists)
      if not write:
        return false
      # A file reached through a link is emptied, never removed: the link
      # would be left dangling (see `RcRewrite`).
      if removeWhenEmpty and content.len == 0 and t.followedLinks == 0:
        if dirfd >= 0:
          removeIn(dirfd, t, prior, state)
        return state.exists
      if dirfd < 0:
        # The owner rule before any directory is created for the file.
        requireOwner(t, state)
        dirfd = openFileDir(t, create = true)
      commitIn(dirfd, t, content, mode, prior, state)
      true
    finally:
      if dirfd >= 0:
        discard posix.close(dirfd)

proc readRcFile*(t: RcWriteTarget): string =
  ## The bytes of the planned file, or "" when it does not exist.
  when defined(windows):
    readWin(t, extendedPath(t.path)).content
  else:
    let dirfd = openFileDir(t, create = false)
    if dirfd < 0:
      return ""
    defer: discard posix.close(dirfd)
    readIn(dirfd, t).content

proc writeRcFile*(t: RcWriteTarget; content: string; mode = -1) =
  ## Replace (or create) the planned file with `content`: `rewriteRcFile`
  ## with nothing read deciding it.
  let compute = proc (prior: string; exists: bool): RcRewrite =
    (true, content)
  discard rewriteRcFile(t, compute, mode)

proc removeRcFile*(t: RcWriteTarget) =
  ## Remove the planned file (a regular file only; absent is fine), or
  ## empty it when the plan followed a link to it (see `RcRewrite`).
  let compute = proc (prior: string; exists: bool): RcRewrite =
    (exists, "")
  discard rewriteRcFile(t, compute, removeWhenEmpty = true)

proc rcBlockBody*(t: RcWriteTarget; blockId: string):
    tuple[found: bool; body: string] =
  ## `blockId`'s managed block in the planned file (`readHomeManagedBlockBody`).
  readHomeManagedBlockBody(readRcFile(t), blockId, t.path)

proc applyRcBlock*(t: RcWriteTarget; blockId, body: string): bool =
  ## Insert or update `blockId`'s managed block in the planned file, every
  ## other byte kept; not written when nothing would change. Returns
  ## whether the file was written.
  enforceTestHomeFence(t.path, "shell rc managed block apply")
  let compute = proc (prior: string; exists: bool): RcRewrite =
    let next = spliceHomeManagedBlock(prior, blockId, body, t.path)
    (next != prior, next)
  rewriteRcFile(t, compute)

proc removeRcBlock*(t: RcWriteTarget; blockId: string): bool =
  ## Remove `blockId`'s managed block from the planned file, every other
  ## byte kept; when the block was all it held the file is removed
  ## (`destroyManagedBlockResource`'s rule), or left empty when the plan
  ## followed a link to it. Returns whether anything changed.
  enforceTestHomeFence(t.path, "shell rc managed block removal")
  let compute = proc (prior: string; exists: bool): RcRewrite =
    if prior.len == 0:
      return (false, "")
    let rest = withoutHomeManagedBlock(prior, blockId, t.path)
    (rest != prior, rest)
  rewriteRcFile(t, compute, removeWhenEmpty = true)
