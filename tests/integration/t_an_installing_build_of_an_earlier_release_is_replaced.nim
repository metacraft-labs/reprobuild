## A managed hook anchored to a build of an EARLIER release stops running that
## build as soon as a later build's ``repro hooks ensure`` (or a self-heal that
## build services) visits it; a commit through the re-anchored hook leaves a
## current ``repro.lock`` intact; and a hook run by a build other than the
## ``repro`` on ``PATH`` says so.
##
## WHY. A codetracer checkout's hooks named repro 0.2.31 as their installing
## build (``REPRO_INSTALLING_BUILD=``), and 0.2.31's pre-commit lock writer, which
## predates the one-record-per-line ``deps`` layout, deleted the whole ``deps``
## block of a lock the newer writer had laid out and staged the deletion into
## an ordinary commit. The shell's ``PATH`` named another build (0.2.18), no
## later build ran ``ensure`` there, and nothing told the user which build ran.
## The keep rule (CLI/hooks.md §"Plain `ensure` keeps the installing build",
## not in any release yet) would have made that anchor permanent even for a
## later ``ensure``, because 0.2.31 and every later release share one body
## text and so one contract token. The rules pinned here are CLI/hooks.md
## §"A build of an earlier release is replaced" and §"Saying which build
## ran"; the second suite pins Unified-Locking-And-Hooks.md §13.3 "A refresh
## never drops a record".
##
## ARMS (one sibling workspace, the hooks of ``app``):
##
##   (1) Reproduction. The hooks are anchored to the "0.2.31" stub (below). A
##       commit of one unrelated file deletes ``repro.lock``'s ``deps`` block
##       and commits it: the stub reproduces the defect, so the arms after it
##       are not vacuous.
##   (2) The self-heal, when THIS build services the hook (``REPROBUILD_REPRO``
##       names it, the one route by which a later build runs inside a hook
##       anchored to an older one), replaces the anchor and says so.
##   (3) The anchor is put back on the stub; this build runs plain ``ensure``,
##       as a dev shell's entry does: exit 0, ``replaced-older-installing-build``
##       naming the stub and ``v0.2.31``, and every body names this build.
##   (4) A commit through the re-anchored hooks leaves ``repro.lock`` byte for
##       byte as it was and out of the commit.
##   (5) Negative controls. A stub that reports THIS build's version, one that
##       reports a version no record of this build names (a newer release), and
##       one that does not answer ``version`` are all KEPT
##       (``kept-installing-build``).
##   (6) A pre-commit run by this build, the build the hooks name, while
##       ``PATH`` resolves another build's ``repro`` names both; with this
##       build first on ``PATH``, with ``REPROBUILD_REPRO`` set, or when the
##       hooks name another build, it says nothing.
##
## THE ONE STUB, justified. The "earlier release" is a shell script, not repro
## 0.2.31: a real earlier release cannot be built hermetically from this tree
## (the same reason t_hooks_ensure_keeps_the_installing_build_of_a_hook uses
## copies). It keeps the properties the arms read and nothing else:
## ``version --json`` / ``--version`` answer the release it impersonates;
## ``hooks dispatch pre-commit`` does what 0.2.31's did to a current lock in
## the issue (delete the ``deps`` statement, stage it, succeed); every other
## ``hooks dispatch`` does nothing, as an older release's self-heal never
## replaces itself; and everything else (the contract handshake among it) is
## ``exec``ed into this build's real engine, so the stub services the contract
## exactly as a release with the same body does. Git, the hooks, the workspace
## and ``ensure`` are real.
##
## Falsifiability: before the fix (reprobuild ``e20ba19db``) arms (2)-(4) fail
## (the anchor is kept, ``ensure`` reports ``kept-installing-build`` and the
## next commit deletes the ``deps`` block again) and arm (6) prints nothing.
## The second suite fails with the record-count call removed from
## ``committedLockRewriteProblem``.
##
## Hermetic: one scratch directory, local bare repositories, no network.
## Skip rule: ``git`` missing, or not POSIX (the stub is a shell script).

import std/[os, strutils, unittest]
import ./committed_lock_siblings_fixture
import repro_core
import repro_core/cli_images
import repro_cli_support
import repro_lock
import repro_test_support/reasoned_skip

proc engineBinary(): string =
  reproBinary().parentDir / reprobuildEngineExeName()

proc writeStub(path, version: string) =
  ## The "earlier release" (see the header). ``version`` empty: the stub does
  ## not answer ``version`` at all.
  let engine = engineBinary()
  let versionArms =
    if version.len == 0:
      "  --version|version) exit 64 ;;\n"
    else:
      "  --version) echo 'repro " & version & "'; exit 0 ;;\n" &
      "  version) printf '%s\\n' '{\"schemaId\": \"reprobuild.version.v1\", " &
        "\"program\": \"repro\", \"version\": \"" & version & "\"}'; exit 0 ;;\n"
  writeFile(path,
    "#!/bin/sh\n" &
    "case \"$1\" in\n" & versionArms &
    "esac\n" &
    "if [ \"$1\" = hooks ] && [ \"$2\" = dispatch ]; then\n" &
    "  if [ \"$3\" = pre-commit ]; then\n" &
    "    root=$(git rev-parse --show-toplevel)\n" &
    "    sed -i '/^deps = \\[/,/^\\]/d' \"$root/repro.lock\"\n" &
    "    git -C \"$root\" add repro.lock\n" &
    "    echo 'repro-lock refreshed sibling coordinates; staged into this commit'\n" &
    "  fi\n" &
    "  exit 0\n" &
    "fi\n" &
    "exec " & q(engine) & " \"$@\"\n")
  inclFilePermissions(path, {fpUserExec, fpGroupExec, fpOthersExec})

const Hooks = ["pre-commit", "pre-push", "post-commit", "post-merge",
  "post-checkout"]

proc installingBuilds(fx: SiblingFixture): seq[string] =
  ## The ``REPRO_INSTALLING_BUILD=`` line of every managed body of ``app``.
  for hook in Hooks:
    let body = readFile(fx.app / ".git" / "hooks" / (hook & ".repro-managed"))
    for line in body.splitLines():
      if line.startsWith("REPRO_INSTALLING_BUILD="):
        result.add(line)

proc anchorTo(fx: SiblingFixture; build: string) =
  ## Rewrite the one ``REPRO_INSTALLING_BUILD=`` line of every body. The site
  ## is rendered empty when the contract token is derived, so the token is
  ## unchanged: exactly the state of a body an earlier release with the same
  ## body text wrote.
  for hook in Hooks:
    let path = fx.app / ".git" / "hooks" / (hook & ".repro-managed")
    let body = readFile(path)
    var current = ""
    for line in body.splitLines():
      if line.startsWith("REPRO_INSTALLING_BUILD="):
        current = line
    doAssert current.len > 0, hook & " names no installing build"
    # Only that line changes, so the body is otherwise byte for byte what
    # ensure wrote and a re-render of it with the same build is a no-op.
    writeFile(path, body.replace(current,
      "REPRO_INSTALLING_BUILD=" & q(build)))

proc ensure(fx: SiblingFixture): tuple[code: int; output: string] =
  runCmd("env -u REPROBUILD_REPRO " & q(fx.repro) & " hooks ensure --vcs " &
    q(fx.app) & " 2>&1")

proc commitNote(fx: SiblingFixture; text: string; envPrefix = ""):
    tuple[code: int; output: string] =
  ## Commit one new file. ``envPrefix`` is prepended to ``env`` (assignments
  ## such as ``PATH=...``); ``REPROBUILD_REPRO`` is unset unless it sets it.
  writeFile(fx.app / "note.txt", text)
  discard fx.git(fx.app, "add note.txt")
  runCmd("env -u REPROBUILD_REPRO REPRO_ALLOW_PIN_REGRESSION= " & envPrefix &
    " " & q(fx.gitBin) & " -C " & q(fx.app) & " commit -m " & q(text) &
    " 2>&1")

suite "a hook's installing build of an earlier release is replaced":

  test "the stub's deletion reproduces, ensure replaces the anchor, the lock survives":
    if findExe("git").len == 0:
      skip("git is not on PATH; every fixture here is a real git repository")
    elif not defined(posix):
      skip("the earlier-release stub is a POSIX shell script")
    else:
      delEnv("REPRO_WORKSPACE_CONFIG")
      let fx = setupSiblingFixture("older-installing-build")
      defer: removeDir(fx.scratch)
      fx.refreshAndPublishLock()
      let lock = readFile(fx.app / "repro.lock")
      checkpoint("lock written by this build:\n" & lock)
      require depEntry(lock, "lib-b").len > 0
      require "deps = [\n" in lock

      let installed = fx.ensure()
      checkpoint("install:\n" & installed.output)
      require installed.code == 0
      let ours = fx.installingBuilds()
      require ours.len == Hooks.len
      let ourLine = ours[0]
      for line in ours: require line == ourLine
      require ourLine != "REPRO_INSTALLING_BUILD=''"
      let ourBuild = ourLine.substr("REPRO_INSTALLING_BUILD=".len).strip(
        chars = {'\''})

      let stubDir = fx.scratch / "repro 0.2.31" / "bin"
      createDir(stubDir)
      let stub = stubDir / "reprobuild"
      writeStub(stub, "0.2.31")
      let stubLine = "REPRO_INSTALLING_BUILD=" & q(stub)

      # ---- (1) reproduction ----------------------------------------------
      fx.anchorTo(stub)
      let broken = fx.commitNote("note one\n")
      checkpoint("(1) commit through the stub-anchored hooks:\n" &
        broken.output)
      check broken.code == 0
      check "repro.lock" in fx.git(fx.app, "show --name-only --format= HEAD")
      let deleted = readFile(fx.app / "repro.lock")
      check "deps = [" notin deleted
      # The rewrite this build's guard refuses, on the lock this build wrote
      # and the bytes the older writer left (§13.3 "A refresh never drops a
      # record").
      check committedLockRecordsDropped(lock, deleted).len > 0
      # The stub's own self-heal does nothing: the anchor is still the stub.
      check fx.installingBuilds() == @[stubLine, stubLine, stubLine,
        stubLine, stubLine]
      discard fx.git(fx.app, "reset -q --hard HEAD~1")
      require readFile(fx.app / "repro.lock") == lock

      # ---- (2) a self-heal this build services replaces it ---------------
      let healed = runCmd("REPROBUILD_REPRO=" & q(ourBuild) & " " &
        q(fx.gitBin) & " -C " & q(fx.app) &
        " commit -q --allow-empty -m heal 2>&1")
      checkpoint("(2) commit with REPROBUILD_REPRO naming this build:\n" &
        healed.output)
      check healed.code == 0
      for line in fx.installingBuilds(): check line == ourLine
      check "replaced-older-installing-build" in healed.output
      check "v0.2.31" in healed.output
      check readFile(fx.app / "repro.lock") == lock
      discard fx.git(fx.app, "reset -q --hard HEAD~1")

      # ---- (3) plain ensure replaces it ----------------------------------
      fx.anchorTo(stub)
      require fx.installingBuilds() == @[stubLine, stubLine, stubLine,
        stubLine, stubLine]
      let replaced = fx.ensure()
      checkpoint("(3) plain ensure over the stub anchor:\n" & replaced.output)
      check replaced.code == 0
      check "replaced-older-installing-build" in replaced.output
      check stub in replaced.output
      check "v0.2.31" in replaced.output
      check "kept-installing-build" notin replaced.output
      for line in fx.installingBuilds(): check line == ourLine

      # ---- (4) the lock survives a commit --------------------------------
      let clean = fx.commitNote("note two\n")
      checkpoint("(4) commit through the re-anchored hooks:\n" & clean.output)
      check clean.code == 0
      check "repro.lock" notin fx.git(fx.app,
        "show --name-only --format= HEAD")
      check readFile(fx.app / "repro.lock") == lock

      # ---- (6) the hook says which build ran -----------------------------
      # Another build's `repro`: a copy in a directory of its own, so it is a
      # different build by location (``hookBuildDiffersFromPathLine``).
      let otherBin = fx.scratch / "another build" / "bin"
      createDir(otherBin)
      let otherRepro = otherBin / addFileExt("repro", ExeExt)
      copyFileWithPermissions(fx.repro, otherRepro)
      let path = getEnv("PATH")
      let differs = fx.commitNote("note three\n",
        "PATH=" & q(otherBin & PathSep & path))
      checkpoint("(6) commit with another build's repro first on PATH:\n" &
        differs.output)
      check differs.code == 0
      check "pre-commit was run by " & ourBuild in differs.output
      check otherRepro in differs.output
      check "--re-anchor" in differs.output
      let same = fx.commitNote("note four\n",
        "PATH=" & q(fx.repro.parentDir & PathSep & path))
      checkpoint("(6) commit with this build first on PATH:\n" & same.output)
      check same.code == 0
      check "was run by" notin same.output
      let chosen = fx.commitNote("note five\n",
        "PATH=" & q(otherBin & PathSep & path) & " REPROBUILD_REPRO=" &
        q(ourBuild))
      checkpoint("(6) commit with REPROBUILD_REPRO set:\n" & chosen.output)
      check chosen.code == 0
      check "was run by" notin chosen.output
      # Not the build the hooks name: this build is not "the build that
      # installed this repository's hooks", so the line must not say it is.
      # The bodies name the stub, and this build runs the dispatch directly.
      fx.anchorTo(stub)
      let direct = runCmd("env -u REPROBUILD_REPRO PATH=" &
        q(otherBin & PathSep & path) & " " & q(fx.repro) &
        " hooks dispatch pre-commit --repo-root " & q(fx.app) & " 2>&1")
      checkpoint("(6) direct dispatch while the hooks name another build:\n" &
        direct.output)
      check direct.code == 0
      check "was run by" notin direct.output
      fx.anchorTo(ourBuild)

      # ---- (5) negative controls: these are kept -------------------------
      for (label, version) in [("this build's version", ReprobuildVersion),
          ("an unrecorded (newer) release", "99.0.0"),
          ("no answer", "")]:
        let dir = fx.scratch / ("stub " & label) / "bin"
        createDir(dir)
        let other = dir / "reprobuild"
        writeStub(other, version)
        fx.anchorTo(other)
        let kept = fx.ensure()
        checkpoint("(5) " & label & ":\n" & kept.output)
        check kept.code == 0
        check "kept-installing-build" in kept.output
        check "replaced-older-installing-build" notin kept.output
        for line in fx.installingBuilds():
          check line == "REPRO_INSTALLING_BUILD=" & q(other)

suite "a commit-time lock rewrite never drops a record":

  test "a rewrite with fewer deps records than the lock it replaces is refused":
    # Called through ``committedLockRewriteProblem``, the check the commit-time
    # re-pin and ``repro lock update`` run before writing: no writer this
    # build carries drops a record, and the case is what a writer that
    # misread the lock would hand it. ``depsLine`` is what the rewritten
    # document reads back to, so the read-back check passes and the record
    # count is the only reason left to refuse.
    proc rec(name, extra: string): string =
      "  { name = \"" & name & "\"" & extra & ", coord_kind = \"vcs\", " &
        "url = \"https://example.invalid/" & name & "\", revision = \"" &
        repeat('a', 40) & "\", integrity = \"git-sha1:" & repeat('a', 40) &
        "\", version = \"\", visibility = \"public\", participation = \"\", " &
        "depends = \"\", tags = \"\" },\n"
    # Both documents are laid out by the lock writer itself
    # (``serializeLockedDependencies``), so they carry ``deps`` where every
    # committed lock does, in the ``[lock]`` table. A hand-laid document with
    # a top-level ``deps`` once let a counter that looked only there pass
    # this case while refusing nothing on a real lock.
    let seed = parseLockedDependencies(
      "schema = \"reprobuild.solved-graph-lock.v3\"\ndeps = [\n" &
      rec("app", ", self = \"true\"") & rec("lib-b", "") & rec("lib-c", "") &
      "]\n")
    require seed.deps.len == 3
    let original = serializeLockedDependencies(seed)
    require "[lock]" in original
    var fewer = seed
    fewer.deps = seed.deps[0 .. 0]
    let dropped = serializeLockedDependencies(fewer)
    proc readBack(doc: string): string =
      committedLockDepsLine(parseLockedDependencies(doc))
    # Control: the same check passes a rewrite that keeps every record.
    check committedLockRewriteProblem(original, original,
      readBack(original)) == ""
    let problem = committedLockRewriteProblem(original, dropped,
      readBack(dropped))
    checkpoint(problem)
    check "carries 1 `deps` record(s) where the lock it replaces carries 3" in
      problem
    let head = "[lock]\nschema = \"reprobuild.solved-graph-lock.v3\"\n"
    # A rewrite with no `deps` at all is the issue's case.
    check committedLockRecordsDropped(original, head).len > 0
    # Not judged when the replaced document is not strict TOML.
    check committedLockRecordsDropped("deps = [ {", head) == ""
