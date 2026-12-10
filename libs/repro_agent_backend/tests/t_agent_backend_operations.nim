## ReproOS-Agent-Harbor-Integration M3-M6 at library level: the operations
## `ReprobuildBackend` performs for the agent host, driven directly.
##
## Real store, real install-mirror publish, real git, real child processes.
## Two things stand in for the active generation: `repro` is a script that
## reports the argv, directory and store it was run with (what the backend
## promises the `repro` binary), and the generation system is a driver that
## records what it was asked to do. Building and staging with the real
## `repro` is the end-to-end gate's (`t_e2e_agent_harbor_*`).

import std/[algorithm, os, osproc, sets, strutils, tables, tempfiles, unittest]

import repro_agent_protocol
import repro_local_store
import repro_project_dsl/install_mirror_publish
import repro_project_dsl/install_mirror_resolver
import repro_remix
import repro_peer_cache/auth as peerAuth
import repro_agent_backend

const
  AppScript = "#!/bin/sh\n" &
    "echo \"argc=$#\"\n" &
    "for a in \"$@\"; do echo \"arg=$a\"; done\n" &
    "echo \"home=$HOME\"\n" &
    "echo \"extra=$AGENT_TEST_EXTRA\"\n" &
    "[ \"$1\" = fail ] && exit 3\n" &
    "exit 0\n"
  FakeRepro = "#!/bin/sh\n" &
    "echo \"argv=$*\"\n" &
    "echo \"cwd=$(pwd -P)\"\n" &
    "echo \"store=$REPRO_STORE_ROOT\"\n" &
    "echo \"mode=$REPRO_INSTALL_MIRROR_MODE\"\n" &
    "[ \"$2\" = broken ] && exit 3\n" &
    "exit 0\n"
  MainV0 = "int main(void) { return 0; }\n"
  MainV1 = "int main(void) { return 1; }\n"
  RecipeV0 = "## recipe of hello\n"
  RecipeV1 = "## recipe of hello, changed\n"
  PatchMain = "diff --git a/src/main.c b/src/main.c\n" &
    "--- a/src/main.c\n+++ b/src/main.c\n@@ -1 +1 @@\n" &
    "-" & MainV0 & "+" & MainV1
  PatchRecipe = "diff --git a/repro.nim b/repro.nim\n" &
    "--- a/repro.nim\n+++ b/repro.nim\n@@ -1 +1 @@\n" &
    "-" & RecipeV0 & "+" & RecipeV1
  PatchRecipeStale = "diff --git a/repro.nim b/repro.nim\n" &
    "--- a/repro.nim\n+++ b/repro.nim\n@@ -1 +1 @@\n" &
    "-## a recipe that is no longer there\n+" & RecipeV1

proc executable(path, body: string) =
  createDir(path.parentDir)
  writeFile(path, body)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

proc publishPkg(catalog, store, pkg, version: string): string =
  ## Lay out a recipe and publish its install tree as a recipe's install
  ## action does. Returns the installed executable.
  createDir(catalog / pkg / "src")
  writeFile(catalog / pkg / "repro.nim", RecipeV0)
  writeFile(catalog / pkg / "src" / "main.c", MainV0)
  let tree = catalog / pkg / "build" / ("install-" & version)
  executable(tree / "bin" / pkg, AppScript)
  let r = publishInstallMirrorToStore(catalog, pkg, version, tree, store)
  r.absolutePath / "bin" / pkg

proc wipe(dir: string) =
  discard execCmd("chmod -R u+w " & quoteShell(dir))
  removeDir(dir)

proc op(kind: OperationKind; target = "";
        args: openArray[(string, string)] = []): Operation =
  result = Operation(kind: kind, target: target)
  for (k, v) in args:
    result.args.add OpArg(name: k, value: v)

proc filled(b: byte): Digest32 =
  for i in 0 ..< 32: result[i] = b

type RecordingDriver = ref object of GenerationDriver
  gen, bin: string
  switches: int
  log: seq[string]

method current(d: RecordingDriver): string = d.gen
method switchTo(d: RecordingDriver; change: StagedChange): string =
  inc d.switches
  d.gen = "g" & $d.switches
  d.log.add "switch " & change.package
  d.gen
method rollbackTo(d: RecordingDriver; generation: string) =
  d.log.add "rollback " & generation
  d.gen = generation
method launcherDir(d: RecordingDriver): string = d.bin

let tmp = createTempDir("agent-backend-", "")
let catalog = tmp / "catalog"
let store = tmp / "store"
let previewStore = tmp / "preview-store"
let installedExe = publishPkg(catalog, store, "hello", "1.0")
let installedRel = readRealizationInfoFile(catalog, "hello").storeRelativePath
executable(tmp / "fake-repro", FakeRepro)
let b = newReprobuildBackend(tmp / "fake-repro", store, @[catalog],
                             previewStore, timeoutSeconds = 60)

proc checkedOut(name: string): Workspace =
  let r = b.createCheckout("hello", tmp / name)
  doAssert r.status == osCompleted, r.detail
  Workspace(id: name, package: "hello", root: tmp / name)

suite "backend — ownership and checkout":
  test "a package resolves through the catalog, and the record is whole":
    var s = openStore(store)
    let owner = s.prefixOwningPath(installedExe)
    s.registerRoot("home-gen-7", rkProfile)
    s.attachPrefixToRoot("home-gen-7", owner.row.prefixId)
    s.close()
    let r = b.resolveOwnership("hello")
    check r.status == osCompleted
    check "package=hello\n" in r.output
    check "recipe=hello\n" in r.output
    check ("prefix-path=" & store / installedRel) in r.output
    check "home-generation=home-gen-7\n" in r.output
    check r.output.count("pending=") == PendingFacts.len

  test "active-app resolves the captured executable, and nothing without one":
    let none = b.resolveOwnership(ActiveAppTarget)
    check none.status == osFailed
    check "no active application" in none.detail
    b.activeAppPath = installedExe
    defer: b.activeAppPath = ""
    let r = b.resolveOwnership(ActiveAppTarget)
    check r.status == osCompleted
    check "package=hello\n" in r.output

  test "a package with no installed output is refused as no-recipe":
    let r = b.resolveOwnership("nosuch")
    check r.status == osFailed
    check r.detail.startsWith("no-recipe")
    check b.createCheckout("nosuch", tmp / "ws-none").detail.startsWith("no-recipe")

  test "a checkout is recorded, so its workspace can be diffed":
    let r = b.createCheckout("hello", tmp / "ws-diff")
    check r.status == osCompleted
    check r.output.startsWith("base=")
    check "recipe=hello\n" in r.output
    let ws = Workspace(id: "w", root: tmp / "ws-diff")
    check b.diff(ws).status == osCompleted
    check b.diff(ws).output == ""
    writeFile(tmp / "ws-diff" / "hello" / "src" / "main.c", MainV1)
    check ("+" & MainV1) in b.diff(ws).output
    let unknown = b.diff(Workspace(id: "x", root: tmp / "never-checked-out"))
    check unknown.status == osFailed
    check "has no checkout" in unknown.detail

suite "backend — build and test":
  let ws = checkedOut("ws-build")
  let pkgDir = ws.root / "hello"

  test "a build runs repro in the package directory against the preview store":
    b.extraEnv = @[("REPRO_STORE_ROOT", tmp / "ambient-store")]
    defer: b.extraEnv = @[]
    let r = b.runBuild(ws, op(okBuildRun))
    check r.status == osCompleted
    check "argv=build\n" in r.output
    check ("cwd=" & pkgDir & "\n") in r.output
    check ("store=" & previewStore & "\n") in r.output
    check "mode=hashed\n" in r.output
    check "argv=build lib\n" in b.runBuild(ws, op(okBuildRun,
                                                 args = {
                                                     "target": "lib"})).output

  test "a test builds the named edge, `test` by default":
    check "argv=build test\n" in b.runTest(ws, op(okTestRun)).output
    check "argv=build check\n" in b.runTest(ws, op(okTestRun,
                                                   args = {
                                                       "target": "check"})).output

  test "a failing build fails with the command, its exit code and its output":
    let r = b.runBuild(ws, op(okBuildRun, args = {"target": "broken"}))
    check r.status == osFailed
    check r.detail == "repro build broken exited 3"
    check "argv=build broken\n" in r.output

  test "an operation on a workspace with no checkout fails":
    let none = Workspace(id: "x", root: tmp / "never-checked-out")
    check b.runBuild(none, op(okBuildRun)).status == osFailed
    check b.runTest(none, op(okTestRun)).status == osFailed

suite "backend — restart preview":
  let ws = checkedOut("ws-preview")

  test "the baseline runs the installed executable with its own HOME":
    b.extraEnv = @[("AGENT_TEST_EXTRA", "yes"), ("HOME", tmp / "user-home")]
    defer: b.extraEnv = @[]
    let r = b.preview(ws, op(okPreviewStart, args = {"baseline": "1",
      "executable": "bin/hello", "args": "a\0b c"}))
    check r.status == osCompleted
    check r.detail.startsWith("strategy=restart ")
    check "exit=0" in r.detail
    check r.detail.endsWith("prefix=" & installedRel)
    check "argc=2\narg=a\narg=b c\n" in r.output
    check ("home=" & ws.root / ".reproos-agent" / "preview-home" & "\n") in r.output
    check "extra=yes\n" in r.output

  test "a failing preview fails with its exit code":
    let r = b.preview(ws, op(okPreviewStart, args = {"baseline": "1",
      "executable": "bin/hello", "args": "fail"}))
    check r.status == osFailed
    check "exit=3" in r.detail

  test "an executable outside the prefix is refused":
    let r = b.preview(ws, op(okPreviewStart, args = {"baseline": "1",
      "executable": "../hello/repro.nim"}))
    check r.status == osFailed
    check r.detail.startsWith("path-escape")

  test "a change that has not been built has nothing to preview":
    let r = b.preview(ws, op(okPreviewStart, args = {
        "executable": "bin/hello"}))
    check r.status == osFailed
    check r.detail.startsWith("strategy=restart ")
    check "has not been built" in r.detail

  test "an application that proves HCR support is reported, not restarted":
    if hostDirectProfile().len > 0:
      b.hcr = HcrAdvertisement(connected: true,
        supportProfile: hostDirectProfile(), capabilities: @["source-reload"])
      defer: b.hcr = HcrAdvertisement()
      writeFile(ws.root / "hello" / "src" / "main.c", MainV1)
      defer: writeFile(ws.root / "hello" / "src" / "main.c", MainV0)
      let r = b.preview(ws, op(okPreviewStart, args = {
          "executable": "bin/hello"}))
      check r.status == osFailed
      check r.detail.startsWith("strategy=hcr ")
      check "not wired" in r.detail

  test "preview.stop has nothing to stop":
    let none = Workspace(id: "x", root: tmp / "never-checked-out")
    check b.preview(none, op(okPreviewStop)).status == osCompleted

suite "backend — generations":
  let ws = checkedOut("ws-gen")
  let genBin = tmp / "gen" / "bin"
  executable(genBin / "greeter",
             "#!/bin/sh\n[ \"$1\" = fail ] && { echo failing; exit 3; }\nexit 0\n")
  executable(genBin / "sub" / "greeter", "#!/bin/sh\nexit 0\n")
  createDir(tmp / "gen" / "share")
  writeFile(tmp / "outside", "")

  proc stagedWith(spec: string): StagedChange =
    StagedChange(package: "hello", healthChecks: parseHealthChecks(spec))

  test "without a driver there is no generation to act on":
    b.driver = nil
    check b.activeGeneration() == ""
    b.staged["r"] = stagedWith("")
    let r = b.generation(ws, op(okGenerationActivate, "r"))
    check r.status == osFailed
    check "no generation driver" in r.detail

  test "activation switches, runs the checks, and keeps a healthy generation":
    let d = RecordingDriver(gen: "g0", bin: genBin)
    b.driver = d
    check b.activeGeneration() == "g0"
    b.staged["ok"] = stagedWith(
      "command-exit-zero:greeter:7;path-exists:bin/greeter;path-exists:share")
    let r = b.generation(ws, op(okGenerationActivate, "ok"))
    check r.status == osCompleted
    check r.detail == "generation=g1 previous=g0"
    check d.log == @["switch hello"]
    check b.timeoutSeconds == 60

  test "a failing check rolls back to the generation that was active":
    let d = RecordingDriver(gen: "g0", bin: genBin)
    b.driver = d
    for (spec, why) in [("path-exists:missing", "is missing"),
                        ("command-exit-zero:greeter fail", "exited 3"),
                        ("command-exit-zero:sub/greeter", "no launcher"),
                        ("path-exists:../outside", "not a relative path"),
                        ("unit-active:greeter.service",
                         "needs a system generation")]:
      checkpoint spec
      d.gen = "g0"
      d.log = @[]
      b.staged["bad"] = stagedWith(spec)
      let r = b.generation(ws, op(okGenerationActivate, "bad"))
      check r.status == osFailed
      check why in r.detail
      check "rolled back to generation g0" in r.detail
      check d.gen == "g0"
      check d.log.len == 2 and d.log[^1] == "rollback g0"

  test "activating a release that was never staged switches nothing":
    let d = RecordingDriver(gen: "g0", bin: genBin)
    b.driver = d
    let r = b.generation(ws, op(okGenerationActivate, "nope"))
    check r.status == osFailed
    check "no staged change nope" in r.detail
    check d.log.len == 0

  test "a rollback makes the named generation current":
    let d = RecordingDriver(gen: "g5", bin: genBin)
    b.driver = d
    let r = b.generation(ws, op(okGenerationRollback, "g0"))
    check r.status == osCompleted
    check r.detail == "generation=g0"
    check d.log == @["rollback g0"]

suite "backend — remix overlays, reapply and compose":
  let key = generateKeypair()
  b.overlayRoot = tmp / "overlays"
  b.remixKey = key
  let rec = resolveOwnership(store, @[catalog], installedExe)
  let identity = InterfaceIdentity(fingerprint: filled(5),
      artifactDigest: filled(6))
  let ws = checkedOut("ws-remix")

  proc stageOverlay(patch: string): string =
    let m = draftManifest(rec, identity, patch, "a change", "x86_64-linux",
                          @[], keyIdOf(key))
    let (rid, path) = writeOverlay(b.overlayRoot, m, patch, key)
    result = toHex(rid)
    b.staged[result] = StagedChange(package: "hello", patch: patch,
                                    releaseId: rid, manifestPath: path)

  let relMain = stageOverlay(PatchMain)
  let relRecipe = stageOverlay(PatchRecipe)

  test "capture names the overlay, export writes its bundle, submit is not wired":
    let dir = b.staged[relMain].manifestPath.parentDir
    let cap = b.remix(ws, op(okRemixCapture, args = {"release": relMain}))
    check cap.status == osCompleted
    check cap.detail == "overlay=" & dir
    let ex = b.remix(ws, op(okRemixExport, args = {"release": relMain}))
    check ex.status == osCompleted
    check ex.detail == "bundle=" & dir / "export.bundle"
    let raw = readFile(dir / "export.bundle")
    var bytes: seq[byte]
    for c in raw: bytes.add byte(ord(c))
    check readBundle(bytes).manifests.len == 1
    check b.remix(ws, op(okRemixSubmit, args = {"release": relMain})).status ==
      osFailed
    let unknown = b.remix(ws, op(okRemixCapture, args = {"release": "nope"}))
    check unknown.status == osFailed
    check "no staged change" in unknown.detail

  test "a staged change reapplies cleanly to the recipe as the catalog has it":
    let r = b.reapplyCheckout("hello", tmp / "ws-reapply",
                              op(okCheckoutReapply, args = {
                                  "release": relMain}))
    check r.status == osCompleted
    check r.output.startsWith("reapply=clean\nbase=")
    check readFile(tmp / "ws-reapply" / "hello" / "src" / "main.c") == MainV1

  test "a conflicting reapply keeps the clean hunks and names the rejected":
    b.staged["stale"] = StagedChange(package: "hello",
                                     patch: PatchMain & PatchRecipeStale)
    let r = b.reapplyCheckout("hello", tmp / "ws-conflict",
                              op(okCheckoutReapply, args = {
                                  "release": "stale"}))
    check r.status == osCompleted
    check r.output.startsWith("reapply=conflict\nbase=")
    check "\nrejected=hello/repro.nim.rej\n" in r.output
    check readFile(tmp / "ws-conflict" / "hello" / "src" / "main.c") == MainV1
    check readFile(tmp / "ws-conflict" / "hello" / "repro.nim") == RecipeV0

  test "two staged changes compose into one workspace carrying both":
    let r = b.composeCheckout("hello", tmp / "ws-compose", op(okRemixCompose,
      args = {"releases": relMain & "," & relRecipe}))
    check r.status == osCompleted
    check ("\nmembers=" & @[relMain, relRecipe].sorted.join(",") & "\n") in r.output
    check readFile(tmp / "ws-compose" / "hello" / "src" / "main.c") == MainV1
    check readFile(tmp / "ws-compose" / "hello" / "repro.nim") == RecipeV1
    check b.compositionParents[tmp / "ws-compose"].sorted ==
      @[relMain, relRecipe].sorted

  test "a composition needs two releases and refuses a blocked one":
    let one = b.composeCheckout("hello", tmp / "ws-one", op(okRemixCompose,
      args = {"releases": relMain}))
    check one.status == osFailed
    check "at least two" in one.detail
    b.blocked.incl relRecipe
    defer: b.blocked.excl relRecipe
    let blocked = b.composeCheckout("hello", tmp / "ws-blocked", op(okRemixCompose,
      args = {"releases": relMain & "," & relRecipe}))
    check blocked.status == osFailed
    check blocked.detail.startsWith("composition ")
    check not dirExists(tmp / "ws-blocked")

wipe(tmp)
