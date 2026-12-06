## A test chooses its own binary-cache route.
##
## The rule (`CONTRIBUTING.md`, "Test fixtures: the binary-cache route is
## the test's own"): a test or fixture that runs a built `repro` which may
## substitute from or publish to a binary cache chooses the cache route
## itself, in the environment it hands that child, and never inherits the
## caller's. A developer's, release or CI shell is often a cache publisher:
## it exports the cache URL, an operator keypair the fleet trusts and, for an
## apply, `REPRO_APPLY_PUBLISH`. A child that inherits them can publish what
## the test realized into its scratch store to the shared cache, signed with
## that key; and a test that substitutes from the caller's cache passes or
## fails with that cache's contents, not with the tree under test.
##
## THE RULE IS APPLIED WHEN THIS MODULE IS IMPORTED, so every fixture that
## imports `repro_test_support` keeps it without a line of its own, whichever
## way it starts the child (`runShell`, `startProcess` with an inherited
## environment, `execCmdEx`, or a table copied from `envPairs()`):
##
## * every caller cache variable (`callerCacheRouteVariable`) is removed
##   from this process's environment; and
## * `REPRO_CACHE_DISABLE=1` is set. Removing the variables is not enough on
##   its own: the client also reads a `caches.conf` it finds by location
##   (the system file, the user file under `XDG_CONFIG_HOME` or the home
##   directory), and on the `repro build` path the publisher mints a keypair
##   and aims at `http://localhost:7878` when no variable names a cache. The
##   switch turns off every in-process substitute and publish path
##   (`repro_binary_cache_client/caches_config.binaryCacheDisabled`).
##
## `scripts/run_tests.sh` does the same for every test of a suite run, so a
## shell test or a test binary that does not import this module is covered
## when it runs there. This module covers the same tests when one is run by
## hand.
##
## A TEST THAT RUNS A CACHE OF ITS OWN (a server or directory, a
## `caches.conf` named by `REPRO_CACHES_CONFIG` and a keypair, all under its
## scratch root) opts out explicitly: it holds the result of
## `useTestOwnedBinaryCache` while it sets and uses its own variables, or names
## `REPRO_CACHE_DISABLE` empty (or `0`) in the environment it builds for
## the child. A test that builds a child environment by copying the caller's and
## removing names (a "scrubbed" environment) calls `withoutCallerCacheRoute`
## on it, so the child gets the same route even when the copy was taken from
## somewhere other than this process.
##
## The marker `TestCacheRouteChosenVar` records that the route was chosen.
## A test process started by another test (or by the suite runner), whose
## parent already chose the route — possibly a cache of the parent's own —
## keeps that choice instead of tearing the parent's cache variables out.

{.used.}
  # A test imports this module for what its initialisation does, often
  # without naming any of its symbols.

import std/[os, strtabs, strutils]

import ./scoped_env
# Every test that imports only this module still refuses a foreign preload
# (`foreign_preload_guard`), as one importing `repro_test_support` does.
import ./foreign_preload_guard
export scoped_env.ScopedEnv

from repro_binary_cache_client/cache_disable_var import BinaryCacheDisableVar

const
  CacheDisableVar* = BinaryCacheDisableVar
    ## The one switch that turns every in-process substitute and publish
    ## path off. The client reads it only through
    ## `caches_config.binaryCacheDisabled`: `1`, `true` or `yes` disable,
    ## anything else (empty and `0` included) leaves the paths on. Named
    ## through the client's constant so the test support writes the very
    ## variable the client reads.
  TestCacheRouteChosenVar* = "REPRO_TEST_CACHE_ROUTE_CHOSEN"
    ## Set by `ownBinaryCacheRoute` and by `scripts/run_tests.sh`: an
    ## enclosing test or the suite runner has chosen the cache route, and
    ## this process inherits that choice rather than the caller's shell.
  CallerCacheRouteNames* = ["REPRO_CACHES_CONFIG", "REPRO_APPLY_PUBLISH"]
    ## Named cache-route variables besides the `REPRO_BINARY_CACHE_*`
    ## family: a `caches.conf` named by path, and an apply's publish opt-in
    ## (`caches_config.applyPublishOptedIn`).
  CallerCacheRoutePrefix* = "REPRO_BINARY_CACHE_"
    ## Every variable of this family names part of a cache route: the URL,
    ## the keypair, the CA, the scope and role, the auto-credential
    ## directory, TLS options. The family is matched by prefix so a variable
    ## added to the client later is removed without a change here.

proc callerCacheRouteVariable*(name: string): bool =
  ## True for a variable that names (part of) a binary-cache route the
  ## caller's shell may carry, which no test may hand on to its child.
  ## Compared upper-cased: Windows environment names are case-insensitive.
  let upper = name.toUpperAscii()
  upper.startsWith(CallerCacheRoutePrefix) or upper in CallerCacheRouteNames

proc withoutCallerCacheRoute*(env: StringTableRef) =
  ## Remove every caller cache variable from `env` and set
  ## `REPRO_CACHE_DISABLE=1` in it: the route a child gets from a test that
  ## runs no cache of its own. For a scrubbed environment (a copy of the
  ## caller's with names removed); a test that runs its own cache adds its
  ## variables, and its own `REPRO_CACHE_DISABLE`, after this call.
  var drop: seq[string]
  for name, _ in env.pairs:
    if callerCacheRouteVariable(name):
      drop.add name
  for name in drop:
    env.del(name)
  env[CacheDisableVar] = "1"

proc ownBinaryCacheRoute*() =
  ## Choose the route for this process and every child that inherits its
  ## environment: none of the caller's cache variables, and the cache
  ## switched off. Runs when this module is imported. When an enclosing test
  ## or the suite runner already chose the route (`TestCacheRouteChosenVar`
  ## is set), this process keeps that choice.
  if existsEnv(TestCacheRouteChosenVar):
    return
  var drop: seq[string]
  for name, _ in envPairs():
    if callerCacheRouteVariable(name):
      drop.add name
  for name in drop:
    delEnv(name)
  putEnv(CacheDisableVar, "1")
  putEnv(TestCacheRouteChosenVar, "1")

proc useTestOwnedBinaryCache*(): ScopedEnv =
  ## Opt out of the switch for a test that runs a cache of its own and
  ## starts children that inherit this process's environment. Hold the
  ## result for as long as the test's cache is in use, and set the test's
  ## own cache variables after the call: the caller's were already removed
  ## at import, so what the children reach is only what the test sets.
  ##
  ## `REPRO_CACHE_DISABLE` is set empty, which the client reads as "not
  ## disabled". When the last holder of the result goes out of scope it is
  ## `1` again (`scoped_env`), so a later case in the same process, as in a
  ## grouped test binary, gets the switch back rather than a cache route
  ## the case before left open.
  result = scopedEnv([(name: CacheDisableVar, value: "")])
  putEnv(TestCacheRouteChosenVar, "1")

ownBinaryCacheRoute()
