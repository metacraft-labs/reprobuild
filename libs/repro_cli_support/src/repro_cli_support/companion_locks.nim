## The project's other committed solve files, kept on the committed lock's
## dependency revisions.
##
## A project may commit a second solved-graph lock for a platform whose
## solve this host cannot redo. codetracer commits `locks/arm64-macosx.lock`
## beside its `amd64-linux` `repro.lock`, and `scripts/build-once.sh` binds it
## with `--lock` on an Apple-arm host (Locking-And-Solver.md, "Refreshing a
## lock solved for another platform"). The commit-time re-pin,
## `repro lock update` and the pre-push gate all rewrite `repro.lock` alone, so
## every pin they move leaves the second file naming the old revision. On
## 2026-11-30 four pins drifted within a day of a darwin re-solve, and a macOS
## build compiled source no Linux build did, and exited 0.
##
## A dependency revision is a source fact, not a platform fact, so any host
## can re-pin it correctly. That is all this module does: for each companion
## file, every non-self VCS `deps` entry it shares with the committed lock
## takes that entry's `revision` and `integrity`. Nothing else is written: not
## the self entry, `packages`, `depends`, `inputs_digest`, or an entry only the
## companion names. What a native SOLVE adds or drops still needs a host of
## that platform (`repro lock refresh . --lock <file> --platform=<p>`).

import std/[algorithm, os, strutils, tables]
import repro_lock

const CompanionLockDir* = "locks"
  ## Where a project keeps its other committed solve files.

type
  CompanionRepin* = object
    path*: string               ## the companion file
    platform*: string           ## its `platform`
    moved*: seq[tuple[name, oldRev, newRev: string]]
    text*: string               ## the rewritten document ("" when unchanged)
    problem*: string            ## why it was not rewritten ("" when it was)

proc companionSolveFiles*(projectDir, committedPlatform: string): seq[string] =
  ## Every `locks/*.lock` of the project that reads as a solved-graph lock
  ## for a platform other than ``committedPlatform``. A file that does not
  ## read as a lock, or that names the committed lock's own platform, is not
  ## a companion and is left alone.
  let dir = projectDir / CompanionLockDir
  if not dirExists(dir): return
  for kind, path in walkDir(dir):
    if kind notin {pcFile, pcLinkToFile} or not path.endsWith(".lock"):
      continue
    try:
      let ld = parseLockedDependencies(readFile(path))
      if ld.platform.len > 0 and ld.platform != committedPlatform:
        result.add(path)
    except CatchableError:
      discard
  result.sort()

proc depsStatement(ld: LockedDependencies): string =
  lockStatementSource(serializeLockedDependencies(ld), "deps")

proc planCompanionRepin*(path, text: string;
                         committed: LockedDependencies): CompanionRepin =
  ## The re-pin of one companion document ``text`` onto ``committed``'s
  ## revisions. Pure: reads and writes no file.
  result.path = path
  var pins = initTable[string, LockedDep]()
  for d in committed.deps:
    if not isSelfLockedDep(d) and d.coordinates.kind == ckVcs:
      pins[d.name] = d
  var ld: LockedDependencies
  try:
    ld = parseLockedDependencies(text)
  except CatchableError as err:
    result.problem = "it does not read as a lock: " & err.msg
    return
  result.platform = ld.platform
  for i in 0 ..< ld.deps.len:
    let d = ld.deps[i]
    if isSelfLockedDep(d) or d.coordinates.kind != ckVcs or d.name notin pins:
      continue
    let c = pins[d.name]
    if d.coordinates.revision == c.coordinates.revision and
        d.integrity == c.integrity:
      continue
    result.moved.add((name: d.name, oldRev: d.coordinates.revision,
                      newRev: c.coordinates.revision))
    ld.deps[i].coordinates.revision = c.coordinates.revision
    ld.deps[i].integrity = c.integrity
  if result.moved.len == 0: return
  let original = lockStatementSource(text, "deps")
  if original.len == 0:
    result.moved.setLen(0)
    result.problem = "it has no `deps` statement to re-pin"
    return
  let rewritten = text.replace(original, depsStatement(ld))
  # A rewrite that does not read back as the lock it meant to write is never
  # put on disk (Unified-Locking-And-Hooks.md §13.3).
  try:
    let back = parseLockedDependencies(rewritten)
    if serializeLockedDependencies(back) != serializeLockedDependencies(ld):
      result.problem = "the rewrite does not read back as the re-pinned lock"
  except CatchableError as err:
    result.problem = "the rewrite does not parse: " & err.msg
  if result.problem.len == 0:
    result.text = rewritten

proc short(rev: string): string =
  if rev.len > 12: rev[0 ..< 12] else: rev

proc describe*(r: CompanionRepin; projectDir: string): string =
  ## One log line for a planned or applied companion re-pin.
  let rel = relativePath(r.path, projectDir)
  if r.problem.len > 0:
    return "companion-lock " & rel & " not-written: " & r.problem
  var parts: seq[string]
  for m in r.moved:
    parts.add(m.name & " " & short(m.oldRev) & " -> " & short(m.newRev))
  "companion-lock " & rel & " (" & r.platform & ") re-pinned: " &
    parts.join(", ")

proc repinCompanionLocks*(projectDir: string;
                          committed: LockedDependencies):
    tuple[written: seq[string]; lines: seq[string]] =
  ## Re-pin every companion solve file of ``projectDir`` onto ``committed``
  ## (the committed lock as just written) and write the ones that change.
  ## Never raises: a companion that cannot be re-pinned is reported, and the
  ## committed lock's own write stands.
  for path in companionSolveFiles(projectDir, committed.platform):
    var plan: CompanionRepin
    try:
      plan = planCompanionRepin(path, readFile(path), committed)
    except CatchableError as err:
      result.lines.add("companion-lock " & relativePath(path, projectDir) &
        " not-read: " & err.msg)
      continue
    if plan.problem.len == 0 and plan.moved.len == 0: continue
    if plan.problem.len == 0:
      try:
        writeFile(path, plan.text)
        result.written.add(path)
      except CatchableError as err:
        plan.problem = "write failed: " & err.msg
    result.lines.add(describe(plan, projectDir))

proc repinCompanionsOfWrittenLock*(projectDir, committedLock,
                                   writtenPath: string):
    tuple[written: seq[string]; lines: seq[string]] =
  ## After a writer has put a lock at ``writtenPath``: when that path IS the
  ## project's committed lock ``committedLock``, re-pin the project's
  ## companion solve files onto it, as written (``repinCompanionLocks``).
  ##
  ## The one entry point for every writer that lands a whole lock document
  ## rather than a planned re-pin: `repro lock refresh` / `repro lock solve
  ## --write` re-solving on a host of the lock's own platform, their
  ## `--repin` door and `--provisioning` re-selection. Reading the file back,
  ## rather than taking the caller's document, re-pins onto exactly the bytes
  ## that landed (a refresh carries provisioning records forward into them).
  ##
  ## A lock selected with `--lock` elsewhere is not the committed lock, and
  ## nothing is re-pinned: that file may itself be a companion, being
  ## re-solved natively on its own platform. Never raises.
  if writtenPath.len == 0 or committedLock.len == 0: return
  if cmpPaths(normalizedPath(absolutePath(writtenPath)),
      normalizedPath(absolutePath(committedLock))) != 0:
    return
  var committed: LockedDependencies
  try:
    committed = parseLockedDependencies(readFile(writtenPath))
  except CatchableError as err:
    result.lines.add("companion-lock: the committed lock " & writtenPath &
      " does not read back (" & err.msg & "); no companion solve file " &
      "was re-pinned")
    return
  repinCompanionLocks(projectDir, committed)
