## A pre-push gate whose engine generates an extraction runner the recipe's
## SDK cannot compile says so: its own property, both builds, the runner's
## missing symbol, and a remedy that can work -- not "make the recipe
## readable". `repro lock refresh`, which fails the same way, says the same.
##
## Spec: Unified-Locking-And-Hooks.md §13.5, "An engine the recipe's SDK does
## not match" (amended 2026-11-29). Observed 2026-11-25: the hooks
## ran reprobuild 0.2.31 while the workspace's `reprobuild` sibling sat at
## `3fbceecee` (before `eab5fc652` added `writeInterfaceArtifactRecipeRelative`),
## and the gate refused with
##
##   committed_lock_dependency_set_unverified — make the recipe readable — …
##   extract_runner_….nim(10, 1) Error: undeclared identifier:
##   'writeInterfaceArtifactRecipeRelative'
##
## although the recipe was readable and `repro lock refresh` with the same
## engine failed identically.
##
## ## The shape
##
## A one-repo workspace (`app`, a recipe with no dependencies), as in
## `t_a_gate_older_than_the_interface_envelope_says_so`. Its recipe compiles
## against an SDK at `<scratch>/sdk` named by `REPROBUILD_LIBS_DIR`: every
## library of this checkout, symlinked, except `repro_interface_artifacts`,
## whose main module is a copy in which `writeInterfaceArtifactRecipeRelative`
## is renamed -- the exact API an SDK predating `eab5fc652` lacks, produced
## without building a second engine. The SDK directory is a git repository
## with one commit, so it has a `HEAD` the refusal must name, and carries
## this checkout's `flake.nix` (by symlink) so the re-anchor remedy has a
## flake to name.
##
## Asserted:
##   1. the gate exits 2 with `gate_engine_recipe_sdk_mismatch`, not
##      `committed_lock_dependency_set_unverified`; its evidence names
##      `missing=writeInterfaceArtifactRecipeRelative`, the SDK and its HEAD,
##      and the engine's version and revision; its remedy names
##      `git -C <sdk> fetch origin`, the engine-revision checkout (or, for an
##      engine whose revision is unknown or `-dirty`, the "at least as new as"
##      form), a build of the SDK and `hooks ensure --vcs --re-anchor <ws>`,
##      and not "make the recipe readable";
##   2. `repro lock refresh` fails, leads with the mismatch, and names the
##      refresh as the verb of the re-anchor alternative;
##   3. control: with `REPROBUILD_LIBS_DIR` at this checkout's own libs, the
##      refresh succeeds -- so the refusal is about the SDK and nothing else
##      in the fixture.
##
## Fails before the fix: (1) the property is
## `committed_lock_dependency_set_unverified` with "make the recipe readable";
## (2) the refresh's report is only the raw `undeclared identifier`.
##
## Test-double policy: NO mocks. The SDK copy is a real reprobuild source tree
## (this one's files) with one proc renamed -- the only way to have an SDK
## older than the engine under test without building a second engine. Real
## git, real origin, the real provider and interface compiles, the real gate.
##
## Skip rule: `git` missing on PATH.

import std/[json, os, strutils, tempfiles, unittest]

import repro_test_support
import repro_test_support/reasoned_skip

proc repoRoot(): string =
  result = currentSourcePath().parentDir.parentDir.parentDir

proc reproBinary(): string =
  requireBinary(repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt),
    "reprobuild.apps.repro")

const
  InterfaceModule = "repro_interface_artifacts"
  MissingProc = "writeInterfaceArtifactRecipeRelative"
    ## The SDK proc the runner calls under the recipe-relative edge, added by
    ## reprobuild `eab5fc652`.

proc runGit(gitBin, cwd: string; args: varargs[string]): string =
  var argv = @[gitBin, "-c", "user.email=tester@example.invalid", "-c",
    "user.name=Gate Tester", "-c", "commit.gpgsign=false"]
  for a in args: argv.add(a)
  let res = runShell(shellCommand(argv), cwd = cwd)
  if res.code != 0:
    raise newException(OSError, argv.join(" ") & " (in " & cwd &
      ") exited " & $res.code & ":\n" & res.output)
  res.output.strip()

proc makeOlderSdk(sdk, gitBin: string): string =
  ## ``sdk``: this checkout's libraries, with the interface module's
  ## ``writeInterfaceArtifactRecipeRelative`` renamed so the runner cannot
  ## find it. Committed once; returns the commit.
  let libs = repoRoot() / "libs"
  createDir(sdk / "libs")
  for kind, path in walkDir(libs):
    if kind notin {pcDir, pcLinkToDir}: continue
    let name = path.extractFilename
    if name == InterfaceModule: continue
    createSymlink(path, sdk / "libs" / name)
  # The remedy builds an engine from the SDK's flake; the test reads that
  # command, it does not run it.
  createSymlink(repoRoot() / "flake.nix", sdk / "flake.nix")
  let srcDir = sdk / "libs" / InterfaceModule / "src"
  createDir(srcDir)
  createSymlink(libs / InterfaceModule / "src" / InterfaceModule,
    srcDir / InterfaceModule)
  let original = readFile(libs / InterfaceModule / "src" /
    (InterfaceModule & ".nim"))
  doAssert ("proc " & MissingProc & "*") in original,
    MissingProc & " is not defined in " & InterfaceModule
  # Every occurrence, so the module itself still compiles: only the name the
  # runner calls is gone.
  writeFile(srcDir / (InterfaceModule & ".nim"),
    original.replace(MissingProc, MissingProc & "BeforeItExisted"))
  discard runGit(gitBin, sdk, "init", "-q", "-b", "main")
  discard runGit(gitBin, sdk, "add", "-A")
  discard runGit(gitBin, sdk, "commit", "-q", "-m", "an SDK before " &
    MissingProc)
  runGit(gitBin, sdk, "rev-parse", "HEAD")

const projectToml = """
schema = "reprobuild.workspace.project.v1"

[project]
name = "app"

[[remote]]
name = "app-origin"
fetch = "$1"

includes = [
  "repos/app.toml",
]
"""

const workspaceLocalToml = """
schema = "reprobuild.workspace.state.v1"

[workspace]
project = "app"
branch = "main"
"""

const appFragment = """
schema = "reprobuild.workspace.repo.v2"

[repo]
name = "app"
path = "app"
remote = "app-origin"
mainline = "main"
"""

const appRecipe = """
import repro_project_dsl

package app:
  defaultToolProvisioning "path"
  build:
    discard aggregate("app-aggregate", actions = @[])
"""

type Fixture = object
  scratch, ws, sdk, sdkRevision, reproBin, gitBin: string

proc git(fx: Fixture; args: varargs[string]): string =
  runGit(fx.gitBin, fx.ws / "app", args)

proc buildFixture(): Fixture =
  result.gitBin = findExe("git")
  result.reproBin = reproBinary()
  result.scratch = createTempDir("repro-sdk-mismatch-", "")
  result.ws = result.scratch / "workspace"
  result.sdk = result.scratch / "sdk"
  result.sdkRevision = makeOlderSdk(result.sdk, result.gitBin)
  createDir(result.ws / "projects")
  createDir(result.ws / "repos")
  createDir(result.ws / ".repro")
  writeFile(result.ws / ".repro" / "workspace-state.toml", workspaceLocalToml)
  let origin = result.scratch / "origin-app.git"
  discard runGit(result.gitBin, result.scratch, "init", "-q", "--bare", "-b",
    "main", origin)
  discard runGit(result.gitBin, result.scratch, "clone", "-q",
    fileUrl(origin), result.ws / "app")
  discard result.git("symbolic-ref", "HEAD", "refs/heads/main")
  writeFile(result.ws / "app" / "repro.nim", appRecipe)
  writeFile(result.ws / "app" / ".gitignore", ".repro/\n")
  discard result.git("add", "-A")
  discard result.git("commit", "-q", "-m", "seed app")
  discard result.git("push", "-q", "origin", "HEAD:main")
  writeFile(result.ws / "projects" / "app.toml", projectToml % [fileUrl(origin)])
  writeFile(result.ws / "repos" / "app.toml", appFragment)

proc sdkEnv(libsDir: string): seq[(string, string)] =
  @[("REPROBUILD_NO_RUNQUOTA", "1"), ("REPROBUILD_LIBS_DIR", libsDir)]

proc runGate(fx: Fixture): tuple[code: int; report: JsonNode] =
  let refsFile = fx.scratch / "pushed-refs.txt"
  writeFile(refsFile, "refs/heads/main " & fx.git("rev-parse", "HEAD") &
    " refs/heads/main 0000000000000000000000000000000000000000\n")
  let res = runShell(shellCommand(@[
    fx.reproBin, "check", "--mode=pre-push",
    "--workspace-root=" & fx.ws,
    "--current-repo=" & fx.ws / "app",
    "--pushed-refs=" & refsFile,
    "--json",
  ], sdkEnv(fx.sdk / "libs")))
  checkpoint("gate exit " & $res.code & ":\n" & res.output)
  let start = res.output.find('{')
  if start < 0:
    return (res.code, newJObject())
  (res.code, parseJson(res.output[start .. ^1]))

proc failureOf(report: JsonNode; property: string): JsonNode =
  if report.hasKey("failures"):
    for f in report["failures"]:
      if f["property"].getStr() == property: return f
  newJNull()

proc properties(report: JsonNode): seq[string] =
  if report.hasKey("failures"):
    for f in report["failures"]: result.add(f["property"].getStr())

proc evidenceField(evidence, key: string): string =
  ## The value of ``key=`` in the evidence's field list (space-separated).
  let at = evidence.find(key & "=")
  if at < 0: return
  let start = at + key.len + 1
  var stop = start
  while stop < evidence.len and evidence[stop] notin {' ', ']'}:
    inc stop
  evidence[start ..< stop]

suite "a recipe SDK the gate's engine does not match says so":

  test "the gate and the refresh name both builds, the symbol and a remedy":
    if findExe("git").len == 0:
      skip("git is not on PATH")
    else:
      let fx = buildFixture()
      defer: removeDir(fx.scratch)
      let engineHead = runGit(fx.gitBin, repoRoot(), "rev-parse", "HEAD")

      # ---- (1) the gate ---------------------------------------------------
      let gate = fx.runGate()
      check gate.code == 2
      checkpoint("properties: " & $gate.report.properties)
      check "committed_lock_dependency_set_unverified" notin
        gate.report.properties
      let refusal = gate.report.failureOf("gate_engine_recipe_sdk_mismatch")
      require refusal.kind == JObject
      let evidence = refusal["evidence"].getStr()
      let remedy = refusal["remediation"].getStr()
      checkpoint("evidence: " & evidence)
      checkpoint("remediation: " & remedy)
      check evidence.contains("missing=" & MissingProc)
      check evidence.contains("sdk=" & fx.sdk & " ")
      check evidence.contains("sdk-revision=" & fx.sdkRevision)
      check evidence.evidenceField("engine-version").len > 0
      check evidence.evidenceField("sdk-version").len > 0
      # The derivation's error follows the fields: the compiler's own line.
      check evidence.contains("undeclared identifier: '" & MissingProc & "'")
      # The engine's revision is the one this checkout was built from: its
      # HEAD, `-dirty` while the tree carries changes, or unknown when the
      # build did not record one.
      let engineRevision = evidence.evidenceField("engine-revision")
      check engineRevision in [engineHead, engineHead & "-dirty", "unknown"]
      check remedy.contains("git -C " & fx.sdk & " fetch origin")
      if engineRevision == engineHead:
        check remedy.contains("git -C " & fx.sdk & " checkout --detach " &
          engineHead)
      else:
        check remedy.contains("at least as new as reprobuild")
        check not remedy.contains("checkout --detach " & engineRevision)
      check remedy.contains("nix build --no-link --print-out-paths")
      check remedy.contains(fx.sdk & "#default")
      check remedy.contains("hooks ensure --vcs --re-anchor " & fx.ws)
      check not remedy.contains("make the recipe readable")

      # ---- (2) the refresh ------------------------------------------------
      let refresh = runShell(shellCommand(@[fx.reproBin, "lock", "refresh"],
        sdkEnv(fx.sdk / "libs")), cwd = fx.ws / "app")
      checkpoint("refresh exit " & $refresh.code & ":\n" & refresh.output)
      check refresh.code != 0
      let lead = refresh.output.find("does not compile against the " &
        "reprobuild SDK")
      check lead >= 0
      check refresh.output.contains("'" & MissingProc & "'")
      check refresh.output.contains("git -C " & fx.sdk & " fetch origin")
      check refresh.output.contains("lock refresh " & fx.ws / "app")
      # It LEADS: the explanation comes before the generic refusal.
      let generic = refresh.output.find("could not read the solve of")
      check generic < 0 or lead < generic
      check not fileExists(fx.ws / "app" / "repro.lock")

      # ---- (3) control: the same fixture against this checkout's libs -----
      let control = runShell(shellCommand(@[fx.reproBin, "lock", "refresh"],
        sdkEnv(repoRoot() / "libs")), cwd = fx.ws / "app")
      checkpoint("control refresh exit " & $control.code & ":\n" &
        control.output)
      check control.code == 0
