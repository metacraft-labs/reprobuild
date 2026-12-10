## UID assignments for users declared without a ``uid``.
##
## A user without a ``uid`` gets one the first time a generation that
## declares the user is applied. The host keeps the assignment in its
## system state, outside the generations
## (``<state>/uid-assignments``), so every later generation and every
## rollback gives the user the same UID, whatever order users are
## declared in and whichever users are added or removed. A UID that was
## held once is never assigned to another user, even after its user is
## removed: files the user owned may still carry it.
## (docs/reproos-config-dsl.md, ``users:``.)
##
## The record is plain text, one fact per line, in a deterministic
## order:
##
## .. code-block::
##   schema = 1
##   user <name> <uid>     # the UID the user is given when it declares none
##   held <uid>            # a UID held once, no longer any user's
##
## A user with an explicit ``uid`` is recorded too: the UID counts as
## held, and the user keeps it if a later configuration drops the field.
## Giving a user a different UID takes an explicit ``uid``; the UID it
## held before stays reserved.
##
## Assignment itself (``assignUids``) is a pure function of the users
## and the record; only ``planApplyRecord`` writes the record back, under
## the apply lock and before the generation that uses it is written.

import std/[algorithm, options, os, sets, strutils, tables]

from repro_core/paths import extendedPath

import ./errors
import ./types

const
  UidAssignmentsFileName* = "uid-assignments"
    ## ``<state>/uid-assignments``: the host's UID record.
  RootUid* = 0
    ## ``root`` declared without a ``uid`` is given UID 0.
  FirstAssignedUid* = 1000
    ## The first UID handed to a regular user (``UID_MIN`` of
    ## ``login.defs``).
  LastAssignedUid* = 60000
    ## The last UID handed to a regular user (``UID_MAX`` of
    ## ``login.defs``).

type
  UidAssignments* = object
    byName*: OrderedTable[string, int]
      ## user name -> the UID the user holds
    held*: HashSet[int]
      ## every UID ever held, including those in ``byName``

proc uidAssignmentsPath*(stateDir: string): string =
  stateDir / UidAssignmentsFileName

proc isEmpty*(a: UidAssignments): bool =
  ## True when no UID has been held.
  a.held.len == 0

proc record(a: var UidAssignments; name: string; uid: int) =
  a.byName[name] = uid
  a.held.incl uid

proc parseUidAssignments*(body: string; source = ""): UidAssignments =
  ## Parse a record written by ``serializeUidAssignments``. A line that
  ## does not parse raises ``ESystemConfig``: starting over from an empty
  ## record would hand out UIDs that are already held.
  for rawLine in body.split('\n'):
    let line = rawLine.strip()
    if line.len == 0 or line.startsWith("#"): continue
    let f = line.splitWhitespace()
    try:
      if f.len == 3 and f[0] == "schema" and f[1] == "=":
        if f[2] != "1":
          raise newException(ValueError, "unsupported schema " & f[2])
      elif f.len == 3 and f[0] == "user":
        result.record(f[1], parseInt(f[2]))
      elif f.len == 2 and f[0] == "held":
        result.held.incl parseInt(f[1])
      else:
        raise newException(ValueError, "unrecognised line")
    except ValueError as e:
      raise newException(ESystemConfig,
        "malformed UID assignment record " & source & ": '" & line &
        "' (" & e.msg & ")")

proc serializeUidAssignments*(a: UidAssignments): string =
  var lines = @["schema = 1"]
  var names = newSeq[string]()
  for n in a.byName.keys: names.add n
  names.sort()
  var mapped = initHashSet[int]()
  for n in names:
    lines.add "user " & n & " " & $a.byName[n]
    mapped.incl a.byName[n]
  var orphans = newSeq[int]()
  for u in a.held:
    if u notin mapped: orphans.add u
  orphans.sort()
  for u in orphans:
    lines.add "held " & $u
  lines.join("\n") & "\n"

proc loadUidAssignments*(stateDir: string): UidAssignments =
  ## Read ``<state>/uid-assignments``; an absent file is an empty record.
  let p = uidAssignmentsPath(stateDir)
  if not fileExists(extendedPath(p)):
    return
  parseUidAssignments(readFile(extendedPath(p)), p)

proc saveUidAssignments*(stateDir: string; a: UidAssignments) =
  ## Replace ``<state>/uid-assignments`` atomically (write, then rename).
  let p = uidAssignmentsPath(stateDir)
  let tmp = p & ".tmp"
  if not dirExists(extendedPath(stateDir)):
    createDir(extendedPath(stateDir))
  writeFile(extendedPath(tmp), serializeUidAssignments(a))
  moveFile(extendedPath(tmp), extendedPath(p))

proc absorbUsers*(a: var UidAssignments; users: seq[User]) =
  ## Fold users recorded in an existing generation into ``a``: their
  ## UIDs count as held, and a user ``a`` has no entry for keeps the UID
  ## the generation gave it. The record's own entries win. This keeps
  ## the guarantees for generations recorded before the record existed.
  for u in users:
    if u.uid.isNone: continue
    a.held.incl u.uid.get
    if u.name notin a.byName:
      a.byName[u.name] = u.uid.get

proc assignUids*(users: seq[User]; a: UidAssignments):
    tuple[users: seq[User]; assignments: UidAssignments] =
  ## Give every user in ``users`` a UID: its explicit ``uid``, else the
  ## UID ``a`` records for it, else ``RootUid`` for ``root``, else the
  ## lowest UID in ``FirstAssignedUid .. LastAssignedUid`` that was
  ## never held and is not declared by another user. New users are
  ## assigned in name order, so the result does not depend on the order
  ## of declaration. Returns the users with ``uid`` filled in, and the
  ## record extended by what was assigned; the input record is not
  ## changed.
  var rec = a
  var declared = initHashSet[int]()
  for u in users:
    if u.uid.isSome: declared.incl u.uid.get
  var resolved = users
  # Explicit UIDs first: they are recorded and reserve their UID before
  # any user without one is given a new UID.
  for i in 0 ..< resolved.len:
    if resolved[i].uid.isSome:
      rec.record(resolved[i].name, resolved[i].uid.get)
  var pending = newSeq[int]()
  for i in 0 ..< resolved.len:
    if resolved[i].uid.isSome: continue
    let name = resolved[i].name
    if name in rec.byName:
      resolved[i].uid = some(rec.byName[name])
    elif name == "root":
      resolved[i].uid = some(RootUid)
      rec.record(name, RootUid)
    else:
      pending.add i
  pending.sort(proc(x, y: int): int = cmp(resolved[x].name, resolved[y].name))
  var next = FirstAssignedUid
  for i in pending:
    while next in rec.held or next in declared:
      inc next
    if next > LastAssignedUid:
      raise newException(ESystemConfig,
        "no UID left to assign to user '" & resolved[i].name & "': every UID in " &
        $FirstAssignedUid & ".." & $LastAssignedUid &
        " has been held; give the user an explicit `uid`")
    resolved[i].uid = some(next)
    rec.record(resolved[i].name, next)
  (resolved, rec)
