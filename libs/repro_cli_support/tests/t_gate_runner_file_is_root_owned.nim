## The gate host's runner file, /etc/reprobuild/gate-runner.toml, is the
## ONLY source of the gate signal and of the handoff path's anchor: owned by
## root, writable by no one else, parsed strictly, and absent only on ENOENT.
## And the handoff path checks of §18.2 ("repro checks the path it is
## given"). Unified-Locking-And-Hooks.md §18.2, §18.6
## ``t_gate_runner_file_is_root_owned`` and ``t_verify_only_checks_its_path``
## (the unit halves; the dispatch halves run the repro binary).
##
## A unit test cannot create root-owned files, so it loads with
## ``ownerUid`` = its own uid; production passes root.

import std/[os, posix, strutils, tempfiles, unittest]
import repro_cli_support/lock_handoff

let me = getuid()
# Every directory above must be owned by root or by the test user and not
# group/world-writable, like /etc/reprobuild is for root, so not under /tmp
# (mode 1777). Not in the real home either: a private directory under
# $XDG_RUNTIME_DIR (/run/user/<uid>, mode 0700) when it is this user's and
# writable by no one else, else under the build tree (what this creates is
# made 0755; a group-writable build directory or a checkout under a
# world-writable directory then fails the setup, loudly).
proc privateParent(): string =
  let runtime = getEnv("XDG_RUNTIME_DIR")
  var st: Stat
  if runtime.len > 0 and stat(runtime.cstring, st) == 0 and
      S_ISDIR(st.st_mode) and st.st_uid == getuid() and
      (st.st_mode.int and 0o022) == 0:
    return runtime
  for dir in ["build", "build" / "test-tmp"]:
    let p = absolutePath(dir)
    if not dirExists(p):
      createDir(p)
      discard chmod(p.cstring, 0o755.Mode)
  absolutePath("build" / "test-tmp")
let base = createTempDir("t-gate-runner-", "", privateParent())
discard chmod(base.cstring, 0o755.Mode)

const goodText = "schema = \"reprobuild.gate-runner.v1\"\n" &
  "gate_uid = 4242\n"

proc place(name, text: string; mode = 0o644): string =
  result = base / name
  writeFile(result, text)
  discard chmod(result.cstring, mode.Mode)

proc refuses(f: proc ()): bool =
  try:
    f()
    false
  except HandoffError:
    true

suite "§18.2 the gate runner file and the handoff path":
  test "absent (ENOENT) means no gate user on this host (vacuity guard)":
    let r = loadGateRunnerAt(base / "missing.toml", me)
    check not r.present

  test "a good file loads":
    let ex = base / "exchange"
    createDir(ex)
    discard chmod(ex.cstring, 0o755.Mode)
    let p = place("good.toml", goodText & "exchange_root = \"" & ex & "\"\n")
    let r = loadGateRunnerAt(p, me)
    check r.present and r.gateUid == 4242.Uid and r.exchangeRoot == ex

  test "group- or world-writable, a link, another owner: refused":
    let ex = base / "exchange"
    let text = goodText & "exchange_root = \"" & ex & "\"\n"
    let p1 = place("gw.toml", text, 0o664)
    check refuses(proc () = discard loadGateRunnerAt(p1, me))
    let p2 = place("ww.toml", text, 0o646)
    check refuses(proc () = discard loadGateRunnerAt(p2, me))
    let target = place("target.toml", text)
    createSymlink(target, base / "link.toml")
    check refuses(proc () = discard loadGateRunnerAt(base / "link.toml", me))
    # not root and not the given owner: production asks for root
    let p3 = place("mine.toml", text)
    check refuses(proc () = discard loadGateRunnerAt(p3))

  test "an unknown key, a duplicate or a missing key, a bad schema: refused":
    let ex = base / "exchange"
    let tail = "exchange_root = \"" & ex & "\"\n"
    for t in [goodText & tail & "extra = \"x\"\n",
              goodText & tail & "gate_uid = 1\n",
              goodText,
              goodText.replace("v1", "v2") & tail,
              goodText.replace("4242", "-1") & tail,
              goodText.replace("4242", "\"4242\"") & tail,
              goodText & "exchange_root = \"relative/x\"\n",
              goodText & "exchange_root = \"" & ex & "/../x\"\n"]:
      let p = place("bad.toml", t)
      check refuses(proc () = discard loadGateRunnerAt(p, me))
      removeFile(p)

  test "an unreadable file refuses rather than reading as absent":
    let ex = base / "exchange"
    let p = place("unreadable.toml", goodText & "exchange_root = \"" & ex &
      "\"\n", 0o000)
    if me != 0.Uid:
      check refuses(proc () = discard loadGateRunnerAt(p, me))
    let sub = base / "notadir.toml"
    writeFile(sub, "x")
    check refuses(proc () = discard loadGateRunnerAt(sub / "gate-runner.toml",
      me))    # ENOTDIR, not ENOENT

  test "the handoff path: absolute, normal, absent, no symlink component":
    let none = GateRunner(present: false)
    check refuses(proc () = checkHandoffPath("", none))
    check refuses(proc () = checkHandoffPath("relative/h.json", none))
    # Spelled out: `/` (joinPath) would resolve the `..` before the check.
    check refuses(proc () = checkHandoffPath(base & "/a/../h.json", none))
    let existing = place("exists.json", "{}")
    check refuses(proc () = checkHandoffPath(existing, none))
    createDir(base / "real")
    createSymlink(base / "real", base / "via-link")
    check refuses(proc () = checkHandoffPath(base / "via-link" / "h.json", none))
    checkHandoffPath(base / "real" / "h.json", none)   # accepted

  test "with a runner file: only <exchange_root>/handoff/<attempt id>.json":
    # The test user plays both root (ownerUid) and the gate user (gateUid).
    let ex = base / "exchange"
    let hd = ex / "handoff"
    createDir(hd)
    discard chmod(ex.cstring, 0o755.Mode)
    discard chmod(hd.cstring, 0o2750.Mode)
    let runner = GateRunner(present: true, gateUid: me, exchangeRoot: ex,
      ownerUid: me)
    let id = repeat('a', 40) & "-" & repeat('0', 32)
    checkHandoffPath(hd / (id & ".json"), runner)   # accepted (vacuity guard)
    # Not directly in handoff/, or not an attempt id followed by .json.
    check refuses(proc () = checkHandoffPath(ex / (id & ".json"), runner))
    check refuses(proc () = checkHandoffPath(base / "real" / (id & ".json"),
      runner))
    for bad in ["h.json", id, id & ".JSON", repeat('A', 40) & "-" &
        repeat('0', 32) & ".json", repeat('a', 39) & "-" & repeat('0', 33) &
        ".json", repeat('a', 40) & "_" & repeat('0', 32) & ".json"]:
      checkpoint(bad)
      check refuses(proc () = checkHandoffPath(hd / bad, runner))
    # handoff/ must be gate-owned, setgid and not world-writable.
    let other = GateRunner(present: true, gateUid: (me.int + 1).Uid,
      exchangeRoot: ex, ownerUid: me)
    check refuses(proc () = checkHandoffPath(hd / (id & ".json"), other))
    discard chmod(hd.cstring, 0o750.Mode)
    check refuses(proc () = checkHandoffPath(hd / (id & ".json"), runner))
    discard chmod(hd.cstring, 0o2757.Mode)
    check refuses(proc () = checkHandoffPath(hd / (id & ".json"), runner))
    discard chmod(hd.cstring, 0o2750.Mode)
    # An exchange root the gate user could write.
    discard chmod(ex.cstring, 0o777.Mode)
    check refuses(proc () = checkHandoffPath(hd / (id & ".json"), runner))
    discard chmod(ex.cstring, 0o755.Mode)
    # handoff/ as a symbolic link.
    let ex2 = base / "exchange2"
    createDir(ex2)
    createDir(base / "elsewhere")
    discard chmod((base / "elsewhere").cstring, 0o2750.Mode)
    createSymlink(base / "elsewhere", ex2 / "handoff")
    let runner2 = GateRunner(present: true, gateUid: me, exchangeRoot: ex2,
      ownerUid: me)
    check refuses(proc () =
      checkHandoffPath(ex2 / "handoff" / (id & ".json"), runner2))

  test "with a runner file: the refs file is root-owned in a root-owned dir":
    let ex = base / "exchange-refs"
    let rd = ex / "refs"
    createDir(rd)
    discard chmod(ex.cstring, 0o755.Mode)
    discard chmod(rd.cstring, 0o711.Mode)
    let runner = GateRunner(present: true, gateUid: (me.int + 1).Uid,
      exchangeRoot: ex, ownerUid: me)
    let refs = rd / "attempt"
    writeFile(refs, "refs/heads/main " & repeat('a', 40) & " refs/heads/main " &
      repeat('b', 40) & "\n")
    discard chmod(refs.cstring, 0o444.Mode)
    checkRefsFilePath(refs, runner)   # accepted (vacuity guard)
    checkRefsFilePath("relative", GateRunner(present: false))   # no runner
    discard chmod(refs.cstring, 0o666.Mode)
    check refuses(proc () = checkRefsFilePath(refs, runner))
    discard chmod(refs.cstring, 0o444.Mode)
    discard chmod(rd.cstring, 0o777.Mode)   # a gate-writable directory
    check refuses(proc () = checkRefsFilePath(refs, runner))
    discard chmod(rd.cstring, 0o711.Mode)
    check refuses(proc () = checkRefsFilePath("relative/refs", runner))
    createSymlink(refs, rd / "link")
    check refuses(proc () = checkRefsFilePath(rd / "link", runner))

discard chmod((base / "unreadable.toml").cstring, 0o600.Mode)
removeDir(base)
