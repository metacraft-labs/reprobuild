## A push of landing-queue refs only (Unified-Locking-And-Hooks.md §18.5).
##
## The landing queue's own writes are recognised by the push's DESTINATION ref
## namespace only, never by a commit message or anything else the pusher
## controls, and the content of every commit such a push brings is checked:
##
## * ``refs/landing/hold/<name>/<n>-<m>``: nothing. The ref is deleted, or
##   points at a commit that a branch on the remote already contains.
## * ``refs/landing/<repo>/lease``: each commit the push brings changes only
##   ``lease.toml``.
##
## All of ``refs/landing/`` is reserved: a destination there that is neither
## form (a near miss) is refused, and so is a push that mixes landing refs
## with any other ref. A push with no landing ref is not this module's: it is
## judged in full.
##
## Records are data: nothing here resolves, checks out or evaluates a revision
## a record names. Every git call is a read with a deadline, and the check
## never fetches a missing object; a check that cannot finish refuses.
##
## git runs through ``gitRunSeparated``: its answer is stdout alone (a
## warning git prints on stderr while exiting 0 never becomes part of an
## object id or a path), both pipes are drained together, and a git still
## running at the check's deadline is killed.
##
## git may reach the remote only over the transports the check needs:
## ``LandingRemoteProtocols`` (file, https, ssh). Every other transport is
## refused, ``ext::`` (which runs a command the URL names) above all. The list
## goes in ``GIT_ALLOW_PROTOCOL``, which outranks every git config layer and
## replaces any inherited value (git(1)), so neither the caller's environment
## nor a repository's or user's ``protocol.*.allow`` can widen it.

import std/[strtabs, strutils, times]
import repro_core/git_separated
import git_tool

type
  LandingVerdictKind* = enum
    lvNotLanding   ## no update targets refs/landing/: judge in full
    lvAccepted     ## every update is a landing ref with allowed content
    lvRefused

  LandingVerdict* = object
    kind*: LandingVerdictKind
    reason*: string

  LandingUpdate* = object
    localRef*, localOid*, remoteRef*, remoteOid*: string

const
  LandingPrefix = "refs/landing/"
  LandingBudget* = 4.5   ## seconds; the answer is due within 5 s
  LeaseFile = "lease.toml"

proc isNameChar(c: char): bool = c in {'A'..'Z', 'a'..'z', '0'..'9', '.', '_', '-'}

proc isHoldRef*(r: string): bool =
  ## ``^refs/landing/hold/[A-Za-z0-9._-]+/[0-9]+-[0-9]+$``
  const p = "refs/landing/hold/"
  if not r.startsWith(p): return false
  let rest = r[p.len .. ^1].split('/')
  if rest.len != 2 or rest[0].len == 0: return false
  for c in rest[0]:
    if not isNameChar(c): return false
  let nm = rest[1].split('-')
  if nm.len != 2 or nm[0].len == 0 or nm[1].len == 0: return false
  for part in nm:
    for c in part:
      if c notin {'0'..'9'}: return false
  true

proc isLeaseRef*(r: string): bool =
  ## ``refs/landing/<repo>/lease``, ``<repo>`` one ``[A-Za-z0-9._-]+`` word
  ## that is not ``hold``.
  if not r.startsWith(LandingPrefix): return false
  let rest = r[LandingPrefix.len .. ^1].split('/')
  if rest.len != 2 or rest[1] != "lease" or rest[0].len == 0 or
      rest[0] == "hold" or rest[0] in [".", ".."]:
    return false
  for c in rest[0]:
    if not isNameChar(c): return false
  true

proc isZeroOid(oid: string): bool =
  oid.len > 0 and oid.allCharsInSet({'0'})

proc isObjectId(oid: string): bool =
  ## A full object name as git writes it: 40 (SHA-1) or 64 (SHA-256)
  ## lower-case hex digits. Nothing else reaches git as a revision.
  oid.len in [40, 64] and oid.allCharsInSet({'0'..'9', 'a'..'f'})

const LandingRemoteProtocols* = "file:https:ssh"
  ## The only transports the check's git may use (``GIT_ALLOW_PROTOCOL``).

proc landingGitEnv(): StringTableRef =
  ## This process's environment without git's repository-local bindings
  ## (``GIT_DIR``, ``GIT_CONFIG_PARAMETERS``, ``GIT_CONFIG_COUNT`` and the
  ## rest: ``scrubbedGitRepositoryEnv``), without ``GIT_EXEC_PATH`` and
  ## ``LD_PRELOAD``, and with ``GIT_ALLOW_PROTOCOL`` set to
  ## ``LandingRemoteProtocols`` in place of any inherited value.
  ##
  ## The environment is the caller's own (the pusher's, or the gate
  ## runner's), not content of the push, so this is not an allow-list: the
  ## transport settings it names for ``ls-remote`` (``GIT_SSH_COMMAND``,
  ## ``GIT_ASKPASS``, a proxy) are the caller's choice and stay. What goes is
  ## what binds git to the pushing repository, what would run git code from
  ## elsewhere than the resolved binary (``GIT_EXEC_PATH``, ``LD_PRELOAD``),
  ## and any widening of the allowed transports, which the push's URL
  ## chooses.
  result = scrubbedGitRepositoryEnv()
  result.del("GIT_EXEC_PATH")
  result.del("LD_PRELOAD")
  result["GIT_ALLOW_PROTOCOL"] = LandingRemoteProtocols

type GitReader = object
  git, repo: string
  deadline: float

proc read(g: GitReader; args: openArray[string]):
    tuple[ok: bool; output: string] =
  ## One git read, killed at the deadline. Never a fetch: the callers pass
  ## only local queries and ``ls-remote``. ``output`` is git's stdout when
  ## the read succeeds, and its diagnostic (stderr first) when it fails.
  if epochTime() >= g.deadline: return (false, "the check ran out of time")
  let env = landingGitEnv()
  var argv = @["-C", g.repo, "-c", "core.fsmonitor=false",
    "--no-replace-objects"]
  argv.add(args)
  let res = gitRunSeparated(g.git, argv, env, deadline = g.deadline)
  if res.code == 0: return (true, res.output)
  if epochTime() >= g.deadline: return (false, "the check ran out of time")
  (false, res.diagnostic)

proc hasObject(g: GitReader; oid: string): bool =
  g.read(["cat-file", "-e", oid & "^{commit}"]).ok

proc remoteBranchTips(g: GitReader; remoteUrl: string):
    tuple[ok: bool; tips: seq[string]; reason: string] =
  let res = g.read(["ls-remote", "--heads", "--", remoteUrl])
  if not res.ok:
    return (false, @[], "cannot list the remote's branches: " &
      res.output.strip())
  for line in res.output.splitLines():
    let f = line.splitWhitespace()
    if f.len == 2 and isObjectId(f[0]): result.tips.add(f[0])   # the remote's answer is data
  result.ok = true

proc broughtCommits(g: GitReader; newOid: string; exclude: seq[string]):
    tuple[ok: bool; commits: seq[string]; reason: string] =
  ## The commits this update brings: reachable from ``newOid`` and from none
  ## of ``exclude`` (the remote's tips and the update's old value, those this
  ## repository has).
  var args = @["rev-list", newOid]
  for x in exclude:
    if g.hasObject(x): args.add("^" & x)
  let res = g.read(args)
  if not res.ok:
    return (false, @[], "cannot list the commits of " & newOid & ": " &
      res.output.strip())
  for line in res.output.splitLines():
    if line.strip().len > 0: result.commits.add(line.strip())
  result.ok = true

proc changedPaths(g: GitReader; commit: string):
    tuple[ok: bool; paths: seq[string]] =
  ## Every path the commit changes against each of its parents (against the
  ## empty tree for a root commit).
  let res = g.read(["diff-tree", "--no-commit-id", "--root", "-m", "-r",
    "--name-only", "-z", commit])
  if not res.ok: return (false, @[])
  for p in res.output.split('\0'):
    if p.len > 0: result.paths.add(p)
  result.ok = true

proc judgeLandingPush*(git, repo, remoteUrl: string;
                       updates: seq[LandingUpdate]): LandingVerdict =
  var landing, other = 0
  for u in updates:
    if u.remoteRef.startsWith(LandingPrefix): inc landing
    else: inc other
  if landing == 0: return LandingVerdict(kind: lvNotLanding)
  if other > 0:
    return LandingVerdict(kind: lvRefused, reason: "the push mixes " &
      "landing-queue refs with other refs; push them separately")
  for u in updates:
    if not isObjectId(u.localOid) or not isObjectId(u.remoteOid):
      return LandingVerdict(kind: lvRefused, reason: "the update of " &
        u.remoteRef & " does not name full object ids")
  let g = GitReader(git: git, repo: repo,
    deadline: epochTime() + LandingBudget)
  var tips: seq[string]
  var tipsRead = false
  for u in updates:
    let r = u.remoteRef
    if isHoldRef(r):
      if isZeroOid(u.localOid): continue      # deleted
      if not tipsRead:
        let t = g.remoteBranchTips(remoteUrl)
        if not t.ok:
          return LandingVerdict(kind: lvRefused, reason: t.reason)
        tips = t.tips
        tipsRead = true
      if not g.hasObject(u.localOid):
        return LandingVerdict(kind: lvRefused, reason: r & " names " &
          u.localOid & ", which this repository does not have")
      var contained = false
      for tip in tips:
        if not g.hasObject(tip): continue     # never fetched
        if g.read(["merge-base", "--is-ancestor", u.localOid, tip]).ok:
          contained = true
          break
      if not contained:
        return LandingVerdict(kind: lvRefused, reason: r & " points at " &
          u.localOid & ", which no branch on the remote contains (as far " &
          "as this repository knows the remote's branches)")
    elif isLeaseRef(r):
      if isZeroOid(u.localOid):
        return LandingVerdict(kind: lvRefused, reason: r &
          " is a lease; it is never deleted by a push")
      if not tipsRead:
        let t = g.remoteBranchTips(remoteUrl)
        if not t.ok:
          return LandingVerdict(kind: lvRefused, reason: t.reason)
        tips = t.tips
        tipsRead = true
      var exclude = tips
      if not isZeroOid(u.remoteOid): exclude.add(u.remoteOid)
      let brought = g.broughtCommits(u.localOid, exclude)
      if not brought.ok:
        return LandingVerdict(kind: lvRefused, reason: brought.reason)
      for c in brought.commits:
        let changed = g.changedPaths(c)
        if not changed.ok:
          return LandingVerdict(kind: lvRefused, reason: "cannot read the " &
            "changes of " & c)
        for p in changed.paths:
          if p != LeaseFile:
            return LandingVerdict(kind: lvRefused, reason: "commit " & c &
              " pushed to " & r & " changes " & p & "; a lease commit " &
              "changes only " & LeaseFile)
    else:
      return LandingVerdict(kind: lvRefused, reason: r & " is under " &
        LandingPrefix & " but is neither a hold ref nor a lease ref")
  LandingVerdict(kind: lvAccepted)
