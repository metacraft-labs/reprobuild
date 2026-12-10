## The package store's ROOT directory is exempt from membership tracking
## (`isImmutablePackageStoreRoot`), and the monitor reports it both as
## `/nix/store` and as `/nix/store/`: both spellings are the store root.
## Any other spelling is not exempt, which is the conservative direction.

import std/unittest
import repro_local_store

suite "the package store root is recognised in both spellings":

  test "with and without a trailing slash":
    check isImmutablePackageStoreRoot("/nix/store")
    check isImmutablePackageStoreRoot("/nix/store/")
    check isImmutablePackageStoreRoot("/nix/store//")

  test "a path inside the store, or another spelling, is not the root":
    check not isImmutablePackageStoreRoot("/nix/store/abc-hello")
    check not isImmutablePackageStoreRoot("/nix/./store")
    check not isImmutablePackageStoreRoot("/nix")
    check not isImmutablePackageStoreRoot("")
    check not isImmutablePackageStoreRoot("/")
