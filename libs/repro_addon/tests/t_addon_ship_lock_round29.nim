## The shipping lock stays the shipping user's own (ReproOS Add-On Mode spec
## §13 decision 181, the shipping unit's dynamic user; A11 round 29).
##
## Round 28 made the privileged harvest's legacy move take this engine's
## shipping lock (``<state>/ship.lock``) and, when it was absent, create it
## as root with mode 0666 -- clipped by the unit's umask (systemd's default
## 0022) to root-owned 0644. The shipping user could then never open it
## again, so every host the move migrated stopped shipping for good, and
## the move, its legacy state gone, never ran there again to undo it.
##
## * The move, as root, leaves the lock the state directory owner's, 0600.
## * A lock an earlier engine left root-owned 0644 is handed back by
##   ``repairShipLock``, which the harvest and a root caller's ship run
##   first, whether or not there is anything to move; an absent lock is
##   not made (the shipping user makes its own); in a state directory that
##   is still root's, the mode is repaired and the owner stays root's
##   (systemd hands such a directory over, contents included).
## * A FIFO, a hard link or a symbolic link planted under the name is
##   refused, never opened through or handed over, and never blocks.
## * Run as anyone but root, both are no-ops, and a shipping run that cannot
##   open the lock says so instead of naming a holder that does not exist.
##
## The root half runs as uid 0 in a user namespace with the subordinate uids
## mapped (``unshare --map-auto -r``, this binary re-run with
## ``AsRootEnv``), the state directory handed to uid 1000: no host root is
## needed, and the cases skip, saying why, where the host offers no such
## namespace. The uid split itself (a confined shipping run of another user
## opening the lock) is the VM gate's: ``e2e_addon_evidence_migration``,
## steps 6 and 6b.
##
## Falsifying builds: ``confined-lock-root-owned`` (round 28's engine: the
## move's lock is root's 0644, and nothing repairs it) and
## ``ship-lock-repair-skipped`` (a root-owned lock is not handed back).
##
## *Mocking.* None: real directories, files, a real user namespace and the
## module's code. No shipping run reaches a sink: the outer case's run stops
## at the lock, before any connection.

import std/[os, osproc, posix, strtabs, strutils, unittest]

import repro_addon/evidence_ship
import repro_addon/record_dir
import repro_core/process_streams
import repro_test_support/reasoned_skip

const AsRootEnv = "REPRO_ADDON_SHIP_LOCK_AS_ROOT"
  ## Set to a directory, this binary is the root half: started by
  ## ``unshare --map-auto -r`` (uid 0 in a user namespace, uid 1000 one of
  ## the subordinate uids), it runs each case, prints one ``key=value`` per
  ## case, and gives everything back to uid 0 (the invoking user outside) so
  ## the suite can remove it.

proc siteAt(base: string; owner: int): ShipSite =
  ## A host-shaped site under ``base``: the dynamic user's state directory
  ## inside a root-only parent (as /var/lib/private is), owned by ``owner``.
  createDir(base / "private")
  discard posix.chmod(cstring(base / "private"), Mode(0o700))
  createDir(base / "private" / "s" / "outbox")
  discard posix.chown(cstring(base / "private" / "s"), Uid(owner), Gid(owner))
  discard posix.chown(cstring(base / "private" / "s" / "outbox"), Uid(owner), Gid(owner))
  createDir(base / "evidence" / "outbox")
  createDir(base / "evidence-state")
  ShipSite(stateDir: base / "private" / "s", outbox: base / "private" / "s" / "outbox",
           legacyOutbox: base / "evidence" / "outbox",
           legacyStateDir: base / "evidence-state",
           dropDir: base / "evidence" / "egress-drop")

proc describe(p: string): string =
  ## ``<uid> <mode> <links>`` of ``p`` without following a link, or
  ## ``absent``.
  var st: Stat
  if lstat(p.cstring, st) != 0: return "absent"
  $st.st_uid & " " & toOct(int(st.st_mode) and 0o777, 3) & " " & $st.st_nlink

proc plantRootLock(p: string) =
  ## A lock as round 28's engine left it: root's, 0644.
  writeFile(p, "")
  discard posix.chown(p.cstring, Uid(0), Gid(0))
  discard posix.chmod(p.cstring, Mode(0o644))

proc refusedOf(s: ShipSite): string =
  try:
    repairShipLock(s)
    "no"
  except OSError:
    "yes"

if existsEnv(AsRootEnv):
  let base = getEnv(AsRootEnv)
  discard umask(Mode(0o022))      # systemd's default for a service
  var said = "ASROOT euid=" & $geteuid()
  # 1. The move makes the lock the state directory owner's, 0600.
  block:
    let s = siteAt(base / "move", 1000)
    writeFile(s.legacyOutbox / "01-1-apply.evr", "record")
    let m = moveLegacyShipState(s)
    said.add(" moveSkipped=" & $(m.skipped.len > 0))
    said.add(" moveLock=" & describe(shipLockPath(s)).replace(' ', ','))
  # 2. A root-owned 0644 lock is handed back, with nothing to move.
  block:
    let s = siteAt(base / "repair", 1000)
    plantRootLock(shipLockPath(s))
    repairShipLock(s)
    said.add(" repairLock=" & describe(shipLockPath(s)).replace(' ', ','))
  # 3. An absent lock is not made.
  block:
    let s = siteAt(base / "absent", 1000)
    repairShipLock(s)
    said.add(" absentLock=" & describe(shipLockPath(s)))
  # 4. A state directory still root's: the mode is repaired, the owner kept.
  block:
    let s = siteAt(base / "rootstate", 0)
    plantRootLock(shipLockPath(s))
    repairShipLock(s)
    said.add(" rootStateLock=" & describe(shipLockPath(s)).replace(' ', ','))
  # 5. Planted names are refused and left as they were.
  block:
    let s = siteAt(base / "fifo", 1000)
    discard mkfifo(cstring(shipLockPath(s)), Mode(0o644))
    said.add(" fifoRefused=" & refusedOf(s))
  block:
    let s = siteAt(base / "hardlink", 1000)
    let other = base / "hardlink" / "evidence-state" / "root-file"
    plantRootLock(other)
    discard posix.link(other.cstring, cstring(shipLockPath(s)))
    said.add(" hardlinkRefused=" & refusedOf(s) &
             " hardlinkOther=" & describe(other).replace(' ', ','))
  block:
    let s = siteAt(base / "symlink", 1000)
    let other = base / "symlink" / "evidence-state" / "root-file"
    plantRootLock(other)
    createSymlink(other, shipLockPath(s))
    said.add(" symlinkRefused=" & refusedOf(s) &
             " symlinkOther=" & describe(other).replace(' ', ','))
  for p in walkDirRec(base, yieldFilter = {pcFile, pcDir, pcLinkToFile, pcLinkToDir}):
    discard posix.lchown(p.cstring, Uid(0), Gid(0))
  echo said
  quit(0)

let root = getTempDir() / ("addon-ship-lock-r29-" & $getCurrentProcessId())
removeDir(root)
createDir(root)

suite "round 29: the shipping lock stays the shipping user's":
  test "as root, the move's lock and a repaired one are the state directory owner's":
    let base = root / "asroot"
    createDir(base)
    # Whether the host offers the namespace is a probe of its own, run apart
    # from the root half: a root half that fails is then a failure, never a
    # skip (A11 round 30, F3; round 29 decided the skip from the root half's
    # own output, which prints ASROOT only at its end).
    let unshare = findExe("unshare")
    var why = ""
    if unshare.len == 0:
      why = "no unshare(1) on this host: the euid-0 branch needs a user namespace"
    else:
      let probe = startProcess(unshare, args = ["--map-auto", "-r", "true"],
                               options = {poStdErrToStdOut})
      let probeOut = drainStream(probe.outputStream)
      if probe.waitForExit() != 0:
        why = "no user namespace with subordinate uids here: " & probeOut.strip()
      probe.close()
    if why.len > 0:
      skip(why)
    else:
      let p = startProcess(unshare, args = ["--map-auto", "-r", getAppFilename()],
        env = newStringTable({AsRootEnv: base, "PATH": getEnv("PATH")}),
        options = {poStdErrToStdOut})
      let output = drainStream(p.outputStream)
      let code = p.waitForExit()
      p.close()
      checkpoint output
      if true:
        check code == 0
        check "ASROOT euid=0" in output
        check " moveSkipped=false" in output
        check " moveLock=1000,600,1" in output
        check " repairLock=1000,600,1" in output
        check " absentLock=absent" in output
        check " rootStateLock=0,600,1" in output
        check " fifoRefused=yes" in output
        check " hardlinkRefused=yes hardlinkOther=0,644,2" in output
        check " symlinkRefused=yes symlinkOther=0,644,1" in output

  test "run as anyone but root, neither makes nor changes a lock":
    if geteuid() == 0:
      skip("this case is the unprivileged branch; the suite runs as root here")
    else:
      let st = root / "user" / "s"
      createDir(st)
      ensureDelegatedStateFile(st, "ship.lock")
      check not fileExists(st / "ship.lock")
      writeFile(st / "ship.lock", "")
      discard posix.chmod(cstring(st / "ship.lock"), Mode(0o644))
      repairShipLock(ShipSite(stateDir: st, outbox: st / "outbox"))
      check describe(st / "ship.lock") == $geteuid() & " 644 1"

  test "a shipping run that cannot open its lock says so, naming no holder":
    if geteuid() == 0:
      skip("root opens a mode-000 file; this case needs an unprivileged run")
    else:
      let st = root / "unopenable" / "s"
      createDir(st / "outbox")
      writeFile(st / "ship.lock", "")
      discard posix.chmod(cstring(st / "ship.lock"), Mode(0o000))
      let r = runEvidenceShip(ShipSite(stateDir: st, outbox: st / "outbox"),
        EvidenceConf(sinkEndpoint: "127.0.0.1:1", sinkHost: repeat('0', 64),
                     heartbeatSec: 300), "h", lockWaitMs = 200)
      checkpoint r.error
      check r.error.startsWith("cannot take the shipping lock ")
      check "another shipping run holds" notin r.error
      check r.shipped == 0

removeDir(root)
