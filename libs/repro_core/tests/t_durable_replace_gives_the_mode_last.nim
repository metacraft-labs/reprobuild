## A durable replacement gives its temporary file the final mode last.
##
## `replaceFileDurably` writes a temporary file and renames it over the
## destination. With a mode (an explicit one, or the destination's kept with
## `keepMode`) the temporary file is `0600` while its bytes are written and
## synced, and gets the final mode only after them, so the bytes never sit
## in a file more open than its creator's, and a mode given first never
## outlives a half-written file.
##
## No mocks: the module is included to reach its private `writeSyncedFile`
## and the `afterWrite` point it offers (a parameter of a private proc, so no
## public API exists for the test), and every write is a real file in a
## directory this run creates. POSIX only: on Windows the permission set
## maps to the read-only attribute alone.
import std/[tempfiles, unittest]
include ../src/repro_core/durable_replace

when not defined(windows):
  suite "durable replacement: the mode comes last":
    test "the temporary file is 0600 until its bytes are written and synced":
      let dir = createTempDir("durable_mode_last_", "")
      defer: removeDir(dir)
      let tmp = dir / "out.tmp"
      let bytes = "#!/bin/sh\necho hi\n"
      let final = {fpUserRead, fpUserWrite, fpUserExec, fpGroupRead,
                   fpGroupExec, fpOthersRead, fpOthersExec}
      var seen = -1
      let look = proc () =
        var st: posix.Stat
        doAssert posix.lstat(cstring(tmp), st) == 0
        seen = int(st.st_mode) and 0o7777
      writeSyncedFile(tmp, unsafeAddr bytes[0], bytes.len, final, look)
      check seen >= 0
      check (seen and not 0o600) == 0
      check getFilePermissions(tmp) == final
      check readFile(tmp) == bytes

    test "a failure before the final mode leaves nothing wider than 0600":
      let dir = createTempDir("durable_mode_last_fail_", "")
      defer: removeDir(dir)
      let tmp = dir / "out.tmp"
      let bytes = "secret\n"
      let fail = proc () = raise newException(IOError, "injected")
      expect IOError:
        writeSyncedFile(tmp, unsafeAddr bytes[0], bytes.len,
          {fpUserRead, fpUserWrite, fpGroupRead, fpOthersRead}, fail)
      # writeSyncedFile leaves the removal to its caller
      # (replaceFileDurablyImpl): what is left is open to its creator alone.
      var st: posix.Stat
      if posix.lstat(cstring(tmp), st) == 0:
        check (int(st.st_mode) and 0o7777 and not 0o600) == 0
