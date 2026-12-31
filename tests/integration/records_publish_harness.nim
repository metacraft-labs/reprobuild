## Shared fixture for the ``repro records publish`` integration tests
## (Unified-Locking-And-Hooks.md §18.4, §18.6).
##
## A workspace with a trigger repo ``lib-a`` and a sibling ``lib-b``, each with
## a bare origin, and a record store: a bare upstream plus its checkout at
## ``<workspace>/.repro/records``, declared by ``repro-workspace.toml``. No
## mocks: the real ``repro`` binary, real ``git``, local bare repositories.
##
## The handoff is written by the test (as a hostile gate user could), in the
## caller's copy form: owned by the test user, its primary group, mode 0600.

import std/[os, osproc, posix, strutils, tempfiles]
import repro_test_support
import repro_cli_support/lock_handoff

export lock_handoff, fileUrl

proc q*(value: string): string = quoteShell(value)

proc run*(command: string; cwd = ""): tuple[code: int; output: string] =
  let res = execCmdEx(command, workingDir = cwd)
  (code: res.exitCode, output: res.output)

proc must*(command: string; cwd = ""): string =
  let res = run(command, cwd)
  if res.code != 0:
    raise newException(OSError, "command failed: " & command & "\nexit=" &
      $res.code & "\n" & res.output)
  res.output

proc repoRoot(): string = currentSourcePath().parentDir.parentDir.parentDir

proc reproBinary*(): string =
  requireBinary(repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt),
    "reprobuild.apps.repro")

type
  PublishFixture* = object
    scratch*: string
    repro*: string
    git*: string
    workspace*: string
    storeBare*: string
    storeCheckout*: string
    libAOrigin*: string
    libBOrigin*: string
    tip*: string          ## lib-a's pushed tip
    base*: string         ## lib-a's commit before it (--old)
    merges*: seq[string]  ## first-parent commits below the tip, oldest first
    libBSha*: string      ## a published lib-b commit
    owner*: string
    group*: string

proc configureUser(git, repo: string) =
  discard must(q(git) & " -C " & q(repo) &
    " config user.email tester@example.invalid")
  discard must(q(git) & " -C " & q(repo) & " config user.name Tester")

proc commitFile(git, repo, name, text, msg: string): string =
  writeFile(repo / name, text)
  discard must(q(git) & " -C " & q(repo) & " add " & q(name))
  discard must(q(git) & " -C " & q(repo) & " commit -q -m " & q(msg))
  must(q(git) & " -C " & q(repo) & " rev-parse HEAD").strip()

proc userAndGroup(): tuple[user, group: string] =
  let pw = getpwuid(getuid())
  let gr = getgrgid(getgid())
  ($pw.pw_name, $gr.gr_name)

const RepoIdentity* = "example-org"
  ## The pushed repo's url-prefix name (``--repo``), as a real lock record
  ## carries it: an org-scoped name, which lib-b shares.
const LibBPrefix* = "example-org"
  ## lib-b's url-prefix name: the ``remote`` a record pins lib-b under, and
  ## the url-prefix field of its ``--sibling``.

var libBRemote* = ""
  ## lib-b's origin URL in the current fixture: the URL of its ``--sibling``,
  ## which the trusted checkout has as ``origin``.

proc setupPublishFixture*(slug: string; mergesBelowTip = 0): PublishFixture =
  result.git = findExe("git")
  result.repro = reproBinary()
  result.scratch = createTempDir("repro-records-publish-" & slug & "-", "")
  (result.owner, result.group) = userAndGroup()
  let git = result.git
  let ws = result.scratch / "workspace"
  createDir(ws)
  result.workspace = ws

  for name in ["lib-a", "lib-b"]:
    let origin = result.scratch / ("origin-" & name & ".git")
    discard must(q(git) & " init -q --bare -b main " & q(origin))
    discard must(q(git) & " init -q -b main " & q(ws / name))
    configureUser(git, ws / name)
    discard commitFile(git, ws / name, "README.md", name & "\n", "seed")
    discard must(q(git) & " -C " & q(ws / name) & " remote add origin " &
      q(fileUrl(origin)))
    discard must(q(git) & " -C " & q(ws / name) & " push -q -u origin main")
    if name == "lib-a": result.libAOrigin = origin
    else: result.libBOrigin = origin
  result.libBSha = must(q(git) & " -C " & q(ws / "lib-b") &
    " rev-parse HEAD").strip()
  libBRemote = fileUrl(result.libBOrigin)

  let a = ws / "lib-a"
  result.base = must(q(git) & " -C " & q(a) & " rev-parse HEAD").strip()
  for i in 0 ..< mergesBelowTip:
    result.merges.add(commitFile(git, a, "m" & $i & ".txt", $i, "merge " & $i))
  result.tip = commitFile(git, a, "tip.txt", "tip", "tip")
  discard must(q(git) & " -C " & q(a) & " push -q origin main")

  result.storeBare = result.scratch / "store.git"
  discard must(q(git) & " init -q --bare -b main " & q(result.storeBare))
  let seed = result.scratch / "store-seed"
  discard must(q(git) & " init -q -b main " & q(seed))
  configureUser(git, seed)
  discard commitFile(git, seed, "README.md", "store\n", "seed store")
  discard must(q(git) & " -C " & q(seed) & " push -q " &
    q(fileUrl(result.storeBare)) & " main")
  result.storeCheckout = ws / ".repro" / "records"
  createDir(ws / ".repro")
  discard must(q(git) & " clone -q " & q(fileUrl(result.storeBare)) & " " &
    q(result.storeCheckout))
  configureUser(git, result.storeCheckout)
  writeFile(ws / "repro-workspace.toml",
    "schema = \"reprobuild.workspace.settings.v1\"\n\n[records]\n" &
    "url = \"" & fileUrl(result.storeBare) & "\"\nbranch = \"main\"\n")

proc recordToml*(project, repo, sha, siblingSha: string;
                 ownRemote = RepoIdentity; siblingName = "lib-b";
                 siblingPath = "lib-b"; siblingRemote = ""): string =
  let sr = if siblingRemote.len > 0: siblingRemote else: LibBPrefix
  "schema = \"reprobuild.workspace.lock.v1\"\n\n[lock]\n" &
  "project = \"" & project & "\"\ncreated_at = \"2026-12-19T00:00:00Z\"\n\n" &
  "[[repo]]\nname = \"" & repo & "\"\npath = \"" & repo &
  "\"\nremote = \"" & ownRemote & "\"\nrevision = \"" & sha & "\"\n\n" &
  "[[repo]]\nname = \"" & siblingName & "\"\npath = \"" & siblingPath &
  "\"\nremote = \"" & sr & "\"\n" &
  "revision = \"" & siblingSha & "\"\n"

proc rawRecordToml*(project: string;
    entries: openArray[tuple[name, path, remote, revision: string]]): string =
  ## A lock record with exactly the given ``[[repo]]`` entries.
  result = "schema = \"reprobuild.workspace.lock.v1\"\n\n[lock]\n" &
    "project = \"" & project & "\"\ncreated_at = \"2026-12-19T00:00:00Z\"\n"
  for e in entries:
    result.add("\n[[repo]]\nname = \"" & e.name & "\"\npath = \"" & e.path &
      "\"\nremote = \"" & e.remote & "\"\nrevision = \"" & e.revision &
      "\"\n")

proc recordPath*(project, repo, sha: string): string =
  "locks/" & project & "/" & repo & "/" & sha & ".toml"

proc goodHandoff*(fx: PublishFixture): LockHandoff =
  result = LockHandoff(repo: RepoIdentity,
    remoteUrl: fileUrl(fx.libAOrigin),
    pushed: @[HandoffPushed(refName: "refs/heads/main", oldSha: fx.base,
      newSha: fx.tip)],
    producer: HandoffProducer(tool: "repro", revision: "test",
      mode: "verify-only"))
  for sha in fx.merges & @[fx.tip]:
    result.records.add(newHandoffRecord(recordPath("lib-a", "lib-a", sha),
      recordToml("lib-a", "lib-a", sha, fx.libBSha)))

proc writeCopy*(fx: PublishFixture; name, text: string; mode = 0o600): string =
  ## The caller's copy of a handoff (§18.7 step 4).
  result = fx.scratch / name
  if fileExists(result): removeFile(result)
  writeFile(result, text)
  discard chmod(result.cstring, mode.Mode)

type PublishCall* = object
  file*, repo*, project*, repoName*, sha*, refName*, old*, remoteUrl*: string
  revisions*: seq[string]
  owner*, group*, mode*: string
  siblings*: seq[string]   ## ``--sibling <name>=<url-prefix>=<checkout>=<url>``

proc defaultCall*(fx: PublishFixture; file: string): PublishCall =
  PublishCall(file: file, repo: RepoIdentity,
    project: "lib-a", repoName: "lib-a", sha: fx.tip,
    refName: "refs/heads/main", old: fx.base,
    remoteUrl: fileUrl(fx.libAOrigin), revisions: fx.merges,
    owner: fx.owner, group: fx.group, mode: "0600",
    siblings: @["lib-b=" & LibBPrefix & "=" & (fx.workspace / "lib-b") & "=" &
      libBRemote])

proc publish*(fx: PublishFixture; c: PublishCall;
              extraEnv = ""): tuple[code: int; output: string] =
  var cmd = extraEnv & " " & q(fx.repro) & " records publish " & q(c.file) &
    " --repo " & q(c.repo) & " --project " & q(c.project) &
    " --repo-name " & q(c.repoName) & " --sha " & q(c.sha) &
    " --ref " & q(c.refName) & " --old " & q(c.old) &
    " --remote-url " & q(c.remoteUrl) & " --file-owner " & q(c.owner) &
    " --file-group " & q(c.group) & " --file-mode " & q(c.mode) &
    " --store " & q(fx.storeCheckout)
  for s in c.siblings: cmd.add(" --sibling " & q(s))
  for r in c.revisions: cmd.add(" --revision " & q(r))
  run(cmd, fx.workspace)

proc storeCommitCount*(fx: PublishFixture): int =
  must(q(fx.git) & " -C " & q(fx.storeBare) &
    " rev-list --count refs/heads/main").strip().parseInt()

proc storeHas*(fx: PublishFixture; relPath: string): bool =
  run(q(fx.git) & " -C " & q(fx.storeBare) & " cat-file -e refs/heads/main:" &
    q(relPath)).code == 0

proc storeBlob*(fx: PublishFixture; relPath: string): string =
  must(q(fx.git) & " -C " & q(fx.storeBare) & " show refs/heads/main:" &
    q(relPath))

# The reason every no-trust-file case gives when it is skipped.
const TrustFileSkipReason* = "this host has a record-store trust file " &
  "(/etc/reprobuild/record-store-trust.toml); these cases assert the " &
  "behaviour of a host without one"

proc hostHasTrustFile*(): bool =
  ## These tests assert the no-trust-file behaviour; a host with the file
  ## runs the verified-store tests instead.
  var st: Stat
  lstat("/etc/reprobuild/record-store-trust.toml".cstring, st) == 0 or
    errno != ENOENT
