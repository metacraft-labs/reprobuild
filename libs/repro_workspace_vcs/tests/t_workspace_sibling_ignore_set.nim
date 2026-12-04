## Workspace sibling ignore set — the four properties that make the managed
## ``.git/info/exclude`` block safe to regenerate on every workspace command.
##
## Spec: ``reprobuild-specs/Workspace-Sibling-Ignore-Set.md``.
##
## No mocks. Each case builds a REAL git checkout in a temp directory, creates
## real sibling directories and real symlinks, and drives the real
## ``refreshWorkspaceSiblingIgnores`` against the real ``git`` binary. The
## properties under test (what git considers tracked; how git distinguishes a
## symlink from a directory) are only meaningful against git itself, so a fake
## would test nothing.
##
## Cases:
##   - ``regeneration_preserves_user_entries`` — hand-written lines outside
##     the marker block survive. This is the load-bearing property: without
##     it, "regenerate on every workspace verb" silently eats hand-added
##     ignores.
##   - ``tracked_directory_is_not_ignored`` — a tracked directory never
##     enters the set, and one that BECOMES tracked leaves it.
##   - ``symlinked_checkout_uses_the_no_slash_form`` — ``/name`` for a
##     symlinked checkout, ``/name/`` for a real directory.
##   - ``regeneration_is_idempotent`` — two runs produce byte-identical
##     bytes and the second reports no change.
##   - ``ensure_root_file_adds_only_that_entry`` — the narrow update a root
##     file's writer uses adds its one entry, keeps the entries already
##     written, and does NOT ignore an untracked directory that appeared
##     since: a verb mid-edit may have just created a manifest directory it is
##     about to ``git add``. A tracked root file is never added.
##   - ``ensure_root_file_reaches_git_in_a_worktree_and_a_nested_root`` — the
##     entry is written to the ``info/exclude`` git actually reads: the COMMON
##     git dir for a linked worktree (not ``.git/worktrees/<name>``), and
##     under the root's prefix when the root sits below the top level.
##     Asserted through ``git status``, not by reading the file back.
##   - ``repro_state_is_ignored_before_any_regeneration`` — a root with no
##     managed block yet (an MO-2 committed-lock repository right after
##     ``git init``) gets ``/.repro/`` in the real-directory form, so state
##     filed there afterwards leaves ``git status`` empty. A root that tracks
##     something under ``.repro/`` gets only ``/.repro/build/``, so a new
##     durable file beside the tracked one stays visible. A nested root gets
##     the entry under its prefix, as for the index.
##
## Skip rule: ``git`` missing on PATH (the convention the workspace suite
## already follows).

import std/[algorithm, os, osproc, strutils, tempfiles, unittest]

import sibling_ignores

proc q(value: string): string = quoteShell(value)

proc git(gitBin, cwd: string; args: varargs[string]): string =
  var cmd = q(gitBin)
  for a in args:
    cmd.add(" " & q(a))
  let res = execCmdEx(cmd, workingDir = cwd)
  if res.exitCode != 0:
    checkpoint("git failed: " & cmd & "\nexit=" & $res.exitCode &
      "\n" & res.output)
    doAssert false, "git command failed"
  res.output

proc seedWorkspaceRoot(gitBin, root: string) =
  ## A workspace root is an ordinary git checkout carrying the manifests.
  createDir(root)
  discard git(gitBin, root, "init", "-b", "main", ".")
  discard git(gitBin, root, "config", "user.email", "tester@example.invalid")
  discard git(gitBin, root, "config", "user.name", "Sibling Ignore Tester")
  writeFile(root / "README.md", "workspace manifests\n")
  discard git(gitBin, root, "add", "README.md")
  discard git(gitBin, root, "commit", "-m", "seed")

proc excludePath(root: string): string =
  root / ".git" / "info" / "exclude"

proc managedBlock(text: string): seq[string] =
  ## The lines strictly between the markers (markers excluded).
  var inside = false
  for line in text.splitLines():
    if line == SiblingIgnoreBeginMarker:
      inside = true
      continue
    if line == SiblingIgnoreEndMarker:
      inside = false
      continue
    if inside:
      result.add(line)

proc markerCount(text, marker: string): int =
  for line in text.splitLines():
    if line == marker:
      inc result

suite "workspace sibling ignore set":

  test "regeneration_preserves_user_entries":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let scratch = createTempDir("repro-sibling-ignore-preserve-", "")
      defer: removeDir(scratch)
      let root = scratch / "workspace"
      seedWorkspaceRoot(gitBin, root)
      createDir(root / "sibling-a")

      let first = refreshWorkspaceSiblingIgnores(gitBin, root)
      check first.ok
      check first.changed

      # A developer edits the file by hand: one line ABOVE the managed block
      # and one BELOW it. Both are outside the markers, so both must survive.
      let handAbove = "my-local-scratch/"
      let handBelow = "*.local-notes"
      block:
        var text = readFile(excludePath(root))
        text = text.replace(SiblingIgnoreBeginMarker,
          handAbove & "\n" & SiblingIgnoreBeginMarker)
        if not text.endsWith("\n"): text.add("\n")
        text.add(handBelow & "\n")
        writeFile(excludePath(root), text)

      # The sibling set changes, so the block genuinely has to be rewritten.
      createDir(root / "sibling-b")
      let second = refreshWorkspaceSiblingIgnores(gitBin, root)
      check second.ok

      let after = readFile(excludePath(root))
      let inside = managedBlock(after)

      # PRIMARY: both hand-written lines survived a rewrite of the block.
      check handAbove in after.splitLines()
      check handBelow in after.splitLines()
      # ...and they are the user's lines, not managed ones: they live OUTSIDE
      # the markers, so a future regeneration will not drop them either.
      check handAbove notin inside
      check handBelow notin inside

      # Secondary: the rewrite did what it was for.
      check "/sibling-b/" in inside
      check "/sibling-a/" in inside
      check markerCount(after, SiblingIgnoreBeginMarker) == 1
      check markerCount(after, SiblingIgnoreEndMarker) == 1

  test "tracked_directory_is_not_ignored":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let scratch = createTempDir("repro-sibling-ignore-tracked-", "")
      defer: removeDir(scratch)
      let root = scratch / "workspace"
      seedWorkspaceRoot(gitBin, root)

      # A REAL source directory the workspace repo tracks...
      createDir(root / "projects")
      writeFile(root / "projects" / "codetracer.toml", "name = \"ct\"\n")
      discard git(gitBin, root, "add", "projects/codetracer.toml")
      discard git(gitBin, root, "commit", "-m", "add projects")

      # ...and a sibling checkout it does not.
      createDir(root / "sibling-checkout")
      writeFile(root / "sibling-checkout" / "file.txt", "hello\n")

      let first = refreshWorkspaceSiblingIgnores(gitBin, root)
      check first.ok
      let firstInside = managedBlock(readFile(excludePath(root)))

      # PRIMARY: a tracked directory never enters the set. If it did, it would
      # disappear from `git status` and its changes would go unnoticed.
      check "/projects/" notin firstInside
      check "/projects" notin firstInside
      check "/sibling-checkout/" in firstInside

      # Now the sibling BECOMES tracked. The next regeneration must drop it.
      discard git(gitBin, root, "add", "-f", "sibling-checkout/file.txt")
      discard git(gitBin, root, "commit", "-m", "absorb sibling")

      let second = refreshWorkspaceSiblingIgnores(gitBin, root)
      check second.ok
      let secondInside = managedBlock(readFile(excludePath(root)))

      # PRIMARY: it left the set.
      check "/sibling-checkout/" notin secondInside
      check "/sibling-checkout" notin secondInside
      check "/projects/" notin secondInside

  test "symlinked_checkout_uses_the_no_slash_form":
    let gitBin = findExe("git")
    if gitBin.len == 0 or defined(windows):
      skip()
    else:
      let scratch = createTempDir("repro-sibling-ignore-symlink-", "")
      defer: removeDir(scratch)
      let root = scratch / "workspace"
      seedWorkspaceRoot(gitBin, root)

      # A real checkout beside the manifests...
      createDir(root / "real-checkout")
      # ...and a worktree/shared-clone style checkout materialized as a
      # symlink to a directory living outside the workspace.
      let elsewhere = scratch / "elsewhere"
      createDir(elsewhere)
      createSymlink(elsewhere, root / "linked-checkout")

      let res = refreshWorkspaceSiblingIgnores(gitBin, root)
      check res.ok
      let inside = managedBlock(readFile(excludePath(root)))

      # PRIMARY: a symlinked checkout is named WITHOUT the trailing slash —
      # git's `name/` form matches directories only and would not match the
      # symlink entry at all.
      check "/linked-checkout" in inside
      check "/linked-checkout/" notin inside

      # PRIMARY (the other half of the distinction): a real directory keeps
      # the trailing slash.
      check "/real-checkout/" in inside
      check "/real-checkout" notin inside

  test "regeneration_is_idempotent":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let scratch = createTempDir("repro-sibling-ignore-idempotent-", "")
      defer: removeDir(scratch)
      let root = scratch / "workspace"
      seedWorkspaceRoot(gitBin, root)
      for name in ["zeta-repo", "alpha-repo", "middle-repo"]:
        createDir(root / name)

      let first = refreshWorkspaceSiblingIgnores(gitBin, root)
      check first.ok
      check first.changed
      let firstBytes = readFile(excludePath(root))

      let second = refreshWorkspaceSiblingIgnores(gitBin, root)
      check second.ok
      let secondBytes = readFile(excludePath(root))

      # PRIMARY: byte-identical. Anything else churns the file on every
      # workspace command.
      check secondBytes == firstBytes
      # A third pass, because a duplicated block only shows up once a
      # previously-written block exists to be mishandled.
      let third = refreshWorkspaceSiblingIgnores(gitBin, root)
      check third.ok
      check readFile(excludePath(root)) == firstBytes

      # Secondary: an unchanged result does not rewrite the file at all.
      check not second.changed
      check not third.changed
      # Secondary: entries are sorted, which is what makes the bytes stable
      # independent of directory-iteration order.
      let inside = managedBlock(firstBytes)
      var entriesOnly: seq[string]
      for line in inside:
        if not line.startsWith("#"):
          entriesOnly.add(line)
      check "/alpha-repo/" in entriesOnly
      check "/middle-repo/" in entriesOnly
      check "/zeta-repo/" in entriesOnly
      check entriesOnly == entriesOnly.sorted()

  test "ensure_root_file_adds_only_that_entry":
    # `git` missing is a hard failure here, not a skip: a skip reads as a pass.
    let gitBin = findExe("git")
    doAssert gitBin.len > 0, "git must be on PATH for this case"
    block:
      let scratch = createTempDir("repro-sibling-ignore-root-file-", "")
      defer: removeDir(scratch)
      let root = scratch / "workspace"
      seedWorkspaceRoot(gitBin, root)
      createDir(root / "sibling-a")
      check refreshWorkspaceSiblingIgnores(gitBin, root).ok

      # A verb mid-edit has just created a manifest directory and is about to
      # `git add` it. Untracked, so a FULL refresh would ignore it now.
      createDir(root / "repos")
      writeFile(root / "repos" / "lib.toml", "remote = \"x\"\n")

      # Start from a block that does not list the index yet.
      block:
        var kept: seq[string]
        for line in readFile(excludePath(root)).splitLines():
          if line != GeneratedIndexIgnoreEntry:
            kept.add(line)
        writeFile(excludePath(root), kept.join("\n"))

      let added = ensureRootFileIgnored(gitBin, root, GeneratedIndexIgnoreEntry)
      check added.ok
      check added.changed
      let inside = managedBlock(readFile(excludePath(root)))
      # PRIMARY: the new manifest directory is still addable.
      check "/repos/" notin inside
      discard git(gitBin, root, "add", "repos")
      # The entry was added, and the entries already written were kept.
      check GeneratedIndexIgnoreEntry in inside
      check "/sibling-a/" in inside
      check LocalSettingsIgnoreEntry in inside

      # Idempotent: a second call leaves the file alone.
      check not ensureRootFileIgnored(gitBin, root,
        GeneratedIndexIgnoreEntry).changed

      # A root that TRACKS the file does not get it ignored.
      let other = scratch / "tracking"
      seedWorkspaceRoot(gitBin, other)
      writeFile(other / "workspace-projects.md", "committed\n")
      discard git(gitBin, other, "add", "workspace-projects.md")
      discard git(gitBin, other, "commit", "-m", "track")
      check ensureRootFileIgnored(gitBin, other, GeneratedIndexIgnoreEntry).ok
      let otherText =
        if fileExists(excludePath(other)): readFile(excludePath(other)) else: ""
      check GeneratedIndexIgnoreEntry notin managedBlock(otherText)

  test "ensure_root_file_reaches_git_in_a_worktree_and_a_nested_root":
    # `git` missing is a hard failure here, not a skip: a skip reads as a pass.
    let gitBin = findExe("git")
    doAssert gitBin.len > 0, "git must be on PATH for this case"
    block:
      let scratch = createTempDir("repro-sibling-ignore-worktree-", "")
      defer: removeDir(scratch)
      let main = scratch / "main"
      seedWorkspaceRoot(gitBin, main)

      # A linked worktree is the workspace root. Its `--absolute-git-dir` is
      # `main/.git/worktrees/linked`, whose `info/exclude` git never reads.
      let linked = scratch / "linked"
      discard git(gitBin, main, "worktree", "add", "-q", "-b", "side", linked)
      check ensureRootFileIgnored(gitBin, linked, GeneratedIndexIgnoreEntry).ok
      writeFile(linked / "workspace-projects.md", "generated\n")
      # PRIMARY: git itself no longer reports the file.
      check git(gitBin, linked, "status", "--porcelain").strip() == ""

      # A root nested below its repository's top level: the entry carries the
      # prefix, because the block is anchored at the top level.
      let nested = main / "sub"
      createDir(nested)
      check ensureRootFileIgnored(gitBin, nested, GeneratedIndexIgnoreEntry).ok
      writeFile(nested / "workspace-projects.md", "generated\n")
      check git(gitBin, main, "status", "--porcelain").strip() == ""
      check "/sub/workspace-projects.md" in managedBlock(readFile(excludePath(main)))

  test "repro_state_is_ignored_before_any_regeneration":
    # `git` missing is a hard failure here, not a skip: a skip reads as a pass.
    let gitBin = findExe("git")
    doAssert gitBin.len > 0, "git must be on PATH for this case"
    block:
      let scratch = createTempDir("repro-sibling-ignore-state-", "")
      defer: removeDir(scratch)
      # No workspace verb has run: there is no managed block at all.
      let root = scratch / "committed-lock"
      seedWorkspaceRoot(gitBin, root)
      check not fileExists(excludePath(root)) or
        managedBlock(readFile(excludePath(root))).len == 0

      let added = ensureReproStateIgnored(gitBin, root)
      check added.ok
      check added.changed
      check managedBlock(readFile(excludePath(root))).contains(
        ReproStateDirIgnoreEntry)
      # What the managed commit hooks file on the first commit.
      createDir(root / ".repro" / "build" / "reports")
      writeFile(root / ".repro" / "build" / "reports" / "post-commit-lock.log",
        "no-lock-failed\n")
      # PRIMARY: git itself has nothing to report.
      check git(gitBin, root, "status", "--porcelain").strip() == ""
      # Idempotent: a second call leaves the file alone.
      check not ensureReproStateIgnored(gitBin, root).changed
      # The real-directory form: the entry does not also hide a FILE of
      # that name elsewhere, and a full regeneration agrees on the spelling.
      check refreshWorkspaceSiblingIgnores(gitBin, root).entries.contains(
        ReproStateDirIgnoreEntry)

      # A root that TRACKS something under `.repro/` (the native-root layout
      # commits its marker there): only the disposable tree is ignored.
      let native = scratch / "native-root"
      seedWorkspaceRoot(gitBin, native)
      createDir(native / ".repro" / "workspace")
      writeFile(native / ".repro" / "workspace" / "workspace.toml", "x = 1\n")
      discard git(gitBin, native, "add", ".repro")
      discard git(gitBin, native, "commit", "-m", "marker")
      check ensureReproStateIgnored(gitBin, native).ok
      let nativeBlock = managedBlock(readFile(excludePath(native)))
      check ReproDisposableTreeIgnoreEntry in nativeBlock
      check ReproStateDirIgnoreEntry notin nativeBlock
      createDir(native / ".repro" / "build" / "reports")
      writeFile(native / ".repro" / "build" / "reports" / "x.log", "x\n")
      check git(gitBin, native, "status", "--porcelain").strip() == ""
      # A new durable file beside the tracked marker is still reported.
      writeFile(native / ".repro" / "workspace" / "signing.key", "k\n")
      check git(gitBin, native, "status", "--porcelain").strip() ==
        "?? .repro/workspace/signing.key"

      # A nested root: the entry carries the prefix, as for the index.
      let nested = native / "sub"
      createDir(nested)
      removeFile(native / ".repro" / "workspace" / "signing.key")
      check ensureReproStateIgnored(gitBin, nested).ok
      createDir(nested / ".repro" / "build")
      writeFile(nested / ".repro" / "build" / "y.log", "y\n")
      check git(gitBin, native, "status", "--porcelain").strip() == ""
      check "/sub/.repro/" in managedBlock(readFile(excludePath(native)))
