## Git object-id integrity: the VCS-native content hash.
##
## ``gitObjectFormatToAlg`` maps what ``git rev-parse --show-object-format``
## prints to the multihash algorithm code (SHA-256 repositories report
## ``sha256``; anything else is git's default SHA-1). ``gitObjectMultihash``
## re-tags an object id as ``git-sha1:<oid>`` / ``git-sha256:<oid>``. Both
## take git's raw output, trailing newline included, and the result is a
## well-formed integrity value.

import std/unittest

import repro_multihash

const
  sha1Oid = "0123456789abcdef0123456789abcdef01234567"
  sha256Oid = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

suite "repro_multihash: git object-id integrity":
  test "sha256 repositories map to git-sha256":
    check gitObjectFormatToAlg("sha256") == "git-sha256"

  test "sha1, and anything that is not sha256, map to git's default git-sha1":
    for fmt in ["sha1", "", "sha512", "sha2566", "sha"]:
      check gitObjectFormatToAlg(fmt) == "git-sha1"

  test "git's raw output is accepted: surrounding whitespace and case":
    check gitObjectFormatToAlg("sha256\n") == "git-sha256"
    check gitObjectFormatToAlg("  sha256 \r\n") == "git-sha256"
    check gitObjectFormatToAlg("SHA256") == "git-sha256"
    check gitObjectFormatToAlg("sha1\n") == "git-sha1"

  test "an object id is re-tagged with the repository's algorithm":
    check gitObjectMultihash("sha1", sha1Oid) == "git-sha1:" & sha1Oid
    check gitObjectMultihash("sha256\n", sha256Oid) == "git-sha256:" & sha256Oid

  test "the object id is normalized: trailing newline stripped, lowercased":
    check gitObjectMultihash("sha1\n", sha1Oid & "\n") == "git-sha1:" & sha1Oid
    check gitObjectMultihash("sha1", "ABCDEF0123") == "git-sha1:abcdef0123"
    check isWellFormedMultihash(gitObjectMultihash("sha1\n", "ABCDEF0123\n"))
