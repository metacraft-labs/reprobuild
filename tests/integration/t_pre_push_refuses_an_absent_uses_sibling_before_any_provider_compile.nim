## A pre-push gate run inside a workspace, for a repo whose committed
## `repro.lock` pins a `uses:` sibling that is not checked out, refuses
## BEFORE it compiles any recipe provider (Unified-Locking-And-Hooks.md
## §13.5, "a `uses:` sibling absent"), and a push already refused by a check
## that needs no compile is not held for the derivation's compiles either
## (§13.5, "refusals that need no compile come first").
##
## THE DEFECT: the pre-push check reported an unverified committed-lock
## dependency set only after hours of provider compiles. A codetracer branch
## push from a workspace that lacked two `uses:` siblings (isonim-gpui,
## isonim-render-serve) ran the gate for 3.9 h: stage 3d derived the
## dependency set, compiling the provider of every recipe the `uses:` fold
## reached, and only at the end found the absent siblings and refused
## `committed_lock_dependency_set_unverified`. Nothing the compiles produced
## could change that verdict: it follows from the committed lock, the
## recipe's literal `uses:` entries and which checkouts exist.
##
## HOW "NO COMPILE" IS OBSERVED, not assumed. After the lock is refreshed and
## committed, app's recipe is POISONED: compiling it writes `<marker>` (a
## `static: writeFile`) and then fails (`static: doAssert false`). Any
## provider compile of app, by any stage of the gate, leaves the marker. The
## first control shows the gate really does compile it when the sibling is
## present, so the marker's absence in a refused run means the recipe was not
## compiled, not that the fixture could not see it. The other way round, a
## marker in a run proves the early decision was NOT taken.
##
## Every app recipe carries the comment codetracer's recipe carries
## ("… develop-mode from-source consumption"): a mention of the mode in a
## comment is not a `from-source` declaration, and the first version of this
## fix treated it as one, so it never fired for the push the issue is about.
##
## Fixture (built `./build/bin/repro`, black-box; real git, real recipes,
## real provider compiles):
##
##   <scratch>/workspace/                 a manifest workspace; project `app`
##     projects/app.toml, repos/*.toml    whose members are app, lib-b, lib-c
##     app/    repro.nim: `uses: "lib-b"` (or `pinned: "lib-b"`)
##     lib-b/  repro.nim (a library; `uses: "lib-c"` in case 4)
##     lib-c/  repro.nim (a library)
##
## Cases:
##
##   1. `t_an_absent_uses_sibling_is_refused_before_any_provider_compile` —
##      the lock pins lib-b, a declared member; the gate passes (control).
##      With app's recipe poisoned and lib-b present, the gate's derivation
##      compiles it: the marker appears (control). With an untracked file in
##      app, the push is refused `dirty` and the derivation is not run: no
##      marker, and a notice says the set was not derived. With lib-b's
##      checkout gone, the gate refuses `committed_lock_dependency_set_
##      unverified` and nothing else; the evidence names lib-b, the path it
##      was expected at, and that the set was not derived; the remedy names
##      `repro sync` / `repro ws enable` and not `repro lock refresh`; no
##      marker is written and the output carries no compiler diagnostic. With
##      the checkout back, the poisoned recipe is compiled again.
##   2. `t_an_absent_pinned_sibling_is_left_to_the_derivation` (control) —
##      app's recipe `pinned:` lib-b instead. A pinned sibling that is not
##      checked out keeps the pin the committed lock carries (§14.2 item 4),
##      so the gate passes with lib-b gone.
##   3. `t_shapes_the_text_cannot_decide_are_left_to_the_derivation`
##      (controls) — lib-b absent, recipe poisoned, and one thing that makes
##      the early decision unsafe: provisioning `fromSource`; the `uses:`
##      entry under a `when` arm; a directory (not a checkout) where lib-b is
##      kept; a `#[ … ]#` block comment (the text scan cannot see where it
##      ends); lib-b also named by `pinned:`; `fromSource` written after a
##      `'"'` character literal, or after a raw string `r"C:\"`, on the same
##      line (neither opens a string that would hide it). Each time the
##      derivation runs: the marker is written, and the refusal does not carry
##      the early evidence (`[absent=`).
##   4. `t_a_transitive_absent_sibling_is_left_to_the_derivation` (control) —
##      app uses lib-b, lib-b uses lib-c; lib-c's checkout gone. The lock
##      records lib-c only as lib-b's dependency, so the derivation decides:
##      it refuses `committed_lock_dependency_set_unverified` through
##      `unreachedDevelopSiblings`, naming lib-c, with the derivation's remedy.
##
## Falsifiability: against reprobuild `90a00931d` (unfixed) case 1 fails at
## the refused run's marker assertion: the derivation compiles the poisoned
## recipe before it finds lib-b absent, so the marker is written and the
## refusal's evidence is the compile failure. Cases 2-4 pass there; they
## guard the fix against over-reach.
##
## NO MOCKS. Every repository is a real local git repository with a real bare
## origin, every recipe is compiled by the real provider path `repro lock
## refresh` uses, and the manifest is read by the production resolver.
## Nothing touches the network.
##
## Skip rule: `git` missing on PATH.

import std/[json, os, strutils, tempfiles, unittest]

import repro_lock
import repro_test_support
import repro_test_support/reasoned_skip
import repro_test_support/recipe_dependencies

proc repoRoot(): string =
  result = currentSourcePath().parentDir.parentDir.parentDir

proc reproBinary(): string =
  requireBinary(repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt),
    "reprobuild.apps.repro")

const projectToml = """
schema = "reprobuild.workspace.project.v1"

[project]
name = "app"

[[remote]]
name = "app-origin"
fetch = "$1"

[[remote]]
name = "lib-b-origin"
fetch = "$2"

[[remote]]
name = "lib-c-origin"
fetch = "$3"

includes = [
  "repos/app.toml",
  "repos/lib-b.toml",
  "repos/lib-c.toml",
]
"""

const workspaceLocalToml = """
schema = "reprobuild.workspace.state.v1"

[workspace]
project = "app"
branch = "main"
"""

const CompiledMessage = "THE GATE COMPILED APP'S RECIPE"

proc fragmentToml(name: string): string =
  "schema = \"reprobuild.workspace.repo.v2\"\n\n[repo]\n" &
    "name = \"" & name & "\"\npath = \"" & name & "\"\n" &
    "remote = \"" & name & "-origin\"\nmainline = \"main\"\n"

type RecipeShape = enum
  rsUses          ## `uses: "lib-b"`
  rsPinned        ## `pinned: "lib-b"`
  rsConditional   ## `uses:` with lib-b under a `when` arm
  rsFromSource    ## `uses: "lib-b"`, provisioning `fromSource`
  rsBlockComment  ## `uses: "lib-b"`, and a `#[ … ]#` block comment
  rsAlsoPinned    ## `uses: "lib-b"`, and `pinned: "lib-b"` too
  rsCharLiteralFromSource
    ## `fromSource` after a `'"'` character literal on the same line
  rsRawStringFromSource
    ## `fromSource` after a raw string ending in a backslash (`r"C:\"`)

proc appRecipe(shape: RecipeShape; poisonMarker = ""): string =
  ## app's recipe naming lib-b. With ``poisonMarker``, compiling it writes
  ## that file and then fails.
  result = "import repro_project_dsl\n\n"
  if poisonMarker.len > 0:
    result.add("static:\n  writeFile(\"" & poisonMarker &
      "\", \"compiled\\n\")\n  doAssert false, \"" & CompiledMessage &
      "\"\n\n")
  result.add("package app:\n")
  case shape
  of rsFromSource:
    result.add("  defaultToolProvisioning fromSource\n")
  of rsCharLiteralFromSource:
    # A quote inside a character literal opens no string: the declaration
    # after it is code.
    result.add("  const quote = '\"'; defaultToolProvisioning fromSource\n")
  of rsRawStringFromSource:
    # A backslash in a raw string escapes nothing: the literal ends at the
    # next quote, and the declaration after it is code.
    result.add("  const dir = r\"C:\\\"; defaultToolProvisioning fromSource\n")
  else:
    result.add("  defaultToolProvisioning \"path\"\n")
  case shape
  of rsPinned:
    result.add("  pinned:\n    \"lib-b\"\n")
  of rsConditional:
    result.add("  uses:\n    when defined(posix):\n      \"lib-b\"\n")
  of rsBlockComment:
    # The scan reads entries inside a block comment as code, so a recipe
    # that has one is left to the compile.
    result.add("  #[ an old layout:\n  uses:\n    \"lib-z\"\n  ]#\n" &
      "  uses:\n    \"lib-b\"\n")
  of rsAlsoPinned:
    result.add("  pinned:\n    \"lib-b\"\n  uses:\n    \"lib-b\"\n")
  of rsUses, rsFromSource, rsCharLiteralFromSource, rsRawStringFromSource:
    result.add("  uses:\n" &
      "    # Sibling library dependencies (develop-mode from-source " &
      "consumption)\n    \"lib-b\"\n")
  result.add("  build:\n    discard aggregate(\"app-aggregate\", " &
    "actions = @[])\n")

type Fixture = object
  scratch, ws, reproBin, gitBin, marker: string

proc git(fx: Fixture; repo: string; args: varargs[string]): CmdResult =
  var argv = @[fx.gitBin, "-C", fx.ws / repo]
  for a in args: argv.add(a)
  runShell(shellCommand(argv))

proc requireGit(fx: Fixture; repo: string; args: varargs[string]): string =
  let res = fx.git(repo, args)
  if res.code != 0:
    checkpoint("git -C " & repo & " " & args.join(" ") & " failed:\n" &
      res.output)
    quit 1
  res.output.strip()

proc head(fx: Fixture; repo: string): string =
  fx.requireGit(repo, "rev-parse", "HEAD")

proc commitAll(fx: Fixture; repo, message: string) =
  discard fx.requireGit(repo, "add", "-A")
  discard fx.requireGit(repo, "commit", "-q", "-m", message)

proc publish(fx: Fixture; repo: string) =
  discard fx.requireGit(repo, "push", "-q", "origin", "HEAD:main")

proc seedRepo(fx: Fixture; name, recipe: string): string =
  ## A clone of a fresh bare origin, carrying ``recipe`` as its repro.nim,
  ## committed and published. Returns the origin's file URL.
  let origin = fx.scratch / ("origin-" & name & ".git")
  discard runShell(shellCommand(@[fx.gitBin, "init", "-q", "--bare", "-b",
    "main", origin]))
  discard runShell(shellCommand(@[fx.gitBin, "clone", "-q", fileUrl(origin),
    fx.ws / name]))
  discard fx.requireGit(name, "config", "user.email", "tester@example.invalid")
  discard fx.requireGit(name, "config", "user.name", "Gate Tester")
  discard fx.requireGit(name, "config", "commit.gpgsign", "false")
  discard fx.requireGit(name, "symbolic-ref", "HEAD", "refs/heads/main")
  writeFile(fx.ws / name / "repro.nim", recipe)
  # Lock refresh and the gate's derivation compile the recipe under `.repro/`.
  writeFile(fx.ws / name / ".gitignore", ".repro/\n")
  fx.commitAll(name, "seed " & name)
  fx.publish(name)
  fileUrl(origin)

proc buildFixture(label: string; shape: RecipeShape;
    libBUses: seq[string] = @[]): Fixture =
  result.gitBin = findExe("git")
  result.reproBin = reproBinary()
  result.scratch = createTempDir("repro-absent-uses-" & label & "-", "")
  result.ws = result.scratch / "workspace"
  result.marker = result.scratch / "app-recipe-compiled.marker"
  createDir(result.ws / "projects")
  createDir(result.ws / "repos")
  createDir(result.ws / ".repro")
  writeFile(result.ws / ".repro" / "workspace-state.toml", workspaceLocalToml)
  let appUrl = result.seedRepo("app", appRecipe(shape))
  let libBUrl = result.seedRepo("lib-b", dependencyRecipe("lib-b", libBUses))
  let libCUrl = result.seedRepo("lib-c", dependencyRecipe("lib-c", []))
  writeFile(result.ws / "projects" / "app.toml", projectToml % [appUrl,
    libBUrl, libCUrl])
  for name in ["app", "lib-b", "lib-c"]:
    writeFile(result.ws / "repos" / (name & ".toml"), fragmentToml(name))

proc refreshLock(fx: Fixture; repo: string): CmdResult =
  result = refreshCommittedLock(fx.reproBin, fx.ws / repo)
  if result.code != 0:
    checkpoint("repro lock refresh in " & repo & " exited " & $result.code &
      ":\n" & result.output)

proc lockNames(fx: Fixture; repo: string): seq[string] =
  let path = fx.ws / repo / "repro.lock"
  if not fileExists(path): return
  for d in parseLockedDependencies(readFile(path)).deps:
    if not isSelfLockedDep(d) and d.coordinates.kind == ckVcs:
      result.add(d.name)

type GateRun = object
  code: int
  output: string
  report: JsonNode

proc runGate(fx: Fixture; repo = "app"): GateRun =
  let refsFile = fx.scratch / "pushed-refs.txt"
  writeFile(refsFile, "refs/heads/main " & fx.head(repo) &
    " refs/heads/main 0000000000000000000000000000000000000000\n")
  let res = runShell(shellCommand(@[
    fx.reproBin, "check", "--mode=pre-push",
    "--workspace-root=" & fx.ws,
    "--current-repo=" & fx.ws / repo,
    "--pushed-refs=" & refsFile,
    "--json",
  ], [("REPROBUILD_NO_RUNQUOTA", "1")]))
  checkpoint("gate exit " & $res.code & ":\n" & res.output)
  result.code = res.code
  result.output = res.output
  let start = res.output.find('{')
  result.report =
    if start < 0: newJObject()
    else: parseJson(res.output[start .. ^1])

proc properties(report: JsonNode): seq[string] =
  if report.hasKey("failures"):
    for f in report["failures"]: result.add(f["property"].getStr())

proc failureOf(report: JsonNode; property: string): JsonNode =
  if report.hasKey("failures"):
    for f in report["failures"]:
      if f["property"].getStr() == property: return f
  newJNull()

proc noticesText(report: JsonNode): string =
  if report.hasKey("notices"):
    for n in report["notices"]: result.add(n.getStr() & "\n")

proc lockAndPublish(fx: Fixture) =
  require fx.refreshLock("app").code == 0
  require fx.lockNames("app").len > 0
  fx.commitAll("app", "lock")
  fx.publish("app")

proc poison(fx: Fixture; shape: RecipeShape) =
  ## Commit and publish a recipe whose compile is visible (``marker``) and
  ## fails. The lock is not touched: the recipe still names lib-b, so the
  ## committed lock still records what it declares.
  writeFile(fx.ws / "app" / "repro.nim",
    appRecipe(shape, poisonMarker = fx.marker))
  fx.commitAll("app", "poison the recipe")
  fx.publish("app")
  removeFile(fx.marker)

suite "an absent uses: sibling is refused before any provider compile":

  test "t_an_absent_uses_sibling_is_refused_before_any_provider_compile":
    if findExe("git").len == 0:
      skip("git is not on PATH")
    else:
      let fx = buildFixture("uses", rsUses)
      defer: removeDir(fx.scratch)
      fx.lockAndPublish()
      check fx.lockNames("app") == @["lib-b"]
      let green = fx.runGate()
      check green.code == 0
      check green.report.properties.len == 0

      # Control: with lib-b present, the gate compiles the poisoned recipe.
      fx.poison(rsUses)
      let compiled = fx.runGate()
      check compiled.code == 2
      check fileExists(fx.marker)
      removeFile(fx.marker)

      # Already refused by a check that needs no compile: not derived.
      writeFile(fx.ws / "app" / "WIP.txt", "uncommitted\n")
      let dirty = fx.runGate()
      check dirty.code == 2
      check dirty.report.properties == @["dirty"]
      check not fileExists(fx.marker)
      check CompiledMessage notin dirty.output
      check dirty.report.noticesText.contains(
        "committed_lock_dependency_set: not derived")
      removeFile(fx.ws / "app" / "WIP.txt")

      # lib-b's checkout gone: refused from the lock and the recipe text.
      let expectedAt = fx.ws / "lib-b"
      let away = fx.scratch / "lib-b-away"
      moveDir(expectedAt, away)
      let refused = fx.runGate()
      check refused.code == 2
      check not fileExists(fx.marker)
      check CompiledMessage notin refused.output
      check refused.report.properties ==
        @["committed_lock_dependency_set_unverified"]
      let u = refused.report.failureOf(
        "committed_lock_dependency_set_unverified")
      require u.kind == JObject
      let evidence = u["evidence"].getStr()
      check evidence.contains("'lib-b'")
      check evidence.contains(expectedAt)
      check evidence.contains("not checked out")
      check evidence.contains("was not derived")
      check evidence.contains("[absent=lib-b]")
      let remedy = u["remediation"].getStr()
      check remedy.contains("repro sync")
      check remedy.contains("repro ws enable")
      check not remedy.contains("repro lock refresh")

      # With the checkout back, the recipe is compiled again.
      moveDir(away, expectedAt)
      let again = fx.runGate()
      check again.code == 2
      check fileExists(fx.marker)

  test "t_an_absent_pinned_sibling_is_left_to_the_derivation":
    if findExe("git").len == 0:
      skip("git is not on PATH")
    else:
      let fx = buildFixture("pinned", rsPinned)
      defer: removeDir(fx.scratch)
      fx.lockAndPublish()
      check fx.lockNames("app") == @["lib-b"]
      check fx.runGate().code == 0

      let away = fx.scratch / "lib-b-away"
      moveDir(fx.ws / "lib-b", away)
      let gate = fx.runGate()
      check gate.code == 0
      check gate.report.properties.len == 0

  test "t_shapes_the_text_cannot_decide_are_left_to_the_derivation":
    if findExe("git").len == 0:
      skip("git is not on PATH")
    else:
      # Each shape: the lock pins lib-b as app's direct dependency (refreshed
      # from the plain `uses:` recipe), lib-b is not a checkout, and the
      # poisoned recipe is committed in that shape. Only the text differs,
      # which is all the early decision reads; the poison makes the shape's
      # own validity irrelevant, since the derivation stops at the compile.
      for (label, shape, dirLeft) in [("from-source", rsFromSource, false),
          ("conditional", rsConditional, false), ("bare-dir", rsUses, true),
          ("block-comment", rsBlockComment, false),
          ("also-pinned", rsAlsoPinned, false),
          ("char-literal-from-source", rsCharLiteralFromSource, false),
          ("raw-string-from-source", rsRawStringFromSource, false)]:
        checkpoint("shape: " & label)
        let fx = buildFixture(label, rsUses)
        defer: removeDir(fx.scratch)
        fx.lockAndPublish()
        check fx.lockNames("app") == @["lib-b"]
        fx.poison(shape)
        moveDir(fx.ws / "lib-b", fx.scratch / "lib-b-away")
        if dirLeft: createDir(fx.ws / "lib-b")
        let gate = fx.runGate()
        check gate.code == 2
        check fileExists(fx.marker)
        check "[absent=" notin gate.output

  test "t_a_transitive_absent_sibling_is_left_to_the_derivation":
    if findExe("git").len == 0:
      skip("git is not on PATH")
    else:
      let fx = buildFixture("transitive", rsUses, libBUses = @["lib-c"])
      defer: removeDir(fx.scratch)
      fx.lockAndPublish()
      check fx.lockNames("app").len == 2
      check "lib-c" in fx.lockNames("app")
      check fx.runGate().code == 0

      moveDir(fx.ws / "lib-c", fx.scratch / "lib-c-away")
      let gate = fx.runGate()
      check gate.code == 2
      check gate.report.properties ==
        @["committed_lock_dependency_set_unverified"]
      let u = gate.report.failureOf(
        "committed_lock_dependency_set_unverified")
      require u.kind == JObject
      check u["evidence"].getStr().contains("'lib-c'")
      check "[absent=" notin u["evidence"].getStr()
      check u["remediation"].getStr().contains("repro lock refresh")
