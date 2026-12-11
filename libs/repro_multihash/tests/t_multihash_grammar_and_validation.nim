## The self-describing integrity grammar: ``<alg>:<digest>``.
##
## ``formatMultihash`` renders it, ``parseMultihash`` splits it at the
## separator and refuses a string without both halves, and
## ``isWellFormedMultihash`` — the check the lock reader and
## ``repro lock validate`` apply — accepts exactly a REGISTERED algorithm
## code followed by a non-empty lowercase-hex digest. Each case below states
## one of those promises from the outside: strings in, verdicts out.

import std/unittest

import repro_multihash

const hexDigits = "0123456789abcdef"

suite "repro_multihash: rendering and parsing <alg>:<digest>":
  test "formatMultihash renders the algorithm, a colon, then the digest":
    check formatMultihash("blake3", "00ff") == "blake3:00ff"
    check formatMultihash("git-sha1", "abc") == "git-sha1:abc"

  test "a parsed multihash renders back to the string it came from":
    check $parseMultihash("git-sha256:0a1b2c") == "git-sha256:0a1b2c"
    check $Multihash(alg: "fnv1a64", digest: "deadbeef") == "fnv1a64:deadbeef"

  test "parseMultihash splits at the separator into algorithm and digest":
    let m = parseMultihash("git-sha1:0a1b")
    check m.alg == "git-sha1"
    check m.digest == "0a1b"

  test "the leading token is the algorithm: the split is at the FIRST colon":
    let m = parseMultihash("blake3:ab:cd")
    check m.alg == "blake3"
    check m.digest == "ab:cd"

  test "parseMultihash refuses a string without both halves":
    for bad in ["", "blake3", ":", ":00ff", "blake3:"]:
      expect MultihashError:
        discard parseMultihash(bad)

suite "repro_multihash: isWellFormedMultihash":
  test "every registered algorithm with a lowercase-hex digest is accepted":
    for alg in ["git-sha1", "git-sha256", "blake3", "fnv1a64"]:
      check isWellFormedMultihash(alg & ":" & hexDigits)
    check registeredMultihashAlgs.len == 4

  test "every lowercase hex digit is accepted on its own":
    for d in hexDigits:
      check isWellFormedMultihash("blake3:" & $d)

  test "an unregistered algorithm is refused, however well-formed the digest":
    for alg in ["sha1", "sha256", "blake2", "md5", "BLAKE3", "git-sha512", "x"]:
      check not isWellFormedMultihash(alg & ":" & hexDigits)

  test "an uppercase digest is refused: the digest is LOWERCASE hex":
    check not isWellFormedMultihash("blake3:ABCDEF")
    check not isWellFormedMultihash("blake3:00fF")

  test "a digest holding a non-hex character is refused":
    for bad in ["blake3:g", "blake3:00z1", "git-sha1:abc ", "fnv1a64:-1",
                "blake3:0x00", "blake3:ab:cd"]:
      check not isWellFormedMultihash(bad)

  test "a string without both halves is refused":
    for bad in ["", "blake3", "blake300ff", ":", ":00ff", "blake3:"]:
      check not isWellFormedMultihash(bad)
