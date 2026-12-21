## ReproOS-Agent-Harbor-Integration M0: a cancelled operation leaves no
## process of its tree running (spec §"Revocation", leased resources).
##
## Real processes: a shell that starts one grandchild in its process group
## and another that leaves it (`setsid`, or `setpgrp` where there is no
## `setsid` binary), which a `killpg` would not reach. `killProcessTree` must
## end all of them. Nothing is mocked.

import std/[os, osproc, posix, strutils, unittest]

import repro_core/ambient_execution
import repro_agent_backend/process_tree

proc alive(pid: int): bool =
  ## Running, not merely a zombie its parent has not reaped yet. Linux
  ## reads the state from /proc; elsewhere `ps` is found on PATH, since not
  ## every system has /bin/ps (NixOS has none).
  if pid <= 0 or posix.kill(Pid(pid), 0) != 0:
    return false
  when defined(linux):
    let stat = try: readFile("/proc/" & $pid & "/stat") except IOError: ""
    let close = stat.rfind(')')
    close >= 0 and close + 2 < stat.len and stat[close + 2] != 'Z'
  else:
    let ps = findExe("ps")
    if ps.len == 0:
      return true
    let (state, code) = uncontrolledExecCmdEx(ps & " -o stat= -p " & $pid)
    code == 0 and not state.strip.startsWith("Z")

suite "M0 — a cancelled operation's process tree is stopped":
  test "descendants that left the process group are stopped too":
    let dir = getTempDir() / "t_ptree_" & $getCurrentProcessId()
    removeDir(dir)
    createDir(dir)
    # The child writes the pids of its descendants, then waits.
    let script = dir / "tree.sh"
    writeFile(script, """
sleep 300 &
echo $! > "$1/grandchild.tmp" && mv "$1/grandchild.tmp" "$1/grandchild"
if command -v setsid >/dev/null 2>&1; then
  setsid sleep 300 &
else
  perl -e 'setpgrp(0, 0); exec @ARGV' sleep 300 &
fi
echo $! > "$1/detached.tmp" && mv "$1/detached.tmp" "$1/detached"
wait
""")
    let p = uncontrolledStartProcess("/bin/sh", args = [script, dir],
                                     options = {})
    defer: p.close()
    var waited = 0
    while not (fileExists(dir / "grandchild") and
               fileExists(dir / "detached")) and waited < 5000:
      sleep(20)
      waited += 20
    let grandchild = parseInt(readFile(dir / "grandchild").strip)
    let detached = parseInt(readFile(dir / "detached").strip)
    # The detached one really left the child's process group.
    for _ in 0 ..< 100:
      if getpgid(Pid(detached)) != getpgid(Pid(p.processID)): break
      sleep(20)
    check getpgid(Pid(detached)) != getpgid(Pid(p.processID))
    check alive(p.processID)
    check alive(grandchild)
    check alive(detached)
    check grandchild in descendantsOf(p.processID)
    check detached in descendantsOf(p.processID)
    killProcessTree(p.processID)
    discard p.waitForExit()
    # The orphans are reaped by init; give it a moment.
    for _ in 0 ..< 100:
      if not alive(grandchild) and not alive(detached): break
      sleep(20)
    check not alive(grandchild)
    check not alive(detached)
    removeDir(dir)

  test "a tree given a grace period handles SIGTERM, then what is left dies":
    let dir = getTempDir() / "t_ptree_grace_" & $getCurrentProcessId()
    removeDir(dir)
    createDir(dir)
    # The child cleans up on SIGTERM; its grandchild ignores SIGTERM.
    let script = dir / "tree.sh"
    writeFile(script, """
trap 'echo cleaned > "$1/cleaned"; exit 0' TERM
sh -c 'trap "" TERM; echo $$ > "$1/stubborn.tmp"; mv "$1/stubborn.tmp" "$1/stubborn"; while :; do sleep 1; done' sh "$1" &
while :; do sleep 1; done
""")
    let p = uncontrolledStartProcess("/bin/sh", args = [script, dir],
                                     options = {})
    defer: p.close()
    var waited = 0
    while not fileExists(dir / "stubborn") and waited < 5000:
      sleep(20)
      waited += 20
    let stubborn = parseInt(readFile(dir / "stubborn").strip)
    check alive(stubborn)
    terminateProcessTree(p.processID, 1000)
    discard p.waitForExit()
    for _ in 0 ..< 100:
      if not alive(stubborn): break
      sleep(20)
    check fileExists(dir / "cleaned") # the SIGTERM handler ran
    check not alive(stubborn)         # and what ignored it was killed
    removeDir(dir)
