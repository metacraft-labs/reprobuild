## Four edges of a shared service's identity that the L4/L5 suites do not
## reach.
##
##   * `identity stable` needs an identifier. One that is only whitespace is
##     as empty as `""`: accepting it would name an instance after blanks,
##     and every service that made the same mistake would share it.
##   * The rendered outputs a derived identity digests are listed once each
##     and sorted, so declaring the same files in another order is the same
##     identity.
##   * `canonicalRoot` keeps the filesystem root as `/`. Trailing slashes
##     are dropped, but the root itself is not a trailing slash.
##   * A service's state directory is addressed by its key, and a state
##     directory written by one release must be the one the next release
##     finds. The address is pinned here for a fixed key, so a change to how
##     the scope key is turned into a path component cannot pass unnoticed
##     (it would fork every existing instance's state).

import std/[strutils, unittest]

import repro_project_dsl
import repro_resources/service_identity

proc stableService(id: string): DslServiceDef =
  DslServiceDef(packageName: "pkg", serviceName: "svc",
                identity: ServiceIdentityDef(kind: sikStable, stableId: id))

suite "a stable identity needs a real identifier":
  test "an id of only whitespace is refused like an empty one":
    expect ServiceIdentityError:
      discard serviceIdentity(stableService(""))
    expect ServiceIdentityError:
      discard serviceIdentity(stableService("   "))
    expect ServiceIdentityError:
      discard serviceIdentity(stableService("\t \n"))

  test "a real id is returned verbatim":
    check serviceIdentity(stableService("com.example.sso")) == "com.example.sso"

suite "a derived identity's declared outputs are in one fixed order":
  test "outputs are deduplicated and sorted, whatever order they are declared in":
    var def = stableService("com.example.sso")
    def.runtimeFiles = @[ServiceRuntimeFileDef(path: "etc/z.toml"),
                         ServiceRuntimeFileDef(path: "etc/a.toml"),
                         ServiceRuntimeFileDef(path: "etc/z.toml"),
                         ServiceRuntimeFileDef(path: "etc/m.toml")]
    check serviceDeclaredOutputPaths(def) ==
      @["etc/a.toml", "etc/m.toml", "etc/z.toml"]

suite "canonicalRoot keeps the root a root":
  test "the filesystem root stays `/`":
    check canonicalRoot("/") == "/"

  test "a trailing slash is dropped from any other directory":
    check canonicalRoot("/") & "x" == "/x"
    check not canonicalRoot("/tmp/").endsWith("/")

suite "a state directory's address is stable across releases":
  let key = ServiceInstanceKey(identityKind: sikStable,
                               identity: "com.example.sso",
                               scope: sscWorkspace,
                               scopeKey: "workspace-id-0001",
                               environment: "")

  test "the scope key's path component is a fixed digest prefix":
    # The first 16 hex digits of BLAKE3("workspace\0workspace-id-0001"),
    # checked against an independent BLAKE3 implementation (`b3sum`).
    check scopeKeyDigest(key) == "99b64b96b90ac446"

  test "the state root and the lease address are built from it":
    check serviceStateRoot("/store", key) ==
      "/store/services/workspace/" & scopeKeyDigest(key) &
      "/no-environment/com.example.sso"
    check serviceInstanceAddress(key) ==
      "service:workspace:" & scopeKeyDigest(key) &
      ":no-environment:stable:com.example.sso"
