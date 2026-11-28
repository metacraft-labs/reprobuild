## `repro lock refresh --repin` holds every sibling revision pin, and says so
## instead of reporting a pin move it does not write.
##
## The contract (docs/user-guide/workspace-locking.md, "re-pin one package"): a
## re-pin carries every sibling revision pin forward unchanged, so the
## pin-regression gate, which judges pin moves, does not run on it; the run
## says which pins it held and names `repro lock update` as the writer that
## moves one.
##
## THE DEFECT. A targeted re-pin carries every committed `deps` entry forward
## byte for byte, but the sibling pin-regression gate still ran over the
## freshly OBSERVED checkouts. With a sibling checkout behind its pin, the run
## printed "allowed pin regression (--allow-pin-regression): repro.lock
## sibling '<s>' moved BACKWARD from <pin> to <checkout>" and exited 0 while
## the written lock still pinned <pin>; without the flag it REFUSED (exit 4) a
## move it would never have made. Naming the sibling in `--repin` (it is a
## package too) changed nothing about its pin, and nothing said so or named
## `repro lock update`, the writer that moves a sibling pin.
##
## Fixture: two real git repositories cloned from real bare origins in a
## real manifest workspace. `app` `uses: "widget"`; `widget` is a library
## whose package name equals its repository name, so `widget` is both a
## `packages` entry and a sibling `deps` entry of app's lock — the shape of
## `isonim` in the issue. app's lock pins widget at its newest published
## commit, and each case moves widget's checkout two commits back.
##
## Cases:
##   * `--repin=widget --allow-pin-regression=widget` over the behind
##     checkout: exit 0; widget's pin is unchanged; no "allowed pin
##     regression" / "moved BACKWARD" line; a line says --repin holds
##     widget at the pin, that naming it does not move it, and prints
##     `repro lock update widget --to=<checkout> --allow-pin-regression=
##     widget`. Running that printed command moves the pin to the checkout.
##   * the same re-pin WITHOUT the flag: exit 0 (nothing moves, so nothing is
##     refused), widget's pin unchanged, the held line printed;
##   * `--repin=widget` with the checkout AT the pin still says the re-pin
##     holds the sibling's revision and names `repro lock update`.
##
## Falsifiability: against the unfixed engine the first case prints the
## "allowed pin regression … moved BACKWARD" line and no held line, the
## second exits 4, and the third prints nothing about the sibling.
##
## NO MOCKS: real git, the built `repro`, real recipe compiles and solves.

import std/[os, osproc, strutils, tempfiles, unittest]
import repro_test_support
import repro_test_support/reasoned_skip
import repro_test_support/recipe_dependencies
import repro_workspace_manifests

const AllowEnv = "REPRO_ALLOW_PIN_REGRESSION"

proc q(value: string): string = quoteShell(value)

proc run(command: string; cwd = ""): tuple[code: int; output: string] =
  let r = execCmdEx(command, workingDir = cwd)
  (r.exitCode, r.output)

proc must(command: string; cwd = ""): string =
  let r = run(command, cwd)
  doAssert r.code == 0, "command failed: " & command & "\n" & r.output
  r.output

proc reproBinary(): string =
  requireBinary(currentSourcePath().parentDir.parentDir.parentDir / "build" /
    "bin" / addFileExt("repro", ExeExt), "reprobuild.apps.repro")

type Fixture = object
  gitBin, repro, scratch, ws, app, widget: string
  seed, pinned: string   ## widget's first and newest published commits

proc git(fx: Fixture; repo, args: string): string =
  must(q(fx.gitBin) & " -C " & q(repo) & " " & args)

proc headOf(fx: Fixture; repo: string): string =
  fx.git(repo, "rev-parse HEAD").strip()

proc depEntry(lockBody, name: string): string =
  ## The inline table of the `deps` entry `name` (searched after `deps = [`,
  ## since a `packages` entry starts with the same prefix), or "".
  let at = lockBody.find("{ name = \"" & name & "\"",
    max(0, lockBody.find("deps = [")))
  if at < 0: return ""
  let open = lockBody.rfind('{', 0, at)
  let close = lockBody.find('}', at)
  if open < 0 or close < 0: return ""
  lockBody[open .. close]

proc pinOf(lockBody, name: string): string =
  let entry = depEntry(lockBody, name)
  let k = "revision = \""
  let at = entry.find(k)
  if at < 0: return "<absent>"
  entry[at + k.len ..< entry.find('"', at + k.len)]

proc packageRecorded(lockBody, name: string): bool =
  let deps = lockBody.find("deps = [")
  let at = lockBody.find("{ name = \"" & name & "\"")
  at >= 0 and (deps < 0 or at < deps)

proc lineWith(text: string; needles: varargs[string]): string =
  for line in text.splitLines():
    var all = true
    for n in needles:
      if n notin line:
        all = false
        break
    if all: return line
  ""

proc backticked(text: string): seq[string] =
  var i = 0
  while true:
    let open = text.find('`', i)
    if open < 0: break
    let close = text.find('`', open + 1)
    if close < 0: break
    result.add(text[open + 1 ..< close])
    i = close + 1

proc setup(label: string): Fixture =
  ## app → widget, app's lock committed and published pinning widget at its
  ## newest of three published commits.
  result.gitBin = findExe("git")
  result.repro = reproBinary()
  result.scratch = createTempDir("repro-" & label & "-", "")
  result.ws = result.scratch / "workspace"
  createDir(result.ws / "projects")
  createDir(result.ws / "repos")
  var project = "schema = \"reprobuild.workspace.project.v1\"\n\n" &
    "[project]\nname = \"app\"\n\n"
  for name in ["app", "widget"]:
    let origin = result.scratch / ("origin-" & name & ".git")
    let work = result.ws / name
    discard must(q(result.gitBin) & " init -q --bare -b main " & q(origin))
    discard must(q(result.gitBin) & " clone -q " & q(fileUrl(origin)) & " " &
      q(work))
    discard result.git(work, "config user.email tester@example.invalid")
    discard result.git(work, "config user.name \"Lock Tester\"")
    discard result.git(work, "config commit.gpgsign false")
    writeFile(work / "README.md", name & " fixture\n")
    if name == "app":
      writeDependencyRecipe(work, ["widget"], library = false)
    else:
      writeDependencyRecipe(work, [], library = true)
    discard result.git(work, "add -A")
    discard result.git(work, "commit -q -m seed")
    discard result.git(work, "push -q origin main")
    project.add("[[remote]]\nname = \"" & name & "-origin\"\nfetch = \"" &
      fileUrl(origin) & "\"\n\n")
    writeFile(result.ws / "repos" / (name & ".toml"),
      "schema = \"reprobuild.workspace.repo.v2\"\n\n[repo]\n" &
      "name = \"" & name & "\"\npath = \"" & name & "\"\n" &
      "remote = \"" & name & "-origin\"\nmainline = \"main\"\n")
  project.add("includes = [\n  \"repos/app.toml\",\n" &
    "  \"repos/widget.toml\",\n]\n")
  writeFile(result.ws / "projects" / "app.toml", project)
  writeWorkspaceBranch(result.ws, project = "app", branch = "main")
  result.app = result.ws / "app"
  result.widget = result.ws / "widget"
  result.seed = result.headOf(result.widget)
  for i in 1 .. 2:
    writeFile(result.widget / "change.txt", "advance " & $i & "\n")
    discard result.git(result.widget, "add change.txt")
    discard result.git(result.widget, "commit -q -m advance")
    discard result.git(result.widget, "push -q origin main")
  result.pinned = result.headOf(result.widget)
  let refreshed = refreshCommittedLock(result.repro, result.app)
  doAssert refreshed.code == 0, "app lock refresh failed:\n" &
    refreshed.output
  discard result.git(result.app, "add repro.lock")
  discard result.git(result.app, "commit -q -m lock")
  discard result.git(result.app, "push -q origin main")
  let lock = readFile(result.app / "repro.lock")
  doAssert pinOf(lock, "widget") == result.pinned,
    "the baseline lock does not pin widget's newest commit:\n" & lock
  doAssert packageRecorded(lock, "widget"),
    "the baseline lock records no `widget` package, so --repin=widget " &
    "would not name a package the solve has:\n" & lock

proc repinRefresh(fx: Fixture; extra: string): tuple[code: int; output: string] =
  ## `repro lock refresh --write --repin=widget <extra>` in app, with
  ## `REPRO_ALLOW_PIN_REGRESSION` set empty so the suite's environment cannot
  ## leak an allowance in.
  run(AllowEnv & "= REPROBUILD_NO_RUNQUOTA=1 " & q(fx.repro) &
    " lock refresh --write --repin=widget" &
    (if extra.len > 0: " " & extra else: "") & " 2>&1", cwd = fx.app)

suite "repro lock refresh --repin holds a sibling pin and says so":

  test "t_an_allowed_backward_checkout_is_reported_held_not_moved":
    if findExe("git").len == 0:
      skip("git is not on PATH; every fixture here is a real git repository")
    else:
      let fx = setup("repin-held-allowed")
      defer: removeDir(fx.scratch)
      discard fx.git(fx.widget, "reset -q --hard HEAD~2")
      check fx.headOf(fx.widget) == fx.seed

      let r = fx.repinRefresh("--allow-pin-regression=widget")
      checkpoint(r.output)
      check r.code == 0
      let written = readFile(fx.app / "repro.lock")
      check pinOf(written, "widget") == fx.pinned
      # Nothing moved, so nothing may be reported as moved or allowed.
      check "allowed pin regression" notin r.output
      check "moved BACKWARD" notin r.output
      let held = lineWith(r.output, "--repin holds sibling 'widget'",
        fx.pinned)
      checkpoint("held: " & held)
      check held.len > 0
      check fx.seed in held
      check "does not move its pin" in held
      check "behind by 2 commit(s)" in held
      # The line quotes field names too (`packages`, `deps`); the remedy is
      # the one backticked span that is a command.
      var commands: seq[string]
      for span in backticked(held):
        if span.startsWith("repro lock update "): commands.add(span)
      check commands.len == 1
      if commands.len == 1:
        let update = commands[0]
        check update.startsWith("repro lock update widget --to=" & fx.seed)
        check "--allow-pin-regression=widget" in update
        # The printed remedy is real: run it with the binary under test and
        # the pin moves to the checkout.
        let ran = run("REPROBUILD_NO_RUNQUOTA=1 " & q(fx.repro) &
          update["repro".len .. ^1] & " 2>&1", cwd = fx.app)
        checkpoint("ran `" & update & "`:\n" & ran.output)
        check ran.code == 0
        check pinOf(readFile(fx.app / "repro.lock"), "widget") == fx.seed

  test "t_a_backward_checkout_without_the_flag_is_not_refused":
    if findExe("git").len == 0:
      skip("git is not on PATH; every fixture here is a real git repository")
    else:
      let fx = setup("repin-held-unflagged")
      defer: removeDir(fx.scratch)
      discard fx.git(fx.widget, "reset -q --hard HEAD~2")

      let r = fx.repinRefresh("")
      checkpoint(r.output)
      check r.code == 0
      check pinOf(readFile(fx.app / "repro.lock"), "widget") == fx.pinned
      check "moved BACKWARD" notin r.output
      check "REFUSED" notin r.output
      check lineWith(r.output, "--repin holds sibling 'widget'",
        fx.pinned, fx.seed, "repro lock update widget").len > 0

  test "t_naming_a_sibling_at_its_pin_says_the_pin_is_held":
    if findExe("git").len == 0:
      skip("git is not on PATH; every fixture here is a real git repository")
    else:
      let fx = setup("repin-held-at-pin")
      defer: removeDir(fx.scratch)

      let r = fx.repinRefresh("")
      checkpoint(r.output)
      check r.code == 0
      check pinOf(readFile(fx.app / "repro.lock"), "widget") == fx.pinned
      let held = lineWith(r.output, "--repin holds sibling 'widget'",
        fx.pinned, "does not move its pin", "repro lock update widget")
      checkpoint("held: " & held)
      check held.len > 0
