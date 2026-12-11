## Root never reads or changes the shipping user's state through a name that
## user can replace (ReproOS Add-On Mode spec §13 decision 181; threat model
## C104; A11 round 30, the round-29 confirmation review's F1 and F3).
##
## The shipping unit's dynamic user owns its state directory, so it can
## replace any name in it: the ``harvest`` directory, the ``legacy-left``
## mark in it, the outbox. Round 29 read the mark by path on every privileged
## harvest and in every root caller's ship (contain, release, uninstall, the
## credential check): a FIFO there blocked them, a link to ``/dev/zero`` read
## without bound. The enrolment chmod-ed the outbox by path, through a link
## planted at its place.
##
## * The mark is read without following a link or blocking, at most a few
##   bytes: a FIFO, a link to ``/dev/zero``, a ``harvest`` replaced by a link
##   to a directory holding a "0" -- each reads as 1 (the move runs again and
##   nothing ships twice); absent is 0, a count is that count, anything else
##   is 1. The move returns with a FIFO planted.
## * A shipping lock left root-owned is handed back by ``shipFor`` itself,
##   not only by the harvest (F3: dropping ``shipFor``'s ``repairShipLock``
##   passed every test of round 29).
## * The enrolment's outbox is reached by descriptor: a link planted at its
##   place is refused and the link's target keeps its mode.
##
## The root half runs as uid 0 in a user namespace with the subordinate uids
## mapped (``unshare --map-auto -r``, this binary re-run with ``AsRootEnv``),
## the state directory handed to uid 1000, under ``timeout`` and a virtual
## memory limit so a falsifying build that blocks or reads ``/dev/zero`` is
## stopped, not left to hang or exhaust the host. Whether the host offers
## such a namespace is decided first by a probe (``unshare --map-auto -r
## true``), so a failure of the root half itself is never taken for a
## missing namespace (F3).
##
## * The shipping run itself, uid 1000, reads a mark (a count of 2) in the
##   0711 harvest directory root made (a directory it can pass through but
##   not list). 2 is neither the 1 the falsifying build reads nor the 0 of a
##   state directory uid 1000 cannot reach, and the test's directory is made
##   where uid 1000 can reach it (``traversableTempDir``), inside a
##   development shell too (A11 round 32, R1).
##
## Falsifying builds: ``delegated-count-dir-needs-read`` (the shipping run
## reads the mark as 1 and would ship nothing), ``legacy-left-read-by-path`` (the FIFO case blocks
## until the timeout), ``ship-lock-repair-skipped`` (``shipFor`` leaves the
## lock root's) and ``enrol-outbox-chmod-by-path`` (the link's target is
## chmod-ed 0700).
##
## *Mocking.* ``confinedRunner`` stands in for ``systemd-run`` in the
## ``shipFor`` case: a unit test has no PID 1 to start a transient unit in;
## the case is about what ``shipFor`` does as root before that run. The VM
## gates run the real one. Everything else is real directories, files, a
## real user namespace and the module's code.

import std/[os, osproc, posix, strtabs, strutils, unittest]

import repro_addon/evidence_keys
import repro_addon/evidence_ship
import repro_addon/host_exec
import repro_addon/record_dir
import repro_core/process_streams
import repro_test_support/reasoned_skip

const AsRootEnv = "REPRO_ADDON_ROUND30_AS_ROOT"
const AsUserEnv = "REPRO_ADDON_ROUND30_AS_USER"
  ## Set to a state directory, this binary is the shipping user's half: run
  ## by the root half as uid 1000 (``setpriv``), it reads the mark as the
  ## shipping run does and prints it.

if existsEnv(AsUserEnv):
  echo "USERLEFT=", legacyLeft(getEnv(AsUserEnv)), " euid=", geteuid()
  quit(0)

proc privateState(base: string; owner: int): string =
  ## A state directory owned by ``owner`` in a root-only parent, as
  ## /var/lib/private/<unit> is.
  createDir(base / "private")
  discard posix.chmod(cstring(base / "private"), Mode(0o700))
  result = base / "private" / "s"
  createDir(result / "outbox")
  discard posix.chown(result.cstring, Uid(owner), Gid(owner))
  discard posix.chown(cstring(result / "outbox"), Uid(owner), Gid(owner))

proc userHarvest(state: string): string =
  ## A ``harvest`` directory the shipping user made itself.
  result = state / "harvest"
  createDir(result)
  discard posix.chown(result.cstring, Uid(1000), Gid(1000))

proc modeOf(p: string): string =
  var st: Stat
  if stat(p.cstring, st) != 0: return "absent"
  toOct(int(st.st_mode) and 0o777, 3)

proc ownerModeOf(p: string): string =
  var st: Stat
  if lstat(p.cstring, st) != 0: return "absent"
  $st.st_uid & "," & toOct(int(st.st_mode) and 0o777, 3)

if existsEnv(AsRootEnv):
  let base = getEnv(AsRootEnv)
  discard umask(Mode(0o022))
  var said = "ASROOT euid=" & $geteuid()
  # 1. A FIFO at the mark: never waited on. First, so a falsifying build
  # that blocks here is stopped by the timeout before any unbounded read.
  block:
    let st = privateState(base / "fifo", 1000)
    discard mkfifo(cstring(userHarvest(st) / LegacyLeftName), Mode(0o644))
    said.add(" fifoLeft=" & $legacyLeft(st))
    let m = moveLegacyShipState(ShipSite(stateDir: st, outbox: st / "outbox",
      legacyOutbox: base / "fifo" / "legacy-outbox",
      legacyStateDir: base / "fifo" / "legacy-state"), lockWaitMs = 500)
    said.add(" fifoMoveReturned=" & $m.found)
  # 2. A link to /dev/zero at the mark: not followed.
  block:
    let st = privateState(base / "zero", 1000)
    createSymlink("/dev/zero", userHarvest(st) / LegacyLeftName)
    said.add(" zeroLeft=" & $legacyLeft(st))
  # 3. ``harvest`` replaced by a link to a directory holding "0".
  block:
    let st = privateState(base / "link", 1000)
    createDir(base / "link" / "elsewhere")
    writeFile(base / "link" / "elsewhere" / LegacyLeftName, "0\n")
    createSymlink(base / "link" / "elsewhere", st / "harvest")
    said.add(" harvestLinkLeft=" & $legacyLeft(st))
  # 4. Absent, a count, and something that is not a count.
  block:
    let st = privateState(base / "plain", 1000)
    said.add(" absentLeft=" & $legacyLeft(st))
    writeFile(userHarvest(st) / LegacyLeftName, "3\n")
    said.add(" countLeft=" & $legacyLeft(st))
    writeFile(st / "harvest" / LegacyLeftName, "three\n")
    said.add(" garbageLeft=" & $legacyLeft(st))
    writeFile(st / "harvest" / LegacyLeftName, repeat('1', 200) & "\n")
    said.add(" longLeft=" & $legacyLeft(st))
  # 4b. The shipping run reads a mark root wrote in the harvest directory
  # root made: 0711 and root's, which that user can pass through but not
  # list (round 30: opening it for reading made the mark unreadable to the
  # shipping run, so it shipped nothing).
  block:
    # Not under the root-only "private" parent: on a host the unit reaches
    # its state through the mount systemd gives it; here uid 1000 must be
    # able to pass through every parent, and to run a copy of this binary.
    let st = base / "user" / "s"
    createDir(st)
    discard posix.chmod(cstring(base / "user"), Mode(0o755))
    discard posix.chown(st.cstring, Uid(1000), Gid(1000))
    # A count other than 0 and 1: 0 is also what an unreachable state
    # directory reads as (absent), and 1 what the falsifying build reads,
    # so the three outcomes are told apart (A11 round 32, R1).
    writeDelegatedEntry(st / "harvest", LegacyLeftName, "2\n", mode = 0o644)
    said.add(" harvestMode=" & ownerModeOf(st / "harvest"))
    let half = base / "user" / "half"
    copyFile(getAppFilename(), half)
    discard posix.chmod(half.cstring, Mode(0o755))
    let p = startProcess("setpriv", args = ["--reuid=1000", "--regid=1000",
      "--clear-groups", half],
      env = newStringTable({AsUserEnv: st, "PATH": getEnv("PATH")}),
      options = {poUsePath, poStdErrToStdOut})
    let o = drainStream(p.outputStream)
    discard p.waitForExit()
    p.close()
    said.add(" " & o.strip().replace(' ', ','))
  # 5. shipFor hands back a root-owned lock before its confined run.
  block:
    let st = privateState(base / "shipfor", 1000)
    writeFile(st / "ship.lock", "")
    discard posix.chown(cstring(st / "ship.lock"), Uid(0), Gid(0))
    discard posix.chmod(cstring(st / "ship.lock"), Mode(0o644))
    confinedRunner = proc (argv: seq[string]): HostToolResult {.nimcall.} =
      HostToolResult(exitCode: 0, output: "evidence: shipped 0, queued 0\n")
    discard shipFor(ShipSite(stateDir: st, outbox: st / "outbox", confined: true),
      EvidenceConf(sinkEndpoint: "127.0.0.1:1", sinkHost: repeat('0', 64),
                   heartbeatSec: 300), "h")
    confinedRunner = nil
    said.add(" shipForLock=" & ownerModeOf(st / "ship.lock"))
  # 6. The enrolment's outbox: a link planted at its place is refused, and
  # its target keeps its mode.
  block:
    let st = privateState(base / "enrol", 1000)
    let target = base / "enrol" / "target"
    createDir(target)
    discard posix.chmod(target.cstring, Mode(0o755))
    removeDir(st / "outbox")
    createSymlink(target, st / "outbox")
    var refused = false
    try:
      createEvidenceDirs(evidenceDir = base / "enrol" / "evidence",
                         shipState = st, outbox = st / "outbox")
    except OSError:
      refused = true
    said.add(" enrolRefused=" & $refused & " enrolTarget=" & modeOf(target))
  for p in walkDirRec(base, yieldFilter = {pcFile, pcDir, pcLinkToFile, pcLinkToDir}):
    discard posix.lchown(p.cstring, Uid(0), Gid(0))
  echo said
  quit(0)

proc traversableTempDir(): string =
  ## ``getTempDir()``, unless a directory on its path is closed to other
  ## users: then ``/tmp``. The uid-1000 half must pass through every parent
  ## of its state directory, and a development shell's ``TMPDIR`` is a 0700
  ## ``/tmp/nix-shell.*``, which it cannot. Its state then read as absent,
  ## 0, and the falsifying build passed inside the shell (A11 round 32, R1).
  let t = getTempDir()
  var d = t.strip(leading = false, chars = {'/'})
  while d.len > 0:
    var st: Stat
    if stat(d.cstring, st) != 0 or (int(st.st_mode) and 0o001) == 0:
      return "/tmp"
    d = parentDir(d)
    if d == "/" or d.len == 0: break
  t

let root = traversableTempDir() / ("addon-evidence-r30-" & $getCurrentProcessId())
createDir(root)

proc namespaceProbe(): string =
  ## "" when ``unshare --map-auto -r`` works here, else why not. Run apart
  ## from the root half, so the root half's own failure is a failure.
  let unshare = findExe("unshare")
  if unshare.len == 0: return "no unshare(1) on this host"
  let p = startProcess(unshare, args = ["--map-auto", "-r", "true"],
                       options = {poStdErrToStdOut})
  let output = drainStream(p.outputStream)
  let code = p.waitForExit()
  p.close()
  if code != 0: return "no user namespace with subordinate uids here: " & output.strip()
  ""

suite "round 30: root reads nothing of the shipping user's state through a name it can replace":
  test "the mark, shipFor's lock repair and the enrolment's outbox, as root":
    let why = namespaceProbe()
    if why.len > 0:
      skip(why)
    else:
      let base = root / "asroot"
      createDir(base)
      # A falsifying build blocks on the FIFO or reads /dev/zero: the
      # timeout and the address-space limit stop it.
      let p = startProcess("/bin/sh", args = ["-c",
        "ulimit -v 2000000; exec timeout -k 5 30 unshare --map-auto -r \"$0\"",
        getAppFilename()],
        env = newStringTable({AsRootEnv: base, "PATH": getEnv("PATH")}),
        options = {poStdErrToStdOut})
      let output = drainStream(p.outputStream)
      let code = p.waitForExit()
      p.close()
      checkpoint output
      if code != 0:
        # The root half was stopped (a falsifying build blocks on the FIFO)
        # before it gave its files back to uid 0: give them back from a
        # namespace of their own, so the suite can remove them.
        discard execCmd("unshare --map-auto -r chown -R -h 0:0 " & quoteShell(base))
      check code == 0
      check "ASROOT euid=0" in output
      check " fifoLeft=1" in output
      check " fifoMoveReturned=true" in output
      check " zeroLeft=1" in output
      check " harvestLinkLeft=1" in output
      check " absentLeft=0" in output
      check " countLeft=3" in output
      check " garbageLeft=1" in output
      check " longLeft=1" in output
      check " harvestMode=0,711" in output
      check " USERLEFT=2,euid=1000" in output
      check " shipForLock=1000,600" in output
      check " enrolRefused=true enrolTarget=755" in output

try: removeDir(root)
except OSError as e: echo "left ", root, ": ", e.msg
