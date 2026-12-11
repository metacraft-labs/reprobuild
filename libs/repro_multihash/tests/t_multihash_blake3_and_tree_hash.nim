## BLAKE3 own-file-hash and the NAR-style canonical tree hash.
##
## ``blake3Hex`` is the lowercase hex of the BLAKE3-256 digest; the cases pin
## it to the published BLAKE3 test vectors. The tree serialization is a
## recorded format — a ``blake3:`` integrity value in a committed lock is a
## hash of it — so the cases spell the documented layout out byte by byte
## (domain tag, 8-byte little-endian entry count, then each entry's path and
## content, each framed by an 8-byte little-endian length, in path order) and
## pin the digest of a fixed tree. The expected digests were computed with
## the reference ``b3sum`` over bytes built from that layout, not with this
## module.

import std/[algorithm, strutils, unittest]

import repro_multihash

const
  blake3OfEmpty =
    "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262"
  blake3OfAbc =
    "6437b3ac38465133ffb63b75273a8db548c558465d79db03fd359c6cd5bd9d85"
  # b3sum of the layout below for `fixedTree()`, and of the empty tree.
  fixedTreeDigest =
    "94d4a6311ce89a6dd35801c9a81917cf6a93a2bb8db3b5a8132bdc9556bef9f9"
  emptyTreeDigest =
    "30b1fd53cbb008f32cdde16a5235b845a243ee0ff78162010472112b9e4bc981"

type Entry = tuple[path: string, content: string]

proc bytesOf(s: string): seq[byte] =
  for ch in s:
    result.add(byte(ch))

proc u64le(n: int): seq[byte] =
  var v = uint64(n)
  for _ in 0 ..< 8:
    result.add(byte(v and 0xff'u64))
    v = v shr 8

proc framed(s: string): seq[byte] =
  u64le(s.len) & bytesOf(s)

proc fixedTree(): seq[Entry] =
  # Given out of path order on purpose; the 456-byte content needs two
  # length bytes and sets the high bit of the low one (0x1c8).
  @[(path: "src/b.nim", content: 'z'.repeat(456)),
    (path: "a.nim", content: "x")]

suite "repro_multihash: BLAKE3 own-file-hash":
  test "blake3Hex is the lowercase hex BLAKE3-256 digest (reference vectors)":
    check blake3Hex(newSeq[byte]()) == blake3OfEmpty
    check blake3Hex(bytesOf("abc")) == blake3OfAbc

  test "blake3Multihash tags the digest as blake3 and is well-formed":
    check blake3Multihash(bytesOf("abc")) == "blake3:" & blake3OfAbc
    check blake3Multihash(newSeq[byte]()) == "blake3:" & blake3OfEmpty
    check isWellFormedMultihash(blake3Multihash(bytesOf("abc")))

suite "repro_multihash: the NAR-style canonical tree serialization":
  test "the serialization is the documented layout, entries in path order":
    let expected = bytesOf("reprobuild-nar-tree-v1") & u64le(2) &
      framed("a.nim") & framed("x") &
      framed("src/b.nim") & framed('z'.repeat(456))
    check narStyleTreeSerialization(fixedTree()) == expected
    # Path order, not content order: here the two disagree.
    check narStyleTreeSerialization(@[(path: "b", content: "1"),
                                      (path: "a", content: "2")]) ==
      bytesOf("reprobuild-nar-tree-v1") & u64le(2) &
      framed("a") & framed("2") & framed("b") & framed("1")

  test "an empty tree is the domain tag and a zero count":
    check narStyleTreeSerialization(@[]) ==
      bytesOf("reprobuild-nar-tree-v1") & u64le(0)
    check narTreeMagicV1 == "reprobuild-nar-tree-v1"

  test "the tree digest of a fixed tree is stable":
    check narStyleTreeMultihash(fixedTree()) == "blake3:" & fixedTreeDigest
    check narStyleTreeMultihash(@[]) == "blake3:" & emptyTreeDigest

  test "the digest does not depend on the order entries are given in":
    var reordered = fixedTree()
    reordered.reverse()
    check narStyleTreeMultihash(reordered) == narStyleTreeMultihash(fixedTree())
    let three = @[(path: "c", content: "3"), (path: "a", content: "1"),
                  (path: "b", content: "2")]
    let base = narStyleTreeMultihash(three)
    for perm in [@[1, 2, 0], @[2, 1, 0], @[0, 2, 1]]:
      var p: seq[Entry]
      for i in perm:
        p.add(three[i])
      check narStyleTreeMultihash(p) == base

  test "changing any file's content or any path changes the digest":
    let base = narStyleTreeMultihash(fixedTree())
    var t = fixedTree()
    t[1].content = "y"
    check narStyleTreeMultihash(t) != base
    t = fixedTree()
    t[0].content[455] = 'y'
    check narStyleTreeMultihash(t) != base
    t = fixedTree()
    t[1].path = "b.nim"
    check narStyleTreeMultihash(t) != base
    t = fixedTree()
    t.add((path: "empty", content: ""))
    check narStyleTreeMultihash(t) != base

  test "length framing: moving bytes between path and content is another tree":
    check narStyleTreeMultihash(@[(path: "ab", content: "c")]) !=
      narStyleTreeMultihash(@[(path: "a", content: "bc")])
    check narStyleTreeMultihash(@[(path: "a", content: "b")]) !=
      narStyleTreeMultihash(@[(path: "b", content: "a")])
    let twoEmpty = @[(path: "a", content: ""), (path: "b", content: "")]
    check narStyleTreeMultihash(twoEmpty) !=
      narStyleTreeMultihash(@[(path: "a", content: "b")])

  test "a tree digest never equals the raw BLAKE3 hash of the same bytes":
    let only = @[(path: "f", content: "abc")]
    check narStyleTreeMultihash(only) != blake3Multihash(bytesOf("abc"))
    check narStyleTreeMultihash(@[]) != blake3Multihash(u64le(0))
    check narStyleTreeMultihash(@[]) != blake3Multihash(newSeq[byte]())
