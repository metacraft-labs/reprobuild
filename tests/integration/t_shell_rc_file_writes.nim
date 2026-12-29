## test_shell_rc_file_writes: the rc and profile files `repro hooks` writes
## managed blocks and completion scripts into (`shell_rc_files`).
##
## * **A chain of links is written through to its end.** `~/.bashrc ->
##   links/bashrc -> dotfiles/bashrc` puts the block in `dotfiles/bashrc`
##   and leaves both links as they were. A relative link is read from the
##   real directory it is in, as the kernel reads it, also when the rc path
##   names that directory through a link.
## * **Refused, with nothing written:** a chain whose second link points
##   into the Nix store, a chain that ends at nothing (no directory is
##   created for it), and a read-only end.
## * **The write goes to the checked file.** A write is planned once
##   (`planRcWrite`) and then made without resolving a path again. Each
##   case changes the path between the plan and the write so that it no
##   longer leads to the checked file or directory, and checks that the
##   write is refused and writes nothing anywhere; one case then removes the
##   change and checks the same plan writes (the control).
## * **The end of a link chain is the person's.** Removing the block that
##   was all `~/.zshrc -> dotfiles/zshrc` held leaves `dotfiles/zshrc` empty,
##   not removed. A replacement keeps the file's group (skipped when this
##   account has no second group), and a refused exclusive rename (`EPERM`)
##   is not taken for one the file system lacks.
## * **A directory others can write is refused.** Writable by every account
##   (sticky or not): refused. Group-writable: written only when the group is
##   the account's own private group, as a umask of 002 makes it. A new rc
##   file gets 0644 less the umask's bits. A Linux
##   ACL entry for another account is refused (setfacl; skipped without it).
##   A group the account cannot give is refused, naming it (skipped as root).
## * **A group is private only to the account the listing shows alone.**
##   groupIsPrivate over listings the case builds, both answers: incomplete,
##   the account missing, another primary or member, a second line with
##   the same gid; privateGroup through its listing seam.
## * **A group is private only where every account can be listed.** The
##   nsswitch.conf parser over its cases, and privateGroup over a file of
##   the test's own: another source, a missing or an unreadable file make
##   no group private.
## * **The link rule takes the private-group exception for a writer that is
##   not root.** A link in a 0775 directory of the writer's private group is
##   followed; root refuses one in a directory of its own private group
##   (the container run plants that group; skipped elsewhere).
## * **A temporary file stays 0600 until its text is complete**, the mode
##   given last (`writeTempBeside`); a failure before the mode leaves none.
## * **The anchor is the directory judged.** Its name given to another
##   directory right after the plan's walk of it (`afterAnchorWalk`), the
##   write finds the other one and writes nothing. The plan counts the links
##   it followed (`followedLinks`), and a file made read-only after the plan
##   is refused when the write reads it.
## * **The file judged is the one replaced or removed.** While the new
##   bytes are being decided (`rewriteRcFile`'s `compute`), another file
##   with the same bytes takes the name, or the file is edited in place: the
##   write, or the removal, is refused and the name keeps what it holds; the
##   control changes nothing and is written.
## * **The rename replaces only what was read.** Driven one step at a time
##   (`renameIntoPlace` on a held directory): when the file's name no longer
##   holds the regular file the write read, or holds something where the
##   write found nothing, the rename is refused and the name keeps what it
##   holds.
## * **Owner.** A write into a directory the process's user does not own is
##   refused with the owner named (`/`, owned by root and not writable; not
##   run as root). Run as root, a root-owned file in a directory another
##   account owns is refused too, with the way out by hand (skipped
##   otherwise: it needs root to set up).
## * **The trusted-link rule, as a table.** The decision (`linkDecision`)
##   over the facts of one component on the way (the writer's uid; is it a
##   link; the owner of the link and of the directory that holds it; is that
##   directory `/`, closed to other writers, sticky), tested
##   on every host: the Homebrew case, the staff case, another user's link in
##   `/tmp`, and the links that must be followed.
## * **A link in a search-only directory is followed** (Linux, not root):
##   a `0311` directory cannot be opened by this account to read its ACL (a
##   control checks that), and its mode bits decide.
## * **A link another account owns is not followed.** Run as root, two
##   cases: a link another account owns in root's own directory is refused
##   naming the link's owner; one in a directory that account owns as well
##   is refused naming the directory's owner, which is judged first. Nothing
##   is written where either leads (skipped otherwise: they need root to set
##   up). Links this account owns are followed, as the chain cases show.
## * **Temporary names.** A taken temporary name is never opened: the next
##   random name is used, and a write whose every name is taken is refused.
## * **Modes and removal.** A `0600` file stays `0600`; removing the only
##   block removes the file, and removing it from a file that holds more
##   keeps every other byte.
##
## Every case runs on a scratch directory of its own, made with
## `createTempDir` (an unpredictable name, never a fixed one in a shared
## temporary directory), with real links and the real filesystem; nothing is
## mocked. The whole module needs the writer's own procs, so on code without
## them it is red at compile time only; the cases that run through
## `completion_hooks` on any code are in
## `t_shell_rc_writes_through_completion_hooks.nim`. POSIX only: creating a
## link on Windows needs a privilege CI runners do not hold; the Windows
## writer is not run here.

import std/[algorithm, os, strutils, tempfiles, unittest]

import repro_test_support
import repro_test_support/reasoned_skip

when not defined(windows):
  import std/posix
  import repro_cli_support/shell_rc_files
  from repro_elevation/nofollow_write import writeTempBeside

  # The trusted-link rule refuses a link in a directory a group other than
  # root's may write, so the scratch directories are made under umask 022
  # whatever the runner's umask is (002 on user-private-group systems).
  discard umask(Mode(0o022))

  type Scratch = object
    base: string

  proc newScratch(name: string): Scratch =
    # A new directory with an unpredictable name, made by this run alone.
    result.base = createTempDir("rc_writes_" & name & testCaseScratchSlug() &
      "_", "")
    # Compare with resolved paths: a temporary directory may itself be
    # behind a link (macOS: /var is /private/var).
    result.base = expandFilename(result.base)

  proc `/`(s: Scratch; rel: string): string = s.base / rel

  proc isLink(p: string): bool = symlinkExists(p)

  const Block = "repro-test-block"

  proc files(dir: string): seq[string] =
    ## Every entry under `dir`, relative, sorted: "nothing written
    ## anywhere" is this staying the same.
    if not dirExists(dir) and not symlinkExists(dir):
      return
    for p in walkDirRec(dir, yieldFilter = {pcFile, pcLinkToFile, pcDir,
        pcLinkToDir}, followFilter = {pcDir}):
      result.add(p.relativePath(dir))
    result.sort()

  suite "test_shell_rc_file_writes":

    test "a chain of two links is written through to its end":
      let s = newScratch("chain")
      createDir(s / "dotfiles")
      createDir(s / "links")
      createDir(s / "home")
      writeFile(s / "dotfiles/bashrc", "# the user's own\n")
      createSymlink(s / "dotfiles/bashrc", s / "links/bashrc")
      createSymlink(s / "links/bashrc", s / "home/.bashrc")
      check rcFileWritePath(s / "home/.bashrc") == s / "dotfiles/bashrc"
      check applyRcBlock(planRcWrite(s / "home/.bashrc"), Block, "echo hi\n")
      check isLink(s / "home/.bashrc")
      check isLink(s / "links/bashrc")
      check expandSymlink(s / "links/bashrc") == s / "dotfiles/bashrc"
      let text = readFile(s / "dotfiles/bashrc")
      check text.startsWith("# the user's own\n")
      check text.contains("echo hi")
      check rcBlockBody(planRcWrite(s / "home/.bashrc"), Block).found

    test "a relative link is read from the real directory it is in":
      let s = newScratch("relative")
      createDir(s / "real/h")
      createDir(s / "real/dot")
      writeFile(s / "real/dot/bashrc", "")
      createSymlink("../dot/bashrc", s / "real/h/.bashrc")
      createSymlink(s / "real/h", s / "alias")
      # Through `alias`, the target's `..` is still `real`, not the scratch
      # directory that holds `alias`.
      check rcFileWritePath(s / "alias/.bashrc") == s / "real/dot/bashrc"

    test "a second link into the Nix store is refused":
      let s = newScratch("store")
      createDir(s / "links")
      createDir(s / "home")
      createSymlink("/nix/store/00000000000000000000000000000000-hm-files/bashrc",
        s / "links/bashrc")
      createSymlink(s / "links/bashrc", s / "home/.bashrc")
      expect ValueError:
        discard rcFileWritePath(s / "home/.bashrc")
      check isLink(s / "links/bashrc")

    test "a chain that ends at nothing is refused and creates nothing":
      let s = newScratch("dangling")
      createDir(s / "home")
      createSymlink(s / "gone/dir/bashrc", s / "home/.bashrc")
      expect ValueError:
        discard rcFileWritePath(s / "home/.bashrc")
      check not dirExists(s / "gone")

    test "a read-only end is refused":
      let s = newScratch("readonly")
      createDir(s / "home")
      writeFile(s / "ro", "x\n")
      setFilePermissions(s / "ro", {fpUserRead})
      createSymlink(s / "ro", s / "home/.bashrc")
      expect ValueError:
        discard rcFileWritePath(s / "home/.bashrc")
      check readFile(s / "ro") == "x\n"

    test "reads and writes reach only the checked file":
      let s = newScratch("leaf")
      createDir(s / "home")
      writeFile(s / "home/.bashrc", "mine\n")
      writeFile(s / "elsewhere", "theirs\n")
      let plan = planRcWrite(s / "home/.bashrc")
      removeFile(s / "home/.bashrc")
      createSymlink(s / "elsewhere", s / "home/.bashrc")
      expect RcWriteError:
        discard applyRcBlock(plan, Block, "echo hi\n")
      expect RcWriteError:
        writeRcFile(plan, "replaced\n")
      check readFile(s / "elsewhere") == "theirs\n"
      check isLink(s / "home/.bashrc")
      check files(s / "home") == @[".bashrc"]

    test "a write goes only into the checked directory":
      let s = newScratch("dirlink")
      createDir(s / "home/.config/fish")
      createDir(s / "elsewhere")
      let plan = planRcWrite(s / "home/.config/fish/config.fish")
      moveDir(s / "home/.config", s / "home/.config.old")
      createSymlink(s / "elsewhere", s / "home/.config")
      createDir(s / "elsewhere/fish")
      expect RcWriteError:
        writeRcFile(plan, "set x 1\n")
      check files(s / "elsewhere") == @["fish"]
      check files(s / "home/.config.old") == @["fish"]

    test "a write whose directory is no longer the checked one writes nothing":
      let s = newScratch("dirswap")
      createDir(s / "home")
      let plan = planRcWrite(s / "home/.bashrc")
      moveDir(s / "home", s / "home.old")
      createDir(s / "home")
      expect ValueError:
        writeRcFile(plan, "x\n")
      check files(s / "home").len == 0
      check files(s / "home.old").len == 0

    test "the anchor's identity is the directory the walk judged":
      # The anchor's name is given to another directory right after its walk
      # (`afterAnchorWalk`). The plan keeps the identity of the directory it
      # judged, so the write finds another one there and writes nothing; an
      # identity read again by name at that moment would be the new one's,
      # and the write would go into it.
      let s = newScratch("anchorswap")
      createDir(s / "home")
      writeFile(s / "home/.bashrc", "mine\n")
      let swap = proc (anchor: string) =
        moveDir(s / "home", s / "home.judged")
        createDir(s / "home")
      let plan = planRcWrite(s / "home/.bashrc", afterAnchorWalk = swap)
      expect RcWriteError:
        writeRcFile(plan, "x\n")
      check files(s / "home").len == 0
      check readFile(s / "home.judged/.bashrc") == "mine\n"
      # Control: a plan made after the swap writes, into the new directory.
      let again = planRcWrite(s / "home/.bashrc")
      writeRcFile(again, "x\n")
      check readFile(s / "home/.bashrc") == "x\n"

    test "the plan counts the links it followed":
      let s = newScratch("hops")
      createDir(s / "home")
      createDir(s / "dotfiles")
      writeFile(s / "dotfiles/bashrc", "mine\n")
      check planRcWrite(s / "dotfiles/bashrc").followedLinks == 0
      createSymlink(s / "dotfiles/bashrc", s / "home/.bashrc")
      check planRcWrite(s / "home/.bashrc").followedLinks == 1
      createSymlink(s / "home/.bashrc", s / "home/.profile")
      check planRcWrite(s / "home/.profile").followedLinks == 2

    test "a file made read-only after the plan is refused":
      let s = newScratch("readonly-late")
      createDir(s / "home")
      writeFile(s / "home/.bashrc", "mine\n")
      let plan = planRcWrite(s / "home/.bashrc")
      setFilePermissions(s / "home/.bashrc", {fpUserRead})
      expect RcWriteError:
        writeRcFile(plan, "x\n")
      check readFile(s / "home/.bashrc") == "mine\n"
      # Control: writable again, the same plan writes.
      setFilePermissions(s / "home/.bashrc", {fpUserRead, fpUserWrite})
      writeRcFile(plan, "x\n")
      check readFile(s / "home/.bashrc") == "x\n"

    test "missing directories are created only where they were checked":
      let s = newScratch("missing")
      createDir(s / "home")
      createDir(s / "elsewhere")
      let plan = planRcWrite(s / "home/.config/fish/config.fish")
      check plan.missing == @[".config", "fish"]
      createSymlink(s / "elsewhere", s / "home/.config")
      expect RcWriteError:
        writeRcFile(plan, "set x 1\n")
      check files(s / "elsewhere").len == 0
      # Control: with the link gone the same plan writes, creating both
      # directories.
      removeFile(s / "home/.config")
      writeRcFile(plan, "set x 1\n")
      check readFile(s / "home/.config/fish/config.fish") == "set x 1\n"
      check files(s / "elsewhere").len == 0

    test "a private file keeps its mode; removal keeps the user's bytes":
      let s = newScratch("mode")
      createDir(s / "home")
      writeFile(s / "home/.zshrc", "# mine\n")
      setFilePermissions(s / "home/.zshrc", {fpUserRead, fpUserWrite})
      let plan = planRcWrite(s / "home/.zshrc")
      check applyRcBlock(plan, Block, "echo hi\n")
      check getFilePermissions(s / "home/.zshrc") == {fpUserRead, fpUserWrite}
      check not applyRcBlock(plan, Block, "echo hi\n")   # unchanged
      check removeRcBlock(plan, Block)
      check readFile(s / "home/.zshrc") == "# mine\n"
      check getFilePermissions(s / "home/.zshrc") == {fpUserRead, fpUserWrite}
      # A file that held only the block is removed with it.
      let only = planRcWrite(s / "home/.bash_profile")
      check applyRcBlock(only, Block, "echo hi\n")
      check fileExists(s / "home/.bash_profile")
      check removeRcBlock(only, Block)
      check not fileExists(s / "home/.bash_profile")
      # No temporary file is left behind by any of it.
      check files(s / "home") == @[".zshrc"]

    test "removing the last block empties the end of a link chain":
      # ~/.zshrc -> dotfiles/zshrc, which held only the block: the chain and
      # its end are the person's, so the end is left empty, not removed
      # (which would leave ~/.zshrc dangling).
      let s = newScratch("chain-end")
      createDir(s / "home")
      createDir(s / "dotfiles")
      writeFile(s / "dotfiles/zshrc", "")
      createSymlink(s / "dotfiles/zshrc", s / "home/.zshrc")
      check applyRcBlock(planRcWrite(s / "home/.zshrc"), Block, "echo hi\n")
      check readFile(s / "dotfiles/zshrc").len > 0
      check removeRcBlock(planRcWrite(s / "home/.zshrc"), Block)
      check symlinkExists(s / "home/.zshrc")
      check fileExists(s / "dotfiles/zshrc")
      check readFile(s / "dotfiles/zshrc") == ""
      check files(s / "dotfiles") == @["zshrc"]

    test "a replacement keeps the file's group":
      # A second group of this account's, given to the file: the new file
      # the rename installs keeps it, not the process's own group.
      var groups: array[0..255, Gid]
      let n = getgroups(256, addr groups)
      var other = -1
      for k in 0 ..< max(n, 0):
        if groups[k] != getegid():
          other = int(groups[k])
          break
      if other < 0:
        skip("this account has no second group to give the file")
      else:
        let s = newScratch("group")
        createDir(s / "home")
        writeFile(s / "home/.bashrc", "mine\n")
        doAssert chown(cstring(s / "home/.bashrc"), getuid(), Gid(other)) == 0
        writeRcFile(planRcWrite(s / "home/.bashrc"), "x\n")
        var st: Stat
        doAssert lstat(cstring(s / "home/.bashrc"), st) == 0
        check readFile(s / "home/.bashrc") == "x\n"
        check int(st.st_gid) == other

    proc refusalOf(plan: RcWriteTarget; content: string): string =
      ## The refusal's message, or "" when the write went through.
      try:
        writeRcFile(plan, content)
      except RcWriteError as e:
        return e.msg

    test "a directory every account may write is refused, sticky or not":
      for mode in [0o777, 0o1777, 0o757]:
        let s = newScratch("open-dir")
        createDir(s / "home")
        doAssert chmod(cstring(s / "home"), Mode(mode)) == 0
        let msg = refusalOf(planRcWrite(s / "home/.bashrc"), "x\n")
        check "may be written by every account" in msg
        check files(s / "home").len == 0
        # Nor a file whose own directory does not exist yet: the anchor is
        # judged by the same rule.
        let deep = refusalOf(planRcWrite(s / "home/.config/fish/x.fish"), "x\n")
        check "may be written by every account" in deep
        check files(s / "home").len == 0

    test "a group-writable directory is refused unless its group is private":
      # A secondary group of this account's is never its primary group, so
      # it is never private: refused. The account's own group is accepted
      # only when it is private (privateGroup). The primary group is the
      # passwd entry's as well as the effective one (under sg they differ).
      let pw = getpwuid(geteuid())
      var groups: array[0..255, Gid]
      let n = getgroups(256, addr groups)
      var other = -1
      for k in 0 ..< max(n, 0):
        if groups[k] != getegid() and (pw == nil or groups[k] != pw.pw_gid):
          other = int(groups[k])
          break
      if other < 0:
        skip("this account has no second group to give the directory")
      else:
        let s = newScratch("group-dir")
        createDir(s / "home")
        doAssert chown(cstring(s / "home"), getuid(), Gid(other)) == 0
        doAssert chmod(cstring(s / "home"), Mode(0o775)) == 0
        check not privateGroup(other)
        let msg = refusalOf(planRcWrite(s / "home/.bashrc"), "x\n")
        check "may be written by the group" in msg
        check "cannot be confirmed as this account's alone" in msg
        check files(s / "home").len == 0
      let own = newScratch("own-group-dir")
      createDir(own / "home")
      doAssert chmod(cstring(own / "home"), Mode(0o775)) == 0
      let msg = refusalOf(planRcWrite(own / "home/.bashrc"), "x\n")
      if privateGroup(int(getegid())):
        check msg == ""
        check readFile(own / "home/.bashrc") == "x\n"
      else:
        check "may be written by the group" in msg
        check files(own / "home").len == 0

    test "a new rc file follows the umask, a named mode and an old file do not":
      let s = newScratch("umask-new")
      createDir(s / "home")
      writeFile(s / "home/.zshrc", "old\n")
      doAssert chmod(cstring(s / "home/.zshrc"), Mode(0o644)) == 0
      let old = umask(Mode(0o077))
      defer: discard umask(old)
      proc modeOf(name: string): int =
        var st: Stat
        doAssert lstat(cstring(s / "home" / name), st) == 0
        int(st.st_mode) and 0o7777
      writeRcFile(planRcWrite(s / "home/.bashrc"), "x\n")
      check modeOf(".bashrc") == 0o600
      writeRcFile(planRcWrite(s / "home/.zshrc"), "new\n")
      check modeOf(".zshrc") == 0o644
      writeRcFile(planRcWrite(s / "home/named"), "x\n", mode = 0o644)
      check modeOf("named") == 0o644
      # Reading the umask left it as it was.
      check int(umask(Mode(0o077))) == 0o077

    test "under umask 002 a user-private group's directories are written":
      # The layout a umask of 002 makes (Debian, Fedora): every directory is
      # group-writable, and the group is the user's own. Written when that
      # group is private, refused otherwise; a new file still gets 0644,
      # not the 0664 the umask would give it.
      let old = umask(Mode(0o002))
      defer: discard umask(old)
      let s = newScratch("umask")
      createDir(s / "home")
      var st: Stat
      doAssert lstat(cstring(s / "home"), st) == 0
      check (int(st.st_mode) and 0o777) == 0o775
      let msg = refusalOf(planRcWrite(s / "home/.config/fish/x.fish"), "x\n")
      # The file's own directory, made under the same umask: judged when the
      # file is written, not only as the plan's anchor.
      createDir(s / "home/.bashrc.d")
      doAssert lstat(cstring(s / "home/.bashrc.d"), st) == 0
      check (int(st.st_mode) and 0o777) == 0o775
      let own = refusalOf(planRcWrite(s / "home/.bashrc.d/repro.sh"), "y\n")
      if privateGroup(int(getegid())):
        check msg == ""
        doAssert lstat(cstring(s / "home/.config/fish/x.fish"), st) == 0
        check (int(st.st_mode) and 0o777) == 0o644
        check readFile(s / "home/.config/fish/x.fish") == "x\n"
        check own == ""
        check readFile(s / "home/.bashrc.d/repro.sh") == "y\n"
      else:
        check "may be written by the group" in msg
        check "may be written by the group" in own
        check files(s / "home") == @[".bashrc.d"]

    test "the anchor is judged again when the write creates directories":
      # Planned while ~/.config/fish does not exist: the anchor is home. Made
      # writable by every account after the plan, it is refused at the write.
      let s = newScratch("anchor-late")
      createDir(s / "home")
      let plan = planRcWrite(s / "home/.config/fish/x.fish")
      doAssert chmod(cstring(s / "home"), Mode(0o777)) == 0
      let msg = refusalOf(plan, "x\n")
      check "may be written by every account" in msg
      check files(s / "home").len == 0

    test "a directory with an ACL entry for another account is refused":
      # setfacl gives one named user write; the group bits become the mask.
      let setfacl = findExe("setfacl")
      if setfacl.len == 0:
        skip("setfacl is not on PATH")
      else:
        let s = newScratch("acl-dir")
        createDir(s / "home")
        if execShellCmd(quoteShell(setfacl) & " -m u:nobody:rwx " &
            quoteShell(s / "home")) != 0:
          skip("this file system takes no ACL")
        else:
          let msg = refusalOf(planRcWrite(s / "home/.bashrc"), "x\n")
          check "carries an ACL" in msg
          check files(s / "home").len == 0

    test "a refused exclusive rename is not taken for a missing one":
      # EPERM: the rename was refused, and so is the write; only an exclusive
      # rename that is not there falls back to a re-checked plain rename.
      check noExclusiveRename(OSErrorCode(EINVAL))
      check noExclusiveRename(OSErrorCode(ENOSYS))
      check noExclusiveRename(OSErrorCode(EOPNOTSUPP))
      check not noExclusiveRename(OSErrorCode(EPERM))
      check not noExclusiveRename(OSErrorCode(EEXIST))
      check not noExclusiveRename(OSErrorCode(EACCES))

    proc stateOf(path: string): RcFileState =
      var st: Stat
      doAssert lstat(path.cstring, st) == 0
      RcFileState(exists: true, dev: uint64(st.st_dev), ino: uint64(st.st_ino),
        mode: int(st.st_mode) and 0o7777, uid: int(st.st_uid),
        gid: int(st.st_gid))

    proc openDir(path: string): cint =
      result = posix.open(path.cstring, O_RDONLY)
      doAssert result >= 0

    test "an exclusive rename refused with EPERM refuses the write":
      let s = newScratch("rename-eperm")
      createDir(s / "home")
      let plan = planRcWrite(s / "home/.bashrc")
      let dirfd = openDir(s / "home")
      defer: discard posix.close(dirfd)
      let tmp = createRcTemp(dirfd, plan, "ours\n", 0o644)
      let eperm: RenameExclusive =
        proc (dirfd: cint; src, dst: string): OSErrorCode = OSErrorCode(EPERM)
      expect RcWriteError:
        renameIntoPlace(dirfd, tmp, plan, RcFileState(), eperm)
      check not fileExists(s / "home/.bashrc")
      # The exclusive rename missing (EINVAL): the re-checked plain rename.
      let einval: RenameExclusive =
        proc (dirfd: cint; src, dst: string): OSErrorCode = OSErrorCode(EINVAL)
      renameIntoPlace(dirfd, tmp, plan, RcFileState(), einval)
      check readFile(s / "home/.bashrc") == "ours\n"

    test "a group this account cannot give is refused, naming it":
      if geteuid() == 0:
        skip("root may give any group")
      else:
        var groups: array[0..255, Gid]
        let n = getgroups(256, addr groups)
        var foreign = -1
        for g in 0 .. 65533:
          var mine = Gid(g) == getegid()
          for k in 0 ..< max(n, 0):
            if groups[k] == Gid(g): mine = true
          if not mine:
            foreign = g
            break
        let s = newScratch("foreign-group")
        createDir(s / "home")
        let plan = planRcWrite(s / "home/.bashrc")
        let dirfd = openDir(s / "home")
        defer: discard posix.close(dirfd)
        var msg = ""
        try:
          discard createRcTemp(dirfd, plan, "ours\n", 0o644, gid = foreign)
        except RcWriteError as e:
          msg = e.msg
        check "belongs to the group" in msg
        check ("gid " & $foreign) in msg
        check files(s / "home").len == 0

    test "a rename replaces only the file that was read":
      let s = newScratch("renamecheck")
      createDir(s / "home")
      writeFile(s / "home/.bashrc", "read\n")
      let plan = planRcWrite(s / "home/.bashrc")
      let read = stateOf(s / "home/.bashrc")
      # Another file takes the name (an editor's save renames over it).
      writeFile(s / "home/.bashrc.new", "saved\n")
      moveFile(s / "home/.bashrc.new", s / "home/.bashrc")
      writeFile(s / "home/tmp", "ours\n")
      let dirfd = openDir(s / "home")
      defer: discard posix.close(dirfd)
      expect RcWriteError:
        renameIntoPlace(dirfd, "tmp", plan, read)
      check readFile(s / "home/.bashrc") == "saved\n"
      # Control: the file that is there now is accepted.
      renameIntoPlace(dirfd, "tmp", plan, stateOf(s / "home/.bashrc"))
      check readFile(s / "home/.bashrc") == "ours\n"

    test "a new file does not replace what appeared after the read":
      let s = newScratch("renamenew")
      createDir(s / "home")
      let plan = planRcWrite(s / "home/.bashrc")
      writeFile(s / "home/.bashrc", "appeared\n")
      writeFile(s / "home/tmp", "ours\n")
      let dirfd = openDir(s / "home")
      defer: discard posix.close(dirfd)
      expect RcWriteError:
        renameIntoPlace(dirfd, "tmp", plan, RcFileState())
      check readFile(s / "home/.bashrc") == "appeared\n"
      check readFile(s / "home/tmp") == "ours\n"

    test "a write into a directory another user owns is refused":
      var root: Stat
      doAssert lstat("/", root) == 0
      if geteuid() == 0 or root.st_uid != Uid(0) or access("/", W_OK) == 0:
        skip("this case needs an unprivileged user and a root-owned `/` it " &
             "cannot write")
      else:
        let dir = "/clispec-rc-owner-" & $getCurrentProcessId()
        let plan = planRcWrite(dir / "rc")
        check plan.anchor == "/"
        try:
          writeRcFile(plan, "x\n")
          checkpoint "the write was not refused"
          fail()
        except RcWriteError as e:
          check "owned by uid 0" in e.msg
        check not dirExists(dir)

    test "the file judged is the one replaced":
      let s = newScratch("judged")
      createDir(s / "home")
      writeFile(s / "home/.bashrc", "same\n")
      let plan = planRcWrite(s / "home/.bashrc")
      # Another file with the same bytes takes the name while the new bytes
      # are decided: only its identity tells it apart.
      let swap = proc (prior: string; exists: bool): RcRewrite =
        writeFile(s / "home/.bashrc.new", "same\n")
        moveFile(s / "home/.bashrc.new", s / "home/.bashrc")
        (true, "ours\n")
      expect RcWriteError:
        discard rewriteRcFile(plan, swap)
      check readFile(s / "home/.bashrc") == "same\n"
      # The same file edited in place: only its bytes tell it apart.
      let edit = proc (prior: string; exists: bool): RcRewrite =
        writeFile(s / "home/.bashrc", "edited\n")
        (true, "ours\n")
      expect RcWriteError:
        discard rewriteRcFile(plan, edit)
      check readFile(s / "home/.bashrc") == "edited\n"
      # Control: nothing changes under it, and it writes.
      let plain = proc (prior: string; exists: bool): RcRewrite =
        (true, "ours\n")
      check rewriteRcFile(plan, plain)
      check readFile(s / "home/.bashrc") == "ours\n"
      check files(s / "home") == @[".bashrc"]

    test "the file judged is the one removed":
      let s = newScratch("removejudged")
      createDir(s / "home")
      writeFile(s / "home/.bash_profile", "same\n")
      let plan = planRcWrite(s / "home/.bash_profile")
      let swap = proc (prior: string; exists: bool): RcRewrite =
        writeFile(s / "home/profile.new", "same\n")
        moveFile(s / "home/profile.new", s / "home/.bash_profile")
        (true, "")
      expect RcWriteError:
        discard rewriteRcFile(plan, swap, removeWhenEmpty = true)
      check readFile(s / "home/.bash_profile") == "same\n"
      let edit = proc (prior: string; exists: bool): RcRewrite =
        writeFile(s / "home/.bash_profile", "edited\n")
        (true, "")
      expect RcWriteError:
        discard rewriteRcFile(plan, edit, removeWhenEmpty = true)
      check readFile(s / "home/.bash_profile") == "edited\n"
      # Control: nothing changes under it, and it is removed.
      let plain = proc (prior: string; exists: bool): RcRewrite = (true, "")
      check rewriteRcFile(plan, plain, removeWhenEmpty = true)
      check files(s / "home").len == 0

    test "root does not write in a directory another account owns":
      if geteuid() != 0:
        skip("this case needs root, to give a directory to another account")
      else:
        let s = newScratch("dirowner")
        createDir(s / "home")
        writeFile(s / "home/.bashrc", "root's\n")
        doAssert chown((s / "home").cstring, Uid(65534), Gid(65534)) == 0
        let plan = planRcWrite(s / "home/.bashrc")
        try:
          writeRcFile(plan, "x\n")
          checkpoint "the write was not refused"
          fail()
        except RcWriteError as e:
          check "which uid 65534 owns; remove it by hand" in e.msg
        check readFile(s / "home/.bashrc") == "root's\n"
        check files(s / "home") == @[".bashrc"]

    test "the trusted-link rule, as a table of facts":
      # Per row: the writer's uid; is the component a link; the link's owner;
      # the owner of the directory holding it; is that directory /; is its
      # mode closed to other writers (no world write, group write only for
      # root's group); is it sticky; and the decision. uid 0 is root; 501
      # owns Homebrew's directories (Intel macOS); 1001 is in a group that
      # may write a root-owned directory (Debian's staff, /usr/local 2775);
      # 65534 is the overflow uid, as / shows in a user namespace.
      const rows = [
        (0, false, 501, 501, false, true, false, ldAccept),             # not a link
        (0, true, 0, 0, false, true, false, ldAccept),                  # root's link, root's directory
        (0, true, 501, 501, false, true, false, ldRefuseDirOwner),      # Homebrew's link, Homebrew's directory
        (0, true, 0, 501, false, true, false, ldRefuseDirOwner),        # root's link, Homebrew may replace it
        (0, true, 1001, 0, false, true, false, ldRefuseLinkOwner),      # planted in a root directory it may not write
        (0, true, 0, 0, false, false, false, ldRefuseDirOpen),          # staff may rename a root link into /usr/local
        (0, true, 1001, 0, false, false, false, ldRefuseDirOpen),       # staff's own link in /usr/local
        (1000, true, 1000, 1000, false, true, false, ldAccept),         # the user's own dotfiles link
        (1000, true, 0, 0, false, true, false, ldAccept),               # a system link
        (1000, true, 1000, 0, false, false, true, ldAccept),            # the user's link in /tmp (sticky)
        (1000, true, 1001, 0, false, false, true, ldRefuseLinkOwner),   # another user's link in /tmp
        (1000, true, 1000, 1001, false, true, false, ldRefuseDirOwner), # the user's link in another's directory
        (1000, true, 65534, 65534, true, true, false, ldAccept),        # /bin or /home in a user namespace
        (0, true, 0, 0, true, false, false, ldRefuseDirOpen),           # a / anyone may write
        (0, true, 1001, 0, true, false, true, ldRefuseLinkOwner),       # an open sticky /: no exemption
        (1000, true, 1000, 1000, false, false, false, ldRefuseDirOpen), # a 0775 user-private-group directory
        (1000, true, 1000, 1001, false, false, true, ldRefuseDirOwner), # a sticky directory another account owns
      ]
      for (writer, isLink, linkOwner, dirOwner, isRoot, closed, sticky, want) in rows:
        checkpoint $writer & " " & $isLink & " " & $linkOwner & " " & $dirOwner &
          " " & $isRoot & " " & $closed & " " & $sticky
        check linkDecision(writer, isLink, linkOwner, dirOwner, isRoot, closed,
          sticky) == want

    test "the trusted-link rule is read from the directory's mode":
      # Not root: a link of this account's own in a directory anyone may
      # write is refused, the same directory made sticky is accepted, and
      # closed again it is accepted (the control).
      let s = newScratch("openlink")
      createDir(s / "real")
      createDir(s / "open")
      createSymlink(s / "real", s / "open/link")
      doAssert chmod((s / "open").cstring, Mode(0o777)) == 0
      try:
        discard planRcWrite(s / "open/link/.bashrc")
        checkpoint "the plan followed a link in an open directory"
        fail()
      except RcWriteError as e:
        check "which accounts other than its owner and root can change" in e.msg
      doAssert chmod((s / "open").cstring, Mode(0o1777)) == 0
      check rcFileWritePath(s / "open/link/.bashrc") == s / "real/.bashrc"
      doAssert chmod((s / "open").cstring, Mode(0o755)) == 0
      check rcFileWritePath(s / "open/link/.bashrc") == s / "real/.bashrc"

    test "a link in a search-only directory is followed (Linux)":
      # A directory that grants search but not read cannot be opened to read
      # its ACL; on Linux its mode bits are what count, so a link of this
      # account's own in it is followed. 0311 takes the owner's own read bit
      # away (a 0711 directory is still readable by its owner).
      when not defined(linux):
        skip("only Linux opens the directories on the way for search only")
      else:
        let s = newScratch("searchlink")
        createDir(s / "real")
        createDir(s / "top")
        createSymlink(s / "real", s / "top/alias")
        doAssert chmod((s / "top").cstring, Mode(0o311)) == 0
        try:
          # Control: this process cannot open the directory for reading (root,
          # or CAP_DAC_READ_SEARCH, could, and would not reach the fallback).
          let probe = posix.open((s / "top").cstring, O_RDONLY)
          if probe >= 0:
            discard posix.close(probe)
            skip("this process can read a 0311 directory (root or a " &
                 "capability); the case needs an unprivileged user")
          else:
            check rcFileWritePath(s / "top/alias/.bashrc") == s / "real/.bashrc"
        finally:
          doAssert chmod((s / "top").cstring, Mode(0o755)) == 0

    test "only sources whose accounts can all be listed make a group private":
      check nsswitchListsLocalOnly(
        "passwd: files systemd\ngroup: files [success=merge] systemd\n")
      check nsswitchListsLocalOnly(
        "# passwd: sss\npasswd: files\ngroup:\tfiles\n")
      # An action in brackets names no source.
      check nsswitchListsLocalOnly(
        "passwd: files [NOTFOUND=return] systemd\ngroup: files\n")
      check not nsswitchListsLocalOnly(
        "passwd: files [NOTFOUND=return] sss\ngroup: files\n")
      check not nsswitchListsLocalOnly("passwd: files sss\ngroup: files sss\n")
      check not nsswitchListsLocalOnly("passwd: files ldap\ngroup: files\n")
      check not nsswitchListsLocalOnly("passwd: files winbind\ngroup: files\n")
      check not nsswitchListsLocalOnly("passwd: nis\ngroup: nis\n")
      check not nsswitchListsLocalOnly("passwd: compat\ngroup: compat\n")
      # A malformed line: a bracket left open, one closed without being
      # opened, one opened inside another.
      check not nsswitchListsLocalOnly("passwd: files\ngroup: files [ sss\n")
      check not nsswitchListsLocalOnly(
        "passwd: files ] systemd\ngroup: files\n")
      check not nsswitchListsLocalOnly(
        "passwd: files [[NOTFOUND=return]] systemd\ngroup: files\n")
      # initgroups: decides an account's other groups when it is there.
      check nsswitchListsLocalOnly(
        "passwd: files\ngroup: files\ninitgroups: files systemd\n")
      check not nsswitchListsLocalOnly(
        "passwd: files\ngroup: files\ninitgroups: sss\n")
      check not nsswitchListsLocalOnly(
        "passwd: files\ngroup: files\n" &
        "initgroups: files [SUCCESS=continue] sss\n")
      # A missing line, a line without a source, no file at all.
      check not nsswitchListsLocalOnly("passwd: files\n")
      check not nsswitchListsLocalOnly("passwd:\ngroup: files\n")
      check not nsswitchListsLocalOnly("")

    test "a group is private only to the account the listing shows alone":
      # groupIsPrivate over listings this case builds, so both answers are
      # checked on every host. alice is uid 1000 with gid 1000; bob is 1001.
      let base = AccountListing(complete: true,
        accounts: @[("alice", 1000, 1000), ("bob", 1001, 1001)],
        groups: @[("alice", 1000, newSeq[string]()),
                  ("bob", 1001, newSeq[string]())])
      check groupIsPrivate(1000, 1000, base)
      # Her own name listed as a member is still hers alone.
      var own = base
      own.groups[0].members = @["alice"]
      check groupIsPrivate(1000, 1000, own)
      # A listing that ended with an error proves nothing.
      var cut = base
      cut.complete = false
      check not groupIsPrivate(1000, 1000, cut)
      # The account itself missing from the listing.
      check not groupIsPrivate(1000, 1002, base)
      # Not her primary group.
      check not groupIsPrivate(1001, 1000, base)
      # Another account with it as its primary group.
      var shared = base
      shared.accounts.add(("carol", 1002, 1000))
      check not groupIsPrivate(1000, 1000, shared)
      # Another member on its line.
      var member = base
      member.groups[0].members = @["bob"]
      check not groupIsPrivate(1000, 1000, member)
      # A second line with the same gid (groupadd -o) that lists another
      # member: initgroups reads every line.
      var second = base
      second.groups.add(("devs", 1000, @["bob"]))
      check not groupIsPrivate(1000, 1000, second)
      # No group line for the gid at all.
      var lineless = base
      lineless.groups = @[("bob", 1001, newSeq[string]())]
      check not groupIsPrivate(1000, 1000, lineless)
      # privateGroup through its listing: this account private by a listing
      # the case builds, with local sources, and not with sss.
      let s = newScratch("listing")
      writeFile(s / "local.conf", "passwd: files\ngroup: files\n")
      writeFile(s / "sss.conf", "passwd: files sss\ngroup: files sss\n")
      let me = int(geteuid())
      let mine: AccountLister = proc (): AccountListing =
        AccountListing(complete: true, accounts: @[("me", me, 4242)],
          groups: @[("me", 4242, newSeq[string]())])
      check privateGroup(4242, s / "local.conf", mine)
      check not privateGroup(4242, s / "sss.conf", mine)
      check not privateGroup(4243, s / "local.conf", mine)

    test "an nsswitch.conf that names another source or cannot be read":
      # privateGroup reads the file it is given. With one that names only
      # files the account's own group is judged by the listing alone;
      # another source, a missing file or an unreadable one makes it not
      # private, whatever the listing says.
      let s = newScratch("nsswitch")
      let pw = getpwuid(geteuid())
      doAssert pw != nil
      let own = int(pw.pw_gid)
      writeFile(s / "local.conf", "passwd: files\ngroup: files\n")
      writeFile(s / "sss.conf", "passwd: files sss\ngroup: files sss\n")
      writeFile(s / "unreadable.conf", "passwd: files\ngroup: files\n")
      doAssert chmod(cstring(s / "unreadable.conf"), Mode(0o000)) == 0
      let listed = privateGroup(own, s / "local.conf")
      checkpoint "the listing alone takes gid " & $own & " as private: " &
        $listed
      check not privateGroup(own, s / "sss.conf")
      check not privateGroup(own, s / "missing.conf")
      if geteuid() != 0:
        # Root reads a 0000 file all the same.
        check not privateGroup(own, s / "unreadable.conf")

    test "a link in a directory of the writer's private group is followed":
      # Under umask 002 (Debian, Fedora) a user's directories are 0775 in
      # the user's own group: only the user can change a link there. For a
      # writer that is not root it is followed when that group is private,
      # and refused otherwise.
      if geteuid() == 0:
        skip("root never takes the private-group exception (the next case)")
      else:
        let s = newScratch("upg-link")
        createDir(s / "home")
        createDir(s / "dotfiles")
        writeFile(s / "dotfiles/zshrc", "# mine\n")
        doAssert chmod(cstring(s / "home"), Mode(0o775)) == 0
        createSymlink(s / "dotfiles/zshrc", s / "home/.zshrc")
        var st: Stat
        doAssert lstat(cstring(s / "home"), st) == 0
        var msg = ""
        try:
          discard applyRcBlock(planRcWrite(s / "home/.zshrc"), Block,
            "echo hi\n")
        except RcWriteError as e:
          msg = e.msg
        check symlinkExists(s / "home/.zshrc")
        if privateGroup(int(st.st_gid)):
          check msg == ""
          check "echo hi" in readFile(s / "dotfiles/zshrc")
        else:
          check msg.len > 0
          check readFile(s / "dotfiles/zshrc") == "# mine\n"

    test "root does not follow a link in a directory of its own private group":
      # The private-group exception is for a writer that is not root. The
      # container run gives root a private primary group of its own; a
      # root-owned 0775 directory in that group holds a link, refused all
      # the same.
      let pw = getpwuid(0)
      # Copied at once: `privateGroup` lists the accounts, and a C library may
      # keep that listing's entry where `pw` points.
      let gid = if pw == nil: -1 else: int(pw.pw_gid)
      if geteuid() != 0:
        skip("this case needs root")
      elif gid <= 0 or not privateGroup(gid):
        skip("root's primary group here is root's own (gid 0) or not private")
      else:
        let g = gid
        let s = newScratch("root-upg-link")
        createDir(s / "home")
        createDir(s / "dotfiles")
        writeFile(s / "dotfiles/zshrc", "# mine\n")
        doAssert chown(cstring(s / "home"), Uid(0), Gid(g)) == 0
        doAssert chmod(cstring(s / "home"), Mode(0o775)) == 0
        createSymlink(s / "dotfiles/zshrc", s / "home/.zshrc")
        expect RcWriteError:
          discard applyRcBlock(planRcWrite(s / "home/.zshrc"), Block,
            "echo hi\n")
        check readFile(s / "dotfiles/zshrc") == "# mine\n"

    test "a temporary file stays 0600 until its text is complete":
      # writeTempBeside gives the mode last: root keeps a set-id bit across
      # its own write(2), so a mode given first would leave a half-written
      # set-id file under the temporary name. Looked at after the write,
      # before the owner and the mode; a failure injected there leaves no
      # file at all.
      let s = newScratch("temp-order")
      createDir(s / "home")
      let dirfd = openDir(s / "home")
      defer: discard posix.close(dirfd)
      let name = ".bashrc.repro-order.tmp"
      var seen = -1
      let look = proc () =
        var st: Stat
        doAssert lstat(cstring(s / "home" / name), st) == 0
        seen = int(st.st_mode) and 0o7777
      discard writeTempBeside(dirfd, ".bashrc", s / "home/.bashrc", "x\n",
        0o4755, -1, -1, name, look)
      check seen >= 0
      check (seen and not 0o600) == 0
      var st: Stat
      doAssert lstat(cstring(s / "home" / name), st) == 0
      check (int(st.st_mode) and 0o7777) == 0o4755
      let other = ".bashrc.repro-order-failed.tmp"
      let fail = proc () = raise newException(IOError, "injected")
      expect IOError:
        discard writeTempBeside(dirfd, ".bashrc", s / "home/.bashrc", "x\n",
          0o4755, -1, -1, other, fail)
      check not fileExists(s / "home" / other)
      check not symlinkExists(s / "home" / other)

    test "a link another account owns is not followed":
      # The link alone is another account's; its directory is root's own
      # (0755), so the refusal names the link's owner.
      if geteuid() != 0:
        skip("this case needs root, to give a link to another account")
      else:
        let s = newScratch("foreignlink")
        createDir(s / "ours")
        createDir(s / "target")
        createSymlink(s / "target", s / "ours/completions")
        if lchown((s / "ours/completions").cstring, Uid(65534),
            Gid(65534)) != 0:
          skip("uid 65534 is not mapped here (a user namespace)")
        else:
          try:
            discard planRcWrite(s / "ours/completions/_repro")
            checkpoint "the plan followed the link"
            fail()
          except RcWriteError as e:
            check "is a link owned by uid 65534" in e.msg
          check files(s / "target").len == 0

    test "a link in a directory another account owns is not followed":
      # The link and its directory are another account's: the directory's
      # owner is judged first, and the refusal names it.
      if geteuid() != 0:
        skip("this case needs root, to give a directory to another account")
      else:
        let s = newScratch("foreigndir")
        createDir(s / "theirs")
        createDir(s / "target")
        createSymlink(s / "target", s / "theirs/completions")
        if lchown((s / "theirs/completions").cstring, Uid(65534),
            Gid(65534)) != 0 or
            chown((s / "theirs").cstring, Uid(65534), Gid(65534)) != 0:
          skip("uid 65534 is not mapped here (a user namespace)")
        else:
          try:
            discard planRcWrite(s / "theirs/completions/_repro")
            checkpoint "the plan followed the link"
            fail()
          except RcWriteError as e:
            check ("is a link in " & s / "theirs" & ", which uid 65534 owns") in
              e.msg
          check files(s / "target").len == 0

    test "a taken temporary name is never opened; the next name is used":
      let s = newScratch("tempnames")
      createDir(s / "home")
      writeFile(s / "other", "untouched\n")
      let plan = planRcWrite(s / "home/.bashrc")
      let taken = "." & ".bashrc.repro-" & repeat('a', 16) & ".tmp"
      createSymlink(s / "other", s / "home" / taken)
      var calls = 0
      let suffix = proc (): string =
        inc calls
        if calls == 1: repeat('a', 16) else: repeat('b', 16)
      let dirfd = openDir(s / "home")
      defer: discard posix.close(dirfd)
      let name = createRcTemp(dirfd, plan, "ours\n", 0o644, suffix)
      check name == "." & ".bashrc.repro-" & repeat('b', 16) & ".tmp"
      check readFile(s / "home" / name) == "ours\n"
      check readFile(s / "other") == "untouched\n"
      check symlinkExists(s / "home" / taken)
      # Every name taken: refused after RcTempNames tries.
      let same = proc (): string = repeat('a', 16)
      expect RcWriteError:
        discard createRcTemp(dirfd, plan, "ours\n", 0o644, same)
      check readFile(s / "other") == "untouched\n"
      # The random names differ.
      check randomTempSuffix() != randomTempSuffix()
      check randomTempSuffix().len == 16

else:
  suite "test_shell_rc_file_writes":
    test "POSIX only":
      skip("creating a link on Windows needs a privilege CI runners do not " &
           "hold, and the Windows write path is the durable replacement by " &
           "path; every case of this file is POSIX")
