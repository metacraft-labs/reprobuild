## A fixture that starts a built `repro` from a cache publisher's shell hands
## that child none of the caller's binary-cache route.
##
## Rule: `CONTRIBUTING.md`, "Test fixtures: the binary-cache route is the
## test's own". Why it is needed: most fixtures start `repro` with an
## environment that is, or is copied from, the caller's, so a caller whose
## shell is a cache publisher (a cache URL, an operator keypair, for an apply
## `REPRO_APPLY_PUBLISH`) handed that role to every child, and nothing in the
## shared test support or the suite runner removed it.
##
## How it is shown
## ---------------
## This binary runs itself as the fixture. The parent builds a publisher's
## environment, with no route chosen yet, and starts this binary in it with
## `--probe-fixture-child`. That process is a fixture like any other: it has
## imported `repro_test_support` and starts a child the usual way
## (`runShell`, which hands the child this process's environment). The child
## (`--report-binary-cache-route`) asks the production resolver every
## in-process substitute and publish path shares
## (`caches_config.resolveTrustedCacheConfig`) what route it has, and lists
## any caller cache variable it still sees.
##
## The positive control starts the reporter directly in the same publisher
## environment, marked as a route an enclosing test chose
## (`REPRO_TEST_CACHE_ROUTE_CHOSEN`), so the import leaves it alone. The
## resolver must find a configured cache, the caller's publish endpoint and a
## usable keypair there. That proves the environment is a publisher's, and
## that a child of a test which chose a cache of its own keeps that choice.
##
## The cases cover a publisher's variables; a `caches.conf` the client finds
## by location under `XDG_CONFIG_HOME`, which no variable drop removes; a
## test that runs a cache of its own and opts out; the table form for a
## scrubbed environment; and the suite runner's shell form
## (`scripts/lib/test_binary_cache_route.sh`), which must run in
## `scripts/run_tests.sh` before the first test.
##
## Falsifying mutation: removing the `ownBinaryCacheRoute()` call at the end
## of `binary_cache_route.nim` makes the first four cases fail (the child keeps
## the caller's URL, keypair and `caches.conf`, and the cache is on).
##
## Mocks: none. No cache server is started and nothing is contacted: a cache
## URL is only resolved, never opened. The key, certificate and
## `caches.conf` are real files in a scratch directory. The processes are real
## processes of this binary, and `bash` is the host's.

import std/[algorithm, os, strtabs, strutils, tempfiles, unittest]

import repro_binary_cache_client/caches_config
import repro_test_support

const
  ReportFlag = "--report-binary-cache-route"
  ProbeFlag = "--probe-fixture-child"
  OwnCacheFlag = "--probe-own-cache"
  SharedCacheUrl = "https://shared-cache.invalid:7878"
  ConfiguredCacheUrl = "https://configured-cache.invalid:7878"
  OwnCacheUrl = "https://test-owned-cache.invalid:7878"
  TrustedKeyHex = "04" & repeat("ab", 64)
    ## Shaped like an uncompressed ECDSA-P256 public key, which is all the
    ## `caches.conf` parser checks; nothing verifies against it here.

proc routeReport(): string =
  ## What this process's binary-cache client would do, one `name=value` per
  ## line: what the resolver finds, whether the switch is on, and which
  ## caller cache variables are still in the environment.
  let c = resolveTrustedCacheConfig()
  var urls: seq[string]
  for e in c.endpoints:
    urls.add e.baseUrl
  var vars: seq[string]
  for name, _ in envPairs():
    if callerCacheRouteVariable(name):
      vars.add name.toUpperAscii()
  vars.sort()
  "configured=" & $c.configured & "\n" &
    "keypair=" & $c.keypairOk & "\n" &
    "publish=" & c.publishEndpoint & "\n" &
    "endpoints=" & urls.join(",") & "\n" &
    "disabled=" & $binaryCacheDisabled() & "\n" &
    "vars=" & vars.join(",") & "\n" &
    "configError=" & c.configError & "\n"

proc childReport(): CmdResult =
  ## Start the reporter as a fixture starts any child: with this process's
  ## environment.
  runShell(shellCommand([getAppFilename(), ReportFlag]))

# The process modes. They run before any suite is registered, so a mode
# prints its report and exits without running a case.
if paramCount() >= 1 and paramStr(1) == ReportFlag:
  stdout.write routeReport()
  quit 0
if paramCount() >= 1 and paramStr(1) == ProbeFlag:
  let r = childReport()
  stdout.write r.output
  quit r.code
if paramCount() >= 2 and paramStr(1) == OwnCacheFlag:
  # A test that runs a cache of its own: it opts out, then names its cache.
  let ownCache = useTestOwnedBinaryCache()
  putEnv("REPRO_CACHES_CONFIG", paramStr(2))
  let r = childReport()
  stdout.write r.output
  discard ownCache
  quit r.code

proc parseReport(output: string): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  for line in output.splitLines():
    let eq = line.find('=')
    if eq > 0:
      result[line[0 ..< eq]] = line[eq + 1 .. ^1]
  doAssert result.hasKey("configured") and result.hasKey("vars"),
    "the reporter printed no route report:\n" & output

proc newEnvTable(): StringTableRef =
  newStringTable(when defined(windows): modeCaseInsensitive
                 else: modeCaseSensitive)

proc writeCachesConf(path, url: string) =
  createDir(path.parentDir())
  writeFile(path, "[fleet]\n" &
    "url = \"" & url & "\"\n" &
    "trusted-public-keys = \"" & TrustedKeyHex & "\"\n" &
    "priority = 10\n")

type Publisher = object
  scratch: string
  env: StringTableRef
    ## A caller's environment with no route chosen: this process's, without
    ## the route this process's own import chose.

proc callerShell(): Publisher =
  ## This process's environment as a caller's shell before any test chose a
  ## route: no marker, no switch, and an `XDG_CONFIG_HOME` of the case's own
  ## so the host's user `caches.conf` is not read.
  result.scratch = createTempDir("cache-route-", "")
  result.env = newEnvTable()
  for k, v in envPairs():
    if k.len == 0 or '=' in k:
      continue          # Windows per-drive working-directory entries
    if callerCacheRouteVariable(k) or
        k.toUpperAscii() in [CacheDisableVar, TestCacheRouteChosenVar]:
      continue
    result.env[k] = v
  result.env["XDG_CONFIG_HOME"] = result.scratch / "xdg"
  createDir(result.scratch / "xdg")

proc makePublisher(p: var Publisher) =
  ## The caller's shell is a cache publisher: a URL, a keypair whose files
  ## exist, a `caches.conf` naming a second cache, the apply-publish opt-in,
  ## and a switch the caller turned the other way.
  let keyPath = p.scratch / "producer.key.pem"
  let certPath = p.scratch / "producer.cert.pem"
  let confPath = p.scratch / "caches.conf"
  writeFile(keyPath, "not a key; the resolver only asks whether it exists\n")
  writeFile(certPath, TrustedKeyHex & "\n")
  writeCachesConf(confPath, ConfiguredCacheUrl)
  p.env["REPRO_BINARY_CACHE_URL"] = SharedCacheUrl
  p.env["REPRO_BINARY_CACHE_KEY_PATH"] = keyPath
  p.env["REPRO_BINARY_CACHE_CERT_PATH"] = certPath
  p.env["REPRO_BINARY_CACHE_SCOPE"] = "intermediate"
  p.env["REPRO_CACHES_CONFIG"] = confPath
  p.env["REPRO_APPLY_PUBLISH"] = "1"
  p.env[CacheDisableVar] = "0"

proc withMarker(env: StringTableRef): StringTableRef =
  result = newEnvTable()
  for k, v in env.pairs:
    result[k] = v
  result[TestCacheRouteChosenVar] = "1"

proc runSelf(args: openArray[string]; env: StringTableRef): StringTableRef =
  let r = runProgramSplit(getAppFilename(), args, env = env)
  doAssert r.code == 0, "this binary in mode " & $(@args) & " exited " &
    $r.code & ":\n" & r.stdout & r.stderr
  parseReport(r.stdout)

proc checkNoRoute(report: StringTableRef) =
  check report["configured"] == "false"
  check report["keypair"] == "false"
  check report["publish"] == ""
  check report["endpoints"] == ""
  check report["disabled"] == "true"
  check report["vars"] == ""

suite "a fixture's child inherits no binary-cache route of the caller":

  test "a publisher's shell: the fixture's child resolves no cache and no keypair":
    var p = callerShell()
    defer: removeDirEventually(p.scratch)
    makePublisher(p)
    # Positive control: by the resolver the publish paths use, the caller
    # IS a publisher, and a route an enclosing test chose is kept.
    let control = runSelf([ReportFlag], withMarker(p.env))
    check control["configError"] == ""
    check control["configured"] == "true"
    check control["keypair"] == "true"
    check control["publish"] == SharedCacheUrl
    check ConfiguredCacheUrl in control["endpoints"].split(',')
    check control["disabled"] == "false"
    check control["vars"] == "REPRO_APPLY_PUBLISH,REPRO_BINARY_CACHE_CERT_PATH," &
      "REPRO_BINARY_CACHE_KEY_PATH,REPRO_BINARY_CACHE_SCOPE," &
      "REPRO_BINARY_CACHE_URL,REPRO_CACHES_CONFIG"
    checkNoRoute(runSelf([ProbeFlag], p.env))

  test "a caches.conf found by location: the fixture's child does not read it":
    var p = callerShell()
    defer: removeDirEventually(p.scratch)
    # No variable names a cache; the user file under XDG_CONFIG_HOME does.
    writeCachesConf(p.scratch / "xdg" / "repro" / "caches.conf",
      ConfiguredCacheUrl)
    let control = runSelf([ReportFlag], withMarker(p.env))
    check control["configured"] == "true"
    check ConfiguredCacheUrl in control["endpoints"].split(',')
    check control["vars"] == ""
    checkNoRoute(runSelf([ProbeFlag], p.env))

  test "a test that runs a cache of its own reaches that cache and no other":
    var p = callerShell()
    defer: removeDirEventually(p.scratch)
    makePublisher(p)
    let ownConf = p.scratch / "own" / "caches.conf"
    writeCachesConf(ownConf, OwnCacheUrl)
    let report = runSelf([OwnCacheFlag, ownConf], p.env)
    check report["configured"] == "true"
    check report["endpoints"] == OwnCacheUrl
    check report["publish"] == OwnCacheUrl
    # The caller's keypair is gone, so the test's child cannot sign as the
    # caller; the test's own cache is the only route it has.
    check report["keypair"] == "false"
    check report["disabled"] == "false"
    check report["vars"] == "REPRO_CACHES_CONFIG"

  test "the opt-out ends with its holder: a later case gets the switch back":
    # This process imported the module, so the switch is on.
    check getEnv(CacheDisableVar) == "1"
    block ownCase:
      let ownCache = useTestOwnedBinaryCache()
      check not binaryCacheDisabled()
      discard ownCache
    check getEnv(CacheDisableVar) == "1"
    check binaryCacheDisabled()

  test "a scrubbed environment table loses the caller's route":
    var p = callerShell()
    defer: removeDirEventually(p.scratch)
    makePublisher(p)
    p.env["UNRELATED_TO_THE_CACHE"] = "kept"
    withoutCallerCacheRoute(p.env)
    for k, _ in p.env.pairs:
      check not callerCacheRouteVariable(k)
    check p.env[CacheDisableVar] == "1"
    check p.env["UNRELATED_TO_THE_CACHE"] == "kept"

  test "the suite runner's shell form removes the route before the first test":
    var p = callerShell()
    defer: removeDirEventually(p.scratch)
    makePublisher(p)
    let bash = findExe("bash")
    doAssert bash.len > 0, "no `bash` on PATH; the suite runner needs one"
    let lib = ReprobuildRepoRoot / "scripts" / "lib" /
      "test_binary_cache_route.sh"
    doAssert fileExists(lib), "missing " & lib
    let script = ". \"$1\"; repro_test_own_binary_cache_route; " &
      "exec \"$2\" " & ReportFlag
    let r = runProgramSplit(bash, ["-c", script, "bash",
      lib.replace('\\', '/'), getAppFilename().replace('\\', '/')], env = p.env)
    doAssert r.code == 0, "bash exited " & $r.code & ":\n" & r.stdout & r.stderr
    checkNoRoute(parseReport(r.stdout))
    # run_tests.sh applies it, and before the runner executes a test.
    let runner = readFile(ReprobuildRepoRoot / "scripts" / "run_tests.sh")
    let applied = runner.find("\nrepro_test_own_binary_cache_route\n")
    let firstTest = runner.find("\nct_test_runner=")
    check applied > 0
    check firstTest > 0
    check applied < firstTest
