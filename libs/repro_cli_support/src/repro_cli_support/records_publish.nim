## ``repro records publish`` — the non-evaluating publisher of a
## ``reprobuild.lock-handoff.v1`` file (Unified-Locking-And-Hooks.md §18.4).
##
## INCLUDED by ``repro_cli_support.nim`` right after ``publishWorkspaceLock``,
## because it publishes through the same verified, replaying publication path
## and its private helpers.
##
## What it never does: evaluate a ``repro.nim``, load a workspace recipe, run
## a hook of the candidate repo, check out a revision a record names, or run a
## a program named by any tree. It reads the handoff file (one descriptor), the
## record store checkout named by ``--store``, and the remote-tracking refs of
## the sibling checkouts named by ``--sibling``. Nothing in a record locates a
## checkout: a record's ``path`` and ``remote`` are data, compared, never
## followed.
##
## Exit status: 0 published, or already published identically; 2 refused
## (the file or its content is wrong, or the store does not verify) — never
## retried; 75 temporary (unreachable store, a race that outlasted the retries,
## a fetch that failed) — retried by the caller from its copy.

const
  RecordsPublishExitOk* = 0
  RecordsPublishExitRefused* = 2
  RecordsPublishExitRetry* = 75
  RecordStoreTrustPath* = "/etc/reprobuild/record-store-trust.toml"
    ## Compiled in (Workspace-Manifests.md). Nothing a workspace, a
    ## user's configuration or the environment says can move it.

type
  RecordsPublishArgs* = object
    file*: string
    repo*: string
    project*: string
    repoName*: string
    sha*: string
    refName*: string
    oldSha*: string
    revisions*: seq[string]
    remoteUrl*: string
    fileOwner*: string
    fileGroup*: string
    fileMode*: string
    store*: string
      ## The queue's record store checkout (deployment record).
    siblings*: seq[string]
      ## ``<name>=<url-prefix>=<checkout>=<url>``: the siblings a record may pin, each
      ## with the queue's own checkout of it and its own remote's URL
      ## (deployment record).

  RecordsPublishVerdict* = object
    code*: int
    message*: string
    warnings*: seq[string]

  StoreTrustKind = enum
    stkUnverified   ## no trust file, or the store is listed `unsigned = true`
    stkVerify       ## the store is listed as signed: every read verifies
    stkRefuse       ## the trust file cannot be read or checked: refuse

  StoreTrust = object
    kind: StoreTrustKind
    reason: string

proc refusedVerdict(msg: string): RecordsPublishVerdict =
  RecordsPublishVerdict(code: RecordsPublishExitRefused, message: msg)

proc retryVerdict(msg: string): RecordsPublishVerdict =
  RecordsPublishVerdict(code: RecordsPublishExitRetry, message: msg)

# ---- the store's trust (verifier seam) --------------------------------------------

proc recordStoreTrustFor(storeUrl: string): StoreTrust =
  ## Only ENOENT means "no trust file" (Workspace-Manifests.md S2). Any other
  ## failure to look refuses every read, so a misdeploy never downgrades the
  ## host to unverified.
  ##
  ## This build carries no store verifier: a host WITH a trust file refuses
  ## (exit 2) rather than publish without verifying. The verifier is wired in
  ## through ``openVerifiedStore`` (libs/repro_lock_store) when it lands.
  let probe = probePath(RecordStoreTrustPath)
  if probe.missing:
    return StoreTrust(kind: stkUnverified, reason: "unverified store: " &
      storeUrl & " is read without verification, because " &
      RecordStoreTrustPath & " does not exist on this host")
  if not probe.exists:
    return StoreTrust(kind: stkRefuse, reason: "cannot read " &
      RecordStoreTrustPath & ": " & probe.errText & "; refusing every read " &
      "of the record store")
  StoreTrust(kind: stkRefuse, reason: RecordStoreTrustPath & " exists, and " &
    "this repro has no record-store verifier; refusing to publish unverified")

proc verifiedRecordAt(trust: StoreTrust; identity: GitToolIdentity;
    storeRoot, tip, relPath: string):
    tuple[ok: bool; present: bool; content: string; diagnostic: string] =
  ## The record at ``relPath`` in the store at ``tip``. On an unverified host
  ## it is read from the clone, under the warning; a verified read goes
  ## through the store verifier.
  case trust.kind
  of stkRefuse, stkVerify:
    return (false, false, "", trust.reason)
  of stkUnverified:
    # No "--" after --end-of-options: git ends option parsing there, so a
    # later "--" would be read as a path, and a store entry named "--" would
    # be listed (first) in place of the record.
    let ls = gitRunPlainQuery(identity,
      ["-C", storeRoot, "--literal-pathspecs", "ls-tree", "--end-of-options",
       tip, relPath])
    if ls.code != 0:
      return (false, false, "", "cannot list " & relPath & " at " & tip)
    if ls.output.strip().len == 0:
      return (true, false, "", "")
    let fields = ls.output.strip().splitWhitespace()
    if fields.len < 3 or fields[0] != "100644" or fields[1] != "blob" or
        not isFullSha(fields[2]):
      return (false, true, "", "the record at " & relPath & " in the store " &
        "has an unsafe git mode or type")
    let shown = gitRunPlainQuery(identity,
      ["-C", storeRoot, "cat-file", "blob", "--end-of-options", fields[2]])
    if shown.code != 0:
      return (false, true, "", "cannot read " & relPath & " at " & tip)
    (true, true, shown.output, "")

proc recordWriteTarget(storeRoot, relPath: string):
    tuple[ok: bool; abs: string; reason: string] =
  ## Where the record at ``relPath`` is written in the store checkout, with its
  ## directories made: every directory from the checkout's top down to the
  ## record's is a real directory (made here when missing), and nothing is at
  ## the record's own path yet. A link on the way is refused, dangling or
  ## not. A committed directory link (``locks`` -> elsewhere) would otherwise
  ## lead the write out of the checkout: git lists nothing below a link, so
  ## the record reads as not yet published, and ``createDir``/``writeFile``
  ## follow the link. May raise on a directory it cannot make.
  let parts = relPath.split('/')
  var cur = storeRoot
  for i, part in parts:
    cur = cur / part
    let shown = parts[0 .. i].join("/")
    if symlinkExists(cur):
      return (false, "", "the store checkout " & storeRoot & " has a link " &
        "at " & shown & "; a record is never written through a link; an " &
        "operator must inspect the store before anything is published")
    if i == parts.high:
      if fileExists(cur) or dirExists(cur):
        return (false, "", "the store checkout " & storeRoot & " already " &
          "has " & shown & ", which the store's tip does not; an operator " &
          "must inspect it before anything is published")
    elif not dirExists(cur):
      if fileExists(cur):
        return (false, "", "the store checkout " & storeRoot & " has " &
          shown & ", which is not a directory; an operator must inspect it " &
          "before anything is published")
      createDir(cur)
  (true, cur, "")

proc verifyStoreTip(trust: StoreTrust; identity: GitToolIdentity;
    storeRoot, tip: string): tuple[ok: bool; reason: string] =
  ## Before a commit on ``tip``, and before every replay onto a fetched tip:
  ## the store verifies up to ``tip``, or the publisher refuses (exit 2).
  case trust.kind
  of stkUnverified: (true, "")
  of stkRefuse, stkVerify: (false, trust.reason)

# ---- sibling publication (§9.1 evidence, data only) ----------------------------

type SiblingPublication = enum
  spPublished      ## a remote-tracking ref of the bound remote contains it
  spUnpublished    ## candidate-chosen: exit 2
  spForeignRemote  ## the pin's remote is no remote of the trusted checkout: 2
  spUnreachable    ## the trusted remote or checkout failed: exit 75

proc siblingGit(checkout: string; args: openArray[string]): seq[string] =
  ## A git argv for the TRUSTED checkout (from ``--sibling``): never a
  ## repository discovered inside it.
  result = @["-C", checkout, "-c", "safe.bareRepository=explicit"]
  result.add(args)

proc revisionPublishedOn(identity: GitToolIdentity; checkout, trustedUrl,
    revision: string):
    tuple[state: SiblingPublication; diagnostic: string] =
  ## Is ``revision`` a commit reachable from a remote-tracking ref of the
  ## remote of ``checkout`` whose URL is ``trustedUrl``? Local evidence first;
  ## then only that remote is fetched (with the trusted checkout's own
  ## refspec for it, no tags) and asked again.
  # `--local`: the checkout's own configuration only. Without it, git reads
  # a checkout it will not open (safe.directory, or no repository there) as
  # "outside any repository", answers from the host's configuration alone
  # and exits 1; with it, that is a fatal 128. Exit 1 then means only that
  # no key matched: no remotes. Any other failure (128: a configuration git
  # cannot parse, a checkout it will not open) is no answer, so it is
  # "cannot tell" (75), never "no remotes" (2).
  let urls = gitRunPlainQuery(identity, siblingGit(checkout,
    ["config", "--local", "--get-regexp", "^remote\\..*\\.url$"]))
  if urls.code notin [0, 1]:
    return (spUnreachable, "cannot list the remotes of " & checkout & ": " &
      urls.diagnostic)
  var remote = ""
  for line in urls.output.splitLines():
    let f = line.strip().split(' ', maxsplit = 1)
    if f.len != 2: continue
    let key = f[0]
    if not (key.startsWith("remote.") and key.endsWith(".url")): continue
    if sameRemoteUrl(f[1], trustedUrl):
      remote = key["remote.".len ..< key.len - ".url".len]
      break
  if remote.len == 0:
    return (spForeignRemote, "the pinned remote " &
      redactUrlUserinfo(trustedUrl) & " is no remote of " & checkout)
  let scope = "refs/remotes/" & remote & "/"
  proc ask(): tuple[ok, yes: bool] =
    let exists = gitRunPlain(identity, siblingGit(checkout,
      ["cat-file", "-e", "--end-of-options", revision & "^{commit}"]))
    if exists.code != 0: return (true, false)
    let refs = gitRunPlainQuery(identity, siblingGit(checkout,
      ["for-each-ref", "--contains=" & revision, "--format=%(refname)",
       "--", scope]))
    if refs.code != 0: return (false, false)
    (true, refs.output.strip().len > 0)
  let first = ask()
  if not first.ok:
    return (spUnreachable, "cannot ask " & checkout & " whether " & revision &
      " is published")
  if first.yes: return (spPublished, "")
  let fetched = gitRunPlain(identity, siblingGit(checkout,
    ["fetch", "--quiet", "--no-tags", "--end-of-options", remote]))
  if fetched.code != 0:
    return (spUnreachable, "fetching " & checkout & " failed: " &
      redactUrlUserinfo(fetched.output.strip().splitLines().join(" | ")))
  let second = ask()
  if not second.ok:
    return (spUnreachable, "cannot ask " & checkout & " whether " & revision &
      " is published")
  if second.yes: (spPublished, "") else: (spUnpublished, "")

type TrustedSibling = object
  urlPrefix, checkout, url: string

proc isSiblingName(s: string): bool =
  ## ``^[A-Za-z0-9._-]+$``
  s.len > 0 and s.allCharsInSet({'A'..'Z', 'a'..'z', '0'..'9', '.', '_', '-'})

proc parseSiblings(values: seq[string]):
    tuple[ok: bool; map: Table[string, TrustedSibling]; diagnostic: string] =
  ## ``<name>=<url-prefix>=<checkout>=<url>``, split at the first three
  ## ``=`` only (agreed with the queue spec): the name and the url-prefix
  ## match ``^[A-Za-z0-9._-]+$``; the checkout is absolute, normalised and
  ## ``=``-free; the URL is the remainder and may hold ``=``. Anything else
  ## refuses, the old three-field form included.
  for v in values:
    let parts = v.split('=', maxsplit = 3)
    if parts.len != 4 or parts[3].len == 0:
      return (false, initTable[string, TrustedSibling](), "--sibling " & v &
        " is not <name>=<url-prefix>=<checkout>=<url>")
    if not isSiblingName(parts[0]):
      return (false, initTable[string, TrustedSibling](), "--sibling " & v &
        ": the name does not match ^[A-Za-z0-9._-]+$")
    if not isSiblingName(parts[1]):
      return (false, initTable[string, TrustedSibling](), "--sibling " & v &
        ": the url-prefix does not match ^[A-Za-z0-9._-]+$")
    if parts[2].len == 0 or not parts[2].isAbsolute or
        os.normalizedPath(parts[2]) != parts[2] or
        (parts[2].len > 1 and parts[2].endsWith("/")):
      return (false, initTable[string, TrustedSibling](), "--sibling " & v &
        ": the checkout is not an absolute, normalised path")
    if parts[0] in result.map:
      return (false, initTable[string, TrustedSibling](), "--sibling " &
        parts[0] & " is given twice")
    result.map[parts[0]] = TrustedSibling(urlPrefix: parts[1],
      checkout: parts[2], url: parts[3])
  result.ok = true

# ---- the checks -------------------------------------------------------------------

proc checkHandoffAgainstArgs(h: LockHandoff; args: RecordsPublishArgs):
    tuple[ok: bool; diagnostic: string; bindings: seq[RecordBinding]] =
  ## Every §18.4 check that needs only the file and the arguments. The
  ## project and repo name come from the arguments, never from the file.
  if h.repo != args.repo:
    return (false, "the handoff names repo " & h.repo & ", not --repo " &
      args.repo, @[])
  if h.pushed.len != 1:
    return (false, "the handoff lists " & $h.pushed.len & " pushed updates; " &
      "exactly one is required", @[])
  let u = h.pushed[0]
  if u.refName != args.refName:
    return (false, "the handoff's pushed ref is " & u.refName & ", not --ref " &
      args.refName, @[])
  if u.oldSha != args.oldSha:
    return (false, "the handoff's pushed old is " & u.oldSha & ", not --old " &
      args.oldSha, @[])
  if u.newSha != args.sha:
    return (false, "the handoff's pushed new is " & u.newSha & ", not --sha " &
      args.sha, @[])
  if not sameRemoteUrl(h.remoteUrl, args.remoteUrl):
    return (false, "the handoff's remote_url is " &
      redactUrlUserinfo(h.remoteUrl) & ", not --remote-url " &
      redactUrlUserinfo(args.remoteUrl), @[])
  let dir = lockRepoSubtreeRelativePath(args.project, args.repoName)
  var allowed = initHashSet[string]()
  allowed.incl(args.sha)
  for r in args.revisions: allowed.incl(r)
  var seen = initHashSet[string]()
  var bindings: seq[RecordBinding]
  for rec in h.records:
    if not rec.path.startsWith(dir):
      return (false, "record " & rec.path & " is outside " & dir &
        " (the --project and --repo-name directory)", @[])
    var b: RecordBinding
    try:
      b = bindRecord(rec)
    except HandoffError as e:
      return (false, e.msg, @[])
    if b.project != args.project or b.repoName != args.repoName:
      return (false, "record " & rec.path & " is filed under another " &
        "project or repo name", @[])
    # The record's own [[repo]] path becomes the repository path the store
    # check expects. It is the candidate's choice, so a non-canonical one
    # ("lib-a/", "./lib-a", "a//b") is refused here, as a mismatch (2). Left
    # to the store check it was a failed verification, and the publisher
    # answered 75: the queue would retry the same file without end.
    var ownPath = ""
    try:
      for entry in readLockFromContent(rec.content, rec.path).repo:
        if entry.name == b.repoName: ownPath = entry.path
    except CatchableError as e:
      return (false, "record " & rec.path & " is not a lock record: " & e.msg,
        @[])
    if not canonicalRepoCoordinate(ownPath):
      return (false, "record " & rec.path & " gives " & args.repoName &
        " the non-canonical path '" & ownPath & "'", @[])
    # The pair (remote name, repo name): names, byte for byte.
    if b.ownRemote != args.repo:
      return (false, "record " & rec.path & " files " & args.repoName &
        " under remote '" & b.ownRemote & "', not --repo '" & args.repo &
        "'", @[])
    if b.revision notin allowed:
      return (false, "record " & rec.path & " is for revision " & b.revision &
        ", which is neither --sha nor a listed --revision", @[])
    if b.revision in seen:
      return (false, "two records are for revision " & b.revision, @[])
    seen.incl(b.revision)
    bindings.add(b)
  if args.sha notin seen:
    return (false, "the handoff has no record for the pushed tip " & args.sha,
      @[])
  for r in args.revisions:
    if r notin seen:
      return (false, "the handoff has no record for --revision " & r, @[])
  (true, "", bindings)

proc checkPublishArgs(args: RecordsPublishArgs): string =
  if args.file.len == 0: return "the handoff file is required"
  for (name, value) in [("--repo", args.repo), ("--project", args.project),
      ("--repo-name", args.repoName), ("--ref", args.refName),
      ("--remote-url", args.remoteUrl), ("--file-owner", args.fileOwner),
      ("--file-group", args.fileGroup), ("--file-mode", args.fileMode)]:
    if value.len == 0: return name & " is required"
  # Names from the deployment record, compared byte for byte.
  for (name, value) in [("--repo", args.repo), ("--project", args.project),
      ("--repo-name", args.repoName)]:
    if not isSiblingName(value):
      return name & " '" & value & "' does not match ^[A-Za-z0-9._-]+$"
  for (name, value) in [("--project", args.project),
      ("--repo-name", args.repoName)]:
    if value == "." or value == "..":
      return name & " is '" & value & "', which is not a path component"
  if not isFullSha(args.sha): return "--sha is not a full lower-case sha"
  if not isFullSha(args.oldSha): return "--old is not a full lower-case sha"
  for r in args.revisions:
    if not isFullSha(r): return "--revision " & r & " is not a full sha"
    if r == args.sha: return "--revision " & r & " is the tip (--sha)"
  if not args.refName.startsWith("refs/"):
    return "--ref is not a full ref name"
  if not isLockPathName(args.project) or not isCanonicalRepoName(args.repoName):
    return "--project or --repo-name is not a valid lock path name"
  if args.store.len == 0: return "--store is required"
  if not args.store.isAbsolute: return "--store is not an absolute path"
  ""

# ---- the publisher -------------------------------------------------------------------

proc executeRecordsPublish*(args: RecordsPublishArgs): RecordsPublishVerdict =
  let argProblem = checkPublishArgs(args)
  if argProblem.len > 0: return refusedVerdict(argProblem)

  # 1. The file: one descriptor, every check on it, then the schema.
  var handoff: LockHandoff
  try:
    let want = HandoffFileExpectation(uid: lookupUid(args.fileOwner),
      gid: lookupGid(args.fileGroup), mode: parseFileMode(args.fileMode),
      limit: HandoffMaxBytes)
    handoff = decodeHandoff(readHandoffBytes(args.file, want))
  except HandoffError as e:
    return refusedVerdict(e.msg)

  # 2. The file against the update the queue gated.
  let bound = checkHandoffAgainstArgs(handoff, args)
  if not bound.ok: return refusedVerdict(bound.diagnostic)

  let siblings = parseSiblings(args.siblings)
  if not siblings.ok: return refusedVerdict(siblings.diagnostic)
  let identity = ensureGitToolResolvable(tpmPathOnly, getEnv("PATH"))

  # 3. Every sibling a record pins is named by --sibling, and its revision is
  #    published on the remote of that trusted checkout whose URL the pin
  #    names. Nothing the record says locates a checkout. What the candidate
  #    chose is exit 2; only the trusted remote's own failure is 75.
  var asked = initHashSet[string]()
  for b in bound.bindings:
    for pin in b.pins:
      # Before any use: the revision is a SHA-1 object name and nothing else
      # (bindRecord checked it; checked again where it is used).
      if not isSha1Hex(pin.revision):
        return refusedVerdict("record pins " & pin.name & " at a revision " &
          "that is not a full lower-case sha")
      let key = pin.name & "\0" & pin.remote & "\0" & pin.revision
      if key in asked: continue
      asked.incl(key)
      if pin.name notin siblings.map:
        return refusedVerdict("record pins " & pin.name & ", which is not " &
          "a sibling named by --sibling")
      let trusted = siblings.map[pin.name]
      # The same pair: the pin's remote name is the --sibling's url-prefix.
      if pin.remote != trusted.urlPrefix:
        return refusedVerdict("record pins " & pin.name & " under remote '" &
          pin.remote & "', not under its --sibling url-prefix '" &
          trusted.urlPrefix & "'")
      let checkout = trusted.checkout
      if not dirExists(checkout):
        return retryVerdict("the sibling checkout " & checkout & " (" &
          pin.name & ") is missing")
      let pub = revisionPublishedOn(identity, checkout, trusted.url,
        pin.revision)
      case pub.state
      of spPublished: discard
      of spUnpublished:
        return refusedVerdict("record pins " & pin.name & " at " &
          pin.revision & ", which is not a commit published on its remote")
      of spForeignRemote:
        return refusedVerdict("record pins " & pin.name & ": " &
          pub.diagnostic)
      of spUnreachable:
        return retryVerdict(pub.diagnostic)

  # 4. The store (--store), and how far this host trusts it.
  let storeRoot = args.store
  if not dirExists(storeRoot):
    return retryVerdict("the record store checkout " & storeRoot &
      " is missing")
  let storeUrlRes = gitRunPlainQuery(identity, ["-C", storeRoot, "-c",
    "safe.bareRepository=explicit", "ls-remote", "--get-url"])
  let storeUrl = storeUrlRes.output.strip()
  let trust = recordStoreTrustFor(storeUrl)
  var verdict = RecordsPublishVerdict()
  if trust.kind == stkRefuse: return refusedVerdict(trust.reason)
  if trust.kind == stkUnverified: verdict.warnings.add(trust.reason)

  let upstream = resolveLockUpstream(identity, storeRoot)
  if not upstream.ok: return retryVerdict(upstream.diagnostic)
  let fetched = fetchImmutableLockTip(identity, storeRoot, upstream.target)
  if not fetched.ok: return retryVerdict(fetched.diagnostic)
  let tipCheck = verifyStoreTip(trust, identity, storeRoot, fetched.oid)
  if not tipCheck.ok: return refusedVerdict(tipCheck.reason)

  # 5. Identical records already published are success; a different one at
  #    the same key is refused (immutability). Identical means the same
  #    path-to-revision map of the `[[repo]]` entries, as the ordinary lock
  #    writer compares (§18.4): `created_at` is the time of each run, so a
  #    second verify-only run over a published commit differs in bytes only.
  var pending: seq[HandoffRecord]
  var expected: seq[ExpectedLockRecord]
  for i, rec in handoff.records:
    let at = verifiedRecordAt(trust, identity, storeRoot, fetched.oid, rec.path)
    if not at.ok:
      return (if at.present: refusedVerdict(at.diagnostic)
              else: retryVerdict(at.diagnostic))
    if at.present:
      let existing = shasFromBody(at.content)
      if existing.len > 0 and existing == shasFromBody(rec.content): continue
      return refusedVerdict("a different record is already published at " &
        rec.path & " (records are immutable)")
    pending.add(rec)
    let b = bound.bindings[i]
    var ownPath = ""
    let lock = readLockFromContent(rec.content, rec.path)
    for entry in lock.repo:
      if entry.name == b.repoName: ownPath = entry.path
    expected.add(ExpectedLockRecord(project: b.project, repoName: b.repoName,
      repoPath: ownPath, oid: b.revision, relPath: rec.path))
  if pending.len == 0:
    verdict.code = RecordsPublishExitOk
    verdict.message = "already published identically: " &
      $handoff.records.len & " record(s) at " & upstream.target.display
    return verdict

  # 6. The checkout as found: HEAD at the fetched tip or behind it, and
  #    nothing else changed. Leftover state is never published by this call.
  let foundHead = gitRunPlainQuery(identity, ["-C", storeRoot, "rev-parse",
    "--verify", "HEAD^{commit}"])
  if foundHead.code != 0:
    return retryVerdict("cannot read the store checkout's HEAD")
  let found = foundHead.output.strip()
  if found != fetched.oid and gitRunPlain(identity, ["-C", storeRoot,
      "merge-base", "--is-ancestor", found, fetched.oid]).code != 0:
    return refusedVerdict("the store checkout " & storeRoot & " is at " &
      found & ", which is not the fetched tip " & fetched.oid & " or behind " &
      "it; an operator must inspect it before anything is published")
  let dirty = gitRunPlainQuery(identity, ["-C", storeRoot, "status",
    "--porcelain", "--untracked-files=all"])
  if dirty.code != 0:
    return retryVerdict("cannot read the store checkout's status")
  if dirty.output.strip().len > 0:
    return refusedVerdict("the store checkout " & storeRoot & " has " &
      "changes of its own; an operator must inspect it before anything is " &
      "published")

  # 7. Stage exactly the handoff's records, never any other.
  var written: seq[string]
  proc restore(v: RecordsPublishVerdict): RecordsPublishVerdict =
    ## Any exit other than 0 leaves the checkout as it was found.
    discard gitRunPlain(identity, ["-C", storeRoot, "reset", "--quiet",
      "--hard", found])
    for abs in written:
      try: removeFile(abs)
      except CatchableError: discard
    v
  for rec in pending:
    var target: tuple[ok: bool; abs: string; reason: string]
    try:
      target = recordWriteTarget(storeRoot, rec.path)
      if target.ok: writeFile(target.abs, rec.content)
    except CatchableError as e:
      return restore(retryVerdict("cannot write " & rec.path & ": " & e.msg))
    if not target.ok: return restore(refusedVerdict(target.reason))
    written.add(target.abs)

  let guard: LockTipGuard = proc (oid: string): tuple[ok: bool; reason: string] =
    verifyStoreTip(trust, identity, storeRoot, oid)
  var published: LockPublishResult
  try:
    published = publishWorkspaceLock(identity, storeRoot,
      exactExpected = expected, tipGuard = guard)
  except CatchableError as e:
    return restore(retryVerdict("publication failed: " & e.msg))
  case published.outcome
  of lpoPublished, lpoNothingToPublish:
    verdict.code = RecordsPublishExitOk
    verdict.message = published.diagnostic
    verdict
  else:
    verdict.code =
      if published.refused: RecordsPublishExitRefused
      else: RecordsPublishExitRetry
    verdict.message = published.diagnostic
    restore(verdict)

proc runRecordsPublishCommand*(args: RecordsPublishArgs): int =
  var v: RecordsPublishVerdict
  try:
    v = executeRecordsPublish(args)
  except CatchableError as e:
    # An unexpected failure is not a verdict on the file: retry.
    v = retryVerdict("unexpected error: " & e.msg)
  except Defect as e:
    # A defect on hostile input is a refusal, never an unmapped exit code.
    v = refusedVerdict("internal error on this input: " & e.msg)
  for w in v.warnings:
    stderr.writeLine("repro records publish: warning: " & w)
  case v.code
  of RecordsPublishExitOk:
    echo "repro records publish: OK (" & v.message & ")"
  of RecordsPublishExitRefused:
    stderr.writeLine("repro records publish: REFUSED (exit 2, do not " &
      "retry): " & v.message)
  else:
    stderr.writeLine("repro records publish: TEMPORARY (exit 75, retry): " &
      v.message)
  v.code
