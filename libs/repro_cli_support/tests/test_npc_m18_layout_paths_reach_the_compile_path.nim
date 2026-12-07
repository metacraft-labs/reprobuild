## NPC-M18 verification `test_npc_m18_layout_paths_reach_the_compile_path`
## (Nimble-Package-Catalog NPC-AREQ21, § 4.2 `paths`; threat model G16).
##
## Package `p` sets `srcDir = "src"` and `paths = @["vendor"]`, and its
## module `p.nim` imports `pvendor`, a module that exists only under
## `vendor/`. A `paths` entry `winvendor` is added under
## `when defined(windows)`.
##
## 1. The consumer's `repro build` compiles: the program prints what
##    `pvendor` returns. `repro.paths` lists `src`, then `vendor`, of `p`'s
##    store tree, and not `winvendor`. The roots the build registers for
##    `nimble:p`, and the `--path:` arguments the engine puts on a Nim
##    compile from them, are `src` then `vendor` in that order.
## 2. Prepared for Windows, the same lock's roots are `src`, `vendor`,
##    `winvendor`: the conditional entry is recorded and applied where it
##    holds (the positive control for its absence on Linux).
## 3. A develop override reads `paths` from the overriding checkout's own
##    `.nimble`: the checkout's `dvendor` replaces the store tree's
##    `vendor`, and the program prints the checkout's stamp.
## 4. Package `r` exports a top-level module `pvendor` from its `srcDir`.
##    The solve cannot see the collision (a record lists only the modules
##    under `srcDir`), so the build refuses it, naming both packages
##    (threat model G16).
## 5. Version 2.0.0 of `p` sets `paths = @["../escape"]`: the build refuses
##    it, naming `p` and the entry.
##
## Falsifying mutation (recorded in the plan): dropping the `paths`
## consumer (``prepareLockedNimbleSources`` not reading ``recordPaths``)
## leaves `vendor` off the path, and the compile of step 1 fails to import
## `pvendor`.
##
## No mock: a real index repository whose records are the production
## reader's reading of each `.nimble`, the production `repro` binary, a real
## HTTPS mirror on loopback and the host's Nim and C compiler.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, osproc, strutils, tables, unittest]

from repro_core/process_streams import drainStream
import repro_build_engine
import repro_nimble_reader

import ./nimble_m7_fixtures

const
  PathsProject = """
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

  PNimble = """
version = "1.0.0"
author = "x"
description = "x"
license = "MIT"
srcDir = "src"
paths = @["vendor"]

when defined(windows):
  paths.add "winvendor"
"""

  PEscapeNimble = """
version = "2.0.0"
author = "x"
description = "x"
license = "MIT"
srcDir = "src"
paths = @["../escape"]
"""

  PModule = "import pvendor\nproc stamp*(): string = vendored()\n"

proc readRecord(f: Fixture; name: string; s: PublishedSource;
                tag, nimbleText: string; modules: seq[string]): VersionRecord =
  ## The record the generator emits for ``nimbleText`` at ``tag``: the
  ## production reader's reading joined with the served source's digests.
  let base = f.recordOf(name, s, tag)
  let reading = readNimbleSource(nimbleText, name & ".nimble")
  doAssert reading.isStaticallyReadable, $reading.readerClass
  recordFromNimbleFile(reading, VersionFacts(tag: tag, commit: base.commit,
    tree: base.tree, archiveSha256: base.archiveSha256, size: base.size,
    firstSeen: base.firstSeen, nimbleFile: base.nimbleFile, modules: modules))

proc sh(args: openArray[string]; cwd = ""): string =
  let argv = @args
  let p = startProcess(argv[0], workingDir = cwd, args = argv[1 .. ^1],
    options = {poUsePath, poStdErrToStdOut})
  result = drainStream(p.outputStream)
  let rc = p.waitForExit()
  p.close()
  doAssert rc == 0, args.join(" ") & ": " & result

proc pathLines(text: string): seq[string] =
  ## The directories `repro.paths` names, in order.
  for line in text.splitLines():
    let start = "switch(\"path\", \""
    if line.startsWith(start) and line.endsWith("\")"):
      result.add line[start.len ..< line.len - 2]

proc pathArgs(argv: seq[string]): seq[string] =
  for a in argv:
    if a.startsWith("--path:"): result.add a["--path:".len .. ^1]

suite "NPC-M18: layout.paths reach the compile path":
  test "p's vendor follows its src on --path and in repro.paths":
    var c = newCliWorld("m18-paths")
    let f = newFixture("m18-paths", c.mirrorRoutes)
    let pSrc = f.package("owner/p.git", @[file("p.nimble", PNimble),
      file("src/p.nim", PModule),
      file("vendor/pvendor.nim",
        "proc vendored*(): string = \"VENDOR-M18\"\n"),
      file("winvendor/pwin.nim", "proc win*(): string = \"WIN\"\n")])
    c.mirror.putSource(pSrc)
    let rSrc = f.package("owner/r.git", @[nimbleFile("r"),
      file("src/r.nim", "proc r*(): int = 1\n"),
      file("src/pvendor.nim", "proc vendored*(): string = \"R-M18\"\n")])
    c.mirror.putSource(rSrc)
    let pRec = f.readRecord("p", pSrc, "v1.0.0", PNimble, @["p"])
    check pRec.layout.paths == @["vendor"]
    check pRec.layout.conditional.len == 1
    let rRec = f.recordOf("r", rSrc, "v1.0.0")
    var rWithModules = rRec
    rWithModules.layout.modules = @["pvendor", "r"]
    let sourceSet = ("nimble-sources.toml",
      sourceSetText(@[f.ipMirrorUrl("/mirror/")]))
    discard c.w.publish(@[f.envelope("p", @[pRec], pSrc),
      f.envelope("r", @[rWithModules], rSrc)], daysAgo(2), "generation 1",
      extraFiles = @[sourceSet])
    let env = cliEnv(c.w, f)

    # 1. The consumer's build compiles through `vendor`.
    let dir = c.w.writeCliProject("app", @[("p", "<2.0.0")],
      "import p\nwriteFile(\"build/app-out.txt\", stamp())\n", PathsProject)
    let locked = runRepro(env, dir, @["lock", "refresh", dir, "--inputs",
      dir / "repro.solver", "--provisioning"])
    checkpoint locked.output
    require locked.rc == 0
    let built = runRepro(env, dir, BuildArgs)
    checkpoint built.output
    check built.rc == 0
    check fileExists(dir / "build" / "app-out.txt") and
      readFile(dir / "build" / "app-out.txt") == "VENDOR-M18"
    let paths = readFile(dir / "repro.paths")
    checkpoint paths
    let lines = pathLines(paths)
    var tree = ""
    for l in lines:
      if pSrc.tree in l and l.endsWith("/src"): tree = l[0 ..< l.len - 4]
    check tree.len > 0
    let ours = block:
      var s: seq[string]
      for l in lines:
        if pSrc.tree in l: s.add l
      s
    check ours == @[tree / "src", tree / "vendor"]
    check "winvendor" notin paths

    # The roots the build registers for `nimble:p`, and the `--path:`
    # arguments a Nim compile receives from them, in the same order.
    let report = prepareLockedNimbleSources(dir, dir / "repro.lock",
      NimbleSourcesOptions(storeRoot: storeRootOf(c.w), offline: true))
    check report.nimPathDirs == @[tree / "src", tree / "vendor"]
    registerNimbleCatalogProducers(report)
    check producerMaterializedAuxPaths["nimble:p"].nimPathDirs ==
      @[tree / "src", tree / "vendor"]
    # Only projected, never run: the engine's `--path:` insertion.
    let projected = applyNimPathArgs(@[findExe("nim"), "c", "app.nim"],
      producerMaterializedAuxPaths["nimble:p"].nimPathDirs)
    checkpoint projected.join(" ")
    check pathArgs(projected) == @[tree / "src", tree / "vendor"]

    # 2. On Windows the conditional entry holds.
    let host = currentPlatformId()
    let winLock = dir / "windows.lock"
    writeFile(winLock, readFile(dir / "repro.lock").replace(host,
      "amd64-windows"))
    let windows = prepareLockedNimbleSources(dir, winLock,
      NimbleSourcesOptions(storeRoot: storeRootOf(c.w), offline: true))
    check windows.nimPathDirs ==
      @[tree / "src", tree / "vendor", tree / "winvendor"]
    removeFile(winLock)

    # 3. A develop override reads the checkout's own `paths`.
    let sibling = parentDir(dir) / "p"
    createDir(sibling)
    discard sh(["git", "init", "-q", "-b", "main", sibling])
    discard sh(["git", "-C", sibling, "remote", "add", "origin",
      f.url("owner/p.git")])
    writeFile(sibling / "p.nimble",
      "version = \"1.0.0\"\nsrcDir = \"src\"\npaths = @[\"dvendor\"]\n")
    createDir(sibling / "src")
    writeFile(sibling / "src" / "p.nim", PModule)
    createDir(sibling / "dvendor")
    writeFile(sibling / "dvendor" / "pvendor.nim",
      "proc vendored*(): string = \"DEVELOP-M18\"\n")
    let recorded = runRepro(env, dir, @["nimble", "develop", "p"])
    checkpoint recorded.output
    require recorded.rc == 0
    let developed = runRepro(env, dir, BuildArgs)
    checkpoint developed.output
    check developed.rc == 0
    check readFile(dir / "build" / "app-out.txt") == "DEVELOP-M18"
    let developedPaths = pathLines(readFile(dir / "repro.paths"))
    checkpoint developedPaths.join("\n")
    let siblingDir = expandFilename(sibling)
    var fromSibling: seq[string]
    for l in developedPaths:
      if l.startsWith(siblingDir): fromSibling.add l
    check fromSibling == @[siblingDir / "src", siblingDir / "dvendor"]
    check pSrc.tree notin readFile(dir / "repro.paths")
    removeFile(dir / ".repro" / "develop-overrides.toml")

    # 4. A module `p` exports through `paths` collides with `r`'s.
    let both = c.w.writeCliProject("app", @[("p", "<2.0.0"), ("r", "")],
      "import p\nwriteFile(\"build/app-out.txt\", stamp())\n", PathsProject)
    let bothLocked = runRepro(env, both, @["lock", "refresh", both,
      "--inputs", both / "repro.solver", "--provisioning"])
    checkpoint bothLocked.output
    require bothLocked.rc == 0
    let collided = runRepro(env, both, BuildArgs)
    checkpoint collided.output
    check collided.rc != 0
    check "module `pvendor` is exported at the top level by nimble:p 1.0.0 " &
      "and nimble:r 1.0.0" in collided.output
    check not fileExists(both / "build" / "app-out.txt")

    # 5. A `paths` entry that leaves the tree is refused, naming `p`.
    let work = f.dir / "work" / pSrc.path
    let c2 = commit(work, @[file("p.nimble", PEscapeNimble),
      file("src/p.nim", "proc stamp*(): string = \"P2\"\n")])
    tag(work, "v2.0.0")
    publish(work)
    let p2 = f.sourceOf(pSrc.path, c2)
    c.mirror.putSource(p2)
    discard c.w.publish(@[f.envelope("p", @[pRec,
        f.readRecord("p", p2, "v2.0.0", PEscapeNimble, @["p"])], pSrc),
      f.envelope("r", @[rWithModules], rSrc)], daysAgo(1), "generation 2",
      extraFiles = @[sourceSet])
    let escaping = c.w.writeCliProject("app", @[("p", ">=2.0.0")],
      "import p\nwriteFile(\"build/app-out.txt\", stamp())\n", PathsProject)
    let escLocked = runRepro(env, escaping, @["lock", "refresh", escaping,
      "--inputs", escaping / "repro.solver", "--provisioning"])
    checkpoint escLocked.output
    require escLocked.rc == 0
    let refused = runRepro(env, escaping, BuildArgs)
    checkpoint refused.output
    check refused.rc != 0
    check "nimble:p 2.0.0: the record's paths entry \"../escape\" leaves " &
      "the package's tree" in refused.output
    check not fileExists(escaping / "build" / "app-out.txt")
