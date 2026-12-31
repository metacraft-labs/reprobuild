## Shared fixture for the verify-only pre-push tests
## (Unified-Locking-And-Hooks.md §18.2, §18.3, §18.6).
##
## A real manifest workspace: ``projects/app.toml`` and ``repos/*.toml`` at the
## root, two git repositories ``app`` and ``lib-b`` each cloned from its own
## bare origin, and a record store, a bare upstream plus its checkout at
## ``.repro/records``, declared by ``repro-workspace.toml``. ``app`` has a
## published base commit and unpublished commits above it, which the tests
## push or verify.
##
## The pre-push is the real ``repro hooks dispatch pre-push --protocol=2``,
## called as a runner calls it: ``--verify-only=<path>`` before ``--``, the
## ref lines in ``--refs-file``. No mocks.

import std/[algorithm, os, osproc, posix, strutils, tempfiles, times]
import repro_test_support
import repro_cli_support/lock_handoff
from repro_workspace_manifests/workspace_branch import writeWorkspaceBranch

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

proc sourceRoot(): string = currentSourcePath().parentDir.parentDir.parentDir

proc reproBinary*(): string =
  requireBinary(sourceRoot() / "build" / "bin" / addFileExt("repro", ExeExt),
    "reprobuild.apps.repro")

const ZeroOid* = "0000000000000000000000000000000000000000"

type
  VerifyFixture* = object
    scratch*, ws*, app*, libB*: string
    appOrigin*, libBOrigin*, storeBare*, storeCheckout*: string
    git*, repro*: string
    base*: string          ## app's published commit
    exchange*: string      ## a private directory for handoff files

proc g*(fx: VerifyFixture; repo, args: string): string =
  must(q(fx.git) & " -C " & q(repo) & " " & args)

proc headOf*(fx: VerifyFixture; repo: string): string =
  fx.g(repo, "rev-parse HEAD").strip()

proc configure(fx: VerifyFixture; repo: string) =
  discard fx.g(repo, "config user.email tester@example.invalid")
  discard fx.g(repo, "config user.name Tester")
  discard fx.g(repo, "config commit.gpgsign false")

proc commitIn*(fx: VerifyFixture; repo, name, text: string;
               msg = "change"): string =
  writeFile(repo / name, text)
  discard fx.g(repo, "add " & q(name))
  discard fx.g(repo, "commit -q -m " & q(msg))
  fx.headOf(repo)

proc fragment(name: string): string =
  "schema = \"reprobuild.workspace.repo.v2\"\n\n[repo]\n" &
    "name = \"" & name & "\"\npath = \"" & name & "\"\n" &
    "remote = \"" & name & "-origin\"\nmainline = \"main\"\n"

proc setupVerifyFixture*(slug: string): VerifyFixture =
  result.git = findExe("git")
  result.repro = reproBinary()
  # No "verify-only" in the path: tests assert that word is absent from the
  # ordinary pre-push's output, and that output prints the lock's path.
  result.scratch = createTempDir("repro-vonly-" & slug & "-", "")
  result.ws = result.scratch / "workspace"
  createDir(result.ws)
  for name in ["app", "lib-b"]:
    let origin = result.scratch / ("origin-" & name & ".git")
    discard must(q(result.git) & " init -q --bare -b main " & q(origin))
    discard must(q(result.git) & " clone -q " & q(fileUrl(origin)) & " " &
      q(result.ws / name))
    result.configure(result.ws / name)
    discard result.commitIn(result.ws / name, "README.md", name & "\n", "seed")
    discard result.g(result.ws / name, "push -q origin main")
    if name == "app": result.appOrigin = origin
    else: result.libBOrigin = origin
  result.app = result.ws / "app"
  result.libB = result.ws / "lib-b"
  result.base = result.headOf(result.app)
  createDir(result.ws / "projects")
  createDir(result.ws / "repos")
  writeFile(result.ws / "projects" / "app.toml",
    "schema = \"reprobuild.workspace.project.v1\"\n\n" &
    "[project]\nname = \"app\"\n\n" &
    "[[remote]]\nname = \"app-origin\"\nfetch = \"" &
      fileUrl(result.appOrigin) & "\"\n\n" &
    "[[remote]]\nname = \"lib-b-origin\"\nfetch = \"" &
      fileUrl(result.libBOrigin) & "\"\n\n" &
    "includes = [\"repos/app.toml\", \"repos/lib-b.toml\"]\n")
  for name in ["app", "lib-b"]:
    writeFile(result.ws / "repos" / (name & ".toml"), fragment(name))
  writeWorkspaceBranch(result.ws, project = "app", branch = "main")

  result.storeBare = result.scratch / "store.git"
  discard must(q(result.git) & " init -q --bare -b main " & q(result.storeBare))
  let seed = result.scratch / "store-seed"
  discard must(q(result.git) & " init -q -b main " & q(seed))
  result.configure(seed)
  discard result.commitIn(seed, "README.md", "store\n", "seed store")
  discard result.g(seed, "push -q " & q(fileUrl(result.storeBare)) & " main")
  result.storeCheckout = result.ws / ".repro" / "records"
  createDir(result.ws / ".repro")
  discard must(q(result.git) & " clone -q " & q(fileUrl(result.storeBare)) &
    " " & q(result.storeCheckout))
  result.configure(result.storeCheckout)
  # Publication on, as on the landing queue: the ordinary pre-push then
  # publishes the record (§18.1; Workspace-Manifests.md "publish_locks"),
  # so "verify-only publishes nothing" is a real difference, not the default.
  writeFile(result.ws / "repro-workspace.toml",
    "schema = \"reprobuild.workspace.settings.v1\"\n\n[records]\n" &
    "url = \"" & fileUrl(result.storeBare) & "\"\nbranch = \"main\"\n" &
    "publish_locks = true\n")

  result.exchange = result.scratch / "exchange"
  createDir(result.exchange)
  discard chmod(result.exchange.cstring, 0o700.Mode)

proc refsLine*(newSha, oldSha: string; refName = "refs/heads/main"): string =
  refName & " " & newSha & " " & refName & " " & oldSha & "\n"

proc writeRefs*(fx: VerifyFixture; lines: string): string =
  result = fx.scratch / ("refs-" & $epochTime().int64 & "-" &
    $lines.len & ".txt")
  writeFile(result, lines)

type DispatchCall* = object
  verifyOnly*: seq[string]      ## each one ``--verify-only=<value>``
  spaceForm*: bool              ## spell them ``--verify-only <value>``
  afterSeparator*: seq[string]  ## extra words after ``--`` (before remote)
  refsFile*: string
  env*: string                  ## ``NAME=value ...`` prefix
  remoteName*: string
  remoteUrl*: string

proc dispatch*(fx: VerifyFixture; c: DispatchCall;
               repo = ""): tuple[code: int; output: string] =
  let root = if repo.len > 0: repo else: fx.app
  var cmd = c.env & " " & q(fx.repro) &
    " hooks dispatch pre-push --protocol=2"
  for v in c.verifyOnly:
    cmd.add((if c.spaceForm: " --verify-only " else: " --verify-only=") & q(v))
  cmd.add(" --repo-root " & q(root) & " --refs-file " & q(c.refsFile) & " --")
  for w in c.afterSeparator: cmd.add(" " & q(w))
  cmd.add(" " & q(if c.remoteName.len > 0: c.remoteName else: "origin"))
  cmd.add(" " & q(if c.remoteUrl.len > 0: c.remoteUrl
    else: fileUrl(fx.appOrigin)))
  run(cmd, root)

proc verifyOnly*(fx: VerifyFixture; handoff, refsFile: string;
                 env = ""): tuple[code: int; output: string] =
  fx.dispatch(DispatchCall(verifyOnly: @[handoff], refsFile: refsFile,
    env: env))

var handoffCounter = 0

proc handoffPath*(fx: VerifyFixture; label = "handoff"): string =
  ## A fresh ``<exchange>/handoff/<attempt id>.json`` (the shape agreed with
  ## the queue), one per call. ``label`` is only a name for the reader.
  inc handoffCounter
  let dir = fx.exchange / "handoff"
  createDir(dir)
  let id = toHex(handoffCounter.int64, 16).toLowerAscii & repeat('0', 24) &
    "-" & toHex(getpid().int64, 16).toLowerAscii & repeat('0', 16)
  dir / (id & ".json")

proc readHandoff*(path: string): LockHandoff =
  decodeHandoff(readFile(path))

proc storeCommitCount*(fx: VerifyFixture): int =
  must(q(fx.git) & " -C " & q(fx.storeBare) &
    " rev-list --count refs/heads/main").strip().parseInt()

proc originTip*(fx: VerifyFixture): string =
  must(q(fx.git) & " -C " & q(fx.appOrigin) & " rev-parse refs/heads/main").strip()

proc recordRel*(sha: string; repo = "app"; project = "app"): string =
  "locks/" & project & "/" & repo & "/" & sha & ".toml"

proc snapshot*(root: string): seq[string] =
  ## Every path under ``root`` with its type, size and mtime, sorted. Nothing
  ## is left out: verify-only fetches nothing, so no ``.git`` (objects,
  ## ``FETCH_HEAD``, refs, index) changes either (§18.2).
  for path in walkDirRec(root, yieldFilter = {pcFile, pcLinkToFile, pcDir,
      pcLinkToDir}, relative = true, checkDir = true):
    var st: Stat
    if lstat((root / path).cstring, st) != 0:
      result.add(path & " <vanished>")
      continue
    result.add(path & " " & $st.st_mode.int & " " & $st.st_size.int & " " &
      $st.st_mtim.tv_sec.int64 & "." & $st.st_mtim.tv_nsec.int64)
  result.sort()

proc fileMode*(path: string): int =
  var st: Stat
  doAssert lstat(path.cstring, st) == 0
  st.st_mode.int and 0o7777

proc exists*(path: string): bool =
  var st: Stat
  lstat(path.cstring, st) == 0
