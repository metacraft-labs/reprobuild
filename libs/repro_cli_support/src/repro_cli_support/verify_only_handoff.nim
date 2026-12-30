## Verify-only pre-push: run every check, publish nothing, and hand the lock
## records off in a ``reprobuild.lock-handoff.v1`` file
## (Unified-Locking-And-Hooks.md §18.2, §18.3).
##
## INCLUDED by ``repro_cli_support.nim`` just before ``runCheckCommand``.
##
## Writes: the handoff file, and the gate user's own temporary directory of
## ``--shared`` clones (one per first-parent commit below the tip). Nothing
## under the workspace: no lock file, no draft sweep, no report, no refusal
## record, no capability, no certificate push.

const VerifyOnlyZeroOid = "0000000000000000000000000000000000000000"

proc verifyOnlyPreflight(parsed: CheckArgs): string =
  ## "" when the call may go on. The gate-user signal (root-owned file and
  ## real uid) refuses a gate user's pre-push without ``--verify-only``; with
  ## it, the path is checked before any stage runs.
  let gate = gateUserVerifyOnlyRefusal(parsed.verifyOnly)
  if gate.len > 0: return gate
  if parsed.verifyOnly.len == 0: return ""
  # The one accepted spelling is `--verify-only=<path>`, before `--` (§18.2).
  # The build-override readers recognise verify-only by that exact prefix
  # (repro_client, project_pins), so a spelling the parser also accepts would
  # select verify-only without them. Refused, whatever the parser made of it.
  var exactSpelling = false
  for word in commandLineParams():
    if word == "--": break
    if word.startsWith("--verify-only="): exactSpelling = true
  if not exactSpelling:
    return "verify-only is selected only by --verify-only=<path> before " &
      "--; this command line selected it without that word"
  when defined(windows):
    return "verify-only is not supported on Windows"
  else:
    if parsed.pushedRefsPath.len == 0:
      return "verify-only needs --pushed-refs (the ref lines are read from " &
        "that file only)"
    try:
      let runner = loadGateRunner()
      checkHandoffPath(parsed.verifyOnly, runner)
      checkRefsFilePath(parsed.pushedRefsPath, runner)
    except HandoffError as e:
      return e.msg
    ""

const VerifyOnlyNoProtocol = "repro-verify-only-allows-no-transport"

proc enterVerifyOnlyReadOnlyMode() =
  ## §18.2 "It fetches nothing": from here on, no query fetches
  ## (``gitQueriesNeverFetch``), no transport is allowed to any git this
  ## process starts (``GIT_ALLOW_PROTOCOL`` names none that exists), and git
  ## takes no optional lock, so ``git status`` never rewrites a checkout's
  ## index.
  gitQueriesNeverFetch = true
  putEnv("GIT_ALLOW_PROTOCOL", VerifyOnlyNoProtocol)
  putEnv("GIT_OPTIONAL_LOCKS", "0")
  delEnv("GIT_DIR")
  delEnv("GIT_WORK_TREE")
  delEnv("GIT_OBJECT_DIRECTORY")
  delEnv("GIT_ALTERNATE_OBJECT_DIRECTORIES")

when not defined(windows):
  proc verifyOnlyRefusal(parsed: CheckArgs; msg: string): int =
    removePartialHandoff(parsed.verifyOnly)
    stderr.writeLine("repro check: push REFUSED (verify-only): " & msg)
    2

  proc firstParentBelowTip(identity: GitToolIdentity; repo, old, tip: string):
      tuple[ok: bool; commits: seq[string]; diagnostic: string] =
    ## ``old..tip --first-parent``, oldest first, without the tip itself.
    if old == VerifyOnlyZeroOid or old.len == 0:
      return (false, @[], "a pushed update with no old value has no " &
        "first-parent range to record")
    let res = gitRunPlainQuery(identity, ["-C", repo, "rev-list",
      "--first-parent", "--reverse", old & ".." & tip])
    if res.code != 0:
      return (false, @[], "cannot list the first-parent commits of " & old &
        ".." & tip & ": " & res.diagnostic)
    for line in res.output.splitLines():
      let sha = line.strip().toLowerAscii()
      if sha.len == 0 or sha == tip.toLowerAscii(): continue
      result.commits.add(sha)
    result.ok = true

  proc gateCloneEnv(): StringTableRef =
    ## The environment of the gate clone's init, gitlink check and checkout:
    ## no system and no global configuration. A filter driver from either
    ## (git-lfs is a common one) would otherwise run at the checkout for
    ## paths the candidate's .gitattributes mark, and git-lfs then fetches
    ## from the candidate's .lfsconfig URL, which GIT_ALLOW_PROTOCOL does not
    ## cover: verify-only fetches nothing. The lock computation's later reads
    ## of the clone keep the process's environment; the clone's own
    ## ``info/attributes`` (below) keeps attribute-named drivers off for
    ## those.
    result = scrubbedGitRepositoryEnv()
    result["GIT_CONFIG_NOSYSTEM"] = "1"
    result["GIT_CONFIG_GLOBAL"] = "/dev/null"

  proc gitlinkRefusal(identity: GitToolIdentity; repo, commit: string;
      env: StringTableRef = nil): string =
    ## A commit with submodules needs them cloned the same way (§18.2); this
    ## build does not do that yet, so it refuses instead of computing a record
    ## from a tree that lacks them. Empty when ``commit``'s tree has no
    ## gitlink. Reads the tree only.
    let lsTree = ["-C", repo, "ls-tree", "-r", "--format=%(objectmode)",
      commit]
    let gitlinks =
      if env.isNil: gitRunPlainQuery(identity, lsTree)
      else: gitRunSeparated(identity.binaryPath, lsTree, env)
    if gitlinks.code != 0:
      return "cannot list the tree of " & commit & ": " & gitlinks.diagnostic
    for line in gitlinks.output.splitLines():
      if line.strip() == "160000":
        return "commit " & commit & " has submodules, which this build's " &
          "verify-only does not clone; refusing rather than computing its " &
          "record without them"
    ""

  proc recordAtCommit(identity: GitToolIdentity; args: WorkspaceLockArgs;
      triggerCheckout, gateDir, commit: string):
      tuple[ok: bool; relPath, body, diagnostic: string] =
    ## The record computed at ``commit``: a ``--shared`` clone of the trigger
    ## checkout under the gate user's own directory, checked out at
    ## ``commit``, and the same lock computation run on it with nothing
    ## written. The clone writes only into itself; the checkout's objects are
    ## read through ``objects/info/alternates``.
    let dir = gateDir / "commits" / commit
    createDir(dir.parentDir)
    # What `git clone --shared --no-checkout --template=` makes, without a
    # transport (none is allowed in verify-only): an empty repository whose
    # alternates name the checkout's objects. Nothing is written in the
    # checkout.
    let common = gitRunPlainQuery(identity, ["-C", triggerCheckout,
      "rev-parse", "--path-format=absolute", "--git-common-dir"])
    if common.code != 0:
      return (false, "", "", "cannot find the git directory of " &
        triggerCheckout & ": " & common.diagnostic)
    let objects = common.output.strip() / "objects"
    let cloneEnv = gateCloneEnv()
    let inited = gitRunSeparated(identity.binaryPath, ["init", "--quiet",
      "--template=", dir], cloneEnv)
    if inited.code != 0:
      return (false, "", "", "cannot create the clone for " & commit & ": " &
        inited.diagnostic)
    try:
      createDir(dir / ".git" / "objects" / "info")
      writeFile(dir / ".git" / "objects" / "info" / "alternates",
        objects & "\n")
      # Above every .gitattributes in the tree: no filter driver runs for
      # any path of the clone, and diff and merge use git's built-in text
      # handling, never a driver an attribute names, whatever configuration
      # a later git call reads.
      createDir(dir / ".git" / "info")
      writeFile(dir / ".git" / "info" / "attributes",
        "* -filter diff merge\n")
    except CatchableError as e:
      return (false, "", "", "cannot create the clone for " & commit & ": " &
        e.msg)
    let links = gitlinkRefusal(identity, dir, commit, cloneEnv)
    if links.len > 0:
      return (false, "", "", links)
    let checked = gitRunSeparated(identity.binaryPath, ["-C", dir, "-c",
      "core.hooksPath=/dev/null", "checkout", "--quiet", "--detach", commit],
      cloneEnv)
    if checked.code != 0:
      return (false, "", "", "cannot check out " & commit & ": " &
        checked.diagnostic)
    # §18.2: the siblings are read at the pins of THIS commit's committed
    # lock. It is read through git from the commit, not from the checked-out
    # file (a candidate's `repro.lock` may be a link), and only revisions are
    # taken from it: the lock is candidate content.
    var pins = initTable[string, string]()
    let lockSpec = commit & ":" & CommittedLockFileName
    let hasLock = gitRunSeparated(identity.binaryPath, ["-C", dir,
      "cat-file", "-e", lockSpec], cloneEnv).code == 0
    if hasLock:
      let blob = gitRunSeparated(identity.binaryPath, ["-C", dir,
        "cat-file", "blob", lockSpec], cloneEnv, exactStdout = true)
      if blob.code != 0:
        return (false, "", "", "cannot read the committed lock at " &
          commit & ": " & blob.diagnostic)
      # Each declared sibling's pin is validated where it is used
      # (executeWorkspaceLock); a dependency that is no sibling is not read.
      try:
        for d in parseLockedDependencies(blob.output).deps:
          if isSelfLockedDep(d) or d.coordinates.kind != ckVcs: continue
          if d.name in pins:
            return (false, "", "", "the committed lock at " & commit &
              " pins " & d.name & " twice")
          pins[d.name] = d.coordinates.revision
      except CatchableError as e:
        return (false, "", "", "the committed lock at " & commit &
          " does not parse: " & e.msg)
      except Defect as e:
        # Hostile bytes are a refusal, never an unmapped exit.
        return (false, "", "", "the committed lock at " & commit &
          " does not parse: " & e.msg)
    var a = args
    a.triggerRepoPath = dir
    a.triggerPathIsGateClone = true
    a.triggerSha = commit
    a.noWrite = true
    a.siblingPinsAtCommit = true
    a.siblingPins = pins
    a.committedLockAtCommit = hasLock
    # A lock-step failure is a refusal (exit 2), not an escaped error.
    var outcome: typeof(executeWorkspaceLock(a, deferParticipation = true))
    try:
      outcome = executeWorkspaceLock(a, deferParticipation = true)
    except CatchableError as e:
      return (false, "", "", "the lock computation at " & commit &
        " failed: " & e.msg)
    if outcome.report.exitCode != 0 or outcome.computedRelPath.len == 0:
      return (false, "", "", "the lock computation at " & commit &
        " did not produce a record")
    (true, outcome.computedRelPath, outcome.computedBody, "")

  proc finishVerifyOnly(parsed: CheckArgs; report: CheckReport): int =
    ## After the gate's stages: on a refusal, render it and write nothing;
    ## on a pass, build the handoff (the tip's record and one for every
    ## first-parent commit below it, per pushed update) and write it.
    if report.exitCode != 0:
      removePartialHandoff(parsed.verifyOnly)
      if parsed.json:
        stdout.writeLine(pretty(report.toJsonNode(), indent = 2))
      else:
        for line in renderCheckTextLines(report):
          stdout.writeLine(line)
      return report.exitCode
    if report.handoffTip.relPath.len == 0 or report.handoffTip.body.len == 0:
      return verifyOnlyRefusal(parsed, "the check produced no lock record " &
        "for the pushed tip, so there is nothing to hand off")
    let identity = ensureGitToolResolvable(parsed.toolProvisioning,
      getEnv("PATH"))
    let triggerCheckout =
      if parsed.currentRepo.len > 0: parsed.currentRepo
      else: parsed.workspaceRoot
    let refs = parsePrePushRefStream(identity.binaryPath, triggerCheckout,
      parsed.pushedRefsPath)
    if not refs.ok:
      return verifyOnlyRefusal(parsed, "malformed pre-push protocol: " &
        refs.diagnostic)
    let tipKey = parseLockRecordRelPath(report.handoffTip.relPath)
    if not tipKey.ok:
      return verifyOnlyRefusal(parsed, tipKey.diagnostic)
    # The tip is a first-parent commit too: "any commit whose tree has a
    # gitlink" includes it, not only the commits below it.
    let tipLinks = gitlinkRefusal(identity, triggerCheckout, tipKey.sha)
    if tipLinks.len > 0:
      return verifyOnlyRefusal(parsed, tipLinks)
    var h = LockHandoff(repo: "", remoteUrl: parsed.hookRemoteLocation,
      producer: HandoffProducer(tool: HandoffProducerTool,
        revision: (if ReprobuildSourceRevision.len > 0:
          ReprobuildSourceRevision else: "unknown"),
        mode: HandoffProducerMode))
    if h.remoteUrl.len == 0:
      h.remoteUrl = parsed.hookRemoteName
    let gateDir = createTempDir("repro-verify-only-", "")
    defer:
      try: removeDir(gateDir)
      except CatchableError: discard
    # The candidate's trees are checked out below it: the gate user's alone.
    try:
      setFilePermissions(gateDir, {fpUserRead, fpUserWrite, fpUserExec},
        followSymlinks = false)
    except CatchableError as e:
      return verifyOnlyRefusal(parsed, "cannot make " & gateDir &
        " private: " & e.msg)
    var seen = initHashSet[string]()
    var tipSeen = false
    for u in refs.updates:
      h.pushed.add(HandoffPushed(refName: u.remoteRef,
        oldSha: u.remoteOid.toLowerAscii(), newSha: u.localOid.toLowerAscii()))
      if u.localOid.toLowerAscii() != tipKey.sha.toLowerAscii():
        return verifyOnlyRefusal(parsed, "pushed update " & u.remoteRef &
          " names " & u.localOid & ", not the checked HEAD " & tipKey.sha)
      let below = firstParentBelowTip(identity, triggerCheckout,
        u.remoteOid.toLowerAscii(), u.localOid.toLowerAscii())
      if not below.ok: return verifyOnlyRefusal(parsed, below.diagnostic)
      for commit in below.commits:
        if commit in seen: continue
        seen.incl(commit)
        let rec = recordAtCommit(identity, report.verifyLockArgs,
          triggerCheckout, gateDir, commit)
        if not rec.ok: return verifyOnlyRefusal(parsed, rec.diagnostic)
        h.records.add(newHandoffRecord(rec.relPath, rec.body))
      if not tipSeen:
        tipSeen = true
        h.records.add(newHandoffRecord(report.handoffTip.relPath,
          report.handoffTip.body))
    # The identity URL as the lock records it: the tip record's own entry.
    try:
      h.repo = bindRecord(newHandoffRecord(report.handoffTip.relPath,
        report.handoffTip.body)).ownRemote
    except HandoffError as e:
      return verifyOnlyRefusal(parsed, e.msg)
    if h.repo.len == 0:
      return verifyOnlyRefusal(parsed, "the tip record names no remote for " &
        "the pushed repo, so the handoff cannot name its identity")
    try:
      writeHandoffFile(parsed.verifyOnly, h)
    except HandoffError as e:
      return verifyOnlyRefusal(parsed, e.msg)
    echo "repro check: OK (verify-only: records handed off to " &
      parsed.verifyOnly & ")"
    0
