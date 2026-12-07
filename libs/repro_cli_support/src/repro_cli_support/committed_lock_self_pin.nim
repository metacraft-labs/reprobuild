## The pre-push rule for a committed `repro.lock`'s self entry
## (Unified-Locking-And-Hooks.md §13.5).
##
## The self entry (`self = "true"` in v3, `path = "."` in v2;
## ``isSelfLockedDep``) records the commit the lock was refreshed on. It can
## never name the commit that carries it, but it must name one the push
## publishes: an ancestor of the pushed commit, or that commit itself. A
## refresh followed by a rebase or amend leaves it naming a commit the remote
## never receives. Nothing refused that push, and every later pusher's gate
## then refused instead, over a revision none of them had and none could
## restore. Asking at the push that introduces the lock is what puts the
## refusal in front of the one session that can fix it.
##
## Everything here is answered by the local repository. Lazy fetch is
## disabled, so a partial clone answers from what it has and the gate makes
## no network call. Being an ancestor of the pushed commit is what makes the
## revision published, so the remote is not consulted, and the self entry's
## `ref` is not required to exist there.
##
## A pushed commit that is ALREADY published is not judged: this push cannot
## introduce its lock, and a refusal could not be met without a new commit
## (a new tag or branch at old history). "Already published" is answered
## locally too: the commit is reachable from a remote-tracking ref of the push
## remote (``refs/remotes/<name>/``). A stale tracking ref can only make that
## answer out of date in the safe direction: it can judge a commit the remote
## has since received (the behaviour without this rule), or skip one the
## remote had when the ref was last fetched, whose lock that push did not
## introduce either. The skip is recorded, never silent
## (``SelfPinCheck.skipped``).

import std/[sequtils, strtabs, strutils]
import git_tool
import repro_core/git_separated
import repro_core/remedy_words
from repro_core/workspace_root import CommittedLockFileName
import repro_lock

const
  CommittedSelfPinProperty* = "committed_lock_self_pin_not_ancestor"
    ## The pre-push refusal's property.

type SelfPinVerdict* = enum
  ## How a committed lock's self revision relates to a pushed commit.
  spAncestor = "ancestor"           ## an ancestor of it, or the commit itself
  spMalformed = "malformed"         ## not a full 40- or 64-hex commit id
  spNotAncestor = "not-ancestor"    ## present here, and not an ancestor
  spAbsent = "absent"               ## not in this (full) checkout
  spAbsentShallow = "absent-shallow"
    ## not in this SHALLOW checkout, which cannot say whether it is one
  spUnknown = "unknown"             ## git could not answer

const AlreadyPublishedRelation* = "already-published"
  ## The relation a skipped pushed commit is recorded with: a remote-tracking
  ## ref of the push remote already reaches it.

type SelfPinCheck* = object
  ## ``verifyCommittedLockSelfPins``'s answer.
  refused*: bool
  evidence*, remediation*: string
    ## Set when ``refused``.
  skipped*: seq[string]
    ## One row per pushed commit whose self pin would have been refused but
    ## that is already published, so it was not judged. The same shape as an
    ## evidence row, with ``relation=already-published`` and the
    ## remote-tracking ref that reaches it.

proc localOnlyGitEnv(): StringTableRef =
  ## The repository-scrubbed git environment, with no way to fetch: a git
  ## that honours ``GIT_NO_LAZY_FETCH`` skips the lazy fetch, and an empty
  ## ``GIT_ALLOW_PROTOCOL`` makes an older git's fetch fail before it
  ## connects.
  result = scrubbedGitRepositoryEnv()
  result["GIT_NO_LAZY_FETCH"] = "1"
  result["GIT_ALLOW_PROTOCOL"] = ""

proc isFullCommitId(rev: string): bool =
  ## 40 (SHA-1) or 64 (SHA-256) hex digits, and nothing else: no value that
  ## git could read as an option, a revision expression or a path.
  (rev.len == 40 or rev.len == 64) and
    rev.allIt(it in {'0'..'9', 'a'..'f', 'A'..'F'})

proc pushRemoteTrackingNamespace*(gitBin, repoRoot, hookRemoteName,
    hookRemoteLocation: string): string =
  ## ``refs/remotes/<name>/`` when the pre-push hook was given a configured
  ## remote NAME, else "". A push by URL hands the hook the URL as its name
  ## (https://git-scm.com/docs/githooks#_pre_push), and a URL owns no
  ## remote-tracking namespace: nothing local says what that destination
  ## already has, so its commits are all judged. A name that git would read
  ## as an option, or that carries a ref-pattern character, is treated the
  ## same way, as is one with no ``remote.<name>.url``.
  let name = hookRemoteName
  if name.len == 0 or name == hookRemoteLocation or name.startsWith("-") or
      name.anyIt(it in {'/', ':', '\\', '*', '?', '[', ' ', '\t', '\n', '\r'}):
    return ""
  if gitRunSeparated(gitBin, ["-C", repoRoot, "config", "--get",
      "remote." & name & ".url"], localOnlyGitEnv()).code != 0:
    return ""
  "refs/remotes/" & name & "/"

proc publishedBy*(gitBin, repoRoot, trackingNamespace, pushed: string):
    string =
  ## The first remote-tracking ref under ``trackingNamespace`` (as
  ## ``pushRemoteTrackingNamespace`` returns it) that reaches ``pushed`` (a
  ## full commit id), or "" when none does or the namespace is "". Symbolic
  ## refs (``<name>/HEAD``) are passed over for the branch they name.
  if trackingNamespace.len == 0 or not isFullCommitId(pushed): return ""
  let res = gitRunSeparated(gitBin, ["-C", repoRoot, "for-each-ref",
    "--format=%(refname) %(symref)", "--contains=" & pushed,
    "--end-of-options", trackingNamespace], localOnlyGitEnv())
  if res.code != 0: return ""
  for line in res.output.splitLines():
    let fields = line.strip().split(' ')
    if fields.len >= 1 and fields[0].len > 0 and
        (fields.len == 1 or fields[1].len == 0):
      return fields[0]

proc pushedCommitsToJudge*(gitBin, repoRoot: string;
    tips: openArray[string]): seq[string] =
  ## ``tips`` (a push's local objects, or `HEAD` without a refs stream)
  ## peeled to full commit ids, each once. A tip that does not peel to a
  ## commit here is skipped. Local only, like every question in this module.
  let env = localOnlyGitEnv()
  for tip in tips:
    let peeled = gitRunSeparated(gitBin, ["-C", repoRoot, "rev-parse",
      "--verify", "-q", "--end-of-options", tip & "^{commit}"], env)
    let commit = peeled.output.strip()
    if peeled.code == 0 and isFullCommitId(commit) and commit notin result:
      result.add(commit)

proc judgeCommittedLockSelfPin*(gitBin, repoRoot, rev, pushed: string):
    tuple[verdict: SelfPinVerdict; diagnostic: string] =
  ## Is ``rev`` (a self entry's revision) an ancestor of ``pushed`` (a full
  ## commit id) in ``repoRoot``? Equality counts as an ancestor. ``rev`` is
  ## validated before it reaches git, and every git call ends its options
  ## with ``--end-of-options``.
  if not isFullCommitId(rev):
    return (spMalformed, "")
  let env = localOnlyGitEnv()
  let anc = gitRunSeparated(gitBin, ["-C", repoRoot, "merge-base",
    "--is-ancestor", "--end-of-options", rev, pushed], env)
  if anc.code == 0: return (spAncestor, "")
  if anc.code == 1: return (spNotAncestor, "")
  if gitRunSeparated(gitBin, ["-C", repoRoot, "cat-file", "-e",
      "--end-of-options", rev & "^{commit}"], env).code == 0:
    return (spUnknown, anc.diagnostic.strip())
  let shallow = gitRunSeparated(gitBin, ["-C", repoRoot, "rev-parse",
    "--is-shallow-repository"], env)
  if shallow.code == 0 and shallow.output.strip() == "true":
    return (spAbsentShallow, "")
  (spAbsent, "")

proc verifyCommittedLockSelfPins*(gitBin, repoRoot: string;
    pushedCommits: openArray[string]; publishedRef = "origin/<branch>";
    pushRemoteName, pushRemoteLocation = ""): SelfPinCheck =
  ## The gate's question for every commit a push publishes (``pushedCommits``,
  ## full commit ids): does the `repro.lock` in its tree have a VCS self entry
  ## whose revision is not an ancestor of it? A commit with no committed lock,
  ## an unreadable lock (the integrity stage reports it), or a lock with no
  ## VCS self entry passes. A revision that a SHALLOW checkout lacks cannot be
  ## judged here; it is left to the integrity stage, which says the checkout
  ## is shallow. ``publishedRef`` is the fetched remote branch the remedy
  ## names. A commit that would be refused but that a remote-tracking ref
  ## of the push remote (``pushRemoteName`` and ``pushRemoteLocation``, the
  ## pre-push hook's two arguments; ``pushRemoteTrackingNamespace``) already
  ## reaches is not refused: it is recorded in ``skipped``. With no remote
  ## name, or a URL, every commit is judged. Reads only.
  var rows: seq[string]
  var malformed = false
  # Resolved on the first commit that would be refused, so a clean push makes
  # no extra git call and records nothing.
  var trackingNamespace = ""
  var namespaceAsked = false
  for pushed in pushedCommits:
    let blob = gitRunSeparated(gitBin, ["-C", repoRoot, "cat-file", "blob",
      "--end-of-options", pushed & ":" & CommittedLockFileName],
      localOnlyGitEnv(), exactStdout = true)
    if blob.code != 0: continue
    var ld: LockedDependencies
    try:
      ld = parseLockedDependencies(blob.output)
    except CatchableError:
      continue
    for d in ld.deps:
      if not isSelfLockedDep(d) or d.coordinates.kind != ckVcs: continue
      let rev = d.coordinates.revision
      let (verdict, diagnostic) =
        judgeCommittedLockSelfPin(gitBin, repoRoot, rev, pushed)
      if verdict in {spAncestor, spAbsentShallow}: continue
      let shown = if verdict == spMalformed: rev.escape() else: rev
      if not namespaceAsked:
        namespaceAsked = true
        trackingNamespace = pushRemoteTrackingNamespace(gitBin, repoRoot,
          pushRemoteName, pushRemoteLocation)
      let publishedAt =
        publishedBy(gitBin, repoRoot, trackingNamespace, pushed)
      if publishedAt.len > 0:
        result.skipped.add("pushed commit " & pushed & " is already " &
          "published (" & publishedAt & " reaches it), so this push does " &
          "not introduce its lock; the self entry '" & d.name & "' was " &
          "not judged [self=" & shown & " pushed=" & pushed & " relation=" &
          AlreadyPublishedRelation & " tracking-ref=" & publishedAt &
          " would-be=" & $verdict & "]")
        continue
      let why =
        case verdict
        of spAncestor, spAbsentShallow: ""
        of spMalformed:
          malformed = true
          "records revision " & shown & ", which is not a full 40- or " &
            "64-hex commit id"
        of spNotAncestor:
          "pins " & rev & ", which is NOT an ancestor of it, so this push " &
            "does not publish it (a rebase or amend replaced it after the " &
            "lock was refreshed)"
        of spAbsent:
          "pins " & rev & ", which this checkout does not have, so it is " &
            "not an ancestor of the pushed commit and this push does not " &
            "publish it (the lock was refreshed on a commit that was never " &
            "published, or that was rewritten away)"
        of spUnknown:
          "pins " & rev & ", which could not be shown to be an ancestor of " &
            "it (git: " & diagnostic & ")"
      rows.add("pushed commit " & pushed & ": the self entry '" & d.name &
        "' " & why & " [self=" & shown & " pushed=" & pushed & " relation=" &
        $verdict & "]")
  if rows.len == 0: return
  result.refused = true
  result.evidence = rows.join("; ")
  result.remediation =
    (if malformed: "The self entry's revision must be a full commit id. "
     else: "") &
    "Re-pin the self entry at a commit this push publishes, then push " &
    "again WITHOUT rebasing: on the commit being pushed run `repro lock " &
    "refresh " & remedyPathWord(repoRoot) & "` (it records HEAD as the self " &
    "entry), commit repro.lock, and push. A rebase or amend after the " &
    "refresh replaces the commit it recorded, so integrate upstream (for " &
    "example the fetched " & publishedRef & ") first and refresh after it. " &
    "Where the refresh cannot run, set the self entry's `revision` and its " &
    "`git-sha1:`/`git-sha256:` integrity by hand to a published ancestor of " &
    "the pushed commit, such as `git rev-parse " & publishedRef &
    "`, and commit"
