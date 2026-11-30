## Reprobuild-Binary-Cache-Fleet R1 — caches config parser + precedence.
##
## Pure unit tests (no server) for ``caches_config``:
##
##   * INI parse: sections, url / trusted-public-keys / priority.
##   * Multiple + comma/space-separated trusted keys.
##   * ``toEndpoint`` sets ``enforceTrust`` (default-untrusted).
##   * ``loadEndpoints`` precedence: REPRO_CACHES_CONFIG override,
##     system+user merge (user overrides by name), priority sort,
##     REPRO_BINARY_CACHE_URL back-compat fold-in (no trust).
##   * Malformed key / priority raises CacheConfigError.
##   * ``REPRO_CACHE_DISABLE`` has one reading, used by every path (the
##     last suite below).

import std/[os, osproc, streams, strtabs, strutils, unittest]

import repro_core/ambient_execution
import repro_core/process_streams
import repro_test_support/reasoned_skip

import ../src/repro_binary_cache_client/caches_config
import ../src/repro_binary_cache_client/engine_publisher

# A valid 65-byte (130-hex) uncompressed ECDSA-P256 pubkey shape:
# 0x04 || 64 bytes. The bytes need not be a real point for parse tests.
const
  KeyA = "04" & repeat("ab", 64)
  KeyB = "04" & repeat("cd", 64)
  KeyC = "04" & repeat("ef", 64)

proc withEnv(name, val: string; body: proc()) =
  let had = existsEnv(name)
  let prev = getEnv(name)
  putEnv(name, val)
  defer:
    if had: putEnv(name, prev) else: delEnv(name)
  body()

suite "R1 — caches config parser":

  test "parses a two-cache file with keys + priority":
    let text = """
[fleet]
url = "https://repro-cache:7878"
trusted-public-keys = "$1, $2"
priority = 20

[local]
url = "http://localhost:7878"
trusted-public-keys = "$3"
priority = 10
""" % [KeyA, KeyB, KeyC]
    let entries = parseCachesText(text, "test")
    check entries.len == 2
    check entries[0].name == "fleet"
    check entries[0].url == "https://repro-cache:7878"
    check entries[0].trustedKeys.len == 2
    check entries[0].priority == 20
    check entries[1].name == "local"
    check entries[1].trustedKeys.len == 1
    check entries[1].priority == 10

  test "trusted-public-keys accepts whitespace-only separators":
    let text = "[c]\nurl = \"u\"\ntrusted-public-keys = \"$1 $2\"\n" %
      [KeyA, KeyB]
    let entries = parseCachesText(text, "test")
    check entries.len == 1
    check entries[0].trustedKeys.len == 2

  test "bare [name] section header works (cache prefix optional)":
    let text = "[fleet]\nurl = \"u\"\ntrusted-public-keys = \"$1\"\n" % [KeyA]
    let entries = parseCachesText(text, "test")
    check entries.len == 1
    check entries[0].name == "fleet"

  test "missing priority defaults; cache with no keys parses (0 trusted)":
    let text = "[c]\nurl = \"u\"\n"
    let entries = parseCachesText(text, "test")
    check entries.len == 1
    check entries[0].priority == DefaultCachePriority
    check entries[0].trustedKeys.len == 0

  test "toEndpoint enables enforceTrust (default-untrusted)":
    let e = CacheEntry(name: "c", url: "u", trustedKeys: @[], priority: 5)
    let ep = toEndpoint(e)
    check ep.enforceTrust
    check ep.trustedSigners.len == 0
    check ep.baseUrl == "u"

  test "malformed pubkey hex raises":
    expect CacheConfigError:
      discard parseCachesText(
        "[c]\nurl=\"u\"\ntrusted-public-keys=\"deadbeef\"\n", "t")

  test "non-integer priority raises":
    expect CacheConfigError:
      discard parseCachesText(
        "[c]\nurl=\"u\"\npriority=\"soon\"\n", "t")

suite "R1 — caches config precedence + env fold-in":

  test "REPRO_CACHES_CONFIG override + priority sort + enforceTrust":
    let tmp = getTempDir() / "r1cfg_override"
    createDir(tmp)
    let cfgPath = tmp / "caches.conf"
    writeFile(cfgPath, """
[hi]
url = "http://hi"
trusted-public-keys = "$1"
priority = 5

[lo]
url = "http://lo"
trusted-public-keys = "$2"
priority = 50
""" % [KeyA, KeyB])
    withEnv(ConfigPathEnvVar, cfgPath, proc() =
      withEnv(EnvUrlVar, "", proc() =
        delEnv(EnvUrlVar)
        let eps = loadEndpoints()
        check eps.len == 2
        # Sorted ascending: priority 5 first.
        check eps[0].baseUrl == "http://hi"
        check eps[0].priority == 5
        check eps[0].enforceTrust
        check eps[1].baseUrl == "http://lo"))
    removeDir(tmp)

  test "REPRO_BINARY_CACHE_URL folds in as lowest-priority, no-trust cache":
    let tmp = getTempDir() / "r1cfg_env"
    createDir(tmp)
    let cfgPath = tmp / "caches.conf"
    writeFile(cfgPath, """
[fleet]
url = "http://fleet"
trusted-public-keys = "$1"
priority = 10
""" % [KeyA])
    withEnv(ConfigPathEnvVar, cfgPath, proc() =
      # The test suite itself may publish through a temporary producer cert.
      # This case specifically proves the no-cert fallback, so isolate that
      # input instead of inheriting suite-level cache credentials.
      withEnv(EnvCertVar, "", proc() =
        withEnv(EnvUrlVar, "http://env-only", proc() =
          let eps = loadEndpoints()
          check eps.len == 2
          # fleet (priority 10) before env (EnvCachePriority, lowest).
          check eps[0].baseUrl == "http://fleet"
          check eps[1].baseUrl == "http://env-only"
          # The env cache carries NO trust => default-untrusted => a MISS.
          check eps[1].trustedSigners.len == 0
          check eps[1].enforceTrust)))
    removeDir(tmp)

  test "env URL already covered by a config cache is NOT duplicated":
    let tmp = getTempDir() / "r1cfg_dup"
    createDir(tmp)
    let cfgPath = tmp / "caches.conf"
    writeFile(cfgPath, """
[fleet]
url = "http://same"
trusted-public-keys = "$1"
priority = 10
""" % [KeyA])
    withEnv(ConfigPathEnvVar, cfgPath, proc() =
      withEnv(EnvUrlVar, "http://same", proc() =
        let eps = loadEndpoints()
        check eps.len == 1
        check eps[0].baseUrl == "http://same"
        check eps[0].trustedSigners.len == 1))
    removeDir(tmp)

# ---------------------------------------------------------------------------
# ``REPRO_CACHE_DISABLE`` has one reading, and every path uses it.
#
# Regression suite. The ``repro build`` publisher
# (``engine_publisher.readPublisherEnv``) treated any non-empty value as
# "disabled", while the shared resolver
# (``caches_config.binaryCacheDisabled``) and the materialized
# substitution probe in ``repro_cli_support`` accepted only ``1``,
# ``true`` and ``yes``. So ``REPRO_CACHE_DISABLE=0`` turned the publisher
# off and left every other path on.
#
# The reading every path now shares: after surrounding whitespace is
# stripped and ASCII case is folded, ``1``, ``true`` and ``yes`` turn the
# paths off; any other value, including ``0`` and the empty string,
# leaves them on, as an unset variable does.
#
# The suite covers four things:
#
#   * the reading itself, value by value, through ``binaryCacheDisabled``;
#   * the ``repro build`` publisher's snapshot agrees with it for every
#     value (the original defect);
#   * the shell recipe helper ``recipes/cache/scripts/cache-helper.sh``,
#     which cannot call the Nim reading, agrees with it as well;
#   * no other production source reads the variable on its own, so a
#     new path cannot grow a third reading unnoticed.
#
# No mocks: the shell helper is sourced by a real ``bash`` and observed
# through its documented stderr line.
# ---------------------------------------------------------------------------

const
  Var = "REPRO_CACHE_DISABLE"
  # (value, expected "disabled")
  Cases = [
    ("", false), ("0", false), ("no", false), ("false", false),
    ("on", false), ("off", false), ("2", false), ("disable", false),
    ("1", true), ("true", true), ("yes", true),
    ("TRUE", true), ("Yes", true), (" 1 ", true), ("yes\t", true)]

proc repoRoot(): string =
  ## The reprobuild checkout: this file is libs/<lib>/tests/<file>.nim.
  currentSourcePath().parentDir.parentDir.parentDir.parentDir

proc withDisableVar(value: string; unset: bool; body: proc()) =
  ## Run ``body`` with the variable set to ``value`` (or unset), then put
  ## back whatever was there: this test shares a group binary with tests
  ## that set the variable for their whole suite.
  let had = existsEnv(Var)
  let saved = getEnv(Var)
  if unset: delEnv(Var) else: putEnv(Var, value)
  try:
    body()
  finally:
    if had: putEnv(Var, saved) else: delEnv(Var)

proc withDisableValue(value: string; body: proc()) =
  withDisableVar(value, unset = false, body)

proc shellPublishIsDisabled(value: string): bool =
  ## Source ``cache-helper.sh`` and call ``cache_publish`` with no
  ## credentials. Disabled, it returns silently; enabled, it reaches the
  ## credential check and prints ``publish skipped (key/cert ...)``.
  let helper = repoRoot() / "recipes" / "cache" / "scripts" / "cache-helper.sh"
  let script = "source " & quoteShell(helper) &
    "; unset REPRO_BINARY_CACHE_KEY_PATH REPRO_BINARY_CACHE_CERT_PATH" &
    "; cache_publish 00 /nonexistent 2>&1"
  var env = newStringTable()
  for k, v in envPairs(): env[k] = v
  env[Var] = value
  # The helper is a bash script that the recipes run with the ambient
  # ``bash``, so the test runs it the same way.
  let p = uncontrolledStartProcess(uncontrolledFindExe("bash"),
    args = ["-c", script], env = env, options = {poStdErrToStdOut})
  let output = drainStream(p.outputStream)
  let code = p.waitForExit()
  p.close()
  doAssert code == 0, "cache_publish exited " & $code & ": " & output
  not output.contains("publish skipped")

suite "REPRO_CACHE_DISABLE has one reading":

  test "the shared reading accepts 1, true and yes only":
    for (value, expected) in Cases:
      withDisableValue(value) do ():
        let disabled = binaryCacheDisabled()
        if disabled != expected:
          checkpoint "REPRO_CACHE_DISABLE=" & value.escape &
            ": shared reading disabled=" & $disabled
        check disabled == expected
    withDisableVar("", unset = true) do ():
      check not binaryCacheDisabled()
      check not readPublisherEnv().disabled

  test "the repro build publisher agrees with the shared reading":
    for (value, expected) in Cases:
      withDisableValue(value) do ():
        let publisher = readPublisherEnv().disabled
        if publisher != expected:
          checkpoint "REPRO_CACHE_DISABLE=" & value.escape &
            ": publisher disabled=" & $publisher &
            ", shared reading disabled=" & $binaryCacheDisabled()
        check publisher == expected

  test "the shell cache helper agrees with the shared reading":
    if uncontrolledFindExe("bash").len == 0:
      skip("no bash on PATH to source the recipe cache helper with")
    else:
      for (value, expected) in Cases:
        let shell = shellPublishIsDisabled(value)
        if shell != expected:
          checkpoint "REPRO_CACHE_DISABLE=" & value.escape &
            ": cache-helper.sh disabled=" & $shell
        check shell == expected

  test "no other production source reads the variable itself":
    # Every in-process path must go through ``binaryCacheDisabled``. A
    # direct read is ``getEnv`` / ``existsEnv`` of the literal, or of a
    # constant bound to it.
    var offenders: seq[string]
    let owner = "libs/repro_binary_cache_client/src/" &
      "repro_binary_cache_client/caches_config.nim"
    for top in ["libs", "apps"]:
      for path in walkDirRec(repoRoot() / top):
        if not path.endsWith(".nim"): continue
        let rel = relativePath(path, repoRoot()).replace('\\', '/')
        if "/tests/" in rel or rel == owner: continue
        var lineNo = 0
        for line in lines(path):
          inc lineNo
          let code = line.split('#')[0]
          if ("Env(\"" & Var & "\"") in code or
              ("= \"" & Var & "\"") in code:
            offenders.add(rel & ":" & $lineNo & ": " & line.strip())
    if offenders.len > 0:
      checkpoint offenders.join("\n")
    check offenders.len == 0
