## A push of landing-queue refs only (Unified-Locking-And-Hooks.md §18.5,
## §18.6 ``t_landing_queue_refs_only``).
##
## The real ``repro hooks dispatch pre-push --protocol=2``, run in bare
## repositories outside every workspace (the queue's ``hold.git``):
##
## * a hold ref at a commit a branch on the remote contains, and a hold ref
##   deletion, pass within 5 s with ``repro check: OK (landing-queue refs
##   only)``;
## * the near misses ``refs/landing/hold/x``, ``refs/landing/holdx/a/1-2`` and
##   ``refs/landing/hold/a/1-2/extra`` are refused; ``refs/heads/landing/
##   hold/a/1-2`` is an ordinary branch and is never answered as a landing
##   ref;
## * a hold ref at a commit the remote lacks, and a hold ref pushed with a
##   branch, are refused;
## * a lease commit changing only ``lease.toml`` passes within 5 s; one that
##   also changes another file is refused.
## * verify-only refuses any update to a landing-queue ref by its name,
##   before git runs: such a push has no records to hand off, and judging it
##   would ask the remote, which verify-only never contacts (§18.2). Exit 1,
##   no handoff written. A push the ordinary run accepts (vacuity guard: it
##   answers ``OK (landing-queue refs only)``) and one it refuses both get
##   that refusal, and neither gets the ordinary run's answer.
##
## Mutants: accept a near miss; skip the
## containment check; skip the lease path check; accept a mixed push;
## verify-only lets a landing-queue ref through (the verify-only runs then
## end on another stage's verdict, or on the remote's answer, without the
## refusal text).

import std/[os, strutils, tempfiles, times, unittest]
import verify_only_harness

type LandingFixture = object
  scratch, git, repro: string
  landing, hold, work: string    ## remote, queue's bare hold repo, a clone
  base: string                   ## commit on landing's main
  stray: string                  ## commit only in hold.git
  store, storeWork: string       ## record store remote and a clone

proc gl(fx: LandingFixture; repo, args: string): string =
  must(q(fx.git) & " -C " & q(repo) & " " & args)

proc setupLanding(): LandingFixture =
  result.git = findExe("git")
  result.repro = reproBinary()
  result.scratch = createTempDir("repro-landing-refs-", "")
  result.landing = result.scratch / "landing.git"
  result.work = result.scratch / "work"
  discard must(q(result.git) & " init -q --bare -b main " & q(result.landing))
  discard must(q(result.git) & " clone -q " & q(result.landing) & " " &
    q(result.work))
  for repo in [result.work]:
    discard result.gl(repo, "config user.email tester@example.invalid")
    discard result.gl(repo, "config user.name Tester")
    discard result.gl(repo, "config commit.gpgsign false")
  writeFile(result.work / "a.txt", "a\n")
  discard result.gl(result.work, "add a.txt")
  discard result.gl(result.work, "commit -q -m base")
  discard result.gl(result.work, "push -q --no-verify origin main")
  result.base = result.gl(result.work, "rev-parse HEAD").strip()
  result.hold = result.scratch / "hold.git"
  discard must(q(result.git) & " clone -q --bare " & q(result.landing) & " " &
    q(result.hold))
  writeFile(result.work / "b.txt", "b\n")
  discard result.gl(result.work, "add b.txt")
  discard result.gl(result.work, "commit -q -m stray")
  result.stray = result.gl(result.work, "rev-parse HEAD").strip()
  discard result.gl(result.work, "push -q --no-verify " & q(result.hold) &
    " HEAD:refs/heads/stray")

  result.store = result.scratch / "store.git"
  result.storeWork = result.scratch / "store-work"
  discard must(q(result.git) & " init -q --bare -b main " & q(result.store))
  discard must(q(result.git) & " clone -q " & q(result.store) & " " &
    q(result.storeWork))
  discard result.gl(result.storeWork, "config user.email tester@example.invalid")
  discard result.gl(result.storeWork, "config user.name Tester")
  discard result.gl(result.storeWork, "config commit.gpgsign false")
  writeFile(result.storeWork / "README.md", "store\n")
  discard result.gl(result.storeWork, "add README.md")
  discard result.gl(result.storeWork, "commit -q -m seed")
  discard result.gl(result.storeWork, "push -q --no-verify origin main")

proc pushHook(fx: LandingFixture; repo, remoteUrl, lines: string):
    tuple[code: int; output: string; seconds: float] =
  let refs = fx.scratch / ("refs-" & $epochTime() & ".txt")
  writeFile(refs, lines)
  let t0 = epochTime()
  let res = run(q(fx.repro) & " hooks dispatch pre-push --protocol=2 " &
    "--repo-root " & q(repo) & " --refs-file " & q(refs) & " -- origin " &
    q(remoteUrl), repo)
  (res.code, res.output, epochTime() - t0)

proc pushHookVerifyOnly(fx: LandingFixture; repo, remoteUrl, lines,
                        handoff: string): tuple[code: int; output: string] =
  ## The same call with ``--verify-only=<handoff>`` before ``--``, as a gate
  ## runner makes it.
  let refs = fx.scratch / ("refs-vo-" & $epochTime() & ".txt")
  writeFile(refs, lines)
  run(q(fx.repro) & " hooks dispatch pre-push --protocol=2 --verify-only=" &
    q(handoff) & " --repo-root " & q(repo) & " --refs-file " & q(refs) &
    " -- origin " & q(remoteUrl), repo)

proc handoffIn(fx: LandingFixture; name: string): string =
  ## A fresh handoff path in a private directory: nothing is there yet.
  let dir = fx.scratch / "exchange"
  if not dirExists(dir):
    createDir(dir)
    setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec})
  dir / name

proc line(newSha, dst, oldSha: string): string =
  "HEAD " & newSha & " " & dst & " " & oldSha & "\n"

const Ok = "repro check: OK (landing-queue refs only)"
const NoRecords = " is a landing-queue ref; a push of landing-queue refs " &
  "has no records to hand off; refusing the verify-only push"
const LandingRefused = "repro check: push REFUSED (landing-queue refs): "

suite "landing-queue refs only":
  let fx = setupLanding()
  let url = fileUrl(fx.landing)

  test "a hold ref at a contained commit passes within 5 s":
    let r = fx.pushHook(fx.hold, url,
      line(fx.base, "refs/landing/hold/agents/12-3", ZeroOid))
    checkpoint(r.output)
    check r.code == 0
    check Ok in r.output
    check r.seconds < 5.0

  test "a hold ref deletion passes":
    let r = fx.pushHook(fx.hold, url,
      line(ZeroOid, "refs/landing/hold/agents/12-3", fx.base))
    checkpoint(r.output)
    check r.code == 0
    check Ok in r.output

  test "near misses are refused":
    for dst in ["refs/landing/hold/x", "refs/landing/holdx/a/1-2",
        "refs/landing/hold/a/1-2/extra", "refs/landing/hold/a/1-x"]:
      let r = fx.pushHook(fx.hold, url, line(fx.base, dst, ZeroOid))
      checkpoint(dst & ": " & r.output)
      check r.code != 0
      check Ok notin r.output

  test "a branch named like a hold ref is never a landing ref":
    let r = fx.pushHook(fx.hold, url,
      line(fx.base, "refs/heads/landing/hold/a/1-2", ZeroOid))
    checkpoint(r.output)
    check Ok notin r.output

  test "a hold ref at a commit the remote lacks is refused":
    let r = fx.pushHook(fx.hold, url,
      line(fx.stray, "refs/landing/hold/agents/12-4", ZeroOid))
    checkpoint(r.output)
    check r.code != 0
    check Ok notin r.output

  test "a hold ref pushed with a branch is refused":
    let r = fx.pushHook(fx.hold, url,
      line(fx.base, "refs/landing/hold/agents/12-5", ZeroOid) &
      line(fx.base, "refs/heads/main", fx.base))
    checkpoint(r.output)
    check r.code != 0
    check Ok notin r.output

  test "a lease commit changing only lease.toml passes within 5 s":
    writeFile(fx.storeWork / "lease.toml", "holder = \"q\"\n")
    discard fx.gl(fx.storeWork, "add lease.toml")
    discard fx.gl(fx.storeWork, "commit -q -m lease")
    let lease = fx.gl(fx.storeWork, "rev-parse HEAD").strip()
    let r = fx.pushHook(fx.storeWork, fileUrl(fx.store),
      line(lease, "refs/landing/app/lease", ZeroOid))
    checkpoint(r.output)
    check r.code == 0
    check Ok in r.output
    check r.seconds < 5.0

  test "a lease commit touching another file is refused":
    writeFile(fx.storeWork / "lease.toml", "holder = \"r\"\n")
    writeFile(fx.storeWork / "code.nim", "echo 1\n")
    discard fx.gl(fx.storeWork, "add lease.toml code.nim")
    discard fx.gl(fx.storeWork, "commit -q -m lease2")
    let lease = fx.gl(fx.storeWork, "rev-parse HEAD").strip()
    let r = fx.pushHook(fx.storeWork, fileUrl(fx.store),
      line(lease, "refs/landing/app/lease", ZeroOid))
    checkpoint(r.output)
    check r.code != 0
    check "code.nim" in r.output

  test "verify-only refuses a landing push the ordinary run accepts":
    let lines = line(fx.base, "refs/landing/hold/agents/12-6", ZeroOid)
    # Vacuity guard: the ordinary run accepts this push as landing refs only.
    let o = fx.pushHook(fx.hold, url, lines)
    checkpoint("ordinary: " & o.output)
    check o.code == 0
    check Ok in o.output
    let handoff = fx.handoffIn("accepted.json")
    let v = fx.pushHookVerifyOnly(fx.hold, url, lines, handoff)
    checkpoint("verify-only: " & v.output)
    check v.code == 1
    check ("refs/landing/hold/agents/12-6" & NoRecords) in v.output
    check Ok notin v.output
    check not exists(handoff)

  test "verify-only refuses a landing push the ordinary run refuses, " &
      "without asking the remote":
    let lines = line(fx.stray, "refs/landing/hold/agents/12-7", ZeroOid)
    let refusal = LandingRefused & "refs/landing/hold/agents/12-7 points " &
      "at " & fx.stray & ", which no branch on the remote contains"
    let o = fx.pushHook(fx.hold, url, lines)
    checkpoint("ordinary: " & o.output)
    check o.code == 1
    check refusal in o.output
    let handoff = fx.handoffIn("refused.json")
    let v = fx.pushHookVerifyOnly(fx.hold, url, lines, handoff)
    checkpoint("verify-only: " & v.output)
    check v.code == 1
    check ("refs/landing/hold/agents/12-7" & NoRecords) in v.output
    check refusal notin v.output   # the containment check (ls-remote) never ran
    check not exists(handoff)
