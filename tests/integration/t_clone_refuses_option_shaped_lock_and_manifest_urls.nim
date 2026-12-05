## `repro develop --all`, `repro workspace enable`, `repro ws sync` and
## `repro ws pull` refuse a lock or manifest url that git would read as an
## option, and nothing runs.
##
## Each of them clones a url taken from committed content: `develop --all`
## the `url` a `repro.lock` records for a dependency, the workspace verbs the
## `fetch` of a project's `[[remote]]` composed with a repo fragment's name.
## A teammate's commit or a pull request chooses those values. `executeClone`
## ran `git clone --no-local <url> <target>` with no end-of-options marker, so
## a url such as `--upload-pack=touch <marker>;false` was read as an option.
## git then takes the target as the repository, and when the target path
## holds a `:` (a lock dependency named `evil:x` is placed at `../evil:x`; a
## manifest may declare `path = "evil:y"`) it is a local-transport url, and
## git runs the upload-pack command through the shell. Before the fix every
## one of the four commands below created its marker. It is the clone-side
## sibling of `t_lock_update_refuses_lock_values_git_would_read_as_options`.
##
## Asserted, per command: the marker does not exist; the refusal says the
## value begins with '-' and shows it only escaped and double-quoted; no
## partial clone is left behind (no target directory, no directory git would
## have created for the url-as-repository in the command's working
## directory, no shared-clone cache entry for the url); and the command exits
## non-zero, except `workspace enable`, which records the membership and
## exits 0 when the manifest cannot be resolved yet ("nothing was checked
## out"), as it does for any unresolvable manifest.
##
## The CLI refuses those values before the clone action is built (the
## manifest resolver at load, `repro develop` before it places a
## dependency), so a third case drives the workspace-VCS executor itself,
## which every clone and fetch above goes through: a clone action whose url is
## an option and a fetch action whose remote name is one are refused with
## `argv-value-refused` and run no git. Before the fix both markers were
## created: `git fetch --upload-pack=<cmd>` with no other positional fetches
## the checkout's `origin`, a local path, through that command.
##
## Test-double policy: NO mocks, doubles or fakes. Real git repositories and
## a bare origin, and the real `./build/bin/repro`. The shared clone cache and
## the manifest cache are redirected into the scratch directory, so nothing
## outside it is written.

import std/[os, osproc, strtabs, strutils, tempfiles, unittest]

import repro_build_engine
import git_actions
import git_tool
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

proc dep(name, path, url, rev, depends: string): string =
  "{ name = \"" & name & "\", path = \"" & path &
  "\", coord_kind = \"vcs\", url = \"" & url & "\", revision = \"" & rev &
  "\", integrity = \"git-sha1:" & rev &
  "\", version = \"\", visibility = \"public\", participation = \"\"" &
  ", depends = \"" & depends & "\", groups = \"\" }"

proc shownOnlyQuoted(output, value: string) =
  ## Every occurrence of ``value`` in ``output`` is inside a double-quoted
  ## span (an escaped value carries no bare quote), so it reads as data.
  for line in output.splitLines():
    var at = line.find(value)
    while at >= 0:
      var quotes = 0
      for i in 0 ..< at:
        if line[i] == '"' and (i == 0 or line[i - 1] != '\\'): inc quotes
      checkpoint("shown: " & line)
      check quotes mod 2 == 1
      at = line.find(value, at + 1)

proc noCacheEntryFor(clones: string) =
  ## No shared-clone cache entry (or its lock file) was made for the url.
  if dirExists(clones):
    for path in walkDirRec(clones, yieldFilter = {pcFile, pcDir}):
      checkpoint("cache entry: " & path)
      check "upload-pack" notin path

suite "clone urls git would read as options are refused":

  test "develop --all refuses a repro.lock url that is an option":
    when defined(windows):
      skip("POSIX shell fixture: the marker command runs through /bin/sh")
    else:
      require fileExists(reproBin)
      let root = createTempDir("repro-clone-argv-lock-", "")
      defer: removeDir(root)
      # A real origin, so the pinned revision is a real commit id and the
      # only thing wrong with the dependency is its url.
      let libWork = root / "lib-work"
      createDir(libWork)
      discard must(Git & " init -q", libWork)
      writeFile(libWork / "f.txt", "lib\n")
      discard must(Git & " add f.txt && " & Git & " commit -q -m lib", libWork)
      let libRev = must("git rev-parse HEAD", libWork)

      let app = root / "app"
      createDir(app)
      discard must(Git & " init -q", app)
      writeFile(app / "README", "app\n")
      discard must(Git & " add README && " & Git & " commit -q -m seed", app)
      let appRev = must("git rev-parse HEAD", app)
      let marker = root / "marker-develop"
      let urlOption = "--upload-pack=touch " & marker & ";false"
      # `evil:x` is placed at `../evil:x`: a target path holding a `:`.
      let lock = "schema = \"reprobuild.solved-graph-lock.v2\"\n\n[lock]\n" &
        "platform = \"x86_64-linux\"\noptimal = true\n" &
        "inputs_digest = \"option-fixture\"\nvariants = []\n" &
        "packages = []\n" & "deps = [" &
        dep("app", ".", "file://" & app, appRev, "evil:x") & ", " &
        dep("evil:x", "../evil:x", urlOption, libRev, "") & "]\n"
      writeFile(app / "repro.lock", lock)
      discard must(Git & " add -A && " & Git & " commit -q -m lock", app)

      var env = newStringTable(modeCaseSensitive)
      for k, v in envPairs(): env[k] = v
      env["REPRO_WORKSPACE_CLONES"] = root / "clones"
      env["REPRO_MANIFEST_CACHE"] = root / "manifests"
      let r = sh(q(reproBin) & " develop --all --tool-provisioning=path 2>&1",
        app, env)
      checkpoint(r.output)
      check r.code != 0
      check not fileExists(marker)
      check "begins with '-'" in r.output
      shownOnlyQuoted(r.output, urlOption)
      # No partial clone: not the target, not the directory git names after
      # the target when it reads the target as the repository.
      check not dirExists(root / "evil:x")
      check not dirExists(root / "x")
      check not dirExists(app / "x")
      check readFile(app / "repro.lock") == lock
      noCacheEntryFor(root / "clones")

  test "workspace enable, ws sync and ws pull refuse a manifest url that is an option":
    when defined(windows):
      skip("POSIX shell fixture: the marker command runs through /bin/sh")
    else:
      require fileExists(reproBin)
      let root = createTempDir("repro-clone-argv-manifest-", "")
      defer: removeDir(root)
      let ws = root / "ws"
      createDir(ws / "projects")
      createDir(ws / "repos")
      let marker = root / "marker-manifest"
      let fetchOption = "--upload-pack=touch " & marker & ";false"
      writeFile(ws / "repos" / "evil.toml",
        "schema = \"reprobuild.workspace.repo.v2\"\n\n[repo]\n" &
        "mainline = \"main\"\nname = \"evil\"\npath = \"evil:y\"\n" &
        "remote = \"evilorigin\"\n")
      writeFile(ws / "projects" / "evilproj.toml",
        "schema = \"reprobuild.workspace.project.v1\"\n\n" &
        "[project]\nname = \"evilproj\"\n\n" &
        "[[remote]]\nname = \"evilorigin\"\nfetch = \"" & fetchOption &
        "\"\n\nincludes = [\n  \"repos/evil.toml\",\n]\n")

      var env = newStringTable(modeCaseSensitive)
      for k, v in envPairs(): env[k] = v
      env["REPRO_WORKSPACE_CLONES"] = root / "clones"
      env["REPRO_MANIFEST_CACHE"] = root / "manifests"
      for args in ["workspace enable evilproj --workspace-root=" & q(ws),
                   "ws sync", "ws pull"]:
        let r = sh(q(reproBin) & " " & args & " 2>&1", ws, env)
        checkpoint("repro " & args & ":\n" & r.output)
        if args.startsWith("workspace enable"):
          check "nothing was checked out" in r.output
        else:
          check r.code != 0
        check not fileExists(marker)
        check "begins with '-'" in r.output
        shownOnlyQuoted(r.output, fetchOption)
        check not dirExists(ws / "evil:y")
        check not dirExists(ws / "y")
        check not dirExists(root / "y")
        noCacheEntryFor(root / "clones")

  test "the workspace-VCS executor refuses an option-shaped url and remote name":
    when defined(windows):
      skip("POSIX shell fixture: the marker command runs through /bin/sh")
    else:
      let gitBin = findExe("git")
      require gitBin.len > 0
      let root = createTempDir("repro-clone-argv-executor-", "")
      defer: removeDir(root)
      let identity = ensureGitToolResolvable(tpmPathOnly, gitBin.parentDir)
      # A checkout whose `origin` is a local path, for the fetch.
      let origin = root / "origin.git"
      discard must(Git & " init -q --bare " & q(origin))
      let work = root / "work"
      discard must(Git & " clone -q " & q(origin) & " " & q(work))
      writeFile(work / "f.txt", "x\n")
      discard must(Git & " add f.txt && " & Git & " commit -q -m c && " &
        Git & " push -q origin HEAD", work)

      let cloneMarker = root / "marker-clone"
      let fetchMarker = root / "marker-fetch"
      var clone = gitCloneAction("argv-clone", identity,
        remoteUrl = "--upload-pack=touch " & cloneMarker & ";false",
        repoPath = "evil:z", receiptPath = "clone-receipt", revision = "main")
      clone.cwd = root
      var fetch = gitFetchAction("argv-fetch", identity,
        remoteName = "--upload-pack=touch " & fetchMarker & ";false",
        repoPath = "work", receiptPath = "fetch-receipt", cacheable = false)
      fetch.cwd = root
      for action in [clone, fetch]:
        var config = defaultBuildEngineConfig(root / "engine-cache")
        config.suppressTrace = true
        var said = ""
        try:
          let res = runBuild(graph([action]), config)
          for outcome in res.results:
            checkpoint(outcome.id & ": " & $outcome.status & " " &
              outcome.reason & " " & outcome.stderr)
            check outcome.status == asFailed
            said.add(outcome.reason & " " & outcome.stderr)
        except CatchableError as err:
          # The engine raises when a graph makes no progress; its message
          # names the failed action and carries its diagnostic.
          said.add(err.msg)
        checkpoint(said)
        check "begins with '-'" in said
      check not fileExists(cloneMarker)
      check not fileExists(fetchMarker)
      check not dirExists(root / "evil:z")
      check not dirExists(root / "z")
      check not fileExists(root / "clone-receipt")
      check not fileExists(root / "fetch-receipt")
