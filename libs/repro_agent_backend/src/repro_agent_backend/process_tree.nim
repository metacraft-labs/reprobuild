## Stopping an operation's whole process tree (spec §"Revocation", leased
## resources).
##
## A cancelled build or test must leave nothing running: not the backend's
## direct child, and not the compilers and helpers that child started. The
## tree is found by walking the process table's parent links from the
## child, so a descendant that left the child's process group (`setsid`,
## `setpgid`) is found too. The root is SIGSTOPped first, then each
## descendant as it is found, and the walk is repeated until nothing new
## appears, so none can fork its way out of the snapshot; then every
## process of the tree is SIGKILLed (a stopped process dies of SIGKILL).
## `terminateProcessTree` first gives the stopped tree a SIGTERM and a
## grace period to exit cleanly (a compiler removing its partial output),
## then stops and kills whatever is left, including anything forked during
## the grace. The walk lists the tree BEFORE
## anything dies, because a dead parent's children are reparented and the
## links the walk follows are gone.
##
## What a walk cannot find is a process already reparented when the walk
## starts (a daemon that double-forked). Containment that holds even then
## is a cgroup on Linux and a job object on Windows; this is what the
## backend has until the host runs operations in one.
##
## The approach is `repro_distributed_worker/lease.killProcessTree`'s,
## kept here so the backend does not depend on the distributed worker.

when defined(posix):
  import std/[os, posix, strutils, tables]

  import repro_core/ambient_execution

  proc parentLinks(): seq[(int, int)] =
    ## (pid, ppid) of every process: `/proc/<pid>/stat` on Linux, `ps`
    ## elsewhere.
    when defined(linux):
      for kind, path in walkDir("/proc"):
        if kind != pcDir: continue
        let name = path.extractFilename
        if name.len == 0 or not name[0].isDigit: continue
        try:
          let stat = readFile(path / "stat")
          # The command name is parenthesised and may contain spaces.
          let close = stat.rfind(')')
          if close < 0: continue
          let rest = stat[close + 2 .. ^1].splitWhitespace
          if rest.len < 2: continue
          result.add((parseInt(name), parseInt(rest[1])))
        except ValueError, IOError, OSError:
          continue
    else:
      let (text, code) =
        try: uncontrolledExecCmdEx("/bin/ps -A -o pid= -o ppid=")
        except OSError: ("", 1)
      if code != 0: return
      for line in text.splitLines:
        let f = line.splitWhitespace
        if f.len != 2: continue
        try:
          result.add((parseInt(f[0]), parseInt(f[1])))
        except ValueError: discard

  proc descendantsOf*(root: int): seq[int] =
    ## Every live descendant of `root`, not `root` itself.
    var children: Table[int, seq[int]]
    for (pid, ppid) in parentLinks():
      children.mgetOrPut(ppid, @[]).add pid
    var todo = @[root]
    while todo.len > 0:
      let cur = todo.pop()
      for c in children.getOrDefault(cur):
        result.add c
        todo.add c

  proc stopTree(root: int; victims: var seq[int]) =
    ## SIGSTOP `root`, then every descendant as the walk finds it, until a
    ## walk finds nothing new. `victims` gains every process stopped.
    if root notin victims:
      victims.add root
    discard posix.kill(Pid(root), SIGSTOP)
    for _ in 0 ..< 16:
      var fresh = false
      for d in descendantsOf(root):
        if d notin victims:
          victims.add d
          discard posix.kill(Pid(d), SIGSTOP)
          fresh = true
      if not fresh: break

  proc gone(pid: int): bool =
    ## Exited: no such process, or a zombie its parent has not reaped.
    if posix.kill(Pid(pid), 0) != 0:
      return true
    when defined(linux):
      let stat = try: readFile("/proc/" & $pid & "/stat") except IOError: ""
      let close = stat.rfind(')')
      close >= 0 and close + 2 < stat.len and stat[close + 2] == 'Z'
    else:
      false

  proc killProcessTree*(root: int) =
    ## SIGKILL `root` and every descendant, all found and stopped first.
    var victims: seq[int]
    stopTree(root, victims)
    for v in victims:
      discard posix.kill(Pid(v), SIGKILL)

  proc terminateProcessTree*(root: int; graceMs: int) =
    ## Stop the tree, send every process SIGTERM and let it run again for
    ## up to `graceMs` to exit, then SIGKILL the tree as it is then (what
    ## was forked meanwhile included). `graceMs <= 0` is `killProcessTree`.
    if graceMs <= 0:
      killProcessTree(root)
      return
    var victims: seq[int]
    stopTree(root, victims)
    for v in victims:
      discard posix.kill(Pid(v), SIGTERM)
    for v in victims:
      discard posix.kill(Pid(v), SIGCONT)
    var waited = 0
    while waited < graceMs:
      var left = false
      for v in victims:
        if not gone(v):
          left = true
          break
      if not left: break
      sleep(20)
      waited += 20
    var rest: seq[int]
    stopTree(root, rest)
    for v in victims:
      if v notin rest and not gone(v):
        rest.add v
        discard posix.kill(Pid(v), SIGSTOP)
    for v in rest:
      discard posix.kill(Pid(v), SIGKILL)

elif defined(windows):
  import std/osproc

  import repro_core/ambient_execution

  proc killProcessTree*(root: int) =
    ## Terminate `root` and every descendant: `taskkill /T` walks the
    ## parent links the same way. A job object, which would also hold a
    ## process that outlived its parent, is the containment to come.
    try:
      discard uncontrolledExecCmdEx("taskkill /PID " & $root & " /T /F",
                                    options = {poUsePath})
    except OSError:
      discard

  proc terminateProcessTree*(root: int; graceMs: int) =
    ## Windows has no SIGTERM to give a console tree; it is terminated at
    ## once (`graceMs` is not used).
    killProcessTree(root)

