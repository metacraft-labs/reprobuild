## `repro lock update` and `repro flake refresh-lock --only` refuse a lock
## whose values git would read as options.
##
## The url and the revisions a lock records reach `git` argv: the mirror
## `repro lock update` fetches to judge a move's direction when there is no
## checkout (`git fetch <url> <revisions…>`), and the direction checks run in
## a checkout. A `repro.lock` is committed content, so a teammate's commit
## (or a hostile pull request) chooses those values. A url that begins with
## `-` is read by git as an option, and some options run a command; so is a
## "revision" that begins with `-`, because `git fetch` reads options after
## positional arguments too. Each such value is refused before any git runs,
## naming the dependency and the lock, and nothing is written.
##
## Cases (one fixture: a repository `app` whose `repro.lock` pins four
## dependencies):
##
##   * `evilurl` records a url that is a `--upload-pack=` option creating a
##     marker file; there is no checkout of it, so `repro lock update
##     dep:evilurl --to <rev>` would fetch a mirror from that url. Refused,
##     marker absent, lock byte-identical. Before the fix the marker was
##     created.
##   * `evilrev` records a real url and a "revision" that is the same kind of
##     option; there is no checkout of it either. Refused the same way. Before
##     the fix `git fetch` read the revision as an option and the marker was
##     created.
##   * `sibling` and `sibling2` have checkouts, so `repro flake refresh-lock
##     --only=<name>` (which hands each name to `repro lock update`) reaches
##     them: one records a url that begins with `-`, the other a revision that
##     is not a full commit id. Both refused, nothing written.
##   * `plain` is an ordinary dependency (its own origin, no checkout) whose
##     pin is a commit id its origin does not have. `--to` with a value that
##     is not a full commit id (an option, a short id) is refused before any
##     git runs. A real `--to` is refused as a move whose direction cannot be
##     judged, and that refusal suggests no `git -C ''` command, because there
##     is no checkout to run one in.
##
## No refusal shows a lock value inside a suggested command: every command
## (the text between backticks) is free of the option-shaped values, and each
## time such a value is shown it is escaped and double-quoted, as data.
##
## And the same for `flake.lock` (a second fixture: a flake `app` with no
## `repro.lock`, whose hand-written `flake.lock` nodes carry the values; the
## refusal comes before nix is run, so nix evaluates nothing here):
##
##   * input `evilurl`: its node's url is a `--upload-pack=` option creating a
##     marker. `repro lock update evilurl --to <rev>` would fetch a mirror from
##     it. Before the fix the marker was created.
##   * input `evilrev`: a real url and a `locked.rev` that is the same kind of
##     option. Before the fix the mirror fetch read it as one and the marker
##     was created. `repro flake refresh-lock --only=evilrev` is refused too.
##   * input `evilref`: a `ref` that begins with `-`.
##   * input `-evilname`, named as `input:-evilname`: a flake input name that
##     begins with `-`, which `nix flake update <name>` would read as an
##     option.
##
## Test-double policy: NO mocks, doubles or fakes. Real git repositories and
## bare origins, and the real `./build/bin/repro`.

import std/[json, os, osproc, strtabs, strutils, tempfiles, unittest]
import repro_test_support/reasoned_skip

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

let reproBin = getEnv("REPROBUILD_REPRO",
  repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt))

proc q(s: string): string = quoteShell(s)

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

const Git = "git -c user.name=t -c user.email=t@example.invalid " &
  "-c commit.gpgsign=false -c init.defaultBranch=main"

proc dep(name, path, url, rev: string): string =
  "{ name = \"" & name & "\", path = \"" & path &
  "\", coord_kind = \"vcs\", url = \"" & url & "\", revision = \"" & rev &
  "\", integrity = \"git-sha1:" & rev &
  "\", version = \"\", visibility = \"public\", participation = \"\"" &
  ", depends = \"\", groups = \"\" }"

proc lockText(deps: openArray[string]): string =
  "schema = \"reprobuild.solved-graph-lock.v2\"\n\n[lock]\n" &
  "platform = \"x86_64-linux\"\noptimal = true\n" &
  "inputs_digest = \"option-fixture\"\nvariants = []\n" &
  "packages = []\n" & "deps = [" & @deps.join(", ") & "]\n"

proc optionsShownOnlyAsData(output: string; values: openArray[string]) =
  ## No suggested command (backtick-delimited) carries any of ``values``, and
  ## every other place one is shown it is inside the escaped, double-quoted
  ## form a refusal uses for data.
  let parts = output.split('`')
  for i in countup(1, parts.len - 1, 2):
    for v in values:
      for form in [v, v.toLowerAscii()]:
        checkpoint("suggested command: " & parts[i])
        check form notin parts[i]
  for line in output.splitLines():
    for v in values:
      for form in [v, v.toLowerAscii()]:
        var at = line.find(form)
        while at >= 0:
          # Inside a double-quoted span: an odd number of unescaped quotes
          # before it on its line (an escaped value carries no bare quote).
          var quotes = 0
          for i in 0 ..< at:
            if line[i] == '"' and (i == 0 or line[i - 1] != '\\'): inc quotes
          checkpoint("shown: " & line)
          check quotes mod 2 == 1
          at = line.find(form, at + 1)

proc commits(dir: string; n: int): seq[string] =
  createDir(dir)
  discard must(Git & " init -q", dir)
  for i in 1 .. n:
    writeFile(dir / "f.txt", $i)
    discard must(Git & " add f.txt && " & Git & " commit -q -m c" & $i, dir)
    result.add(must("git rev-parse HEAD", dir))

suite "lock values git would read as options are refused":

  test "lock update and refresh-lock --only refuse; nothing runs or is written":
    when defined(windows):
      skip("POSIX shell fixture")
    else:
      require fileExists(reproBin)
      let root = createTempDir("repro-lock-argv-", "")
      defer: removeDir(root)
      # An origin with three commits and no checkout left behind.
      let betaWork = root / "beta-work"
      let beta = commits(betaWork, 3)
      let betaOrigin = root / "beta.git"
      discard must("git clone -q --bare " & q(betaWork) & " " & q(betaOrigin))
      removeDir(betaWork)
      let betaUrl = "file://" & betaOrigin
      let gammaWork = root / "gamma-work"
      let gamma = commits(gammaWork, 2)
      let gammaOrigin = root / "gamma.git"
      discard must("git clone -q --bare " & q(gammaWork) & " " & q(gammaOrigin))
      removeDir(gammaWork)
      # A commit id the gamma origin does not have.
      let absent = repeat('0', 40)
      # Two sibling checkouts, each one commit ahead of what the lock pins.
      let sib = commits(root / "sibling", 2)
      let sib2 = commits(root / "sibling2", 2)

      # The url marker is an absolute path. A revision is lower-cased before
      # it reaches git, so its marker is named through a lower-case variable.
      let urlMarker = root / "url-marker"
      let revMarker = root / "rev-marker"
      let urlOption = "--upload-pack=touch " & urlMarker & ";false"
      let revOption = "--upload-pack=touch $repro_lock_argv_marker;false"
      var env = newStringTable(modeCaseSensitive)
      for k, v in envPairs(): env[k] = v
      env["repro_lock_argv_marker"] = revMarker

      let app = root / "app"
      createDir(app)
      discard must(Git & " init -q", app)
      writeFile(app / "README", "app\n")
      discard must(Git & " add README && " & Git & " commit -q -m seed", app)
      let appRev = must("git rev-parse HEAD", app)
      let appUrl = "file://" & app
      let lock = lockText([
        dep("app", ".", appUrl, appRev),
        # No checkout at `../evilurl`: the update fetches a mirror.
        dep("evilurl", "../evilurl", urlOption, beta[0]),
        dep("evilrev", "../evilrev", betaUrl, revOption),
        # A distinct option url, so the two are not one repository.
        dep("sibling", "../sibling",
          "--upload-pack=touch " & root / "sibling-marker" & ";false", sib[0]),
        dep("sibling2", "../sibling2", "file://" & root / "sibling2",
          "HEAD~1"),
        dep("plain", "../plain", "file://" & gammaOrigin, absent)])
      writeFile(app / "repro.lock", lock)
      discard must(Git & " add -A && " & Git & " commit -q -m lock", app)

      proc run(args: string): tuple[code: int; output: string] =
        sh(q(reproBin) & " " & args & " 2>&1", app, env)

      proc refusedWithNothingWritten(r: tuple[code: int; output: string];
          name, what: string) =
        checkpoint(r.output)
        check r.code == 1
        check ("dependency '" & name & "'") in r.output
        check what in r.output
        check (app / "repro.lock") in r.output
        check "nothing was written" in r.output
        check readFile(app / "repro.lock") == lock
        check must("git status --porcelain", app) == ""
        optionsShownOnlyAsData(r.output, [urlOption, revOption,
          "--upload-pack=touch " & root / "sibling-marker" & ";false"])

      # (1) a url that is an option, no checkout: the mirror path.
      let byUrl = run("lock update dep:evilurl --to " & beta[2])
      refusedWithNothingWritten(byUrl, "evilurl",
        "begins with '-', so git would read it as an option")
      check not fileExists(urlMarker)

      # (2) a revision that is an option, no checkout: the mirror path.
      let byRev = run("lock update dep:evilrev --to " & beta[2])
      refusedWithNothingWritten(byRev, "evilrev", "is not a full commit id")
      check not fileExists(revMarker)

      # (3) refresh-lock --only, which hands the name to `repro lock update`
      # with the checkout's HEAD as the target.
      let onlyUrl = run("flake refresh-lock --only=sibling")
      refusedWithNothingWritten(onlyUrl, "sibling",
        "begins with '-', so git would read it as an option")
      let onlyRev = run("flake refresh-lock --only=sibling2")
      refusedWithNothingWritten(onlyRev, "sibling2", "is not a full commit id")
      check sib[1].len == 40 and sib2[1].len == 40
      check not fileExists(root / "sibling-marker")

      # Both marker-carrying values again through refresh-lock --only: still
      # refused, still nothing run.
      let onlyBoth = run("flake refresh-lock --only=dep:evilurl,dep:evilrev")
      checkpoint(onlyBoth.output)
      check onlyBoth.code != 0
      check readFile(app / "repro.lock") == lock
      check not fileExists(urlMarker)
      check not fileExists(revMarker)

      # (4) `--to` is a full commit id: an option, or a short id, is refused
      # before any git runs.
      let toMarker = root / "to-marker"
      let toOption = "--upload-pack=touch " & toMarker & ";false"
      for bad in [toOption, gamma[1][0 ..< 12]]:
        let r = run("lock update dep:plain --to=" & q(bad))
        checkpoint(r.output)
        check r.code == 2
        check "REFUSED: --to " in r.output
        check "is not a full commit id (40 or 64 hex digits)" in r.output
        check "nothing was written" in r.output
        check readFile(app / "repro.lock") == lock
        check must("git status --porcelain", app) == ""
        check not fileExists(toMarker)
        optionsShownOnlyAsData(r.output, [toOption])

      # (5) a real `--to`, judged in a mirror where the pin is absent: refused
      # as unprovable, and no command names an empty checkout path.
      let unprovable = run("lock update dep:plain --to " & gamma[1])
      checkpoint(unprovable.output)
      check unprovable.code == 4
      check ("pinned commit " & absent & " not present in the repository " &
        "fetched from the lock's url") in unprovable.output
      check "there is no checkout of it here" in unprovable.output
      check "-C ''" notin unprovable.output
      check "-C  " notin unprovable.output
      check "nothing was written" in unprovable.output
      check readFile(app / "repro.lock") == lock
      check must("git status --porcelain", app) == ""

  test "flake.lock: an option url, rev, ref or input name is refused before nix":
    when defined(windows):
      skip("POSIX shell fixture")
    else:
      require fileExists(reproBin)
      let root = createTempDir("repro-flake-lock-argv-", "")
      defer: removeDir(root)
      let work = root / "work"
      let revs = commits(work, 3)
      # Four origins of one history: four distinct repositories.
      var origin: seq[string]
      for i in 1 .. 4:
        let o = root / ("origin" & $i & ".git")
        discard must("git clone -q --bare " & q(work) & " " & q(o))
        origin.add("file://" & o)
      removeDir(work)

      let urlMarker = root / "flake-url-marker"
      let revMarker = root / "flake-rev-marker"
      var env = newStringTable(modeCaseSensitive)
      for k, v in envPairs(): env[k] = v
      env["repro_flake_argv_marker"] = revMarker

      proc gitNode(url, rev, gitRef: string): JsonNode =
        result = %*{"type": "git", "url": url, "ref": gitRef}
        if rev.len > 0: result["rev"] = %rev
      proc node(lockedUrl, originalUrl, rev, gitRef: string): JsonNode =
        %*{"locked": gitNode(lockedUrl, rev, gitRef),
           "original": gitNode(originalUrl, "", gitRef)}
      let urlOption = "--upload-pack=touch " & urlMarker & ";false"
      let lockDoc = %*{
        "nodes": {
          "root": {"inputs": {"evilurl": "evilurl", "evilrev": "evilrev",
                              "evilref": "evilref", "-evilname": "evilname"}},
          "evilurl": node(urlOption, urlOption, revs[0], "main"),
          "evilrev": node(origin[1], origin[1],
            "--upload-pack=touch $repro_flake_argv_marker;false", "main"),
          "evilref": node(origin[2], origin[2], revs[0], "-main"),
          "evilname": node(origin[3], origin[3], revs[0], "main")},
        "root": "root", "version": 7}

      let app = root / "app"
      createDir(app)
      discard must(Git & " init -q", app)
      writeFile(app / "flake.nix",
        "{\n  inputs = {\n" &
        "    evilurl.url = \"git+" & origin[0] & "?ref=main\";\n" &
        "    evilrev.url = \"git+" & origin[1] & "?ref=main\";\n" &
        "    evilref.url = \"git+" & origin[2] & "?ref=main\";\n" &
        "  };\n  outputs = _: { };\n}\n")
      let lock = pretty(lockDoc) & "\n"
      writeFile(app / "flake.lock", lock)
      discard must(Git & " add -A && " & Git & " commit -q -m flake", app)

      proc run(args: string): tuple[code: int; output: string] =
        sh(q(reproBin) & " " & args & " 2>&1", app, env)

      proc refused(r: tuple[code: int; output: string]; what: string) =
        checkpoint(r.output)
        check r.code == 1
        check ("REFUSED: " & app / "flake.lock") in r.output
        check what in r.output
        check "nothing was written" in r.output
        check readFile(app / "flake.lock") == lock
        check must("git status --porcelain", app) == ""
        check not fileExists(urlMarker)
        check not fileExists(revMarker)
        optionsShownOnlyAsData(r.output, [urlOption,
          "--upload-pack=touch $repro_flake_argv_marker;false"])

      refused(run("lock update evilurl --to " & revs[2]),
        "dependency 'evilurl' (flake input) records url")
      refused(run("lock update evilrev --to " & revs[2]),
        "dependency 'evilrev' (flake input) records revision")
      refused(run("lock update evilref --to " & revs[2]),
        "dependency 'evilref' (flake input) records ref \"-main\", which " &
        "begins with '-'")
      refused(run("lock update input:-evilname --to " & revs[2]),
        "the flake input name \"-evilname\" begins with '-'")
      refused(run("flake refresh-lock --only=evilrev"),
        "dependency 'evilrev' (flake input) records revision")
