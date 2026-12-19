## Stopping an operation's whole process tree (spec §"Revocation", leased
## resources).
##
## A cancelled build or test must leave nothing running: not the backend's
## direct child, and not the compilers and helpers that child started. The
## tree is found by walking the process table's parent links from the
## child, so a descendant that left the child's process group (`setsid`,
## `setpgid`) is found too. Each descendant is SIGSTOPped as it is found
## and the walk is repeated until nothing new appears, so none can fork its
## way out of the snapshot; then every process of the tree is SIGKILLed (a
## stopped process dies of SIGKILL). The walk lists the tree BEFORE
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

  proc killProcessTree*(root: int) =
    ## SIGKILL `root` and every descendant, found and stopped first.
    var victims: seq[int]
    for _ in 0 ..< 16:
      var fresh = false
      for d in descendantsOf(root):
        if d notin victims:
          victims.add d
          discard posix.kill(Pid(d), SIGSTOP)
          fresh = true
      if not fresh: break
    discard posix.kill(Pid(root), SIGKILL)
    for d in victims:
      discard posix.kill(Pid(d), SIGKILL)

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

