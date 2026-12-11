## The typed canonical tree: an entry's KIND is part of the tree digest.
##
## A symbolic link and an executable file are framed into the plain
## serialization as the paths ``<path> NUL "l"`` and ``<path> NUL "x"``; a
## non-executable regular file is framed as its plain path, so a tree of such
## files hashes exactly as the plain tree hash did. A path holding NUL is
## refused, which is what keeps a typed frame from ever equalling a plain
## one. The expected digest of the fixed tree was computed with the reference
## ``b3sum`` over the documented layout, not with this module.

import std/[algorithm, unittest]

import repro_multihash

const fixedTypedTreeDigest =
  "4999fc7b2bb112a1015dd6ae424f7d0c7442debf89e7bcd542e6821fde1b4306"

proc entry(path: string; kind: CanonicalEntryKind;
           content: string): CanonicalTreeEntry =
  CanonicalTreeEntry(path: path, kind: kind, content: content)

proc fixedTypedTree(): seq[CanonicalTreeEntry] =
  @[entry("src/pkg.nim", cekSymlink, "safe.nim"),
    entry("run.sh", cekExecutable, "#!/bin/sh\n"),
    entry("a.nim", cekRegular, "x")]

suite "repro_multihash: the typed canonical tree":
  test "frames: a regular file is its path, an executable and a link are tagged":
    let frames = canonicalFrames(fixedTypedTree())
    check frames == @[
      (path: "src/pkg.nim\0l", content: "safe.nim"),
      (path: "run.sh\0x", content: "#!/bin/sh\n"),
      (path: "a.nim", content: "x")]
    check ExecutableFrameSuffix == "\0x"
    check SymlinkFrameSuffix == "\0l"

  test "the digest of a fixed typed tree is stable":
    check canonicalTreeMultihash(fixedTypedTree()) ==
      "blake3:" & fixedTypedTreeDigest

  test "a tree of plain regular files hashes as the plain tree hash":
    let plain = @[(path: "a.nim", content: "x"), (path: "src/b.nim", content: "y")]
    check canonicalTreeMultihash(@[entry("a.nim", cekRegular, "x"),
                                   entry("src/b.nim", cekRegular, "y")]) ==
      narStyleTreeMultihash(plain)
    check canonicalTreeSerialization(@[entry("a.nim", cekRegular, "x")]) ==
      narStyleTreeSerialization(@[(path: "a.nim", content: "x")])

  test "regular, executable and link with the same path and bytes are three trees":
    let r = canonicalTreeMultihash(@[entry("f", cekRegular, "t")])
    let x = canonicalTreeMultihash(@[entry("f", cekExecutable, "t")])
    let l = canonicalTreeMultihash(@[entry("f", cekSymlink, "t")])
    check r != x
    check r != l
    check x != l

  test "an executable file never collides with a regular file named after its frame":
    # Without the NUL in the frame, executable `a` and regular `ax` would
    # serialize identically.
    check canonicalTreeMultihash(@[entry("a", cekExecutable, "t")]) !=
      canonicalTreeMultihash(@[entry("ax", cekRegular, "t")])
    check canonicalTreeMultihash(@[entry("a", cekSymlink, "t")]) !=
      canonicalTreeMultihash(@[entry("al", cekRegular, "t")])

  test "retargeting a link, or changing a file's bytes, changes the digest":
    let base = canonicalTreeMultihash(fixedTypedTree())
    var t = fixedTypedTree()
    t[0].content = "other.nim"
    check canonicalTreeMultihash(t) != base
    t = fixedTypedTree()
    t[1].content = "#!/bin/sh\necho\n"
    check canonicalTreeMultihash(t) != base

  test "the typed digest does not depend on the order entries are given in":
    var reordered = fixedTypedTree()
    reordered.reverse()
    check canonicalTreeMultihash(reordered) ==
      canonicalTreeMultihash(fixedTypedTree())

  test "a path holding NUL is refused":
    for kind in [cekRegular, cekExecutable, cekSymlink]:
      expect MultihashError:
        discard canonicalFrames(@[entry("a\0x", kind, "t")])
      expect MultihashError:
        discard canonicalTreeMultihash(@[entry("ok", cekRegular, ""),
                                         entry("bad\0", kind, "t")])

  test "file CONTENT may hold NUL: binary files hash like any other":
    let bin = @[entry("blob.bin", cekRegular, "\0\1\0\255")]
    check canonicalTreeMultihash(bin) ==
      narStyleTreeMultihash(@[(path: "blob.bin", content: "\0\1\0\255")])
    check isWellFormedMultihash(canonicalTreeMultihash(bin))
