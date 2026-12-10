## THE PARTS OF `repro_hash` THAT ARE NOT DIGEST BYTES.
##
## `t_hash_policy_frame_bytes.nim` pins the bytes every digest is computed
## over. It does not look at anything else a caller receives: which algorithm
## and domain a digest says it carries, what the default domain is, which
## local hash was selected and why, how a file whose size disagrees with the
## declared size is treated, and what `repro_hash/text` renders. A mutation
## pass over `libs/repro_hash` showed each of those could change with every
## test still green (see `docs/mutation-registers/` for the register), and
## each is something a caller does act on:
##
## * the README promises "CAS and cross-machine identities use BLAKE3-256",
##   and a `ContentDigest` that names another algorithm or another domain is
##   a different identity to every consumer that keys on those fields;
## * `casDigest(p)` and `casFileDigest(path, size)` without a domain are the
##   commonest calls in the tree, so the default IS the CAS address;
## * the local-invalidation domain is refused by every BLAKE3 entry point,
##   the file one included;
## * the file digest frames the DECLARED size, so a file that is shorter or
##   longer than declared must be refused rather than digested under a frame
##   that lies about its length;
## * the README promises the local hash "reports that decision": the
##   selection names the algorithm, the implementation and the reason, and
##   the hash it produces carries the selected algorithm;
## * `toHex` is how digests reach paths, logs and wire formats: two lowercase
##   digits per byte, sixteen for a `uint64`.
##
## NO MOCKS. The shipped procedures, real byte arrays, real files in a real
## temporary directory. Expectations come from literals or from a second,
## independent computation in this file, never from the code under test.

import std/[os, unittest]
from std/strutils import contains

import blake3
import gxhash
import repro_hash
import repro_hash/text

const HexDigits = "0123456789abcdef"

proc bytesOf(text: string): seq[byte] =
  result = newSeq[byte](text.len)
  for i, ch in text:
    result[i] = byte(ord(ch))

proc literalHex(bytes: openArray[byte]): string =
  ## An independent rendering: nibble by nibble from a lowercase alphabet.
  for b in bytes:
    result.add(HexDigits[int(b) shr 4])
    result.add(HexDigits[int(b) and 0x0f])

proc scratchDir(name: string): string =
  result = getTempDir() / ("t_repro_hash_public_contract_" & name & "_" &
    $getCurrentProcessId())
  removeDir(result)
  createDir(result)

suite "repro_hash: what a ContentDigest says about itself":

  test "casDigest is BLAKE3-256 and carries the domain it was asked for":
    for domain in HashDomain:
      if domain == hdLocalInvalidation: continue
      let digest = casDigest(bytesOf("payload"), domain)
      check digest.algorithm == haBlake3_256
      check digest.domain == domain

  test "blake3DomainDigest is BLAKE3-256 and carries its domain":
    for domain in HashDomain:
      if domain == hdLocalInvalidation: continue
      let digest = blake3DomainDigest(bytesOf("payload"), domain)
      check digest.algorithm == haBlake3_256
      check digest.domain == domain

  test "casDigest without a domain is the CAS-content digest":
    let payload = bytesOf("the default domain is the CAS address")
    let implicit = casDigest(payload)
    check implicit.domain == hdCasContent
    check implicit.bytes == casDigest(payload, hdCasContent).bytes
    check implicit.bytes != casDigest(payload, hdActionFingerprint).bytes

suite "repro_hash: casFileDigest":

  test "casFileDigest is BLAKE3-256, carries its domain, and defaults to CAS content":
    let dir = scratchDir("identity")
    defer: removeDir(dir)
    let payload = bytesOf("file payload")
    let path = dir / "payload.bin"
    writeFile(path, payload)
    for domain in HashDomain:
      if domain == hdLocalInvalidation: continue
      let digest = casFileDigest(path, uint64(payload.len), domain)
      check digest.algorithm == haBlake3_256
      check digest.domain == domain
    let implicit = casFileDigest(path, uint64(payload.len))
    check implicit.domain == hdCasContent
    check implicit.bytes == casDigest(payload, hdCasContent).bytes
    check implicit.bytes != casDigest(payload, hdActionFingerprint).bytes

  test "casFileDigest refuses the local-invalidation domain":
    let dir = scratchDir("refuse")
    defer: removeDir(dir)
    let path = dir / "payload.bin"
    writeFile(path, bytesOf("x"))
    expect ValueError:
      discard casFileDigest(path, 1, hdLocalInvalidation)

  test "a file shorter than its declared size is refused, not digested":
    let dir = scratchDir("short")
    defer: removeDir(dir)
    let path = dir / "payload.bin"
    writeFile(path, bytesOf("four"))
    expect IOError:
      discard casFileDigest(path, 5)
    expect IOError:
      discard casFileDigest(path, 4 + 1024 * 1024)

  test "a file longer than its declared size is refused, not digested":
    let dir = scratchDir("long")
    defer: removeDir(dir)
    let path = dir / "payload.bin"
    writeFile(path, bytesOf("four"))
    expect IOError:
      discard casFileDigest(path, 3)
    expect IOError:
      discard casFileDigest(path, 0)

  test "a file of exactly its declared size is digested":
    let dir = scratchDir("exact")
    defer: removeDir(dir)
    let path = dir / "payload.bin"
    writeFile(path, bytesOf("four"))
    check casFileDigest(path, 4).bytes == casDigest(bytesOf("four")).bytes

suite "repro_hash: the local hash reports what it selected":

  test "the selection names its algorithm, implementation and reason":
    let selected = localHashSelection()
    check selected.reason.len > 0
    if gxhash.isAvailable():
      check selected.algorithm == haGxHash64
      check selected.implementation == "gxhash"
    else:
      # The fallback the README promises, and the reason it was taken.
      check selected.algorithm == haXxh3_64
      check selected.implementation == "xxh3"
      check "GxHash" in selected.reason
      check gxhash.unavailableReason() in selected.reason

  test "localHash carries the selected algorithm and the local domain":
    let selected = localHashSelection()
    for payload in [newSeq[byte](), bytesOf("a"), bytesOf("local payload")]:
      let hashed = localHash(payload)
      check hashed.algorithm == selected.algorithm
      check hashed.domain == hdLocalInvalidation

suite "repro_hash/text: toHex":

  test "bytes render as two lowercase digits each, in order":
    check text.toHex(newSeq[byte]()) == ""
    check text.toHex([0x00'u8]) == "00"
    check text.toHex([0x0a'u8]) == "0a"
    check text.toHex([0xab'u8, 0x01, 0xff]) == "ab01ff"
    var every = newSeq[byte](256)
    for i in 0 .. 255:
      every[i] = byte(i)
    check text.toHex(every) == literalHex(every)

  test "a digest renders the same through repro_hash and blake3":
    let digest = casDigest(bytesOf("render me"))
    check text.toHex(digest.bytes) == blake3.toHex(digest.bytes)
    check text.toHex(digest.bytes) == literalHex(digest.bytes)
    check text.toHex(digest.bytes).len == 64

  test "a uint64 renders as sixteen lowercase, zero-padded digits":
    check text.toHex(0'u64) == "0000000000000000"
    check text.toHex(0xab'u64) == "00000000000000ab"
    check text.toHex(0x0123456789abcdef'u64) == "0123456789abcdef"
    check text.toHex(high(uint64)) == "ffffffffffffffff"
    check text.toHex(localHash(bytesOf("x")).value).len == 16
