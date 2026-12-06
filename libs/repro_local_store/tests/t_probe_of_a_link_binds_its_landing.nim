## A probe of a symbolic link binds what the link lands on: the kind, and a
## regular file's executable bit, but never its bytes.
##
## `gcc -B tools/` tests `tools/as` for execute permission, which follows a
## link, and runs it only when the bit is set. With `tools/as` a link to
## `as.real`, setting the bit on `as.real` changes the build, while the link
## stays the same. The probe's identity must therefore change too (found by
## the M17 §8 corpus's ninth blind case).
##
## Falsifier: a probe of a link identified by its target text alone (the
## `rbpm-v4` form) gives equal identities before and after `chmod +x`, and
## the first case fails.
##
## MOCK POLICY: none. Real files and links in a temporary directory, and the
## identity functions every walk uses.

import std/[os, strutils, tempfiles, unittest]

import repro_local_store/input_identity
import repro_local_store/portable_fingerprint

suite "a probe of a link binds what it lands on":

  when not defined(windows):
    test "setting the executable bit behind an unchanged link changes the probe":
      let dir = createTempDir("repro-probe-link-", "")
      defer: removeDir(dir)
      writeFile(dir / "as.real", "not a program\n")
      setFilePermissions(dir / "as.real", {fpUserRead, fpUserWrite})
      createSymlink("as.real", dir / "as")
      let before = input_identity.probeIdentityOf(dir / "as")
      check before == "symlink:7:as.real=>file"
      setFilePermissions(dir / "as.real",
        {fpUserRead, fpUserWrite, fpUserExec})
      let after = input_identity.probeIdentityOf(dir / "as")
      check after == "symlink:7:as.real=>exec"
      check before != after
      # The bytes behind the link are not bound: equal kind and bit, other
      # bytes, same probe.
      writeFile(dir / "as.real", "other bytes\n")
      check input_identity.probeIdentityOf(dir / "as") == after

    test "a dangling link says why, a link to a directory says so":
      let dir = createTempDir("repro-probe-link-kinds-", "")
      defer: removeDir(dir)
      createSymlink("gone", dir / "dangling")
      check input_identity.probeIdentityOf(dir / "dangling") ==
        "symlink:4:gone=>unresolved:absent"
      createDir(dir / "d")
      createSymlink("d", dir / "to-dir")
      check input_identity.probeIdentityOf(dir / "to-dir") ==
        "symlink:1:d=>directory"

    test "every probe identity of a link parses back to itself":
      let dir = createTempDir("repro-probe-link-codec-", "")
      defer: removeDir(dir)
      writeFile(dir / "f", "x")
      createSymlink("f", dir / "to-file")
      createSymlink("gone", dir / "dangling")
      createDir(dir / "d")
      createSymlink("d", dir / "to-dir")
      for name in ["to-file", "dangling", "to-dir"]:
        let identity = input_identity.probeIdentityOf(dir / name)
        var parts: IdentityParts
        check identityParts(pikProbe, identity, parts)
        var back = ""
        check identityFromParts(pikProbe, parts, back)
        check back == identity
        check "=>" in identity
