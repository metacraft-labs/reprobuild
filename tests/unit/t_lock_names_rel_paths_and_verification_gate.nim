## How names and relative paths are put into canonical form, and when
## manifest verification switches on.
##
## A lock path component escapes only the real Windows device names
## (``COM1``-``COM9``, not ``COM10``) and a trailing dot; a well-formed lock
## record path reports itself as its own canonical path; a repo name with a
## ``..`` component is not a canonical repo name; a source-relative path
## drops ``.`` components; and verification is active as soon as EITHER a
## signature is required OR a revision is pinned.
##
## No mocks, no files: pure functions over their exported entry points.

import std/unittest

import repro_workspace_manifests
import repro_workspace_manifests/lock_paths

suite "lock names, relative paths and the verification gate":

  test "a two-digit COM or LPT name is not escaped as a device name":
    # Pins: only COM1-COM9 / LPT1-LPT9 are reserved stems.
    check encodeLockPathSegment("COM1") == "%43OM1"
    check encodeLockPathSegment("COM10") == "COM10"
    check encodeLockPathSegment("lpt12.txt") == "lpt12.txt"
    check decodeLockPathSegment("COM10") == "COM10"

  test "a trailing dot in a lock path name is escaped":
    # Pins: a trailing '.' becomes %2E; '.' and '..' never stay traversals.
    check encodeLockPathSegment("release.") == "release%2E"
    check encodeLockPathSegment(".") == "%2E"
    check encodeLockPathSegment("..") == ".%2E"
    check encodeLockPathSegment("a.b") == "a.b"
    check decodeLockPathSegment("release%2E") == "release."

  test "a well-formed lock record path is its own canonical path":
    # Pins: parsing a canonical path reports it as the canonical path.
    let rel = lockRecordRelPath("demo", "stripe/sync-engine", "abc123")
    check rel == "locks/demo/stripe%2Fsync-engine/abc123.toml"
    let parsed = parseLockRecordRelPath(rel)
    check parsed.ok
    check parsed.repo == "stripe/sync-engine"
    check parsed.canonicalRelPath == rel
    check canonicalLockRecordRelPath(rel) == rel

  test "a repo name with a parent-directory component is not canonical":
    # Pins: '..' anywhere in a slash-separated repo name is refused.
    check isCanonicalRepoName("stripe/sync-engine")
    check not isCanonicalRepoName("..")
    check not isCanonicalRepoName("stripe/../core")
    check not isCanonicalRepoName("./core")

  test "a source-relative path drops current-directory components":
    # Pins: '.' and empty components vanish; '..' is kept verbatim.
    check normalizeRelPath("./projects/./demo.toml") == "projects/demo.toml"
    check normalizeRelPath(".\\a\\.\\b") == "a/b"
    check normalizeRelPath("a/../b") == "a/../b"

  test "requiring a signature alone turns manifest verification on":
    # Pins: verification is active for a signature OR a pin, not only both.
    check isVerificationActive(ManifestVerifySpec(requireSignature: true))
    check isVerificationActive(pinnedRevisionSpec("v1.0"))
    check not isVerificationActive(ManifestVerifySpec())
