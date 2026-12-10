## Catalog preparation preserves workspace lookup for recipe-relative helpers.
## No mocks: owned directories provide sibling catalogs and real local Git
## repositories provide lock-only catalogs. No public network or provider/SDK
## build is needed. These exercise ensureLockPinnedCatalog itself; the existing
## provider integration program retains coverage of the isolated compile.
## Lookup prefers an explicit root, then (when the consumer's lock pins the
## catalog) a develop-mode checkout or an ancestor sibling AT the pinned
## commit, then the consumer lock's verified catalog revision. A sibling at
## any other commit does not replace the pin (reprobuild-pm issue
## 2026-11-12-any-ambient-reprobuild-packages-checkout-...). Relative module
## spellings must preserve that order.
##
## The last case covers the call the internal helper commands make from
## inside a recipe compile edge (`insideMonitoredEdge = true`). There the
## fetch and the verification must not copy the environment: a copy is an
## enumeration, which on Windows io-mon records as a read of every variable
## and so keys the edge on the caller's whole environment (reprobuild-pm
## spec/Filesystem-Policy-And-Observed-Inputs.md, "Environment Reads Inside A
## Monitored Edge"; issue
## 2026-11-18-helper-edges-still-reach-an-environment-enumeration.md). The
## case holds the replacement to what the copy guaranteed: `git` is isolated
## from the invoking repository's bindings and from the caller's loader
## controls (`LD_LIBRARY_PATH`), which are removed by name and put back
## afterwards. It also holds every `git` the in-edge call starts to
## INHERITING rather than receiving a scrubbed copy. The two differ in one
## observable way: the copy drops the indexed `GIT_CONFIG_KEY_<n>` /
## `GIT_CONFIG_VALUE_<n>` names, and the by-name removal leaves them (inert,
## once `GIT_CONFIG_COUNT` is gone). On POSIX hosts a `git` placed first on
## `PATH` records which of the two each invocation received, and whether a
## loader control reached it, and then runs the real `git` with the same
## arguments and environment. It is a recorder, not a mock: every answer
## still comes from the real `git`. It is a shell script, so that half is
## skipped on Windows.
##
## Not covered here: that the two helper commands (`compile-provider`,
## `extract-interface`) pass `insideMonitoredEdge = true`, which needs the
## built engine; and what io-mon records for the edge, which is only
## observable under the Windows shim.

import std/[os, osproc, sequtils, strtabs, strutils, tempfiles, unittest]
import repro_cli_support
import repro_core/dependency_links
import repro_test_support
import repro_test_support/process_fixtures

template withFixture(body: untyped) =
  block:
    let root {.inject.} = createTempDir("repro-catalog-anchor-", "")
    releaseDirAtProcessExit(root)
    let previousDir = getCurrentDir()
    var previous: seq[(string, string)] = @[]
    for key, value in envPairs():
      if key.startsWith("GIT_") or key == "REPROBUILD_PACKAGES_ROOT":
        previous.add((key, value))
    for (key, _) in previous: delEnv(key)
    let emptyConfig = root / "empty.gitconfig"
    writeFile(emptyConfig, "")
    putEnv("GIT_CONFIG_GLOBAL", emptyConfig)
    putEnv("GIT_CONFIG_NOSYSTEM", "1")
    # A lock-pinned catalog is realised in the store; this fixture's own.
    let savedStore = getEnv("REPRO_STORE_ROOT")
    let store {.inject.} = root / "store"
    putEnv("REPRO_STORE_ROOT", store)
    try:
      body
    finally:
      if savedStore.len > 0: putEnv("REPRO_STORE_ROOT", savedStore)
      else: delEnv("REPRO_STORE_ROOT")
      # Realisations are read-only.
      makeTreeWritable(root)
      setCurrentDir(previousDir)
      var selectedKeys: seq[string] = @[]
      for key, _ in envPairs():
        if key.startsWith("GIT_") or key == "REPROBUILD_PACKAGES_ROOT":
          selectedKeys.add(key)
      for key in selectedKeys: delEnv(key)
      for (key, value) in previous: putEnv(key, value)
      removeDir(root)

proc writeLock(consumer, url, revision: string; integrity = "") =
  createDir(consumer)
  writeFile(consumer / "repro.nim", "discard\n")
  let digest = if integrity.len > 0: integrity else: "git-sha1:" & revision
  writeFile(consumer / "repro.lock",
    "schema = \"reprobuild.solved-graph-lock.v2\"\n\n" &
    "[lock]\nplatform = \"x86_64-linux\"\npackages = []\n" &
    "deps = [{ name = \"reprobuild-packages\", path = \"../reprobuild-packages\", " &
    "coord_kind = \"vcs\", url = " & escape(url) &
    ", revision = " & escape(revision) &
    ", integrity = " & escape(digest) &
    ", version = \"\", visibility = \"public\", participation = \"\", depends = \"\", tags = \"\" }]\n")

proc git(repo: string; args: varargs[string]): string =
  var command = quoteShell(findExe("git")) & " -C " & quoteShell(repo)
  for arg in args: command.add(" " & quoteShell(arg))
  let execution = execCmdEx(command, options = {poUsePath, poStdErrToStdOut})
  doAssert execution.exitCode == 0, command & "\n" & execution.output
  execution.output.strip()

proc initCatalogRemote(remote, hooks: string) =
  ## A catalog repository whose default branch is ``main`` and whose
  ## ``agents`` branch carries two further commits, so ``agents~1`` is a
  ## revision no default-branch fetch delivers and no ref tip advertises.
  createDir(remote)
  createDir(hooks)
  discard git(remote, "init", "--quiet", "--initial-branch=main", "--object-format=sha1", "--template=")
  discard git(remote, "config", "core.hooksPath", hooks)
  discard git(remote, "config", "commit.gpgsign", "false")
  discard git(remote, "config", "user.name", "Catalog Fixture")
  discard git(remote, "config", "user.email", "fixture@example.invalid")
  writeFile(remote / "repro.nim", "discard\n")
  discard git(remote, "add", "repro.nim")
  discard git(remote, "commit", "--quiet", "-m", "catalog fixture")
  discard git(remote, "checkout", "--quiet", "-b", "agents")
  writeFile(remote / "repro.nim", "agents\n")
  discard git(remote, "commit", "--quiet", "-am", "agents-only pin")
  writeFile(remote / "repro.nim", "agents tip\n")
  discard git(remote, "commit", "--quiet", "-am", "agents tip")
  discard git(remote, "checkout", "--quiet", "main")

proc initPinnedSibling(sibling, hooks: string): string =
  ## A catalog checkout beside the consumer; its HEAD is the revision the
  ## consumer's lock will pin, so it stands in for the pin.
  createDir(sibling)
  createDir(hooks)
  discard git(sibling, "init", "--quiet", "--initial-branch=main", "--object-format=sha1", "--template=")
  discard git(sibling, "config", "core.hooksPath", hooks)
  discard git(sibling, "config", "commit.gpgsign", "false")
  discard git(sibling, "config", "user.name", "Catalog Fixture")
  discard git(sibling, "config", "user.email", "fixture@example.invalid")
  writeFile(sibling / "repro.nim", "discard\n")
  discard git(sibling, "add", "repro.nim")
  discard git(sibling, "commit", "--quiet", "-m", "catalog fixture")
  git(sibling, "rev-parse", "HEAD")

suite "catalog preparation anchors":
  test "bare relative nested relative and absolute modules find the ancestor sibling":
    withFixture:
      let consumer = root / "consumer"
      let nested = consumer / "nested"
      let sibling = root / "reprobuild-packages"
      let revision = initPinnedSibling(sibling, root / "empty-hooks")
      # A lost sibling lookup must fail against a real absent local remote,
      # rather than silently succeeding from a bundled catalog or network.
      writeLock(consumer, fileUrl(root / "absent-remote"), revision)
      createDir(nested)
      writeFile(nested / "repro.nim", "discard\n")
      setCurrentDir(consumer)
      for module in ["repro.nim", "nested" / "repro.nim", nested / "repro.nim"]:
        checkpoint(module)
        check ensureLockPinnedCatalog(module, consumer) == ""
        check not dirExists(consumer / ".repro" / "cross-repo-producers")
        check not dirExists(store / "sources")

  test "a sibling at another commit does not stand in for the pin":
    withFixture:
      require findExe("git").len > 0
      let consumer = root / "consumer"
      discard initPinnedSibling(root / "reprobuild-packages",
        root / "empty-hooks")
      # The lock pins a revision the sibling is not at, and the remote is
      # absent: the pin must be fetched, so the fetch fails loudly.
      writeLock(consumer, fileUrl(root / "absent-remote"), repeat('1', 40))
      setCurrentDir(consumer)
      var diagnostic = ""
      try: discard ensureLockPinnedCatalog("repro.nim", consumer)
      except OSError as error: diagnostic = error.msg
      check repeat('1', 40) in diagnostic

  test "relative consumer-root fallback keeps the same sibling precedence":
    withFixture:
      let consumer = root / "consumer" / "nested"
      let revision = initPinnedSibling(root / "reprobuild-packages",
        root / "empty-hooks")
      writeLock(consumer, fileUrl(root / "absent-remote"), revision)
      setCurrentDir(root)
      check ensureLockPinnedCatalog("", "consumer" / "nested") == ""
      check not dirExists(consumer / ".repro" / "cross-repo-producers")
      check not dirExists(store / "sources")

  test "lock-only local Git materialization and integrity refusal stay intact":
    withFixture:
      require findExe("git").len > 0
      let remote = root / "catalog-remote"
      let hooks = root / "empty-hooks"
      createDir(remote)
      createDir(hooks)
      discard git(remote, "init", "--quiet", "--initial-branch=main", "--object-format=sha1", "--template=")
      discard git(remote, "config", "core.hooksPath", hooks)
      discard git(remote, "config", "commit.gpgsign", "false")
      discard git(remote, "config", "user.name", "Catalog Fixture")
      discard git(remote, "config", "user.email", "fixture@example.invalid")
      writeFile(remote / "repro.nim", "discard\n")
      discard git(remote, "add", "repro.nim")
      discard git(remote, "commit", "--quiet", "-m", "catalog fixture")
      let revision = git(remote, "rev-parse", "HEAD")
      let consumer = root / "consumer"
      writeLock(consumer, fileUrl(remote), revision)
      setCurrentDir(consumer)
      let expected = store / "sources" / "reprobuild-packages" / revision
      check ensureLockPinnedCatalog("repro.nim", consumer) == expected
      check git(expected, "rev-parse", "HEAD") == revision
      check readFile(expected / "repro.nim") == "discard\n"
      writeLock(consumer, fileUrl(remote), revision, "git-sha1:" & repeat('0', 40))
      var diagnostic = ""
      try: discard ensureLockPinnedCatalog("repro.nim", consumer)
      except OSError as error: diagnostic = error.msg
      check "integrity check FAILED" in diagnostic
      check revision in diagnostic

  test "a half-materialized catalog checkout is rebuilt rather than refused":
    withFixture:
      require findExe("git").len > 0
      let remote = root / "catalog-remote"
      initCatalogRemote(remote, root / "empty-hooks")
      let revision = git(remote, "rev-parse", "main")
      let consumer = root / "consumer"
      writeLock(consumer, fileUrl(remote), revision)
      setCurrentDir(consumer)
      let expected = store / "sources" / "reprobuild-packages" / revision
      # The state an interrupted materialization leaves: a repository with
      # objects fetched but nothing checked out (HEAD on an unborn branch, no
      # worktree files), and the empty lock file kept beside it.
      createDir(expected)
      discard git(expected, "init", "--quiet", "--initial-branch=main")
      discard git(expected, "fetch", "--quiet", fileUrl(remote))
      writeFile(expected & ".materialize.lock", "")
      check ensureLockPinnedCatalog("repro.nim", consumer) == expected
      check git(expected, "rev-parse", "HEAD") == revision
      check readFile(expected / "repro.nim") == "discard\n"
      check fileExists(expected & ".realised")
      # A completed realisation whose HEAD was moved is still refused: only
      # one that never wrote its completion marker counts as unfinished. A
      # realisation is read-only, so the move first takes write permission
      # back, as only a deliberate edit could.
      makeTreeWritable(expected)
      discard git(expected, "-c", "user.name=Moved", "-c",
        "user.email=moved@example.invalid", "commit", "--quiet",
        "--allow-empty", "-m", "move the cached HEAD")
      var diagnostic = ""
      try: discard ensureLockPinnedCatalog("repro.nim", consumer)
      except OSError as error: diagnostic = error.msg
      check "source revision mismatch" in diagnostic
      check dirExists(expected / ".git")

  test "a pin reachable only from a non-default branch is materialized":
    withFixture:
      require findExe("git").len > 0
      # Protocol v0 refuses a want for a commit no ref tip advertises, as a
      # server without uploadpack.allowReachableSHA1InWant does, so the
      # single-revision fetch fails and the whole-remote fallback must run.
      writeFile(root / "empty.gitconfig", "[protocol]\n\tversion = 0\n")
      let remote = root / "catalog-remote"
      initCatalogRemote(remote, root / "empty-hooks")
      let revision = git(remote, "rev-parse", "agents~1")
      let consumer = root / "consumer"
      writeLock(consumer, fileUrl(remote), revision)
      setCurrentDir(consumer)
      let expected = store / "sources" / "reprobuild-packages" / revision
      check ensureLockPinnedCatalog("repro.nim", consumer) == expected
      check git(expected, "rev-parse", "HEAD") == revision
      check readFile(expected / "repro.nim") == "agents\n"

  test "a fetch that does not deliver the pin fails and leaves no checkout":
    withFixture:
      require findExe("git").len > 0
      let remote = root / "catalog-remote"
      initCatalogRemote(remote, root / "empty-hooks")
      let revision = repeat('4', 40)
      let consumer = root / "consumer"
      writeLock(consumer, fileUrl(remote), revision)
      setCurrentDir(consumer)
      let expected = store / "sources" / "reprobuild-packages" / revision
      for attempt in 1 .. 2:
        checkpoint("attempt " & $attempt)
        var diagnostic = ""
        try: discard ensureLockPinnedCatalog("repro.nim", consumer)
        except OSError as error: diagnostic = error.msg
        check ("did not deliver the pinned revision " & revision) in diagnostic
        check fileUrl(remote) in diagnostic
        check "source revision mismatch" notin diagnostic
        check not dirExists(expected)

  test "an explicit catalog remains exclusive before relative lookup":
    withFixture:
      let consumer = root / "consumer"
      let explicit = root / "explicit-catalog"
      createDir(explicit)
      writeLock(consumer, fileUrl(root / "absent-remote"), repeat('3', 40))
      putEnv("REPROBUILD_PACKAGES_ROOT", explicit)
      setCurrentDir(consumer)
      check ensureLockPinnedCatalog("repro.nim", consumer) == ""
      check not dirExists(consumer / ".repro" / "cross-repo-producers")
      check not dirExists(store / "sources")

  test "inside a monitored edge git inherits, with repository bindings removed by name":
    withFixture:
      require findExe("git").len > 0
      let remote = root / "catalog-remote"
      initCatalogRemote(remote, root / "empty-hooks")
      let revision = git(remote, "rev-parse", "main")
      # A second repository whose bindings stand in for the ones a Git hook
      # exports: honoured, they would make every `git -C <catalog>` below
      # answer for this repository instead.
      let decoy = root / "decoy"
      initCatalogRemote(decoy, root / "decoy-hooks")
      discard git(decoy, "checkout", "--quiet", "agents")
      let consumer = root / "consumer"
      writeLock(consumer, fileUrl(remote), revision)
      setCurrentDir(consumer)
      let expected = store / "sources" / "reprobuild-packages" / revision
      let bindings = [
        ("GIT_DIR", decoy / ".git"),
        ("GIT_WORK_TREE", decoy),
        # Applied, this would refuse the file:// fetch outright.
        ("GIT_CONFIG_COUNT", "1"),
        ("GIT_CONFIG_KEY_0", "protocol.file.allow"),
        ("GIT_CONFIG_VALUE_0", "never"),
        # A loader control the host git must not receive (a Nix dev shell's
        # `LD_LIBRARY_PATH`); this one names nothing, so only the recorder
        # can tell whether it arrived.
        ("LD_LIBRARY_PATH", root / "no-such-library-dir")]
      # The recorder: which environment did each `git` receive?
      let realGit = findExe("git")
      let spyLog = root / "git-spy.log"
      let savedPath = getEnv("PATH")
      when not defined(windows):
        let spyDir = root / "spy-bin"
        createDir(spyDir)
        writeFile(spyDir / "git",
          "#!/bin/sh\n" &
          "if [ \"${GIT_CONFIG_KEY_0+set}\" = set ]; then m=inherited; " &
          "else m=copied; fi\n" &
          "if [ \"${LD_LIBRARY_PATH+set}\" = set ]; then m=\"$m+loader\"; fi\n" &
          "echo \"$m\" >> " & quoteShell(spyLog) & "\n" &
          "exec " & quoteShell(realGit) & " \"$@\"\n")
        setFilePermissions(spyDir / "git",
          {fpUserRead, fpUserWrite, fpUserExec})
        putEnv("PATH", spyDir & PathSep & savedPath)
      defer: putEnv("PATH", savedPath)
      proc recorded(): seq[string] =
        if fileExists(spyLog):
          result = readFile(spyLog).splitLines()
          result.keepItIf(it.len > 0)
          removeFile(spyLog)
      var savedBindings: seq[(string, bool, string)]
      for (name, _) in bindings:
        savedBindings.add((name, existsEnv(name), getEnv(name)))
      defer:
        for (name, existed, value) in savedBindings:
          if existed: putEnv(name, value) else: delEnv(name)
      for (name, value) in bindings: putEnv(name, value)
      # First call fetches; the second verifies the checkout already on disk.
      for attempt in 1 .. 2:
        checkpoint("attempt " & $attempt)
        var materialized = ""
        var diagnostic = ""
        try:
          materialized = ensureLockPinnedCatalog("repro.nim", consumer,
            insideMonitoredEdge = true)
        except OSError as error: diagnostic = error.msg
        check diagnostic == ""
        check materialized == expected
        # The caller's own environment is as it was.
        for (name, value) in bindings:
          check existsEnv(name)
          check getEnv(name) == value
        when not defined(windows):
          # Every `git` of the fetch (attempt 1) and of the verification of
          # the checkout on disk (attempt 2) inherited, without the loader
          # control.
          let received = recorded()
          checkpoint("git received: " & received.join(" "))
          check received.len >= 3
          check received.allIt(it == "inherited")
      when not defined(windows):
        # Control: the recorder tells the two apart. The engine's own call
        # verifies the same checkout with a scrubbed copy for every `git`.
        # Only the copy is asserted here: the engine's `gitObjectFormatOf`
        # copy does not drop the loader controls (`copied+loader`), which is
        # outside what this case covers.
        check ensureLockPinnedCatalog("repro.nim", consumer) == expected
        let engineReceived = recorded()
        checkpoint("engine git received: " & engineReceived.join(" "))
        check engineReceived.len >= 3
        check engineReceived.allIt(it.startsWith("copied"))
      # A refusal leaves the caller's environment as it was, too.
      writeLock(consumer, fileUrl(remote), revision,
        "git-sha1:" & repeat('0', 40))
      var refusal = ""
      try:
        discard ensureLockPinnedCatalog("repro.nim", consumer,
          insideMonitoredEdge = true)
      except OSError as error: refusal = error.msg
      check "integrity check FAILED" in refusal
      for (name, value) in bindings:
        check existsEnv(name)
        check getEnv(name) == value
      when not defined(windows):
        let refusedReceived = recorded()
        checkpoint("refusal git received: " & refusedReceived.join(" "))
        check refusedReceived.len >= 1
        check refusedReceived.allIt(it == "inherited")
        # The refusal did not leave the in-edge mode on: the engine's own call
        # right after it copies again.
        try: discard ensureLockPinnedCatalog("repro.nim", consumer)
        except OSError: discard
        let afterRefusal = recorded()
        checkpoint("engine git after refusal: " & afterRefusal.join(" "))
        check afterRefusal.len >= 1
        check afterRefusal.allIt(it.startsWith("copied"))
      for (name, _) in bindings: delEnv(name)
      putEnv("PATH", savedPath)
      check git(expected, "rev-parse", "HEAD") == revision
      check readFile(expected / "repro.nim") == "discard\n"
