## `REPRO_STORE_INPUT_CHECK` reaches the portable roots: the `store` root an
## invocation declares is marked with the store input check, by default
## `receipt`, and with `checksum` when asked; no other root is marked; any
## other value is refused.
##
## Falsifier: without `markStoreRoot` in `wirePortableCache`, the store root
## keeps `sicNotStore` and the first case fails.
##
## MOCK POLICY: none. The roots are the engine's own declaration over real
## temporary directories, and the configuration is wired by the same proc a
## build uses.

import std/[os, strutils, tempfiles, unittest]

import repro_build_engine
import repro_local_store
import repro_cli_support/portable_cache

proc storeCheckOf(roots: seq[LogicalRoot]): StoreInputCheck =
  for root in roots:
    if root.label == "store":
      return root.storeInputCheck
  raise newException(AssertionDefect, "no store root was declared")

suite "the store input check marks the declared store root":
  let base = createTempDir("store-input-check-", "")
  let project = base / "project"
  let store = base / "store"
  createDir(project)
  createDir(store)
  putEnv("REPRO_STORE_ROOT", store)
  putEnv("REPRO_PORTABLE_CACHE", "")

  test "wirePortableCache marks the store root receipt by default":
    delEnv(StoreInputCheckEnvVar)
    defer: delEnv(StoreInputCheckEnvVar)
    var config = BuildEngineConfig()
    wirePortableCache(config, project, base / "work")
    check config.portableRoots.storeCheckOf() == sicReceipt
    for root in config.portableRoots:
      if root.label != "store":
        check root.storeInputCheck == sicNotStore
    # The membership classification is not the portable identity: it is
    # left unmarked.
    check config.filesystemRoots.storeCheckOf() == sicNotStore

  test "checksum is applied when asked":
    putEnv(StoreInputCheckEnvVar, "checksum")
    defer: delEnv(StoreInputCheckEnvVar)
    var config = BuildEngineConfig()
    wirePortableCache(config, project, base / "work")
    check config.portableRoots.storeCheckOf() == sicChecksum
    delEnv(StoreInputCheckEnvVar)

  test "any other value is refused, naming the accepted ones":
    putEnv(StoreInputCheckEnvVar, "bytes")
    defer: delEnv(StoreInputCheckEnvVar)
    var config = BuildEngineConfig()
    try:
      wirePortableCache(config, project, base / "work")
      check false
    except ValueError as e:
      check "receipt" in e.msg and "checksum" in e.msg
    delEnv(StoreInputCheckEnvVar)

  test "a malformed value is refused with the portable identity off too":
    putEnv(StoreInputCheckEnvVar, "bytes")
    putEnv("REPRO_PORTABLE_CACHE", "0")
    defer:
      delEnv(StoreInputCheckEnvVar)
      putEnv("REPRO_PORTABLE_CACHE", "")
    var config = BuildEngineConfig()
    expect ValueError:
      wirePortableCache(config, project, base / "work")

  removeDir(base)
