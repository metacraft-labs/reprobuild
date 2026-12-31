## A landing-queue refs check that cannot finish refuses, inside its budget
## (Unified-Locking-And-Hooks.md §18.5: answered within 5 s, and "a check that
## cannot finish refuses").
##
## The stand-in git answers nothing and never exits, as a remote that accepts
## the connection and then stalls does. The check must kill it at the
## deadline and refuse, not wait for it. A stand-in that fails at once shows
## the other side: its refusal is git's own message, never "out of time".
##
## THE STAND-IN, AND WHY IT IS JUSTIFIED. Real git cannot be made to stall on
## demand without a network peer that stalls. ``judgeLandingPush`` takes the
## git it runs as an argument (the hook passes the resolved one), so a
## ``/bin/sh`` script stands in for it; the reads it is asked for do not
## matter, only that it never answers. POSIX only, for ``/bin/sh``.
##
## Mutant: drop the deadline from the read (``deadline = 0.0``). The check
## then waits the stand-in out, and the elapsed-time bound fails.

import std/[monotimes, os, strutils, times, unittest]
import repro_cli_support/landing_refs
import repro_test_support/reasoned_skip
from repro_test_support import testCaseScratchSlug

let dir = "build/test-tmp/t_landing_refs_refuses_when_it_cannot_finish" /
  testCaseScratchSlug()
if dirExists(dir): removeDir(dir)   # a failed run's stand-ins are left behind
createDir(dir)

proc standIn(name, body: string): string =
  result = absolutePath(dir / name)
  writeFile(result, "#!/bin/sh\n" & body & "\n")
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

const
  ZeroOid = "0000000000000000000000000000000000000000"
  SomeOid = "1111111111111111111111111111111111111111"

proc holdPush(git: string): LandingVerdict =
  ## A hold ref at a commit: the first read is the remote's branch list.
  judgeLandingPush(git, absolutePath(dir), "file:///nonexistent/landing.git",
    @[LandingUpdate(localRef: "HEAD", localOid: SomeOid,
      remoteRef: "refs/landing/hold/agents/12-3", remoteOid: ZeroOid)])

suite "§18.5 a landing check that cannot finish refuses":

  test "a git that never answers is killed at the deadline and refused":
    when defined(windows):
      skip("the stand-in git is a /bin/sh script")
    else:
      # `exec` makes the sleeping process the child itself, so the kill at
      # the deadline reaches it.
      let git = standIn("stalled-git", "exec sleep 60")
      let started = getMonoTime()
      let v = holdPush(git)
      let elapsed = getMonoTime() - started
      checkpoint(v.reason)
      check v.kind == lvRefused
      check "ran out of time" in v.reason
      check elapsed < initDuration(
        milliseconds = int(LandingBudget * 1000) + 1500)

  test "a git that fails at once is refused with its own message " &
      "(vacuity guard)":
    when defined(windows):
      skip("the stand-in git is a /bin/sh script")
    else:
      let git = standIn("failing-git",
        "echo 'fatal: no such remote' >&2; exit 128")
      let v = holdPush(git)
      checkpoint(v.reason)
      check v.kind == lvRefused
      check "no such remote" in v.reason
      check "ran out of time" notin v.reason
