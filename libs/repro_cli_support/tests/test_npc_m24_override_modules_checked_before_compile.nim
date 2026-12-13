## NPC-M24: the build's preparation step re-checks module collisions over a
## develop override's working tree (Nimble-Package-Catalog NPC-AREQ27, § 13
## "Whether or not its requirements differ"; NPC-AREQ18; threat model G16).
##
## The step the CLI build runs before anything compiles,
## ``applyNimbleDevelopOverrides``, driven in this process over a real
## prepared lock: packages `a` (module `alpha`) and `b` (module `beta`),
## served by a mirror and locked by the production lock verb, and a git
## checkout of `a`'s origin that the workspace declares. Its `.nimble`
## requires what the record requires (nothing), sets `srcDir = "src"` and
## moves it to `devsrc` under `when not defined(windows)`.
##
## 1. No override: the store trees, nothing refused.
## 2. The declared checkout overrides `a` with its effective `srcDir`,
##    `devsrc`. Its `alpha` is the module its own record exports: no
##    collision.
## 3. `src/beta.nim`, under the plain `srcDir` only: still no collision.
## 4. `devsrc/beta.nim`: refused, naming `beta`, `a` with its checkout and
##    the module's file, `b` and its version, and both remedies; the
##    requirements did not change, so this is not the re-lock refusal.
##    4b. The same checkout recorded (`repro nimble develop a --source`)
##    instead of declared: the refusal names `repro develop --drop=nimble:a`.
## 5. `--locked` applies no override, so nothing is refused.
## 6. Two declared checkouts, of `a` and of `b`, each exporting `gamma`:
##    refused naming both checkouts.
## 7. The control: without `devsrc/beta.nim` it applies again.
## 8. `devsrc` a link out of the checkout: refused, although the directory
##    it names holds the module.
## 9. A `srcDir` assigned under a Nim-version condition, in a lock with no
##    Nim: refused, as a store tree's is.
##
## Falsifying mutation (recorded in the plan, M24-1): without the re-check
## (``developModuleCollisions`` not called), step 4 applies the override and
## the test fails there.
##
## No mock: a real index repository, real source repositories served over
## the shared HTTPS fixture, the production lock verb, the production
## preparation, real git checkouts.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[options, os, osproc, strutils, unittest]

import repro_cli_support/nimble_develop

import ./nimble_m6_fixtures
import ../../repro_nimble_fetch/tests/fetch_fixtures

proc hexBytes(hex: string): seq[byte] =
  for i in countup(0, hex.len - 2, 2):
    result.add byte(parseHexInt(hex[i .. i + 1]))

proc recordOf(name: string; s: PublishedSource;
              modules: seq[string]): VersionRecord =
  result = record(name, "v1.0.0")
  result.commit = s.commit
  let t = hexBytes(s.tree)
  for i in 0 ..< 32: result.tree[i] = t[i]
  let a = hexBytes(s.archiveSha256)
  for i in 0 ..< 32: result.archiveSha256[i] = a[i]
  result.size = uint64(s.archive.len)
  result.layout.srcDir = "src"
  result.layout.modules = modules

proc runGit(args: varargs[string]) =
  let (output, rc) = execCmdEx("git " & quoteShellCommand(@args))
  doAssert rc == 0, output

proc checkoutAt(dir, remote: string; files: seq[(string, string)]) =
  createDir(dir)
  runGit("init", "-q", "-b", "main", dir)
  runGit("-C", dir, "remote", "add", "origin", remote)
  for (p, content) in files:
    createDir(parentDir(dir / p))
    writeFile(dir / p, content)

const DevNimble = "version = \"1.0.0\"\nsrcDir = \"src\"\n" &
  "when not defined(windows):\n  srcDir = \"devsrc\"\n"

suite "NPC-M24: a develop override's modules are re-checked before compiling":
  test "a checkout adding beta.nim collides with nimble:b; without it, applies":
    var w = newWorld("m24-inproc")
    let mirrorDir = w.root / "mirror"
    createDir(mirrorDir)
    let f = newFixture("m24-inproc",
      @[Route(prefix: "/mirror/", serveDir: mirrorDir)])
    let local = parseMirror(mirrorDir)
    var packages: seq[PackageEnvelope]
    var urls: seq[string]
    for (name, module) in [("a", "alpha"), ("b", "beta")]:
      let s = f.package("owner/" & name & ".git", @[nimbleFile(name),
        file("src/" & module & ".nim", "proc " & module & "*() = discard\n")])
      local.putSource(s)
      var p = package(name, @[recordOf(name, s, @[module])])
      p.origins = @[PackageOrigin(url: f.url(s.path), vcs: ovGit)]
      packages.add p
      urls.add f.url(s.path)
    discard w.publish(packages, daysAgo(2), "generation 1")
    var cfg = f.fetchConfig(w.root / "fetch", @[f.httpsMirror("/mirror/")],
      store = w.root / "store")
    cfg.useClosureIndex = false
    let dir = w.newProject(@[("a", ""), ("b", "")])
    let refreshed = refreshProvisioning(dir)
    checkpoint refreshed.output
    require refreshed.rc == 0
    let lock = dir / "repro.lock"
    proc prepared(): NimbleSourcesReport =
      prepareLockedNimbleSources(dir, lock,
        NimbleSourcesOptions(fetchConfig: some(cfg)))
    proc applied(declared: seq[DeclaredRepo]; locked = false):
        tuple[app: DevelopApplication; report: NimbleSourcesReport;
              refusal: string] =
      result.report = prepared()
      try:
        result.app = applyNimbleDevelopOverrides(result.report, dir, lock,
          locked, declared)
      except NimbleDevelopError as e:
        result.refusal = e.msg

    # 1. No override.
    let plain = applied(@[])
    check plain.refusal == ""
    check plain.app.overrides.len == 0

    # 2. The declared checkout, through its effective `srcDir`.
    let checkout = parentDir(dir) / "a-dev"
    checkoutAt(checkout, urls[0], @[("a.nimble", DevNimble),
      ("src/alpha.nim", "this is not Nim\n"),
      ("devsrc/alpha.nim", "proc alpha*() = discard\n")])
    let declared = @[DeclaredRepo(name: "a-dev", checkout: checkout,
      fetchUrl: urls[0], declaredBy: "fragment")]
    let developed = applied(declared)
    checkpoint developed.refusal
    check developed.refusal == ""
    check developed.app.overrides.len == 1
    for p in developed.report.packages:
      if p.row.name == "a":
        check p.srcPath == checkout / "devsrc"
        check p.developDir == checkout
    check (checkout / "devsrc") in developed.report.nimPathDirs
    check (checkout / "src") notin developed.report.nimPathDirs

    # 3. A `beta` under the plain `srcDir` is not on this platform's path.
    writeFile(checkout / "src" / "beta.nim", "proc beta*() = discard\n")
    check applied(declared).refusal == ""

    # 4. A `beta` under the effective `srcDir` collides with `nimble:b`.
    writeFile(checkout / "devsrc" / "beta.nim", "proc beta*() = discard\n")
    let refused = applied(declared)
    checkpoint refused.refusal
    check ("module `beta` is exported at the top level by nimble:a from " &
      "its develop override ../a-dev (declared repo a-dev), at " &
      "../a-dev/devsrc/beta.nim and nimble:b 1.0.0") in refused.refusal
    check ("To build, rename the module ../a-dev/devsrc/beta.nim, or " &
      "remove the override of nimble:a: stop declaring the repo a-dev in " &
      "the workspace, or build `--locked`, which sets aside every develop " &
      "override") in refused.refusal
    check "re-lock required" notin refused.refusal

    # 4b. Recorded rather than declared, the refusal names the recorded
    # override's own removal, spelled as `repro develop --drop` parses it.
    let recordedRc = runNimbleDevelopCommand("a", checkout, lock, "", false)
    require recordedRc == 0
    let overridesFile = dir / ".repro" / "develop-overrides.toml"
    require fileExists(overridesFile)
    let recorded = applied(@[])
    checkpoint recorded.refusal
    check ("nimble:a from its develop override ../a-dev (recorded " &
      "override), at ../a-dev/devsrc/beta.nim and nimble:b 1.0.0") in
      recorded.refusal
    check ("or remove the override of nimble:a: " &
      "`repro develop --drop=nimble:a`") in recorded.refusal
    removeFile(overridesFile)

    # 5. `--locked` applies no override and refuses nothing.
    let setAside = applied(declared, locked = true)
    check setAside.refusal == ""
    check setAside.app.overrides.len == 0

    # 6. Two overrides exporting one module: both checkouts are named.
    let bdev = parentDir(dir) / "b-dev"
    checkoutAt(bdev, urls[1], @[("b.nimble",
      "version = \"1.0.0\"\nsrcDir = \"src\"\n"),
      ("src/beta.nim", "proc beta*() = discard\n"),
      ("src/gamma.nim", "proc gamma*() = discard\n")])
    writeFile(checkout / "devsrc" / "gamma.nim", "proc gamma*() = discard\n")
    let both = applied(declared & @[DeclaredRepo(name: "b-dev",
      checkout: bdev, fetchUrl: urls[1], declaredBy: "fragment")])
    checkpoint both.refusal
    check ("module `gamma` is exported at the top level by nimble:a from " &
      "its develop override ../a-dev (declared repo a-dev), at " &
      "../a-dev/devsrc/gamma.nim and nimble:b from its develop override " &
      "../b-dev (declared repo b-dev), at ../b-dev/src/gamma.nim") in
      both.refusal
    check "stop declaring the repo b-dev" in both.refusal
    removeFile(checkout / "devsrc" / "gamma.nim")

    # 7. The control: the same checkout without `devsrc/beta.nim`.
    removeFile(checkout / "devsrc" / "beta.nim")
    let control = applied(declared)
    checkpoint control.refusal
    check control.refusal == ""
    check control.app.overrides.len == 1

    # 8. An effective `srcDir` that links out of the checkout.
    let outside = parentDir(dir) / "outside-src"
    moveDir(checkout / "devsrc", outside)
    createSymlink(outside, checkout / "devsrc")
    let linked = applied(declared)
    checkpoint linked.refusal
    check ("its srcDir \"devsrc\" links out of the package's tree") in
      linked.refusal
    removeFile(checkout / "devsrc")
    moveDir(outside, checkout / "devsrc")
    check applied(declared).refusal == ""

    # 9. A `srcDir` set under a Nim-version condition, in a lock with no Nim.
    writeFile(checkout / "a.nimble", "version = \"1.0.0\"\nsrcDir = \"src\"\n" &
      "when (NimMajor, NimMinor) >= (2, 0):\n  srcDir = \"devsrc\"\n")
    let nimCond = applied(declared)
    checkpoint nimCond.refusal
    check "the record's srcDir depends on the Nim version" in nimCond.refusal
