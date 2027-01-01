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
## starts (a daemon that double-forked before the cancellation). Containment that holds even then
## is a cgroup on Linux and a job object on Windows; this is what the
## backend has until the host runs operations in one.
##
## The approach is `repro_distributed_worker/lease.killProcessTree`'s,
## kept here so the backend does not depend on the distributed worker.

when defined(posix):
  import std/[monotimes, os, posix, sets, strutils, tables, times]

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

  const GraceTickMs = when defined(linux): 20 else: 50
    ## Elsewhere than on Linux every look at the process table runs `ps`.

  when defined(linux):
    var prSetChildSubreaper {.importc: "PR_SET_CHILD_SUBREAPER",
                              header: "<sys/prctl.h>".}: cint
    var prGetChildSubreaper {.importc: "PR_GET_CHILD_SUBREAPER",
                              header: "<sys/prctl.h>".}: cint
    proc prctlSet(option: cint; value: culong): cint
      {.importc: "prctl", header: "<sys/prctl.h>", varargs.}
    proc prctlGet(option: cint; value: ptr cint): cint
      {.importc: "prctl", header: "<sys/prctl.h>", varargs.}

    proc adoptsOrphans*(): bool =
      ## Whether an orphan below this process becomes its child, not init's.
      var on: cint
      prctlGet(prGetChildSubreaper, addr on) == 0 and on != 0

    proc setAdoptsOrphans(on: bool) =
      discard prctlSet(prSetChildSubreaper, culong(ord(on)))

  type Watch = object
    ## Which processes belong to the tree being ended, kept up to date while
    ## they run: a parent link is lost when the parent exits.
    tree: HashSet[int]   ## seen in the tree and not seen to have ended
    seen: HashSet[int]   ## every process ever in `tree`
    others: HashSet[int] ## below this process, but not in the tree

  proc look(w: var Watch): seq[int] =
    ## One look at the process table. Returns what joined the tree.
    var children: Table[int, seq[int]]
    for (pid, ppid) in parentLinks():
      children.mgetOrPut(ppid, @[]).add pid
    proc grow(known: var HashSet[int]; apart: HashSet[int]): seq[int] =
      var todo: seq[int]
      for pid in known: todo.add pid
      while todo.len > 0:
        for c in children.getOrDefault(todo.pop()):
          if c notin known and c notin apart:
            known.incl c
            result.add c
            todo.add c
    discard grow(w.others, w.tree)
    result = grow(w.tree, w.others)
    when defined(linux):
      # An orphan adopted since the last look. The backend starts nothing
      # while it waits here, so a new child came from below one of its
      # children; what was seen below another one is not the tree's.
      var adopted = false
      for c in children.getOrDefault(getCurrentProcessId()):
        if c notin w.tree and c notin w.seen and c notin w.others:
          w.tree.incl c
          result.add c
          adopted = true
      if adopted:
        result.add grow(w.tree, w.others)
    for pid in result: w.seen.incl pid

  proc forgetEnded(w: var Watch) =
    ## A number that has ended may be given to an unrelated process.
    var ended: seq[int]
    for pid in w.tree:
      if gone(pid): ended.add pid
    for pid in ended: w.tree.excl pid

  proc terminateProcessTree*(root: int; graceMs: int) =
    ## Stop the tree, send every process SIGTERM and let it run again for
    ## up to `graceMs` to exit, then SIGKILL the tree as it is then.
    ## `graceMs <= 0` is `killProcessTree`.
    ##
    ## What is forked during the grace belongs to the tree even when its
    ## parent has exited by the end of it. On Linux this process adopts the
    ## orphans below it for that time, so none can leave by its parent's
    ## exit; elsewhere one is missed whose parent forked it and exited
    ## between two looks at the process table.
    ##
    ## Two limits of the adoption, which a cgroup would not have. A process
    ## that another child of this process starts and orphans between two
    ## looks (a daemon's double fork is that quick) is taken for the tree's
    ## and killed. One that is recognised as another child's runs on, but
    ## stays this process's child: nobody reaps it before this process ends.
    if graceMs <= 0:
      killProcessTree(root)
      return
    # From one look, before any adoption: a process orphaned from here on is
    # not among the others, so it counts as the tree's.
    var w: Watch
    block:
      var children: Table[int, seq[int]]
      for (pid, ppid) in parentLinks():
        children.mgetOrPut(ppid, @[]).add pid
      var todo = @[getCurrentProcessId()]
      while todo.len > 0:
        for c in children.getOrDefault(todo.pop()):
          if c != root and c notin w.others:
            w.others.incl c
            todo.add c
    when defined(linux):
      let adopted = adoptsOrphans()
      setAdoptsOrphans(true)
      defer: setAdoptsOrphans(adopted)
    var first: seq[int]
    stopTree(root, first)
    w.tree = first.toHashSet
    w.seen = w.tree
    for v in first:
      discard posix.kill(Pid(v), SIGTERM)
    for v in first:
      discard posix.kill(Pid(v), SIGCONT)
    let deadline = getMonoTime() + initDuration(milliseconds = graceMs)
    while getMonoTime() < deadline: # a look takes time as well
      discard w.look()
      w.forgetEnded()
      if w.tree.len == 0: break
      sleep(GraceTickMs)
    # Stopped before anything dies, until a look finds nothing new.
    discard w.look()
    w.forgetEnded()
    for v in w.tree:
      discard posix.kill(Pid(v), SIGSTOP)
    for _ in 0 ..< 16:
      let fresh = w.look()
      for v in fresh:
        discard posix.kill(Pid(v), SIGSTOP)
      if fresh.len == 0: break
    for v in w.tree:
      discard posix.kill(Pid(v), SIGKILL)
    when defined(linux):
      # The adopted ones are ours to reap; `root` is its starter's.
      w.seen.excl root
      for _ in 0 ..< 50:
        var left = not gone(root) # what it leaves comes to us after it ended
        for v in w.seen:
          var status: cint
          if waitpid(Pid(v), status, WNOHANG) == 0: left = true
          elif v in w.tree and not gone(v): left = true
        if not left: break
        sleep(20)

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

