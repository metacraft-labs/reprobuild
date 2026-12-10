## A realized prefix's identity and where it lives.
##
## Its id (`computeRealizationHash`) covers EVERY input an adapter passes as
## determining the prefix's bytes: two realizations that differ in any one
## of them -- the provenance checksum included -- get different ids, and so
## different prefix directories; the same inputs always give the same id.
## Its directory (`prefixRelativePath`) is `prefixes/<package>/` for a
## single-output package and for the output named `out`, and
## `prefixes/<package>-<output>/` for every other named output.

import std/[strutils, unittest]
import repro_local_store

proc idWith(field: string; value: string): PrefixIdBytes =
  var name = "pkg"
  var version = "1.0"
  var adapter = "path"
  var lock = "lock-1"
  var exe = "bin/tool"
  var url = "https://example.invalid/pkg-1.0.tar.gz"
  var checksum = "sha256-AAAA"
  var extra = @["x=1"]
  case field
  of "packageName": name = value
  of "version": version = value
  of "adapter": adapter = value
  of "lockIdentity": lock = value
  of "declaredExecutablePath": exe = value
  of "provenanceUrl": url = value
  of "provenanceChecksum": checksum = value
  of "extra": extra = @[value]
  else: discard
  computeRealizationHash(name, version, adapter, lock, exe,
    provenanceUrl = url, provenanceChecksum = checksum, extra = extra)

suite "the realization hash covers every input":

  test "the same inputs give the same id":
    check idWith("", "") == idWith("", "")

  test "changing any one input changes the id":
    let base = idWith("", "")
    for field in ["packageName", "version", "adapter", "lockIdentity",
                  "declaredExecutablePath", "provenanceUrl",
                  "provenanceChecksum", "extra"]:
      checkpoint(field)
      check idWith(field, "changed") != base

suite "where a prefix's output lives":

  test "the output named out uses the plain package directory":
    var id: PrefixIdBytes
    for i in 0 ..< 32: id[i] = byte(i)
    let plain = prefixRelativePath("pkg", "1.0", id)
    check prefixRelativePath("pkg", "1.0", id, outputName = "out") == plain
    check plain.startsWith("prefixes/pkg/")

  test "any other output gets a package-output directory of its own":
    var id: PrefixIdBytes
    for i in 0 ..< 32: id[i] = byte(i)
    let dev = prefixRelativePath("pkg", "1.0", id, outputName = "dev")
    check dev.startsWith("prefixes/pkg-dev/")
    check dev != prefixRelativePath("pkg", "1.0", id)
