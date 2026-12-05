## Starting the shared per-user ``runquotad`` keeps the previous daemon's log.
##
## THE DEFECT THIS PINS. A per-user daemon ended with nothing anyone could
## read: the next start truncated ``runquotad.log`` before it was looked at,
## so whether the daemon idled out, retired or crashed was lost. The
## contract: under the start lock the launcher
## renames a non-empty log to ``runquotad.log.1`` (replacing an older one)
## before it opens the new one empty; an empty log is not kept; anything at
## either path that is not a regular file is refused and never removed.
##
## WHAT THIS RUNS. The real ``openUserDaemonLog`` the launcher calls, on real
## files in a scratch directory. No daemon is started: the property is what
## the launcher does to the files before it starts one, and
## ``t_auto_runquota_shared_per_user_daemon`` covers the start itself.

import std/[os, posix, strutils, tempfiles, unittest]

when defined(posix):
  import repro_cli_support/user_runquota_daemon

  proc reopen(path: string; text = "") =
    ## What a launch does to the log, then what the started daemon writes.
    let fd = openUserDaemonLog(path)
    if text.len > 0:
      check posix.write(fd, text.cstring, text.len) == text.len
    closeUserDaemonLog(fd)

  suite "the launcher keeps the previous runquotad log":
    var dir = ""
    var log = ""
    setup:
      dir = createTempDir("repro-rqlog-", "")
      log = dir / "runquotad.log"
    teardown:
      removeDir(dir)

    test "a daemon's last words survive the next start":
      reopen(log, "first daemon: idle exit: no client connection for 600 s\n")
      reopen(log)
      check readFile(log) == ""
      check fileExists(log & ".1")
      check "first daemon: idle exit" in readFile(log & ".1")

    test "one generation is kept, the older one replaced":
      reopen(log, "first daemon\n")
      reopen(log, "second daemon\n")
      reopen(log)
      check readFile(log & ".1") == "second daemon\n"
      check not fileExists(log & ".2")

    test "an empty log does not displace the last useful one":
      reopen(log, "the daemon that died\n")
      reopen(log)          # this daemon writes nothing
      reopen(log)          # and the next start must not lose the first
      check readFile(log & ".1") == "the daemon that died\n"

    test "the first start has nothing to keep":
      reopen(log)
      check fileExists(log)
      check not fileExists(log & ".1")

    test "something other than a regular file is refused, never removed":
      # A symbolic link at the kept name: never replaced or followed.
      writeFile(dir / "elsewhere", "not the daemon's\n")
      createSymlink(dir / "elsewhere", log & ".1")
      writeFile(log, "a daemon's log\n")
      expect OSError:
        discard openUserDaemonLog(log)
      check symlinkExists(log & ".1")
      check readFile(dir / "elsewhere") == "not the daemon's\n"
      check readFile(log) == "a daemon's log\n"
      removeFile(log & ".1")
      # A symbolic link at the log's own name: never renamed into ``.1``.
      removeFile(log)
      createSymlink(dir / "elsewhere", log)
      expect OSError:
        discard openUserDaemonLog(log)
      check symlinkExists(log)
      check not fileExists(log & ".1") and not symlinkExists(log & ".1")
      check readFile(dir / "elsewhere") == "not the daemon's\n"
      removeFile(log)
      # A directory at the log's own name (refused before the change too,
      # with ``EISDIR``; kept here so the refusal stays a refusal).
      createDir(log)
      expect OSError:
        discard openUserDaemonLog(log)
      check dirExists(log)
      check not fileExists(log & ".1")
