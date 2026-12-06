## Where the per-user reprobuild store lives, and where lock-pinned producer
## sources are realised inside it.
##
## The one resolution every store user shares: `$REPRO_STORE_ROOT` when set,
## else the per-OS default (Local-Content-Addressed-Store.md). It lives here,
## below every library that needs it, so the store runtime
## (`repro_local_store.defaultUserStoreRoot`), the engine and the recipe DSL's
## catalog lookup cannot disagree about it. Pure: environment reads only.

import std/os

const
  StoreRootEnvVarName* = "REPRO_STORE_ROOT"
  StoreSourcesDirName* = "sources"
    ## `<store root>/sources/<name>/<revision>/`: the read-only realisation of
    ## a lock-pinned producer (Cross-Repo-Source-Consumption.md §5.2.1).
  StoreBuildsDirName* = "builds"
    ## `<store root>/builds/<name>/<revision>/`: the link tree a store
    ## realisation is built in, so its build products stay outside it.

proc userStoreRootOrEmpty*(): string =
  ## `$REPRO_STORE_ROOT`, else the per-OS per-user default; "" when neither
  ## can be resolved (no home directory variable).
  let explicit = getEnv(StoreRootEnvVarName)
  if explicit.len > 0:
    return explicit
  when defined(windows):
    let local = getEnv("LOCALAPPDATA")
    if local.len > 0:
      return local / "repro" / "store"
    let home = getEnv("USERPROFILE")
    if home.len > 0:
      return home / "AppData" / "Local" / "repro" / "store"
    ""
  elif defined(macosx):
    let home = getEnv("HOME")
    if home.len == 0:
      return ""
    home / "Library" / "Caches" / "repro" / "store"
  else:
    let xdg = getEnv("XDG_CACHE_HOME")
    if xdg.len > 0:
      return xdg / "repro" / "store"
    let home = getEnv("HOME")
    if home.len == 0:
      return ""
    home / ".cache" / "repro" / "store"

proc storeSourceRealisationPath*(storeRoot, name, revision: string): string =
  ## `<storeRoot>/sources/<name>/<revision>`. The caller validates ``name``
  ## and ``revision`` (one path component; an exact object id).
  storeRoot / StoreSourcesDirName / name / revision
