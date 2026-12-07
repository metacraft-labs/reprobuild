## Cross-Repo-Source-Consumption SC-AREQ2 (§5.2.1, §6): one commit of a
## repository that uses another builds, with no file changed, in three
## layouts, because its configuration reaches the dependency through
## `.repro/deps/<name>`, `REPRO_DEP_<NAME>` and `dependencyRoot("<name>")`
## rather than through `../<name>`.
##
## Fixture (black-box, the built `./build/bin/repro`, real git, real `cargo`
## and `nim`; `REPRO_STORE_ROOT` is a store this test owns):
##
##   lib (git):  src/lib_helpers.nim     `libHelperMarker()`, a recipe module
##               marker.txt              a file a test reads
##               crate/                  the Cargo package `libcrate`
##     Revision V1 is the pin; HEAD (V2) changes every marker, so a read
##     that comes from a checkout instead of the pin is visible.
##   app (git):  repro.nim               `import lib_helpers` by name, the
##                                       nested `uses: "lib"`, and
##                                       `dependencyRoot("lib")`
##               Cargo.toml              `libcrate = { path =
##                                       ".repro/deps/lib/crate" }`
##               Cargo.lock              committed
##               repro.lock              pins lib at V1
##     Its build edge runs `cargo run` and records the recipe module's
##     marker, `dependencyRoot("lib")` and `$REPRO_DEP_LIB/marker.txt`.
##   top:        a consumer whose lock pins app, so app is built as a
##               lock-pinned producer from the store.
##
## Layouts:
##   (a) develop: lib checked out beside app at V2 and named in app's
##       develop overrides — every read is V2, from the checkout.
##   (b) alone: app with nothing beside it — every read is V1, from
##       `<store>/sources/lib/<V1>`.
##   (c) producer: top builds app from the store — app reads lib at app's
##       own pin (V1), not at anything the consumer has.
##   Develop toggle: in layout (a)'s workspace, removing the override
##   retargets `.repro/deps/lib` and `REPRO_DEP_LIB` to the store, adding it
##   back retargets them to the checkout, and `Cargo.lock` stays
##   byte-identical throughout.
##   Negative control: the same app written with `../lib` paths fails in (b)
##   and (c).
##
## Falsifying mutation: against reprobuild 5f45f0b7c layout (b) fails at the
## recipe compile (`cannot open file: lib_helpers`), because nothing exposes
## the store tree and nothing writes `.repro/deps`; `dependencyRoot` does not
## exist, so the recipe does not compile in any layout.
##
## No mocks: real repositories, the real engine, the real compilers.

import repro_test_support/binary_cache_route
import std/[os, osproc, strutils, unittest]
import repro_test_support/reasoned_skip

import repro_lock

const ReprobuildRepoRoot = currentSourcePath().parentDir().parentDir().parentDir()
const reproBinary = ReprobuildRepoRoot / "build/bin/repro".addFileExt(ExeExt)

proc libRecipe(): string = """
import repro_project_dsl

package lib:
  build:
    discard aggregate("lib-noop", actions = @[])
"""

proc libHelpers(version: string): string =
  "proc libHelperMarker*(): string = \"LIB-HELPER-" & version & "\"\n"

proc libCrateManifest(): string = """
[package]
name = "libcrate"
version = "0.1.0"
edition = "2021"

[lib]
path = "src/lib.rs"
"""

proc libCrateSource(version: string): string =
  "pub const MARKER: &str = \"LIB-CRATE-" & version & "\";\n"

proc appRecipe(viaParent: bool): string =
  ## ``viaParent`` is the negative control: the same recipe reaching the
  ## dependency through `../lib`, the defect SC-AREQ2 forbids.
  let importLine =
    if viaParent: "import ../lib/src/lib_helpers\n"
    else: "import lib_helpers\n"
  let rootExpr =
    if viaParent: "\"../lib\""
    else: "dependencyRoot(\"lib\")"
  let envMarker =
    if viaParent: "../lib/marker.txt"
    else: "\\\"$REPRO_DEP_LIB/marker.txt\\\""
  result = "import repro_project_dsl\n" &
    "import repro_dsl_stdlib/packages/sh\n" & importLine & "\n" &
    "package app:\n" &
    "  defaultToolProvisioning \"path\"\n\n" &
    "  uses:\n" &
    "    \"sh\"\n" &
    "    \"mkdir\"\n" &
    "    \"chmod\"\n" &
    "    \"cat\"\n" &
    "    \"cargo\"\n" &
    "    \"cc\"\n" &
    "    uses: \"lib\"\n\n" &
    "  executable app:\n" &
    "    name: \"app\"\n\n" &
    "  build:\n" &
    "    let root = " & rootExpr & "\n" &
    "    let produce = shell(\n" &
    "      command = \"mkdir -p build/bin && \" &\n" &
    "        \"cargo run --offline --quiet > build/cargo.txt && \" &\n" &
    "        \"printf '%s\\\\n' '\" & libHelperMarker() & \"' > build/recipe.txt && \" &\n" &
    "        \"printf '%s\\\\n' '\" & root & \"' > build/root.txt && \" &\n" &
    "        \"cat " & envMarker & " > build/env.txt && \" &\n" &
    "        \"printf '#!/bin/sh\\\\ncat %s/build/cargo.txt %s/build/recipe.txt %s/build/env.txt %s/build/root.txt\\\\n' \" &\n" &
    "        \"\\\"$PWD\\\" \\\"$PWD\\\" \\\"$PWD\\\" \\\"$PWD\\\" > build/bin/app && chmod +x build/bin/app\",\n" &
    "      actionId = \"app.build.produce\",\n" &
    "      extraInputs = @[\"Cargo.toml\", \"Cargo.lock\", \"src/main.rs\"],\n" &
    "      extraOutputs = @[\"build/bin/app\", \"build/cargo.txt\",\n" &
    "        \"build/recipe.txt\", \"build/env.txt\", \"build/root.txt\"],\n" &
    "      cacheable = false)\n" &
    "    appendRegisteredActionToolIdentityRefs(produce.id,\n" &
    "      [\"mkdir\", \"chmod\", \"cat\", \"cargo\", \"cc\"])\n"

proc appManifest(viaParent: bool): string =
  let path = if viaParent: "../lib/crate" else: ".repro/deps/lib/crate"
  "[package]\nname = \"app\"\nversion = \"0.1.0\"\nedition = \"2021\"\n\n" &
    "[dependencies]\nlibcrate = { path = \"" & path & "\" }\n"

const appCargoLock = """
# This file is automatically @generated by Cargo.
# It is not intended for manual editing.
version = 3

[[package]]
name = "app"
version = "0.1.0"
dependencies = [
 "libcrate",
]

[[package]]
name = "libcrate"
version = "0.1.0"
"""

const appMain = """
fn main() {
    println!("{}", libcrate::MARKER);
}
"""

const topRecipe = """
import repro_project_dsl
import repro_dsl_stdlib/packages/sh

package top:
  defaultToolProvisioning "path"

  uses:
    "sh"
    "mkdir"
    "app"

  build:
    let consume = shell(
      command = "mkdir -p build && app > build/top.txt",
      actionId = "top.build.consume",
      extraOutputs = @["build/top.txt"],
      cacheable = false)
    appendRegisteredActionToolIdentityRefs(consume.id, ["app", "mkdir"])
"""

const overridesToml = """
schema = "reprobuild.workspace.develop-overrides.v1"

[[override]]
package = "lib"
local_path = "../lib"
state = "editable"
created_at = "2026-12-06T00:00:00Z"
provenance = "repro develop --only"
"""

proc q(value: string): string = quoteShell(value)

proc run(command: string; cwd = ""): tuple[code: int; output: string] =
  let res = execCmdEx(command & " 2>&1", workingDir = cwd)
  (code: res.exitCode, output: res.output)

proc git(repo: string; args: varargs[string]): string =
  var cmd = "git -C " & q(repo)
  for a in args:
    cmd.add(" " & q(a))
  let r = run(cmd)
  doAssert r.code == 0, "git " & @args.join(" ") & " failed: " & r.output
  r.output.strip()

proc initRepo(repo: string) =
  createDir(repo)
  discard git(repo, "init", "--quiet")
  discard git(repo, "config", "user.email", "deps@example.invalid")
  discard git(repo, "config", "user.name", "Deps Fixture")

proc commitAll(repo, message: string): string =
  discard git(repo, "add", "-A")
  discard git(repo, "commit", "--quiet", "-m", message)
  git(repo, "rev-parse", "HEAD")

proc writeLock(root: string; pins: openArray[tuple[name, url, rev: string]]) =
  var ld = LockedDependencies(
    schema: "reprobuild.solved-graph-lock.v2",
    platform: currentPlatformId(),
    optimal: true,
    inputsDigest: inputsDigestOf("deps-fixture"))
  for pin in pins:
    ld.deps.add(LockedDep(name: pin.name, path: "",
      coordinates: Coordinates(kind: ckVcs, url: pin.url, revision: pin.rev),
      integrity: gitObjectMultihash("sha1", pin.rev),
      visibility: "public"))
  writeFile(root / "repro.lock", serializeLockedDependencies(ld))

proc writeLib(lib, version: string) =
  createDir(lib / "src")
  createDir(lib / "crate" / "src")
  writeFile(lib / "repro.nim", libRecipe())
  writeFile(lib / "src" / "lib_helpers.nim", libHelpers(version))
  writeFile(lib / "marker.txt", "LIB-MARKER-" & version & "\n")
  writeFile(lib / "crate" / "Cargo.toml", libCrateManifest())
  writeFile(lib / "crate" / "src" / "lib.rs", libCrateSource(version))

proc writeApp(app, libUrl, libRev: string; viaParent: bool) =
  createDir(app / "src")
  writeFile(app / "repro.nim", appRecipe(viaParent))
  writeFile(app / "Cargo.toml", appManifest(viaParent))
  writeFile(app / "Cargo.lock", appCargoLock)
  writeFile(app / "src" / "main.rs", appMain)
  writeFile(app / ".gitignore", ".repro/\nbuild/\ntarget/\n")
  writeLock(app, [(name: "lib", url: libUrl, rev: libRev)])

proc makeWritable(path: string) =
  if dirExists(path) or fileExists(path):
    discard run("chmod -R u+w " & q(path))

proc linkTarget(path: string): string =
  ## The target text of the link at ``path``, or "<not a link>".
  if symlinkExists(path): expandSymlink(path) else: "<not a link>"

proc expectReads(where, version, root: string) =
  ## Every read the app's build made names ``version``, and the root the
  ## recipe saw is ``root``.
  checkpoint("expect " & version & " from " & root & " in " & where)
  check fileExists(where / "build" / "cargo.txt")
  if fileExists(where / "build" / "cargo.txt") and
      fileExists(where / "build" / "root.txt"):
    check readFile(where / "build" / "cargo.txt").strip() ==
      "LIB-CRATE-" & version
    check readFile(where / "build" / "recipe.txt").strip() ==
      "LIB-HELPER-" & version
    check readFile(where / "build" / "env.txt").strip() ==
      "LIB-MARKER-" & version
    check readFile(where / "build" / "root.txt").strip() == root

suite "a repository reaches its dependencies wherever they are":

  test "t_a_repository_reaches_its_dependencies_wherever_they_are":
    if not defined(posix) or findExe("git").len == 0 or
        findExe("cargo").len == 0 or findExe("sh").len == 0 or
        not fileExists(reproBinary):
      checkpoint("skipped — needs a POSIX host, git, sh and cargo on PATH " &
        "(the reprobuild dev shell provides cargo) and a built " &
        "./build/bin/repro (`just build`)")
      skip("needs a POSIX host, git, sh and cargo on PATH and a built " &
        "./build/bin/repro (named above)")
    else:
      let scratch = getTempDir() / "deps-layouts-" & $getCurrentProcessId()
      makeWritable(scratch)
      removeDir(scratch)
      createDir(scratch)
      let store = scratch / "store"
      createDir(store)
      let savedStore = getEnv("REPRO_STORE_ROOT")
      putEnv("REPRO_STORE_ROOT", store)
      defer:
        if savedStore.len > 0: putEnv("REPRO_STORE_ROOT", savedStore)
        else: delEnv("REPRO_STORE_ROOT")
        makeWritable(scratch)
        removeDir(scratch)
      let cacheRoot = scratch / "action-cache-root"
      createDir(cacheRoot)
      # The dev shell puts reprobuild's cargo shim first on PATH; the edge
      # here runs cargo itself, so the real cargo goes first for this case.
      var realCargoDir = ""
      for dir in getEnv("PATH").split(PathSep):
        if dir.len > 0 and "repro-cargo-shim" notin dir and
            fileExists(dir / "cargo"):
          realCargoDir = dir
          break
      let savedPath = getEnv("PATH")
      if realCargoDir.len > 0:
        putEnv("PATH", realCargoDir & $PathSep & savedPath)
      defer: putEnv("PATH", savedPath)
      proc build(recipe: string): tuple[code: int; output: string] =
        let res = run(q(reproBinary) & " build " & q(recipe) &
          " --tool-provisioning=path --daemon=off --log=quiet" &
          " --progress=quiet --measure=none --action-cache-root=" &
          q(cacheRoot), ReprobuildRepoRoot)
        checkpoint("repro build " & recipe & " exit=" & $res.code & "\n" &
          res.output)
        res

      # ---- remotes: lib at V1 (the pin) and V2 (HEAD), app at one commit ----
      let remotes = scratch / "remotes"
      let libRemote = remotes / "lib"
      initRepo(libRemote)
      writeLib(libRemote, "V1")
      let libV1 = commitAll(libRemote, "lib v1")
      writeLib(libRemote, "V2")
      discard commitAll(libRemote, "lib v2")
      let libStore = store / "sources" / "lib" / libV1

      let appRemote = remotes / "app"
      initRepo(appRemote)
      writeApp(appRemote, libRemote, libV1, viaParent = false)
      # The committed Cargo.lock is cargo's own: generated once through a
      # temporary `.repro/deps/lib` link (the path dependency has no source,
      # so the lock does not depend on where the link points).
      createDir(appRemote / ".repro" / "deps")
      createSymlink(libRemote, appRemote / ".repro" / "deps" / "lib")
      let generated = run("cargo generate-lockfile --offline", appRemote)
      checkpoint("cargo generate-lockfile: " & generated.output)
      require generated.code == 0
      removeDir(appRemote / ".repro")
      let appRev = commitAll(appRemote, "app")
      let appNegRemote = remotes / "app-neg"
      initRepo(appNegRemote)
      writeApp(appNegRemote, libRemote, libV1, viaParent = true)
      let appNegRev = commitAll(appNegRemote, "app with ../lib paths")

      # ---- (a) develop: lib beside app at V2, named in the overrides ----
      block developLayout:
        let ws = scratch / "develop"
        createDir(ws)
        discard run("git clone --quiet " & q(libRemote) & " " & q(ws / "lib"))
        discard run("git clone --quiet " & q(appRemote) & " " & q(ws / "app"))
        let app = ws / "app"
        let checkout = absolutePath(ws / "lib")
        createDir(app / ".repro")
        writeFile(app / ".repro" / "develop-overrides.toml", overridesToml)
        let lockBefore = readFile(app / "Cargo.lock")
        let res = build(app / "repro.nim")
        check res.code == 0
        expectReads(app, "V2", checkout)
        check linkTarget(app / ".repro" / "deps" / "lib") == checkout
        check readFile(app / "Cargo.lock") == lockBefore

        # Toggle develop mode off: the link and the variable retarget to the
        # store tree at the pin; Cargo.lock does not change.
        removeFile(app / ".repro" / "develop-overrides.toml")
        let off = run("REPRO_TOOL_PROVISIONING=path " & q(reproBinary) & " exec " & q(app) &
          " -- sh -c " &
          q("printf 'ENV=%s\\n' \"$REPRO_DEP_LIB\""), app)
        checkpoint("exec (override off):\n" & off.output)
        check off.code == 0
        check ("ENV=" & libStore) in off.output
        check linkTarget(app / ".repro" / "deps" / "lib") == libStore
        let offBuild = build(app / "repro.nim")
        check offBuild.code == 0
        expectReads(app, "V1", libStore)
        check readFile(app / "Cargo.lock") == lockBefore

        # And back on.
        writeFile(app / ".repro" / "develop-overrides.toml", overridesToml)
        let on = run("REPRO_TOOL_PROVISIONING=path " & q(reproBinary) & " exec " & q(app) &
          " -- sh -c " &
          q("printf 'ENV=%s\\n' \"$REPRO_DEP_LIB\""), app)
        checkpoint("exec (override on):\n" & on.output)
        check on.code == 0
        check ("ENV=" & checkout) in on.output
        check linkTarget(app / ".repro" / "deps" / "lib") == checkout
        check readFile(app / "Cargo.lock") == lockBefore

      # ---- (b) alone: nothing beside app; lib comes from the store ----
      block aloneLayout:
        let ws = scratch / "alone"
        createDir(ws)
        discard run("git clone --quiet " & q(appRemote) & " " & q(ws / "app"))
        let app = ws / "app"
        check not dirExists(ws / "lib")
        let res = build(app / "repro.nim")
        check res.code == 0
        expectReads(app, "V1", libStore)
        check linkTarget(app / ".repro" / "deps" / "lib") == libStore
        check git(app, "status", "--porcelain").len == 0

        # Negative control: `../lib` paths cannot build alone.
        discard run("git clone --quiet " & q(appNegRemote) & " " &
          q(ws / "app-neg"))
        let neg = build(ws / "app-neg" / "repro.nim")
        check neg.code != 0

      # ---- (c) producer: top builds app from the store at app's pin ----
      block producerLayout:
        let ws = scratch / "producer"
        let top = ws / "top"
        createDir(top)
        writeFile(top / "repro.nim", topRecipe)
        writeLock(top, [(name: "app", url: appRemote, rev: appRev)])
        let res = build(top / "repro.nim")
        check res.code == 0
        let topTxt = top / "build" / "top.txt"
        check fileExists(topTxt)
        if fileExists(topTxt):
          let lines = readFile(topTxt).strip().splitLines()
          checkpoint("top.txt:\n" & lines.join("\n"))
          check lines == @["LIB-CRATE-V1", "LIB-HELPER-V1", "LIB-MARKER-V1",
            libStore]
        let appStore = store / "sources" / "app" / appRev
        check linkTarget(appStore / ".repro" / "deps" / "lib") ==
          "../../../../lib/" & libV1
        check not dirExists(appStore / "build")
        check not dirExists(appStore / "target")

        # Negative control: the `../lib` app cannot be built as a producer.
        let negTop = scratch / "producer-neg" / "top"
        createDir(negTop)
        writeFile(negTop / "repro.nim", topRecipe)
        writeLock(negTop, [(name: "app", url: appNegRemote, rev: appNegRev)])
        let neg = build(negTop / "repro.nim")
        check neg.code != 0
