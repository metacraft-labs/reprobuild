## The store root a command uses: an explicit override, else
## `$REPRO_STORE_ROOT`, else the per-user OS default
## (`repro_local_store/store.resolveStoreRoot`).
##
## An EMPTY explicit override is no override: a CLI that passes its unset
## `--store-root` flag through as "" must still land in the store the
## environment names, not in a store rooted at the current directory.

import std/[os, unittest]
import repro_local_store

proc withStoreRootEnv(value: string; body: proc ()) =
  let had = existsEnv(StoreRootEnvVar)
  let saved = getEnv(StoreRootEnvVar)
  putEnv(StoreRootEnvVar, value)
  try:
    body()
  finally:
    if had: putEnv(StoreRootEnvVar, saved)
    else: delEnv(StoreRootEnvVar)

suite "store root precedence":

  test "an explicit root wins over the environment":
    withStoreRootEnv("/srv/env-store") do ():
      check resolveStoreRoot("/srv/explicit-store") == "/srv/explicit-store"

  test "an empty explicit root falls back to the environment":
    withStoreRootEnv("/srv/env-store") do ():
      check resolveStoreRoot("") == "/srv/env-store"
      check resolveStoreRoot() == "/srv/env-store"

  test "with neither, the per-user default is used":
    withStoreRootEnv("") do ():
      let resolved = resolveStoreRoot("")
      check resolved == defaultUserStoreRoot()
      check resolved.len > 0
