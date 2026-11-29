## A managed hook resolves the ``repro`` its WORKSPACE'S ORG PIN names before
## the build that installed it and before ``PATH``; only an explicit
## ``REPROBUILD_REPRO`` outranks it. When the pinned build writes a different
## body (a pin bump), the hook has that build re-author the repository's hooks
## and runs as the body it wrote, instead of refusing.
##
## The contract is the hooks command's specification, section "Org-pin
## resolution": a workspace declares
##
##   [extensions]
##   repro_pin = { flake_input = "<root input>", file = "<pin file>" }
##
## in its settings file, and the body reads the pinned build from a per-user
## cache entry named by the git blob id of the workspace root's ``flake.lock``.
## A missing entry is resolved with one Nix evaluation of the locked pin file.
##
## Why it matters. Before the step, a hook resolved the build that installed
## it, else ``PATH``. Every pin bump therefore left every hook bound to the old
## build until somebody re-anchored each workspace by hand, and a host's
## ``PATH`` moved only when its home configuration was switched.
##
## Arms:
##
##   (A) In a workspace that declares a pin, the body carries the lock, input
##       and file it reads.
##   (B) With the cache entry present, a ``git commit`` is serviced by the
##       pinned build: neither the installing build (now a refusing stub) nor
##       the ``repro`` first on ``PATH`` (a refusing stub) is asked.
##   (C) A body demanding a token the pinned build does not generate (what a
##       pin bump leaves behind) is re-anchored by the pinned build during the
##       hook, which then runs as the new body: the commit is serviced, the
##       body demands the pinned build's token again, and no refusal is
##       printed.
##   (D) ``REPROBUILD_REPRO`` still outranks the org pin, and an explicit
##       choice is never re-anchored over.
##   (E) A relocked ``flake.lock`` (the pin moved) names a new cache entry.
##       When it cannot be resolved -- here a lock without the declared input,
##       evaluated by the real ``nix`` -- the hook says so, records the
##       failure, falls back to the next step, and a body demanding a foreign
##       token is then refused rather than re-anchored (the fallback build is
##       not the authority). A second fire within ten minutes does not
##       evaluate again.
##   (F) A malformed declaration makes ``hooks ensure`` fail, naming the key.
##   (G) Plain ``hooks ensure``, without ``--re-anchor``: a build that is not
##       the pin refuses a foreign body (``refused-foreign-contract``), and the
##       pinned build re-authors it. (Run between (D) and (E).)
##   (H) A hook firing in the WORKSPACE ROOT's own repository re-anchors that
##       repository alone: a participating sibling's foreign body stays
##       byte-identical. (The adoption passes ``--single-repo``; a bare
##       workspace-root path would sweep every participating repo.)
##   (I) In a sha256-format repository the hook and the in-process mirror
##       name the same cache entry: the commit is serviced by the pinned build
##       and plain ``ensure`` by the pinned build re-authors a foreign body,
##       and neither asks ``nix`` (a logging stub) for anything.
##   (J) ``hooks ensure`` honours and writes the body's ten-minute
##       ``.unresolved`` backoff: a pin that does not resolve is evaluated
##       once (a logging ``nix`` stub that fails), the marker is written, and
##       neither a second ``ensure`` nor a hook fire evaluates it again.
##   (K) ``pre-push``: the adoption and the self-re-exec happen inside a real
##       ``git push``, and the refs line git wrote on stdin reaches the
##       re-executed run's dispatch byte for byte.
##
## STUBS, justified as in the installing-build suite: the refusing ``repro``
## stubs stand for OTHER builds (on ``PATH``, or an installing build that is
## not the pin), which cannot be produced hermetically. Each answers the
## handshake with exit 3, as a real sibling build does, and logs that it was
## asked. The cache entry is laid out as the Nix out-link the body creates (a
## symlink to a build directory holding ``bin/repro`` and its engine), but
## points at a COPY of the real build under test rather than a store path:
## building the pinned package inside a test is neither hermetic nor quick.
## Git, the hooks, the installing build and the pinned build are real, and so
## is ``nix`` in (E) when the host has it.
##
## Hermetic: one ``createTempDir``, ``XDG_CACHE_HOME`` inside it, local bare
## repositories only, no network (the lock in (E) fails before any fetch).
## Skip rules: ``git`` missing on PATH; non-POSIX hosts (the hooks are shell);
## (E)'s ``nix`` half when ``nix`` is missing; (I) when ``git`` cannot create
## a sha256 repository. (I) and (J) put a logging ``nix`` stub first on
## ``PATH``, so they never reach a real ``nix``.

from repro_core/process_streams import drainStream
import std/[algorithm, os, osproc, streams, strtabs, strutils, tempfiles,
  unittest]
from std/sha1 import secureHash, `$`
import repro_core/process_env

import repro_core/cli_images
import repro_test_support
import repro_test_support/process_fixtures
import repro_test_support/reasoned_skip

proc q(value: string): string = quoteShellPosix(value)

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

proc reproBinary(): string =
  requireBinary(repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt),
    "reprobuild.apps.repro")

proc engineBinary(): string =
  requireBinary(repoRoot() / "build" / "bin" / reprobuildEngineExeName(),
    "reprobuild.apps.repro")

const contractFlag = "--hook-contract="
const pinInput = "metacraft-github-actions"
const pinFile = "pins/reprobuild.json"

proc pathWithoutAnyRepro(): string =
  ## The inherited PATH with every ``repro`` and ``reprobuild`` taken out of
  ## it, and nothing else; a directory that supplies one is replaced by a
  ## fixture-local shadow of its other entries (see the installing-build
  ## suite, which this copies).
  var kept: seq[string]
  var shadowIndex = 0
  for dir in getEnv("PATH").split(PathSep):
    if dir.len == 0 or not dirExists(dir):
      continue
    if not (fileExists(dir / addFileExt("repro", ExeExt)) or
        fileExists(dir / addFileExt("reprobuild", ExeExt))):
      kept.add(dir)
      continue
    let shadow = getTempDir() / ("repro-org-pin-path-shadow-" &
      $getCurrentProcessId() & "-" & $shadowIndex)
    inc shadowIndex
    if not dirExists(shadow):
      releaseDirAtProcessExit(shadow)
      createDir(shadow)
      for kind, entry in walkDir(dir):
        let name = extractFilename(entry)
        if name.startsWith("repro") or name.startsWith(".repro"):
          continue
        try:
          createSymlink(entry, shadow / name)
        except OSError:
          discard
    kept.add(shadow)
  kept.join($PathSep)

proc run(args: openArray[string]; pathHead, cacheHome: string;
         reproOverride = ""): CmdResult =
  var env = inheritedEnvTable()
  for key in ["REPROBUILD_REPRO", "REPRO_PUBLIC_CLI_PATH", "REPRO_FULL_CLI",
      "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "REPRO_WORKSPACE_CONFIG"]:
    env.del(key)
  if reproOverride.len > 0:
    env["REPROBUILD_REPRO"] = reproOverride
  env["XDG_CACHE_HOME"] = cacheHome
  env["PATH"] = pathHead & $PathSep & pathWithoutAnyRepro()
  let process = startProcess(args[0], args = args[1 .. ^1], env = env,
    options = {poStdErrToStdOut, poUsePath})
  defer: process.close()
  let output = drainStream(process.outputStream)
  (code: process.waitForExit(), output: output)

proc writeLoggingStub(path, log: string) =
  ## A ``repro`` that generates a different body than anything installed
  ## here: it answers every handshake with 3 and records that it was asked.
  writeFile(path,
    "#!/bin/sh\n" &
    "printf '%s\\n' \"$*\" >> " & q(log) & "\n" &
    "if [ \"${1:-}\" = hooks ] && [ \"${2:-}\" = protocol ]; then\n" &
    "  echo 'stub: this build generates a different body' >&2\n" &
    "  exit 3\n" &
    "fi\n" &
    "if [ \"${1:-}\" = --version ]; then echo 'repro 0.0.0-stub'; fi\n" &
    "exit 0\n")
  inclFilePermissions(path, {fpUserExec, fpGroupExec, fpOthersExec})

proc readOrEmpty(path: string): string =
  if fileExists(path): readFile(path) else: ""

proc copyBuild(root: string): tuple[repro, engine: string] =
  ## A copy of the build under test, laid out as installed: the thin client
  ## and its engine as siblings in ``<root>/bin``.
  createDir(root / "bin")
  result.repro = root / "bin" / addFileExt("repro", ExeExt)
  result.engine = root / "bin" / reprobuildEngineExeName()
  copyFileWithPermissions(reproBinary(), result.repro)
  copyFileWithPermissions(engineBinary(), result.engine)

proc gitBlobId(gitBin, path: string): string =
  ## The cache key the body computes: ``git hash-object --no-filters``.
  let res = run([gitBin, "hash-object", "--no-filters", "--", path],
    parentDir(gitBin), getTempDir())
  doAssert res.code == 0, res.output
  res.output.strip()

proc demandedToken(body: string): string =
  let at = body.find(contractFlag) + contractFlag.len
  body[at ..< body.find(' ', at)]

proc settingsWithPin(): string =
  "schema = \"reprobuild.workspace.settings.v1\"\n\n" &
    "[extensions]\n" &
    "repro_pin = { flake_input = \"" & pinInput & "\", file = \"" & pinFile &
    "\" }\n"

proc mirrorKey(lock: string): string =
  ## The cache key ``orgPinOutLink`` computes in process: the SHA-1 git blob
  ## id of the lock's bytes, whatever repository a hook fires in.
  let content = readFile(lock)
  toLowerAscii($secureHash("blob " & $content.len & "\0" & content))

proc entryName(lock: string): string =
  mirrorKey(lock) & "." & pinInput & "." & pinFile.replace('/', '+')

proc writeNixStub(dir, log: string) =
  ## A ``nix`` that records every invocation and fails, as an evaluation of
  ## a pin that does not resolve does. It never builds anything.
  createDir(dir)
  writeFile(dir / "nix",
    "#!/bin/sh\n" &
    "printf '%s\\n' \"$*\" >> " & q(log) & "\n" &
    "echo 'nix stub: this pin does not resolve' >&2\n" &
    "exit 1\n")
  inclFilePermissions(dir / "nix", {fpUserExec, fpGroupExec, fpOthersExec})

proc countLines(path: string): int =
  for line in readOrEmpty(path).splitLines():
    if line.len > 0: inc result

proc mustRun(args: openArray[string]; pathHead, cacheHome: string) =
  let res = run(args, pathHead, cacheHome)
  checkpoint(args.join(" ") & ":\n" & res.output)
  doAssert res.code == 0, args.join(" ") & ":\n" & res.output

proc makeForeign(managed: string): tuple[token, foreign: string] =
  ## Rewrite an installed body to demand a token no build here generates,
  ## which is what a pin bump leaves behind.
  result.token = demandedToken(readFile(managed))
  result.foreign = result.token[0 .. result.token.rfind('.')] &
    "ffffffffffffffff"
  writeFile(managed, readFile(managed).replace(result.token, result.foreign))

proc managedBodies(repo: string): seq[(string, string)] =
  for kind, path in walkDir(repo / ".git" / "hooks"):
    if path.endsWith(".repro-managed"):
      result.add((extractFilename(path), readFile(path)))
  result.sort()

suite "a managed hook resolves the build its workspace's org pin names":

  test "the org pin outranks the installing build and PATH, adopts a bump, and falls back loudly":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; the case fires real git hooks")
    elif not defined(posix):
      skip("the managed hooks and the out-link layout are POSIX")
    else:
      let scratch = createTempDir("repro-org-pin-", "")
      defer: removeDir(scratch)
      let cacheHome = scratch / "cache home"

      # The workspace: a settings file that declares the pin, and a root
      # flake.lock. Its content does not matter until (E): the cache entry
      # below is named after its bytes.
      let ws = scratch / "workspace"
      createDir(ws)
      writeFile(ws / "repro-workspace.toml", settingsWithPin())
      let lock = ws / "flake.lock"
      writeFile(lock, "{\"nodes\": {\"root\": {}}, \"root\": \"root\", " &
        "\"version\": 7, \"comment\": \"first lock\"}\n")

      # The installing build, and the pinned build behind its cache entry.
      let installing = copyBuild(scratch / "installing build")
      let pinnedDir = scratch / "pinned build's store path"
      let pinned = copyBuild(pinnedDir)
      let pinCache = cacheHome / "reprobuild" / "hook-pins"
      createDir(pinCache)
      let link = pinCache / (gitBlobId(gitBin, lock) & "." & pinInput & "." &
        pinFile.replace('/', '+'))
      createSymlink(pinnedDir, link)

      # The other builds, first on PATH for every command below.
      let stubDir = scratch / "path-bin"
      createDir(stubDir)
      let stub = stubDir / "repro"
      let stubLog = scratch / "path-stub.log"
      writeLoggingStub(stub, stubLog)
      let explicitStub = scratch / "explicit-repro"
      let explicitLog = scratch / "explicit-stub.log"
      writeLoggingStub(explicitStub, explicitLog)

      let origin = scratch / "origin.git"
      let repo = ws / "repo"
      for args in [@[gitBin, "init", "--bare", "-b", "main", origin],
          @[gitBin, "clone", fileUrl(origin), repo],
          @[gitBin, "-C", repo, "config", "user.email", "tester@example.invalid"],
          @[gitBin, "-C", repo, "config", "user.name", "Tester"]]:
        let res = run(args, stubDir, cacheHome)
        checkpoint(args.join(" ") & ":\n" & res.output)
        doAssert res.code == 0

      let installed = run([installing.repro, "hooks", "ensure", "--vcs", repo],
        stubDir, cacheHome)
      checkpoint("install with the installing build:\n" & installed.output)
      check installed.code == 0
      let managed = repo / ".git" / "hooks" / "post-commit.repro-managed"
      let canonical = readFile(managed)
      let token = demandedToken(canonical)

      # ---- (A) ------------------------------------------------------------
      let lines = canonical.splitLines()
      check ("REPRO_PIN_LOCK=" & q(absolutePath(lock))) in lines
      check ("REPRO_PIN_INPUT=" & q(pinInput)) in lines
      check ("REPRO_PIN_FILE=" & q(pinFile)) in lines

      # ---- (B) ------------------------------------------------------------
      # From here on the installing build is not the pin: it refuses and logs.
      let installLog = scratch / "installing-stub.log"
      writeLoggingStub(installing.engine, installLog)
      let serviced = run([gitBin, "-C", repo, "commit", "--allow-empty", "-m",
        "serviced by the pinned build"], stubDir, cacheHome)
      checkpoint("(B) commit:\n" & serviced.output)
      check serviced.code == 0
      check "could not be evaluated" notin serviced.output
      check "re-anchoring" notin serviced.output
      check readOrEmpty(installLog) == ""
      check readOrEmpty(stubLog) == ""

      # ---- (C) ------------------------------------------------------------
      let foreign = token[0 .. token.rfind('.')] & "ffffffffffffffff"
      writeFile(managed, readFile(managed).replace(token, foreign))
      let adopted = run([gitBin, "-C", repo, "commit", "--allow-empty", "-m",
        "a pin bump left a foreign body"], stubDir, cacheHome)
      checkpoint("(C) commit:\n" & adopted.output)
      check adopted.code == 0
      check "the org-pinned repro" in adopted.output
      check "re-anchoring" in adopted.output
      check "could not be evaluated" notin adopted.output
      check demandedToken(readFile(managed)) == token
      check readOrEmpty(installLog) == ""
      check readOrEmpty(stubLog) == ""

      # ---- (D) ------------------------------------------------------------
      let viaExplicit = run([gitBin, "-C", repo, "commit", "--allow-empty",
        "-m", "explicit override"], stubDir, cacheHome,
        reproOverride = explicitStub)
      checkpoint("(D) commit with REPROBUILD_REPRO:\n" & viaExplicit.output)
      check viaExplicit.code == 0
      check ("resolved binary: " & explicitStub &
        " (resolved from REPROBUILD_REPRO)") in viaExplicit.output
      check "re-anchoring" notin viaExplicit.output
      check "hooks protocol" in readOrEmpty(explicitLog)
      check readOrEmpty(stubLog) == ""

      # ---- (G) ------------------------------------------------------------
      # Plain `hooks ensure` (no --re-anchor): a build that is not the pin
      # leaves a foreign body alone; the pinned build re-authors it.
      writeFile(managed, readFile(managed).replace(token, foreign))
      let other = copyBuild(scratch / "another build")
      let byOther = run([other.repro, "hooks", "ensure", "--vcs", repo],
        stubDir, cacheHome)
      checkpoint("(G) ensure by a build that is not the pin:\n" &
        byOther.output)
      check byOther.code != 0
      check "refused-foreign-contract" in byOther.output
      check demandedToken(readFile(managed)) == foreign
      let byPin = run([pinned.repro, "hooks", "ensure", "--vcs", repo],
        stubDir, cacheHome)
      checkpoint("(G) ensure by the pinned build:\n" & byPin.output)
      check byPin.code == 0
      check "refused-foreign-contract" notin byPin.output
      check demandedToken(readFile(managed)) == token

      # ---- (E) ------------------------------------------------------------
      # The pin moved: the root lock is relocked, so its blob id names an
      # entry nobody resolved. This lock has no root input of the declared
      # name, so the real evaluation fails without fetching anything.
      writeFile(lock, "{\"nodes\": {\"root\": {\"inputs\": {}}}, " &
        "\"root\": \"root\", \"version\": 7}\n")
      let newLink = pinCache / (gitBlobId(gitBin, lock) & "." & pinInput &
        "." & pinFile.replace('/', '+'))
      check newLink != link
      writeFile(managed, readFile(managed).replace(token, foreign))
      let fellBack = run([gitBin, "-C", repo, "commit", "--allow-empty", "-m",
        "the new pin does not resolve"], stubDir, cacheHome)
      checkpoint("(E) commit after the relock:\n" & fellBack.output)
      check fellBack.code == 0
      check "re-anchoring" notin fellBack.output
      check "resolved from org-pin" notin fellBack.output
      # Not the pin, so a refusal and not an adoption: the installing build
      # (still baked, a refusing stub since (B)) or, if the pinned build's
      # self-heal re-baked itself as the installing build, that build. Either
      # way the source is the installing-build step.
      check "(resolved from installing-build)" in fellBack.output
      if findExe("nix").len == 0:
        checkpoint("(E) nix is not on PATH: the miss falls through silently")
        check "org pin did not resolve" notin fellBack.output
      else:
        check "resolving the org pin" in fellBack.output
        check "org pin did not resolve" in fellBack.output
        check fileExists(newLink & ".unresolved")
        let again = run([gitBin, "-C", repo, "commit", "--allow-empty", "-m",
          "not evaluated again"], stubDir, cacheHome)
        checkpoint("(E) second commit:\n" & again.output)
        check again.code == 0
        check "resolving the org pin" notin again.output
        check "did not resolve in the last 10 minutes" in again.output

  test "a malformed org pin declaration fails hooks ensure, naming the key":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; the case installs real git hooks")
    elif not defined(posix):
      skip("the managed hooks are POSIX shell")
    else:
      let scratch = createTempDir("repro-org-pin-malformed-", "")
      defer: removeDir(scratch)
      let ws = scratch / "workspace"
      createDir(ws)
      writeFile(ws / "repro-workspace.toml",
        "schema = \"reprobuild.workspace.settings.v1\"\n\n" &
        "[extensions]\n" &
        "repro_pin = { flake_input = \"../escape\", file = \"" & pinFile &
        "\" }\n")
      writeFile(ws / "flake.lock", "{}\n")
      let repo = ws / "repo"
      let init = run([gitBin, "init", "-b", "main", repo], scratch,
        scratch / "cache")
      doAssert init.code == 0, init.output
      let ensured = run([reproBinary(), "hooks", "ensure", "--vcs", repo],
        scratch, scratch / "cache")
      checkpoint("(F) ensure:\n" & ensured.output)
      check ensured.code != 0
      check "extensions.repro_pin" in ensured.output

  test "(H) an adoption in the workspace root's own repository re-anchors that repository alone":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; the case fires real git hooks")
    elif not defined(posix):
      skip("the managed hooks and the out-link layout are POSIX")
    else:
      let scratch = createTempDir("repro-org-pin-root-", "")
      defer: removeDir(scratch)
      let cacheHome = scratch / "cache home"
      let stubDir = scratch / "path-bin"
      createDir(stubDir)
      writeLoggingStub(stubDir / "repro", scratch / "path-stub.log")

      # A sibling repo and its origin.
      let origin = scratch / "origin-lib.git"
      mustRun([gitBin, "init", "--bare", "-b", "main", origin], stubDir,
        cacheHome)
      # The workspace root, itself a git repo carrying the manifests, the
      # state file, the settings file that declares the pin, and the lock.
      let root = scratch / "workspace"
      createDir(root / "projects")
      createDir(root / "repos")
      createDir(root / ".repro")
      writeFile(root / "projects" / "wsroot.toml",
        "schema = \"reprobuild.workspace.project.v1\"\n\n" &
        "[project]\nname = \"wsroot\"\n\n" &
        "[[remote]]\nname = \"lib-origin\"\nfetch = \"" & fileUrl(origin) &
        "\"\n\nincludes = [\"repos/lib.toml\"]\n")
      writeFile(root / "repos" / "lib.toml",
        "schema = \"reprobuild.workspace.repo.v2\"\n\n" &
        "[repo]\nname = \"lib\"\npath = \"lib\"\nremote = \"lib-origin\"\n" &
        "mainline = \"main\"\n")
      writeFile(root / ".repro" / "workspace-state.toml",
        "schema = \"reprobuild.workspace.state.v1\"\n\n" &
        "[workspace]\nproject = \"wsroot\"\nprojects = [\"wsroot\"]\n")
      writeFile(root / "repro-workspace.toml", settingsWithPin())
      let lock = root / "flake.lock"
      writeFile(lock, "{\"nodes\": {\"root\": {}}, \"root\": \"root\", " &
        "\"version\": 7, \"comment\": \"workspace root lock\"}\n")
      writeFile(root / ".gitignore", "lib/\n.repro/\n")
      let lib = root / "lib"
      mustRun([gitBin, "clone", fileUrl(origin), lib], stubDir, cacheHome)
      for dir in [root, lib]:
        if dir == root:
          mustRun([gitBin, "init", "-b", "main", root], stubDir, cacheHome)
        mustRun([gitBin, "-C", dir, "config", "user.email",
          "tester@example.invalid"], stubDir, cacheHome)
        mustRun([gitBin, "-C", dir, "config", "user.name", "Tester"], stubDir,
          cacheHome)
      mustRun([gitBin, "-C", root, "add", "-A"], stubDir, cacheHome)
      mustRun([gitBin, "-C", root, "commit", "-m", "manifests"], stubDir,
        cacheHome)

      let installing = copyBuild(scratch / "installing build")
      let pinnedDir = scratch / "pinned build"
      discard copyBuild(pinnedDir)
      let pinCache = cacheHome / "reprobuild" / "hook-pins"
      createDir(pinCache)
      createSymlink(pinnedDir, pinCache / entryName(lock))

      let installed = run([installing.repro, "hooks", "ensure", "--vcs",
        "--workspace-root=" & root], stubDir, cacheHome)
      checkpoint("install across the workspace:\n" & installed.output)
      check installed.code == 0
      let rootManaged = root / ".git" / "hooks" / "post-commit.repro-managed"
      let libManaged = lib / ".git" / "hooks" / "post-commit.repro-managed"
      check fileExists(rootManaged)
      check fileExists(libManaged)

      # A pin bump left foreign bodies in both repositories. Only the root's
      # hook fires, so only the root may be re-anchored.
      let rootTokens = makeForeign(rootManaged)
      let libTokens = makeForeign(libManaged)
      let libBefore = managedBodies(lib)
      writeLoggingStub(installing.engine, scratch / "installing-stub.log")

      let adopted = run([gitBin, "-C", root, "commit", "--allow-empty", "-m",
        "a pin bump left a foreign body in the workspace root"], stubDir,
        cacheHome)
      checkpoint("(H) commit in the workspace root:\n" & adopted.output)
      check adopted.code == 0
      check ("re-anchoring " & root) in adopted.output
      check demandedToken(readFile(rootManaged)) == rootTokens.token
      check managedBodies(lib) == libBefore
      check demandedToken(readFile(libManaged)) == libTokens.foreign

  test "(I) in a sha256 repository the hook and the in-process mirror name one cache entry":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; the case fires real git hooks")
    elif not defined(posix):
      skip("the managed hooks and the out-link layout are POSIX")
    else:
      let scratch = createTempDir("repro-org-pin-sha256-", "")
      defer: removeDir(scratch)
      let cacheHome = scratch / "cache home"
      let stubDir = scratch / "path-bin"
      let nixLog = scratch / "nix-stub.log"
      writeNixStub(stubDir, nixLog)
      writeLoggingStub(stubDir / "repro", scratch / "path-stub.log")
      let origin = scratch / "origin.git"
      let probe = run([gitBin, "init", "--bare", "--object-format=sha256",
        "-b", "main", origin], stubDir, cacheHome)
      if probe.code != 0:
        skip("this git cannot create a sha256 repository: " & probe.output)
      else:
        let ws = scratch / "workspace"
        createDir(ws)
        writeFile(ws / "repro-workspace.toml", settingsWithPin())
        let lock = ws / "flake.lock"
        writeFile(lock, "{\"nodes\": {\"root\": {}}, \"root\": " &
          "\"root\", \"version\": 7, \"comment\": \"sha256 case\"}\n")
        let repo = ws / "repo"
        mustRun([gitBin, "clone", fileUrl(origin), repo], stubDir, cacheHome)
        let format = run([gitBin, "-C", repo, "rev-parse",
          "--show-object-format"], stubDir, cacheHome)
        check format.output.strip() == "sha256"
        mustRun([gitBin, "-C", repo, "config", "user.email",
          "tester@example.invalid"], stubDir, cacheHome)
        mustRun([gitBin, "-C", repo, "config", "user.name", "Tester"],
          stubDir, cacheHome)

        let installing = copyBuild(scratch / "installing build")
        let pinnedDir = scratch / "pinned build"
        let pinned = copyBuild(pinnedDir)
        let pinCache = cacheHome / "reprobuild" / "hook-pins"
        createDir(pinCache)
        # Named as the in-process mirror names it.
        createSymlink(pinnedDir, pinCache / entryName(lock))
        mustRun([installing.repro, "hooks", "ensure", "--vcs", repo], stubDir,
          cacheHome)
        let installLog = scratch / "installing-stub.log"
        writeLoggingStub(installing.engine, installLog)

        # The hook: serviced by the pinned build from the cache, no evaluation.
        let serviced = run([gitBin, "-C", repo, "commit", "--allow-empty",
          "-m", "serviced by the pinned build in a sha256 repo"], stubDir,
          cacheHome)
        checkpoint("(I) commit:\n" & serviced.output)
        check serviced.code == 0
        check "resolving the org pin" notin serviced.output
        check "could not be evaluated" notin serviced.output
        check readOrEmpty(installLog) == ""
        check readOrEmpty(nixLog) == ""

        # The mirror: plain `ensure` by the pinned build finds itself in the
        # same entry and re-authors a foreign body, again without `nix`.
        let managed = repo / ".git" / "hooks" / "post-commit.repro-managed"
        let tokens = makeForeign(managed)
        let byPin = run([pinned.repro, "hooks", "ensure", "--vcs", repo],
          stubDir, cacheHome)
        checkpoint("(I) ensure by the pinned build:\n" & byPin.output)
        check byPin.code == 0
        check "refused-foreign-contract" notin byPin.output
        check demandedToken(readFile(managed)) == tokens.token
        check readOrEmpty(nixLog) == ""
        check not fileExists(pinCache / (entryName(lock) & ".unresolved"))

  test "(J) hooks ensure honours and writes the ten-minute unresolved backoff":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; the case installs real git hooks")
    elif not defined(posix):
      skip("the managed hooks and the out-link layout are POSIX")
    else:
      let scratch = createTempDir("repro-org-pin-backoff-", "")
      defer: removeDir(scratch)
      let cacheHome = scratch / "cache home"
      let stubDir = scratch / "path-bin"
      let nixLog = scratch / "nix-stub.log"
      writeNixStub(stubDir, nixLog)
      writeLoggingStub(stubDir / "repro", scratch / "path-stub.log")
      let ws = scratch / "workspace"
      createDir(ws)
      writeFile(ws / "repro-workspace.toml", settingsWithPin())
      let lock = ws / "flake.lock"
      writeFile(lock, "{\"nodes\": {\"root\": {}}, \"root\": \"root\", " &
        "\"version\": 7, \"comment\": \"a pin that does not resolve\"}\n")
      let origin = scratch / "origin.git"
      let repo = ws / "repo"
      mustRun([gitBin, "init", "--bare", "-b", "main", origin], stubDir,
        cacheHome)
      mustRun([gitBin, "clone", fileUrl(origin), repo], stubDir, cacheHome)
      mustRun([gitBin, "-C", repo, "config", "user.email",
        "tester@example.invalid"], stubDir, cacheHome)
      mustRun([gitBin, "-C", repo, "config", "user.name", "Tester"], stubDir,
        cacheHome)
      # No cache entry: every resolution of this pin is a miss.
      let build = copyBuild(scratch / "a build")
      mustRun([build.repro, "hooks", "ensure", "--vcs", repo], stubDir,
        cacheHome)
      check readOrEmpty(nixLog) == ""  # a current body asks nothing
      let marker = cacheHome / "reprobuild" / "hook-pins" /
        (entryName(lock) & ".unresolved")
      let managed = repo / ".git" / "hooks" / "post-commit.repro-managed"
      let tokens = makeForeign(managed)

      let first = run([build.repro, "hooks", "ensure", "--vcs", repo],
        stubDir, cacheHome)
      checkpoint("(J) first ensure:\n" & first.output)
      check first.code != 0
      check "refused-foreign-contract" in first.output
      check countLines(nixLog) == 1
      check fileExists(marker)
      check "this pin does not resolve" in readOrEmpty(marker)

      let second = run([build.repro, "hooks", "ensure", "--vcs", repo],
        stubDir, cacheHome)
      checkpoint("(J) second ensure:\n" & second.output)
      check second.code != 0
      check "refused-foreign-contract" in second.output
      check countLines(nixLog) == 1
      check demandedToken(readFile(managed)) == tokens.foreign

      # The hook reads the marker `ensure` wrote, and does not evaluate either.
      let fired = run([gitBin, "-C", repo, "commit", "--allow-empty", "-m",
        "the pin is still broken"], stubDir, cacheHome)
      checkpoint("(J) commit:\n" & fired.output)
      check fired.code == 0
      check "did not resolve in the last 10 minutes" in fired.output
      check countLines(nixLog) == 1

  test "(K) pre-push: the refs on stdin survive the adoption's self-re-exec":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; the case pushes through real git hooks")
    elif not defined(posix):
      skip("the managed hooks and the out-link layout are POSIX")
    else:
      let scratch = createTempDir("repro-org-pin-pre-push-", "")
      defer: removeDir(scratch)
      let cacheHome = scratch / "cache home"
      let stubDir = scratch / "path-bin"
      createDir(stubDir)
      writeLoggingStub(stubDir / "repro", scratch / "path-stub.log")
      let ws = scratch / "workspace"
      createDir(ws)
      writeFile(ws / "repro-workspace.toml", settingsWithPin())
      let lock = ws / "flake.lock"
      writeFile(lock, "{\"nodes\": {\"root\": {}}, \"root\": \"root\", " &
        "\"version\": 7, \"comment\": \"pre-push case\"}\n")
      let origin = scratch / "origin.git"
      let repo = ws / "repo"
      mustRun([gitBin, "init", "--bare", "-b", "main", origin], stubDir,
        cacheHome)
      mustRun([gitBin, "clone", fileUrl(origin), repo], stubDir, cacheHome)
      mustRun([gitBin, "-C", repo, "config", "user.email",
        "tester@example.invalid"], stubDir, cacheHome)
      mustRun([gitBin, "-C", repo, "config", "user.name", "Tester"], stubDir,
        cacheHome)

      # The pinned build behind the cache entry is the real build under test,
      # reached through a wrapper that records what each pre-push DISPATCH
      # receives (its refs file, i.e. the hook's stdin) and stands in for the
      # publication gate; every other verb goes to the real build. The STUB
      # is justified: the gate needs a published workspace this case does not
      # build, and what is under test is the body's handling of stdin across
      # the re-exec, which ends at the dispatch.
      let installing = copyBuild(scratch / "installing build")
      let real = copyBuild(scratch / "real pinned build")
      let pinnedDir = scratch / "pinned build"
      createDir(pinnedDir / "bin")
      let refsLog = scratch / "dispatched-refs.log"
      let dispatchLog = scratch / "dispatches.log"
      writeFile(pinnedDir / "bin" / "repro",
        "#!/bin/sh\n" &
        "if [ \"${1:-}\" = hooks ] && [ \"${2:-}\" = dispatch ] && " &
        "[ \"${3:-}\" = pre-push ]; then\n" &
        "  printf '%s\\n' \"$*\" >> " & q(dispatchLog) & "\n" &
        "  while [ $# -gt 0 ]; do\n" &
        "    if [ \"$1\" = --refs-file ]; then cat \"$2\" >> " & q(refsLog) &
        "; fi\n" &
        "    shift\n" &
        "  done\n" &
        "  exit 0\n" &
        "fi\n" &
        "exec " & q(real.repro) & " \"$@\"\n")
      inclFilePermissions(pinnedDir / "bin" / "repro",
        {fpUserExec, fpGroupExec, fpOthersExec})
      let pinCache = cacheHome / "reprobuild" / "hook-pins"
      createDir(pinCache)
      createSymlink(pinnedDir, pinCache / entryName(lock))

      mustRun([installing.repro, "hooks", "ensure", "--vcs", repo], stubDir,
        cacheHome)
      mustRun([gitBin, "-C", repo, "commit", "--allow-empty", "-m", "first"],
        stubDir, cacheHome)
      let managed = repo / ".git" / "hooks" / "pre-push.repro-managed"
      let tokens = makeForeign(managed)
      let head = run([gitBin, "-C", repo, "rev-parse", "HEAD"], stubDir,
        cacheHome).output.strip()
      let zero = repeat('0', head.len)

      let pushed = run([gitBin, "-C", repo, "push", "origin", "main"],
        stubDir, cacheHome)
      checkpoint("(K) push:\n" & pushed.output)
      check pushed.code == 0
      check pushed.output.count("re-anchoring " & repo) == 1
      check demandedToken(readFile(managed)) == tokens.token
      check countLines(dispatchLog) == 1
      check readOrEmpty(refsLog) ==
        "refs/heads/main " & head & " refs/heads/main " & zero & "\n"
