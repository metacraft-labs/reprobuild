## The publisher reads its handoff on ONE descriptor: opened with
## ``O_RDONLY|O_NOFOLLOW|O_NONBLOCK``, every check made on that descriptor
## (``fstat``) before a byte is read, and at most the limit plus one byte
## read. Unified-Locking-And-Hooks.md §18.4 "Reading the file", §18.6
## ``t_records_publish_reads_safely``.

import std/[os, posix, strutils, unittest]
import repro_cli_support/lock_handoff
from repro_test_support import testCaseScratchSlug

proc mkfifo(path: cstring; mode: Mode): cint {.importc, header: "<sys/stat.h>".}

# Private to the process running one case: sibling cases run concurrently,
# and each places a FIFO, a link and a second hard link under its own name.
let dir = "build/test-tmp/t_records_publish_reads_safely" /
  testCaseScratchSlug()
if dirExists(dir): removeDir(dir)   # a failed run's fixtures are left behind
createDir(dir)
discard alarm(60)   # a FIFO that hangs the reader fails the test, not CI

proc expectation(mode = 0o600): HandoffFileExpectation =
  HandoffFileExpectation(uid: getuid(), gid: getgid(), mode: mode,
    limit: 4096)

proc place(name, content: string; mode = 0o600): string =
  result = dir / name
  writeFile(result, content)
  discard chmod(result.cstring, mode.Mode)

proc refusedWith(path: string; want: HandoffFileExpectation;
                 needle: string): bool =
  try:
    discard readHandoffBytes(path, want)
    checkpoint("read: " & path)
    false
  except HandoffError as e:
    if needle notin e.msg:
      checkpoint("refused for another reason: " & e.msg)
      return false
    true

suite "§18.4 the publisher reads its handoff safely":
  test "a plain file with the expected owner, group and mode is read " &
      "(vacuity guard)":
    let p = place("ok.json", "{}")
    check readHandoffBytes(p, expectation()) == "{}"

  test "a FIFO neither hangs nor is read":
    let p = dir / "fifo"
    check mkfifo(p.cstring, 0o600.Mode) == 0
    check refusedWith(p, expectation(), "not a regular file")

  test "a symbolic link is never followed":
    let target = place("target.json", "{}")
    createSymlink(target, dir / "link.json")
    check refusedWith(dir / "link.json", expectation(), "symbolic link")

  test "a link count of 2 is refused":
    let p = place("nlink.json", "{}")
    check link(p.cstring, (dir / "nlink2.json").cstring) == 0
    check refusedWith(p, expectation(), "links")

  test "the wrong owner is refused":
    let p = place("owner.json", "{}")
    var want = expectation()
    want.uid = if getuid() == 0: 1.Uid else: 0.Uid
    check refusedWith(p, want, "owner uid")

  test "the wrong group is refused":
    let p = place("group.json", "{}")
    var want = expectation()
    want.gid = if getgid() == 0: 1.Gid else: 0.Gid
    check refusedWith(p, want, "group gid")

  test "a mode other than the one given is refused":
    let p = place("mode.json", "{}", 0o640)
    check refusedWith(p, expectation(0o600), "has mode")

  test "a world-readable file is refused, even when that mode is given":
    let p = place("world.json", "{}", 0o644)
    check refusedWith(p, expectation(0o644), "world-readable")

  test "a size over the limit is refused before it is read":
    let p = place("big.json", repeat('x', 4097))
    check refusedWith(p, expectation(), "larger than")
    let q = place("edge.json", repeat('x', 4096))
    check readHandoffBytes(q, expectation()).len == 4096

  test "a file that grows past the limit while it is read is refused":
    # The bounded read on a descriptor that yields more than its fstat size
    # promised: limit + 1 bytes arrive, so the read refuses.
    var fds: array[2, cint]
    check pipe(fds) == 0
    let payload = repeat('y', 4097)
    check posix.write(fds[1], unsafeAddr payload[0], payload.len) ==
      payload.len
    discard posix.close(fds[1])
    expect HandoffError:
      discard readBoundedFd(fds[0], 4096, "pipe")
    discard posix.close(fds[0])

removeDir(dir)
