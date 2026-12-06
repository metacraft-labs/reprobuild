## `repro lock update` in a NESTED project: a directory below the repository
## root with its own `repro.nim` and `repro.lock`.
##
## Cases (all against one fixture: a repository `app` whose root lock records
## only itself, and a nested project `app/ci/sub` whose lock pins `beta`; no
## checkout of `beta` exists anywhere, only its bare origin):
##
##   * Run INSIDE the nested project, with no `--repo-root`, the update moves
##     the nested lock's `beta` forward. Before the fix the command resolved
##     the git top level's lock and refused with "'dep:beta' names no flake
##     input, repro.lock dependency or workspace repo" (exit 2).
##   * The forward move is judged without a checkout, in a blob-less mirror
##     fetched from the url the lock records. Before the fix it was refused as
##     "relation unknown" (exit 4), offering only the downgrade override.
##   * The move is byte-identical apart from the dependency's `revision` and
##     `integrity`; the root lock is not touched.
##   * A backward target is still refused as a regression, judged in the
##     same mirror ("behind"), and the refusal names the lock it read.
##   * `--repo-root=<nested project>` from the repository root does the same.
##
## Test-double policy: NO mocks, doubles or fakes. Real git repositories and
## bare origins, and the real `./build/bin/repro`.

import std/[os, osproc, strutils, tempfiles, unittest]
import repro_test_support/reasoned_skip

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

let reproBin = getEnv("REPROBUILD_REPRO",
  repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt))

proc q(s: string): string = quoteShell(s)

proc sh(cmd: string; cwd = ""): tuple[code: int; output: string] =
  let res = execCmdEx(cmd, workingDir = (if cwd.len > 0: cwd else: getCurrentDir()))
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
  "inputs_digest = \"nested-fixture\"\nvariants = []\n" &
  "packages = []\n" & "deps = [" & @deps.join(", ") & "]\n"

suite "repro lock update in a nested project":

  test "moves the nested lock's pin, judged in a fetched mirror":
    when defined(windows):
      skip("POSIX shell fixture")
    else:
      require fileExists(reproBin)
      let root = createTempDir("repro-nested-lock-", "")
      defer: removeDir(root)
      # beta: an origin with three commits and no checkout left behind.
      let betaWork = root / "beta-work"
      createDir(betaWork)
      discard must(Git & " init -q", betaWork)
      var beta: seq[string]
      for i in 1 .. 3:
        writeFile(betaWork / "f.txt", $i)
        discard must(Git & " add f.txt && " & Git & " commit -q -m c" & $i,
          betaWork)
        beta.add(must("git rev-parse HEAD", betaWork))
      let betaOrigin = root / "beta.git"
      discard must("git clone -q --bare " & q(betaWork) & " " & q(betaOrigin))
      removeDir(betaWork)
      let betaUrl = "file://" & betaOrigin

      let app = root / "app"
      let nested = app / "ci" / "sub"
      createDir(nested)
      discard must(Git & " init -q", app)
      writeFile(app / "README", "app\n")
      discard must(Git & " add README && " & Git & " commit -q -m seed", app)
      let appRev = must("git rev-parse HEAD", app)
      let appUrl = "file://" & app
      let rootLock = lockText([dep("app", ".", appUrl, appRev)])
      writeFile(app / "repro.lock", rootLock)
      writeFile(nested / "repro.nim",
        "import repro_project_dsl\n\npackage sub:\n  uses:\n    \"beta\"\n")
      # `path` names a checkout that does not exist: nothing local can judge.
      writeFile(nested / "repro.lock", lockText([
        dep("sub", ".", appUrl, appRev),
        dep("beta", "../../../beta", betaUrl, beta[0])]))
      discard must(Git & " add -A && " & Git & " commit -q -m nested", app)

      proc update(args, cwd: string): tuple[code: int; output: string] =
        sh(q(reproBin) & " lock update " & args & " 2>&1", cwd)

      # c1 -> c2 from inside the nested project, with no --repo-root. This
      # also leaves the lock in the writer's own layout.
      let first = update("dep:beta --to " & beta[1], nested)
      checkpoint("c1->c2: " & first.output)
      check first.code == 0
      check "names no flake input" notin first.output
      let atTwo = readFile(nested / "repro.lock")
      check beta[1] in atTwo
      check beta[0] notin atTwo
      check readFile(app / "repro.lock") == rootLock

      # c2 -> c3: byte-identical apart from beta's revision and integrity.
      let second = update("dep:beta --to " & beta[2], nested)
      checkpoint("c2->c3: " & second.output)
      check second.code == 0
      check readFile(nested / "repro.lock") == atTwo.replace(beta[1], beta[2])
      check readFile(app / "repro.lock") == rootLock

      # Backward: refused as a regression judged in the mirror, naming the
      # lock it read; nothing written.
      let atThree = readFile(nested / "repro.lock")
      let back = update("dep:beta --to " & beta[0], nested)
      checkpoint("c3->c1: " & back.output)
      check back.code == 4
      check "behind" in back.output
      check "relation unknown" notin back.output
      check ("the lock this update read: " & nested / "repro.lock") in
        back.output
      check readFile(nested / "repro.lock") == atThree

      # The explicit selector, from the repository root.
      let explicit = update("dep:beta --to " & beta[1] &
        " --allow-pin-regression=beta --repo-root=" & q(nested), app)
      checkpoint("explicit: " & explicit.output)
      check explicit.code == 0
      check readFile(nested / "repro.lock") == atTwo
      check readFile(app / "repro.lock") == rootLock

      # A name the resolved lock lacks is refused naming that lock.
      let unknown = update("dep:gamma --to " & beta[1], nested)
      check unknown.code == 2
      check ("the lock this update read: " & nested / "repro.lock") in
        unknown.output
