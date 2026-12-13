## NPC-M24 verification
## `test_npc_m24_develop_override_adding_a_colliding_module_is_refused`
## (Nimble-Package-Catalog NPC-AREQ27, § 13 "Whether or not its requirements
## differ"; NPC-AREQ18; threat model G16).
##
## The lock pins `nimble:a` (module `alpha`) and `nimble:b` (module `beta`).
## The workspace declares `a-dev`, a checkout of `a`'s origin, so it
## overrides `a` automatically. Its `.nimble` requires what the locked record
## requires (nothing), sets `srcDir = "src"`, and moves it to `devsrc` under
## `when not defined(windows)`; `src/alpha.nim` does not compile.
##
## 0. Without the declared repo, the store trees build (`A-STORE B-STORE`).
## 1. With it, the build compiles the checkout's effective `srcDir`:
##    `A-DEVELOP B-STORE`. Its `alpha` is the module its own locked record
##    exports, which is no collision. `repro.paths` names `devsrc`, not
##    `src`.
## 2. A `beta.nim` under the plain `src`, which this platform does not
##    compile, builds: the check reads the effective `srcDir`.
## 3. `devsrc/beta.nim`: the build refuses before compiling anything, naming
##    `a`, `b`, `beta`, the checkout, the module's file and the two
##    remedies; the requirements are unchanged, so no re-lock is asked for.
## 4. `--locked` sets the override aside and builds the store trees.
## 5. A recorded override of the same checkout names its own removal,
##    `repro develop --drop=nimble:a`; running it drops the record, and the
##    declared repo's refusal comes back.
## 6. The control: the same checkout without `devsrc/beta.nim` builds.
## 7. A `devsrc` that is a link out of the checkout is refused, although the
##    directory it names would compile.
##
## Falsifying mutation (recorded in the plan): without the re-check over the
## override's modules (``developModuleCollisions`` not called), step 3
## builds instead of refusing.
##
## No mock: a real index repository, real git checkouts and workspace
## manifests, the production `repro` binary, a real HTTPS mirror on loopback
## and the host's Nim and C compiler.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, strutils, unittest]

import ./nimble_m7_fixtures
import ./nimble_m9_fixtures

const PathsProject = """
import repro_project_dsl
import repro_dsl_stdlib/packages/sh

package app:
  defaultToolProvisioning "path"

  uses:
    "nim"
    "gcc"
    "sh"
    "mkdir"
$USES
  build:
    discard nim.nimRepropathsConfig()
    discard nim.c(
      source = "src/app.nim",
      binary = "build/bin/app",
      parallelBuild = 1)
    discard shell(
      command = "mkdir -p build && ./build/bin/app",
      actionId = "app.run",
      extraInputs = @["build/bin/app"],
      extraOutputs = @["build/app-out.txt"],
      cacheable = false)
"""

const DevNimble = "version = \"1.0.0\"\nsrcDir = \"src\"\n" &
  "when not defined(windows):\n  srcDir = \"devsrc\"\n"

proc alphaModule(stamp: string): string =
  "proc alphaStamp*(): string = \"" & stamp & "\"\n"

proc betaModule(stamp: string): string =
  "proc betaStamp*(): string = \"" & stamp & "\"\n"

suite "NPC-M24: a develop override's modules are checked for collisions":
  test "a checkout adding beta.nim collides with nimble:b; without it, builds":
    var c = newCliWorld("m24-collide")
    let f = newFixture("m24-collide", c.mirrorRoutes)
    let aUrl = f.url("owner/a.git")
    let aSrc = f.package("owner/a.git", @[nimbleFile("a"),
      file("src/alpha.nim", alphaModule("A-STORE"))])
    c.mirror.putSource(aSrc)
    let bSrc = f.package("owner/b.git", @[nimbleFile("b"),
      file("src/beta.nim", betaModule("B-STORE"))])
    c.mirror.putSource(bSrc)
    var aRec = f.recordOf("a", aSrc, "v1.0.0")
    aRec.layout.modules = @["alpha"]
    var bRec = f.recordOf("b", bSrc, "v1.0.0")
    bRec.layout.modules = @["beta"]
    discard c.w.publish(@[f.envelope("a", @[aRec], aSrc),
      f.envelope("b", @[bRec], bSrc)], daysAgo(1), "generation 1",
      extraFiles = @[("nimble-sources.toml",
        sourceSetText(@[f.ipMirrorUrl("/mirror/")]))])
    let dir = c.w.writeCliProject("app", @[("a", ""), ("b", "")],
      "import alpha, beta\n" &
      "writeFile(\"build/app-out.txt\", alphaStamp() & \" \" & betaStamp())\n",
      PathsProject)
    let env = cliEnv(c.w, f)
    let outFile = dir / "build" / "app-out.txt"
    let locked = runRepro(env, dir, @["lock", "refresh", dir, "--inputs",
      dir / "repro.solver", "--provisioning"])
    checkpoint locked.output
    require locked.rc == 0

    let ws = parentDir(dir)
    let appRepo = DeclaredRepoFixture(name: "app",
      path: extractFilename(dir), fetchUrl: "https://example.invalid/app.git")
    let aRepo = DeclaredRepoFixture(name: "a-dev", path: "a-dev",
      fetchUrl: aUrl)
    let checkout = ws / "a-dev"
    checkoutAt(checkout, aUrl, @[
      ("a.nimble", DevNimble),
      ("src/alpha.nim", "this is not Nim and does not compile\n"),
      ("devsrc/alpha.nim", alphaModule("A-DEVELOP"))])

    # 0. No declared repo of `a`'s origin: the store trees.
    writeWorkspace(ws, @[appRepo])
    let store = runRepro(env, dir, BuildArgs)
    checkpoint store.output
    check store.rc == 0
    check readFile(outFile) == "A-STORE B-STORE"

    # 1. The declared repo overrides `a` with its effective `srcDir`.
    writeWorkspace(ws, @[appRepo, aRepo])
    let developed = runRepro(env, dir, BuildArgs)
    checkpoint developed.output
    check developed.rc == 0
    check readFile(outFile) == "A-DEVELOP B-STORE"
    check ("nimble:a <- ../a-dev (declared repo a-dev); lock pins " &
      aSrc.commit) in developed.output
    let paths = readFile(dir / "repro.paths")
    checkpoint paths
    check ("switch(\"path\", \"" & expandFilename(checkout) & "/devsrc\")") in
      paths
    check (expandFilename(checkout) & "/src\"") notin paths

    # 2. A `beta` under the plain `srcDir` is not on this platform's path.
    writeFile(checkout / "src" / "beta.nim", betaModule("A-PLAIN-SRC"))
    let plain = runRepro(env, dir, BuildArgs)
    checkpoint plain.output
    check plain.rc == 0
    check readFile(outFile) == "A-DEVELOP B-STORE"

    # 3. A `beta` under the effective `srcDir` collides with `nimble:b`.
    writeFile(checkout / "devsrc" / "beta.nim", betaModule("A-DEVELOP-BETA"))
    removeFile(outFile)
    let refused = runRepro(env, dir, BuildArgs)
    checkpoint refused.output
    check refused.rc != 0
    check ("module `beta` is exported at the top level by nimble:a from " &
      "its develop override ../a-dev (declared repo a-dev), at " &
      "../a-dev/devsrc/beta.nim and nimble:b 1.0.0") in refused.output
    check ("rename the module ../a-dev/devsrc/beta.nim, or remove the " &
      "override of nimble:a: stop declaring the repo a-dev in the " &
      "workspace, or build `--locked`") in refused.output
    check "re-lock required" notin refused.output
    check not fileExists(outFile)

    # 4. `--locked` sets the override aside.
    let setAside = runRepro(env, dir, BuildArgs & @["--locked"])
    checkpoint setAside.output
    check setAside.rc == 0
    check readFile(outFile) == "A-STORE B-STORE"

    # 5. Recorded, the override names its own removal, which works.
    let recorded = runRepro(env, dir, @["nimble", "develop", "a",
      "--source=" & checkout])
    checkpoint recorded.output
    require recorded.rc == 0
    let overrides = ws / ".repro" / "develop-overrides.toml"
    require fileExists(overrides)
    check "package = \"nimble:a\"" in readFile(overrides)
    let recordedRefused = runRepro(env, dir, BuildArgs)
    checkpoint recordedRefused.output
    check recordedRefused.rc != 0
    check ("nimble:a from its develop override ../a-dev (recorded " &
      "override), at ../a-dev/devsrc/beta.nim and nimble:b 1.0.0") in
      recordedRefused.output
    check ("or remove the override of nimble:a: " &
      "`repro develop --drop=nimble:a`") in recordedRefused.output
    let dropped = runRepro(env, dir, @["develop", "--drop=nimble:a"])
    checkpoint dropped.output
    check dropped.rc == 0
    check "package = \"nimble:a\"" notin readFile(overrides)
    let declaredAgain = runRepro(env, dir, BuildArgs)
    checkpoint declaredAgain.output
    check declaredAgain.rc != 0
    check "(declared repo a-dev), at ../a-dev/devsrc/beta.nim" in
      declaredAgain.output

    # 6. The control: the same checkout without `devsrc/beta.nim` builds.
    removeFile(checkout / "devsrc" / "beta.nim")
    let control = runRepro(env, dir, BuildArgs)
    checkpoint control.output
    check control.rc == 0
    check readFile(outFile) == "A-DEVELOP B-STORE"

    # 7. An effective `srcDir` that links out of the checkout is refused.
    let outside = ws / "outside-src"
    moveDir(checkout / "devsrc", outside)
    createSymlink(outside, checkout / "devsrc")
    removeFile(outFile)
    let linked = runRepro(env, dir, BuildArgs)
    checkpoint linked.output
    check linked.rc != 0
    check ("its srcDir \"devsrc\" links out of the package's tree") in
      linked.output
    check not fileExists(outFile)
