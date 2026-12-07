## Deletes whose target came from committed content, and could name a
## directory or file the command does not own.
##
##   * `repro develop --all --reset` re-clones a drifted dependency checkout
##     by deleting it first. A lock dependency is placed at `../<name>` beside
##     the workspace, and the name is the lock's, so a lock naming a
##     dependency after any directory beside the workspace (a plain directory,
##     or another repository) made `--reset` delete it and clone the lock's
##     url in its place. Now it deletes only a git checkout one of whose
##     remotes names the lock url's repository, and refuses anything else.
##   * `repro ws sets remove <name> --prune-orphan-repos` deletes the repo
##     fragments only the removed definition referenced. `includes` and
##     `member_repos` are the definition's, and Nim's `/` folds `..`, so
##     `includes = ["../x.toml"]` or `member_repos = ["../../y"]` deleted
##     files outside the manifest repo (and an `.md` beside them). Now only a
##     `.toml` strictly beneath `repos/` is pruned.
##
## A committed symbolic link defeated both checks while they compared
## spellings only: `repos/evil -> ../../outside` (or `repos` itself as a link)
## made `repos/evil/x.toml` look beneath `repos/` and the prune deleted the
## file it pointed at, and `--reset` handed a `../<name>` that is a link to a
## checkout elsewhere to `removeDir`, which emptied that checkout (`.git`
## included) and then failed on the link. A link on the way to the target
## did the same: a repository's committed `vendor -> ../elsewhere` placed a
## dependency at `vendor/<name>`, which resolved to a checkout elsewhere that
## `--reset` then deleted. Now a delete steered by committed content goes
## through no link below its root, and `--reset` refuses a link at the target
## or on its path.
##
## The half-clone cleanup of a clone (`executeClone`) had the same defect:
## it deleted the resolved target of a directory without `.git` at a manifest
## checkout path, so a path through a committed `vendor -> ../elsewhere`, or a
## link at the checkout path itself, emptied a directory outside the
## workspace. Now a clone refuses a link on the way to its target, its
## cleanup deletes through no link below the workspace root, and a link at the
## checkout path is refused as an occupied target, neither followed nor
## deleted. The refusal carries its own
## remedy to the user, not the one for an unreadable remote.
## `--force-sync` (`git reset --hard` + `git clean -ffdx`) overwrote a
## checkout outside the workspace through the same links, and a plain
## `repro sync` fast-forwarded one, as did `sync --mainline` and
## `workspace pull`. Each now refuses a link at the checkout path or on the
## way to it, and leaves the checkout outside untouched.
##
## Each case plants victims holding a file, runs the command, and asserts the
## victims survive and the refusal says REFUSED. The reset case first runs
## `--dry-run`, which must refuse the same victims rather than announce a
## reset. A positive control in the reset case (a real drifted checkout of the
## dependency) is still reset to the locked revision. Before the fix every
## victim was deleted.
##
## No mocks: real git repositories and the built `./build/bin/repro`.

import std/[os, osproc, strtabs, strutils, tempfiles, unittest]

import repro_test_support/reasoned_skip

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

let reproBin = getEnv("REPROBUILD_REPRO",
  repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt))

proc q(s: string): string = quoteShell(s)

const Git = "git -c user.name=t -c user.email=t@example.invalid " &
  "-c commit.gpgsign=false -c init.defaultBranch=main"

proc sh(cmd: string; cwd = "";
    env: StringTableRef = nil): tuple[code: int; output: string] =
  let res = execCmdEx(cmd, env = env,
    workingDir = (if cwd.len > 0: cwd else: getCurrentDir()))
  (res.exitCode, res.output)

proc must(cmd: string; cwd = ""): string =
  let r = sh(cmd, cwd)
  if r.code != 0:
    raise newException(OSError, cmd & " failed:\n" & r.output)
  r.output.strip()

proc dep(name, url, rev, depends: string): string =
  "{ name = \"" & name & "\", path = \"" &
  (if name == "app": "." else: "../" & name) &
  "\", coord_kind = \"vcs\", url = \"" & url & "\", revision = \"" & rev &
  "\", integrity = \"git-sha1:" & rev &
  "\", version = \"\", visibility = \"public\", participation = \"\"" &
  ", depends = \"" & depends & "\", groups = \"\" }"

proc isolatedEnv(root: string): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  for k, v in envPairs(): result[k] = v
  result["REPRO_WORKSPACE_CLONES"] = root / "clones"
  result["REPRO_MANIFEST_CACHE"] = root / "manifests"

suite "deletes fed by lock and manifest values stay on what they own":

  test "develop --all --reset deletes only a checkout of the dependency":
    when defined(windows):
      skip("POSIX shell fixture")
    else:
      require fileExists(reproBin)
      let root = createTempDir("repro-reset-victims-", "")
      defer: removeDir(root)
      let lib = root / "lib.git"
      discard must(Git & " init -q --bare " & q(lib))
      discard must(Git & " clone -q " & q(lib) & " " & q(root / "lib-work"))
      writeFile(root / "lib-work" / "f.txt", "one\n")
      discard must(Git & " add f.txt && " & Git & " commit -q -m one", root / "lib-work")
      let locked = must("git rev-parse HEAD", root / "lib-work")
      writeFile(root / "lib-work" / "f.txt", "two\n")
      discard must(Git & " commit -q -am two && " & Git & " push -q origin HEAD",
        root / "lib-work")
      # Victims beside the workspace: a plain directory and an unrelated repo.
      createDir(root / "victim-plain")
      writeFile(root / "victim-plain" / "keep.txt", "precious\n")
      createDir(root / "victim-repo")
      discard must(Git & " init -q", root / "victim-repo")
      writeFile(root / "victim-repo" / "keep.txt", "precious\n")
      discard must(Git & " add keep.txt && " & Git & " commit -q -m v",
        root / "victim-repo")
      # Positive control: a real checkout of the dependency, at its tip.
      discard must(Git & " clone -q " & q(lib) & " " & q(root / "real-dep"))
      let app = root / "app"
      createDir(app)
      discard must(Git & " init -q", app)
      writeFile(app / "README", "app\n")
      discard must(Git & " add README && " & Git & " commit -q -m seed", app)
      let appRev = must("git rev-parse HEAD", app)
      let libUrl = "file://" & lib
      writeFile(app / "repro.lock",
        "schema = \"reprobuild.solved-graph-lock.v2\"\n\n[lock]\n" &
        "platform = \"x86_64-linux\"\noptimal = true\n" &
        "inputs_digest = \"reset-fixture\"\nvariants = []\npackages = []\n" &
        "deps = [" & dep("app", "file://" & app, appRev,
          "victim-plain,victim-repo,real-dep") & ", " &
        dep("victim-plain", libUrl, locked, "") & ", " &
        dep("victim-repo", libUrl, locked, "") & ", " &
        dep("real-dep", libUrl, locked, "") & "]\n")
      discard must(Git & " add -A && " & Git & " commit -q -m lock", app)
      let tipHead = must("git rev-parse HEAD", root / "real-dep")
      # The preview gives the real run's answer: the victims are refused, not
      # announced as "would-reset", and nothing moves.
      let preview = sh(q(reproBin) &
        " develop --all --reset --dry-run --tool-provisioning=path 2>&1",
        app, isolatedEnv(root))
      checkpoint(preview.output)
      check preview.code != 0
      check "refused victim-plain" in preview.output
      check "refused victim-repo" in preview.output
      check "would reset drifted checkout of real-dep" in preview.output
      check fileExists(root / "victim-plain" / "keep.txt")
      check fileExists(root / "victim-repo" / "keep.txt")
      check must("git rev-parse HEAD", root / "real-dep") == tipHead
      let r = sh(q(reproBin) & " develop --all --reset --tool-provisioning=path 2>&1",
        app, isolatedEnv(root))
      checkpoint(r.output)
      check r.code != 0
      check "REFUSED" in r.output
      check fileExists(root / "victim-plain" / "keep.txt") and
        readFile(root / "victim-plain" / "keep.txt") == "precious\n"
      check fileExists(root / "victim-repo" / "keep.txt") and
        readFile(root / "victim-repo" / "keep.txt") == "precious\n"
      # The control is still moved to the lock.
      check must("git rev-parse HEAD", root / "real-dep") == locked

  test "sets remove --prune-orphan-repos prunes only fragments under repos/":
    when defined(windows):
      skip("POSIX shell fixture")
    else:
      require fileExists(reproBin)
      let root = createTempDir("repro-prune-victims-", "")
      defer: removeDir(root)
      let ws = root / "workspace"
      createDir(ws / "projects")
      createDir(ws / "repos")
      for f in ["victim-include.toml", "victim-include.md", "victim-member.toml"]:
        writeFile(root / f, "precious\n")
      writeFile(ws / "repos" / "real.toml", "precious\n")
      writeFile(ws / "projects" / "evil.toml",
        "schema = \"reprobuild.workspace.project.v1\"\n\n" &
        "includes = [\n  \"../victim-include.toml\",\n  \"repos/real.toml\",\n]\n" &
        "member_repos = [\"../../victim-member\"]\n\n" &
        "[project]\nname = \"evil\"\n")
      discard must(Git & " init -q " & q(ws))
      discard must(Git & " add -A && " & Git & " commit -q -m fixture", ws)
      let r = sh(q(reproBin) & " ws sets remove evil --prune-orphan-repos " &
        "--workspace-root=" & q(ws) & " 2>&1", ws, isolatedEnv(root))
      checkpoint(r.output)
      check "REFUSED" in r.output
      for f in ["victim-include.toml", "victim-include.md", "victim-member.toml"]:
        checkpoint(f)
        check fileExists(root / f)
      # The fragment it really orphaned is pruned, and the removal committed.
      check not fileExists(ws / "repos" / "real.toml")
      check not fileExists(ws / "projects" / "evil.toml")
      check r.code == 0

  test "sets remove --prune-orphan-repos deletes nothing through a committed symlink":
    when defined(windows):
      skip("POSIX symlinks in the committed fixture")
    else:
      require fileExists(reproBin)
      let root = createTempDir("repro-prune-symlinks-", "")
      defer: removeDir(root)
      # Two manifest repos: one whose `repos/evil` is a committed link to a
      # directory outside it, one whose `repos` itself is that link.
      let outside1 = root / "outside1"
      let outside2 = root / "outside2"
      createDir(outside1)
      createDir(outside2)
      let victims = @[outside1 / "victim.toml", outside1 / "victim.md",
        outside1 / "inc.toml", outside1 / "inc.md",
        outside2 / "victim2.toml", outside2 / "victim2.md"]
      for v in victims: writeFile(v, "precious\n")
      let ws1 = root / "ws1"
      createDir(ws1 / "projects")
      createDir(ws1 / "repos")
      createSymlink("../../outside1", ws1 / "repos" / "evil")
      writeFile(ws1 / "repos" / "real.toml", "precious\n")
      writeFile(ws1 / "projects" / "evil.toml",
        "schema = \"reprobuild.workspace.project.v1\"\n\n" &
        "includes = [\"repos/evil/inc.toml\", \"repos/real.toml\"]\n" &
        "member_repos = [\"evil/victim\"]\n\n" &
        "[project]\nname = \"evil\"\n")
      let ws2 = root / "ws2"
      createDir(ws2 / "projects")
      createSymlink("../outside2", ws2 / "repos")
      writeFile(ws2 / "projects" / "evil.toml",
        "schema = \"reprobuild.workspace.project.v1\"\n\n" &
        "member_repos = [\"victim2\"]\n\n" &
        "[project]\nname = \"evil\"\n")
      for ws in [ws1, ws2]:
        discard must(Git & " init -q " & q(ws))
        discard must(Git & " add -A && " & Git & " commit -q -m fixture", ws)
      check must("git ls-files -s repos/evil", ws1).startsWith("120000")
      check must("git ls-files -s repos", ws2).startsWith("120000")
      let r1 = sh(q(reproBin) & " ws sets remove evil --prune-orphan-repos " &
        "--workspace-root=" & q(ws1) & " 2>&1", ws1, isolatedEnv(root))
      checkpoint(r1.output)
      check "REFUSED" in r1.output
      check "symbolic link" in r1.output
      # The fragment it really orphaned is still pruned, and committed.
      check not fileExists(ws1 / "repos" / "real.toml")
      check not fileExists(ws1 / "projects" / "evil.toml")
      check r1.code == 0
      let r2 = sh(q(reproBin) & " ws sets remove evil --prune-orphan-repos " &
        "--workspace-root=" & q(ws2) & " 2>&1", ws2, isolatedEnv(root))
      checkpoint(r2.output)
      check "REFUSED" in r2.output
      check "symbolic link" in r2.output
      check r2.code == 0
      for v in victims:
        checkpoint(v)
        check fileExists(v) and readFile(v) == "precious\n"

  test "develop --all --reset does not delete through a symlinked target":
    when defined(windows):
      skip("POSIX symlink fixture")
    else:
      require fileExists(reproBin)
      let root = createTempDir("repro-reset-symlink-", "")
      defer: removeDir(root)
      let lib = root / "lib.git"
      discard must(Git & " init -q --bare " & q(lib))
      discard must(Git & " clone -q " & q(lib) & " " & q(root / "lib-work"))
      writeFile(root / "lib-work" / "f.txt", "one\n")
      discard must(Git & " add f.txt && " & Git & " commit -q -m one", root / "lib-work")
      let locked = must("git rev-parse HEAD", root / "lib-work")
      writeFile(root / "lib-work" / "f.txt", "two\n")
      discard must(Git & " commit -q -am two && " & Git & " push -q origin HEAD",
        root / "lib-work")
      # `../linkdep` is a link to a real, drifted checkout of the dependency
      # elsewhere, holding an untracked file.
      createDir(root / "elsewhere")
      let real = root / "elsewhere" / "realdep"
      discard must(Git & " clone -q " & q(lib) & " " & q(real))
      writeFile(real / "untracked-keep.txt", "precious\n")
      let realHead = must("git rev-parse HEAD", real)
      createSymlink("elsewhere/realdep", root / "linkdep")
      let app = root / "app"
      createDir(app)
      discard must(Git & " init -q", app)
      writeFile(app / "README", "app\n")
      discard must(Git & " add README && " & Git & " commit -q -m seed", app)
      let appRev = must("git rev-parse HEAD", app)
      writeFile(app / "repro.lock",
        "schema = \"reprobuild.solved-graph-lock.v2\"\n\n[lock]\n" &
        "platform = \"x86_64-linux\"\noptimal = true\n" &
        "inputs_digest = \"reset-symlink-fixture\"\nvariants = []\n" &
        "packages = []\n" &
        "deps = [" & dep("app", "file://" & app, appRev, "linkdep") & ", " &
        dep("linkdep", "file://" & lib, locked, "") & "]\n")
      discard must(Git & " add -A && " & Git & " commit -q -m lock", app)
      let r = sh(q(reproBin) & " develop --all --reset --tool-provisioning=path 2>&1",
        app, isolatedEnv(root))
      checkpoint(r.output)
      check r.code != 0
      check "REFUSED" in r.output
      check symlinkExists(root / "linkdep")
      check fileExists(real / "untracked-keep.txt") and
        readFile(real / "untracked-keep.txt") == "precious\n"
      check dirExists(real / ".git")
      check must("git rev-parse HEAD", real) == realHead

  test "develop --all --reset does not delete through a committed link on the target's path":
    when defined(windows):
      skip("POSIX symlink fixture")
    else:
      require fileExists(reproBin)
      let root = createTempDir("repro-reset-nested-link-", "")
      defer: removeDir(root)
      let lib = root / "lib.git"
      discard must(Git & " init -q --bare " & q(lib))
      discard must(Git & " clone -q " & q(lib) & " " & q(root / "lib-work"))
      writeFile(root / "lib-work" / "f.txt", "one\n")
      discard must(Git & " add f.txt && " & Git & " commit -q -m one", root / "lib-work")
      let locked = must("git rev-parse HEAD", root / "lib-work")
      writeFile(root / "lib-work" / "f.txt", "two\n")
      discard must(Git & " commit -q -am two && " & Git & " push -q origin HEAD",
        root / "lib-work")
      # A real, drifted checkout of the dependency two levels from the
      # workspace, holding an untracked file. No placement rule names it.
      let real = root / "elsewhere" / "linkdep"
      createDir(root / "elsewhere")
      discard must(Git & " clone -q " & q(lib) & " " & q(real))
      writeFile(real / "untracked-keep.txt", "precious\n")
      let realHead = must("git rev-parse HEAD", real)
      # The app commits `vendor -> ../elsewhere`, so the nested placement
      # `vendor/linkdep` is a git checkout and resolves to it.
      let app = root / "app"
      createDir(app)
      discard must(Git & " init -q", app)
      createSymlink("../elsewhere", app / "vendor")
      writeFile(app / "README", "app\n")
      discard must(Git & " add -A && " & Git & " commit -q -m seed", app)
      check must("git ls-files -s vendor", app).startsWith("120000")
      let appRev = must("git rev-parse HEAD", app)
      writeFile(app / "repro.lock",
        "schema = \"reprobuild.solved-graph-lock.v2\"\n\n[lock]\n" &
        "platform = \"x86_64-linux\"\noptimal = true\n" &
        "inputs_digest = \"reset-nested-link-fixture\"\nvariants = []\n" &
        "packages = []\n" &
        "deps = [" & dep("app", "file://" & app, appRev, "linkdep") & ", " &
        dep("linkdep", "file://" & lib, locked, "") & "]\n")
      discard must(Git & " add -A && " & Git & " commit -q -m lock", app)
      for dry in [true, false]:
        let r = sh(q(reproBin) & " develop --all --reset --tool-provisioning=path" &
          (if dry: " --dry-run" else: "") & " 2>&1", app, isolatedEnv(root))
        checkpoint(r.output)
        check r.code != 0
        check "REFUSED" in r.output
        check "symbolic link" in r.output
        check symlinkExists(app / "vendor")
        check fileExists(real / "untracked-keep.txt") and
          readFile(real / "untracked-keep.txt") == "precious\n"
        check dirExists(real / ".git")
        check must("git rev-parse HEAD", real) == realHead

  test "a half-clone cleanup deletes nothing through a link on the checkout path":
    # `executeClone` used to remove a directory without `.git` at a checkout
    # path before it cloned there (taking it for an interrupted clone's
    # leftover; it now never deletes an occupied target). It removed the
    # RESOLVED directory, so a manifest path that ran through a
    # link emptied a directory outside the workspace: `vendor -> ../elsewhere`
    # committed above `vendor/dep`, or a link at the checkout path itself.
    when defined(windows):
      skip("POSIX symlinks in the committed fixture")
    else:
      require fileExists(reproBin)
      let root = createTempDir("repro-clone-cleanup-link-", "")
      defer: removeDir(root)
      let lib = root / "lib.git"
      discard must(Git & " init -q --bare " & q(lib))
      discard must(Git & " clone -q " & q(lib) & " " & q(root / "lib-work"))
      writeFile(root / "lib-work" / "f.txt", "one\n")
      discard must(Git & " add f.txt && " & Git & " commit -q -m one && " &
        Git & " push -q origin HEAD:main", root / "lib-work")
      # Directories outside the workspace, not git checkouts, each holding a
      # file: what the two checkout paths resolve to.
      let nested = root / "elsewhere" / "dep"
      let leafTarget = root / "elsewhere2"
      createDir(nested)
      createDir(leafTarget)
      writeFile(nested / "keep.txt", "precious\n")
      writeFile(leafTarget / "keep.txt", "precious\n")
      let ws = root / "ws"
      createDir(ws / "projects")
      createDir(ws / "repos")
      createSymlink("../elsewhere", ws / "vendor")
      createSymlink("../elsewhere2", ws / "leaf")
      proc fragment(name, path: string): string =
        "schema = \"reprobuild.workspace.repo.v2\"\n\n[repo]\n" &
        "mainline = \"main\"\nname = \"" & name & "\"\npath = \"" & path &
        "\"\nremote = \"origin\"\nrevision = \"main\"\n"
      writeFile(ws / "repos" / "dep.toml", fragment("dep", "vendor/dep"))
      writeFile(ws / "repos" / "leafdep.toml", fragment("leafdep", "leaf"))
      writeFile(ws / "projects" / "linked.toml",
        "schema = \"reprobuild.workspace.project.v1\"\n\n" &
        "[project]\nname = \"linked\"\n\n" &
        "[[remote]]\nname = \"origin\"\nfetch = \"file://" & lib & "\"\n\n" &
        "includes = [\"repos/dep.toml\", \"repos/leafdep.toml\"]\n")
      discard must(Git & " init -q " & q(ws))
      discard must(Git & " add -A && " & Git & " commit -q -m fixture", ws)
      check must("git ls-files -s vendor", ws).startsWith("120000")
      check must("git ls-files -s leaf", ws).startsWith("120000")
      let r = sh(q(reproBin) & " workspace enable linked --workspace-root=" &
        q(ws) & " 2>&1", ws, isolatedEnv(root))
      checkpoint(r.output)
      # Nothing outside the workspace was deleted, or cloned into.
      for victim in [nested, leafTarget]:
        checkpoint(victim)
        check fileExists(victim / "keep.txt") and
          readFile(victim / "keep.txt") == "precious\n"
        check not dirExists(victim / ".git")
      # A link on the way to the checkout is refused, and the run says so,
      # with the refusal's own remedy and not the one for an unreadable
      # remote.
      check r.code != 0
      check "REFUSED to clone newly-declared repo 'vendor/dep'" in r.output
      check "REFUSED: not cloning into " & (ws / "vendor" / "dep") & ": " &
        (ws / "vendor") & " is a symbolic link" in r.output
      check "Remedy: remove or replace the link yourself" in r.output
      check "ensure read access" notin r.output
      check symlinkExists(ws / "vendor")
      # A link AT the checkout path is neither followed nor deleted: the
      # clone executor deletes only what it created, so an occupied target
      # (a link included) is refused and left as it is (CLI/sync.md §
      # "Automatic cloning of missing repositories").
      check symlinkExists(ws / "leaf")
      check "REFUSED: not cloning into " & (ws / "leaf") & ": it is " &
        "occupied by a symbolic link" in r.output

  test "force-sync does not reset or clean through a link on the checkout path":
    # `--force-sync` overwrites a dirty checkout with `git reset --hard` and
    # `git clean -ffdx`. A manifest checkout path that ran through a link
    # (`vendor -> ../elsewhere` above `vendor/dep`, or a link at `leaf`
    # itself) made both run in a checkout outside the workspace, deleting
    # its untracked files and its commits' work, at exit 0.
    when defined(windows):
      skip("POSIX symlinks in the committed fixture")
    else:
      require fileExists(reproBin)
      let root = createTempDir("repro-force-reset-link-", "")
      defer: removeDir(root)
      let lib = root / "lib.git"
      discard must(Git & " init -q --bare " & q(lib))
      discard must(Git & " clone -q " & q(lib) & " " & q(root / "lib-work"))
      writeFile(root / "lib-work" / "f.txt", "one\n")
      discard must(Git & " add f.txt && " & Git & " commit -q -m one && " &
        Git & " push -q origin HEAD:main", root / "lib-work")
      # Checkouts of the repo outside the workspace, each with a commit of
      # its own, an edit and an untracked file: what force-sync would take.
      let nested = root / "elsewhere" / "dep"
      let leafTarget = root / "elsewhere2"
      createDir(root / "elsewhere")
      var heads: seq[string]
      for victim in [nested, leafTarget]:
        discard must(Git & " clone -q " & q(lib) & " " & q(victim))
        writeFile(victim / "mine.txt", "mine\n")
        discard must(Git & " add mine.txt && " & Git & " commit -q -m mine",
          victim)
        writeFile(victim / "f.txt", "edited\n")
        writeFile(victim / "untracked-keep.txt", "precious\n")
        heads.add(must("git rev-parse HEAD", victim))
      let ws = root / "ws"
      createDir(ws / "projects")
      createDir(ws / "repos")
      createSymlink("../elsewhere", ws / "vendor")
      createSymlink("../elsewhere2", ws / "leaf")
      proc fragment(name, path: string): string =
        "schema = \"reprobuild.workspace.repo.v2\"\n\n[repo]\n" &
        "mainline = \"main\"\nname = \"" & name & "\"\npath = \"" & path &
        "\"\nremote = \"origin\"\nrevision = \"main\"\n"
      writeFile(ws / "repos" / "dep.toml", fragment("dep", "vendor/dep"))
      writeFile(ws / "repos" / "leafdep.toml", fragment("leafdep", "leaf"))
      writeFile(ws / "projects" / "linked.toml",
        "schema = \"reprobuild.workspace.project.v1\"\n\n" &
        "[project]\nname = \"linked\"\n\n" &
        "[[remote]]\nname = \"origin\"\nfetch = \"file://" & lib & "\"\n\n" &
        "includes = [\"repos/dep.toml\", \"repos/leafdep.toml\"]\n")
      discard must(Git & " init -q " & q(ws))
      discard must(Git & " add -A && " & Git & " commit -q -m fixture", ws)
      check must("git ls-files -s vendor", ws).startsWith("120000")
      check must("git ls-files -s leaf", ws).startsWith("120000")
      let r = sh(q(reproBin) & " workspace sync linked --workspace-root=" &
        q(ws) & " --force-sync --yes 2>&1", ws, isolatedEnv(root))
      checkpoint(r.output)
      # Nothing outside the workspace was reset or cleaned.
      for i, victim in [nested, leafTarget]:
        checkpoint(victim)
        check must("git rev-parse HEAD", victim) == heads[i]
        check readFile(victim / "f.txt") == "edited\n"
        check fileExists(victim / "mine.txt")
        check fileExists(victim / "untracked-keep.txt") and
          readFile(victim / "untracked-keep.txt") == "precious\n"
      # Both are refused, each naming its link, with a remedy.
      check r.code != 0
      check "REFUSED: not force-resetting " & (ws / "vendor" / "dep") &
        ": " & (ws / "vendor") & " is a symbolic link" in r.output
      check "REFUSED: not force-resetting " & (ws / "leaf") & ": " &
        (ws / "leaf") & " is a symbolic link" in r.output
      check "Remedy: remove or replace the link yourself" in r.output
      check symlinkExists(ws / "vendor") and symlinkExists(ws / "leaf")

  test "sync, sync --mainline and pull update nothing through a link on the checkout path":
    # A plain `repro sync` fast-forwards a clean checkout that is behind its
    # remote, `sync --mainline` fast-forwards it onto the mainline, and
    # `workspace pull` converges it onto the manifest revision. A manifest
    # checkout path that ran through a link (`vendor -> ../elsewhere` above
    # `vendor/dep`, or a link at `leaf` itself) made each of them write the
    # tracked files of a checkout outside the workspace.
    when defined(windows):
      skip("POSIX symlinks in the committed fixture")
    else:
      require fileExists(reproBin)
      let root = createTempDir("repro-sync-link-", "")
      defer: removeDir(root)
      let lib = root / "lib.git"
      discard must(Git & " init -q --bare " & q(lib))
      discard must(Git & " clone -q " & q(lib) & " " & q(root / "lib-work"))
      writeFile(root / "lib-work" / "f.txt", "one\n")
      discard must(Git & " add f.txt && " & Git & " commit -q -m one && " &
        Git & " push -q origin HEAD:main", root / "lib-work")
      # Clean checkouts of the repo outside the workspace, at the first
      # commit and tracking `main`: what the links lead to.
      let nested = root / "elsewhere" / "dep"
      let leafTarget = root / "elsewhere2"
      createDir(root / "elsewhere")
      for victim in [nested, leafTarget]:
        discard must(Git & " clone -q --branch main " & q(lib) & " " &
          q(victim))
      let first = must("git rev-parse HEAD", nested)
      let ws = root / "ws"
      createDir(ws / "projects")
      createDir(ws / "repos")
      createDir(ws / ".repro")
      createSymlink("../elsewhere", ws / "vendor")
      createSymlink("../elsewhere2", ws / "leaf")
      proc fragment(name, path: string): string =
        "schema = \"reprobuild.workspace.repo.v2\"\n\n[repo]\n" &
        "mainline = \"main\"\nname = \"" & name & "\"\npath = \"" & path &
        "\"\nremote = \"origin\"\nrevision = \"main\"\n"
      writeFile(ws / "repos" / "dep.toml", fragment("dep", "vendor/dep"))
      writeFile(ws / "repos" / "leafdep.toml", fragment("leafdep", "leaf"))
      writeFile(ws / "repos" / "realdep.toml", fragment("realdep", "real"))
      writeFile(ws / "projects" / "linked.toml",
        "schema = \"reprobuild.workspace.project.v1\"\n\n" &
        "[project]\nname = \"linked\"\n\n" &
        "[[remote]]\nname = \"origin\"\nfetch = \"file://" & lib & "\"\n\n" &
        "includes = [\"repos/dep.toml\", \"repos/leafdep.toml\", " &
        "\"repos/realdep.toml\"]\n")
      writeFile(ws / ".repro" / "workspace-state.toml",
        "schema = \"reprobuild.workspace.state.v1\"\n\n" &
        "[workspace]\nproject = \"linked\"\nprojects = [\"linked\"]\n")
      discard must(Git & " init -q " & q(ws))
      discard must(Git & " add -A && " & Git & " commit -q -m fixture", ws)
      check must("git ls-files -s vendor", ws).startsWith("120000")
      check must("git ls-files -s leaf", ws).startsWith("120000")
      # The positive control: a real checkout in the workspace, at the
      # first commit as well.
      discard must(Git & " clone -q --branch main " & q(lib) & " " &
        q(ws / "real"))
      # The remote moves on.
      writeFile(root / "lib-work" / "f.txt", "two\n")
      discard must(Git & " commit -q -am two && " & Git &
        " push -q origin HEAD:main", root / "lib-work")
      let second = must("git rev-parse HEAD", root / "lib-work")
      proc outsideUntouched() =
        for victim in [nested, leafTarget]:
          checkpoint(victim)
          check must("git rev-parse HEAD", victim) == first
          check readFile(victim / "f.txt") == "one\n"
          check must("git status --porcelain", victim) == ""
        check symlinkExists(ws / "vendor") and symlinkExists(ws / "leaf")
      let wsArg = " --workspace-root=" & q(ws)
      let synced = sh(q(reproBin) & " workspace sync linked" & wsArg &
        " 2>&1", ws, isolatedEnv(root))
      checkpoint(synced.output)
      outsideUntouched()
      check must("git rev-parse HEAD", ws / "real") == second
      check synced.code != 0
      check "REFUSED: not fast-forwarding " & (ws / "vendor" / "dep") & ": " &
        (ws / "vendor") & " is a symbolic link" in synced.output
      check "REFUSED: not fast-forwarding " & (ws / "leaf") & ": " &
        (ws / "leaf") & " is a symbolic link" in synced.output
      check "Remedy: remove or replace the link yourself" in synced.output
      let mainline = sh(q(reproBin) & " workspace sync linked" & wsArg &
        " --mainline --json 2>&1", ws, isolatedEnv(root))
      checkpoint(mainline.output)
      outsideUntouched()
      check mainline.code != 0
      check "checkout_through_link" in mainline.output
      check "REFUSED: not syncing " & (ws / "vendor" / "dep") in
        mainline.output
      check "REFUSED: not syncing " & (ws / "leaf") in mainline.output
      let pulled = sh(q(reproBin) & " workspace pull" & wsArg & " 2>&1", ws,
        isolatedEnv(root))
      checkpoint(pulled.output)
      outsideUntouched()
      check pulled.code != 0
      check "REFUSED: not converging " & (ws / "vendor" / "dep") in
        pulled.output
      check "REFUSED: not converging " & (ws / "leaf") in pulled.output
