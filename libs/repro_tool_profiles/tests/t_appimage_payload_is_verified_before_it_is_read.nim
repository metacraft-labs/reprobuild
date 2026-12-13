## A vendor AppImage is vouched for only after its sha256 equals the
## package's pin, and only by reading it, never by running it.
##
## Cases:
##   * test_vai_tampered_appimage_is_refused_before_it_is_read: one flipped
##     payload byte is a digest mismatch, and so is a copy whose ELF header
##     is also destroyed, because the digest is compared before any header
##     is read; the same destroyed copy, re-pinned, is refused as not ELF,
##     which shows the structural check exists and the first refusal was
##     the digest's. A malformed pin and a missing file are refused too.
##   * test_vai_appimage_structure_refusals_are_named: an image built here
##     in the type-2 layout is accepted with exactly the facts it was built
##     with (the control), and each single defect, re-pinned so that the
##     digest passes, is refused with its own kind.
##   * test_vai_appimage_for_the_other_architecture_is_refused: x86_64 and
##     aarch64 images are accepted only for their own ``cpu``; a ``cpu`` the
##     reader does not support is refused.
##   * test_vai_signed_message_digest_zeroes_signature_sections: the signed
##     message is the file's sha256 with ``.sha256_sig`` and ``.sig_key``
##     zeroed, and nothing else zeroed; a file changed after it was
##     inspected is refused rather than hashed.
##   * test_vai_vendor_appimage_payload_is_inspected_from_its_pin: the real
##     vendor AppImage the stdlib pins (``appimagetool`` 1.9.1 for x86_64,
##     ``AppImageToolSha256`` in ``repro_dsl_stdlib/packages/appimagetool``)
##     is accepted with the payload facts measured on it, and a copy with one
##     payload byte flipped is refused. It reads the ``appimagetool`` on
##     ``PATH``, as ``test_cs_m8d_generated_packages_add_completion`` does,
##     and is skipped with that reason where there is none; an
##     ``appimagetool`` that is not that asset fails the case, because the
##     facts below were measured on that asset alone.
##
## Falsifying mutations: comparing the digest after the structural reads
## turns the first case red (the destroyed copy is then refused as not ELF);
## dropping any one structural check turns the second red at that defect;
## comparing ``e_machine`` with the host instead of the arm turns the third
## red; hashing the sections as written, or computing the message without
## re-checking the pin in the same pass, turns the fourth red.
##
## No mocks: the images are real files in the type-2 layout (an ELF64
## header, the format's four sections and a section name table, then a
## squashfs 4.0 superblock), read through the filesystem. Nothing is
## executed, which is the point of the module under test.

import std/[os, strutils, tempfiles, unittest]

import repro_tool_profiles/archive_digest
import repro_tool_profiles/appimage_payload
import repro_test_support/reasoned_skip

const
  VendorAppImageSha256 =
    "ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0"
    ## The stdlib's ``AppImageToolSha256``: appimagetool 1.9.1, x86_64.
  BuiltSections = [".digest_md5", ".upd_info", ".sha256_sig", ".sig_key",
    ".shstrtab"]
  BuiltSectionSizes = [16, 1024, 1024, 8192]
    ## The type-2 runtime's sizes for the first four; the name table's own
    ## size follows from the names.
  BuiltPayloadBytes = 4096
  BuiltInodes = 3'u32
  BuiltBlockLog = 17'u16

type Built = object
  ## An image in the type-2 layout, and where its parts are.
  data: string
  shoff: int
  headerAt: array[6, int]
    ## File offset of section header ``i`` (0 is the null section).
  contentAt: array[6, int]
    ## File offset of section ``i``'s bytes (0 for the null section).
  payloadOffset: int

proc putLe(data: var string; at: int; value: uint64; width: int) =
  for i in 0 ..< width:
    data[at + i] = char((value shr (8 * i)) and 0xff'u64)

proc build(machine = 62'u16): Built =
  ## ELF64 header, the four AppImage sections and ``.shstrtab``, the section
  ## header table last (so the payload starts at its end, as in the real
  ## runtime), then a squashfs 4.0 superblock heading a 4 KiB image.
  var names = "\0"
  var nameAt: array[6, int]
  for i, name in BuiltSections:
    nameAt[i + 1] = names.len
    names.add(name & "\0")
  var data = repeat('\0', 64)
  var sizes: array[6, int]
  for i in 0 ..< 4:
    sizes[i + 1] = BuiltSectionSizes[i]
  sizes[5] = names.len
  for i in 1 .. 5:
    result.contentAt[i] = data.len
    if i == 5:
      data.add(names)
    else:
      data.add(repeat('\0', sizes[i]))
  while data.len mod 8 != 0:
    data.add('\0')
  result.shoff = data.len
  data.add(repeat('\0', 6 * 64))
  for i in 0 ..< 6:
    result.headerAt[i] = result.shoff + i * 64
  result.payloadOffset = data.len
  data.add(repeat('\0', BuiltPayloadBytes))

  # ELF identification with the type-2 marker, and the header fields read.
  data[0] = '\x7f'
  data[1] = 'E'
  data[2] = 'L'
  data[3] = 'F'
  data[4] = '\x02'          # ELFCLASS64
  data[5] = '\x01'          # ELFDATA2LSB
  data[6] = '\x01'          # EV_CURRENT
  data[8] = 'A'
  data[9] = 'I'
  data[10] = '\x02'
  data.putLe(16, 3, 2)               # e_type ET_DYN, as the runtime is
  data.putLe(18, machine, 2)         # e_machine
  data.putLe(20, 1, 4)               # e_version
  data.putLe(40, uint64(result.shoff), 8)
  data.putLe(52, 64, 2)              # e_ehsize
  data.putLe(58, 64, 2)              # e_shentsize
  data.putLe(60, 6, 2)               # e_shnum
  data.putLe(62, 5, 2)               # e_shstrndx
  for i in 1 .. 5:
    let h = result.headerAt[i]
    data.putLe(h, uint64(nameAt[i]), 4)                 # sh_name
    data.putLe(h + 4, (if i == 5: 3'u64 else: 1'u64), 4) # STRTAB / PROGBITS
    data.putLe(h + 0x18, uint64(result.contentAt[i]), 8) # sh_offset
    data.putLe(h + 0x20, uint64(sizes[i]), 8)            # sh_size
  for i in 0 ..< 16:                  # a .digest_md5 that is not all zero
    data[result.contentAt[1] + i] = char(0xa0 + i)

  # The squashfs 4.0 superblock.
  let sb = result.payloadOffset
  data.putLe(sb, 0x73717368'u64, 4)             # hsqs
  data.putLe(sb + 4, uint64(BuiltInodes), 4)
  data.putLe(sb + 12, 1'u64 shl BuiltBlockLog, 4)
  data.putLe(sb + 20, 6, 2)                     # zstd
  data.putLe(sb + 22, uint64(BuiltBlockLog), 2)
  data.putLe(sb + 26, 1, 2)                     # no_ids
  data.putLe(sb + 28, 4, 2)                     # major
  data.putLe(sb + 30, 0, 2)                     # minor
  data.putLe(sb + 40, uint64(BuiltPayloadBytes), 8)  # bytes_used
  data.putLe(sb + 48, 4000, 8)                  # id table
  data.putLe(sb + 56, high(uint64), 8)          # no xattr table
  data.putLe(sb + 64, 1000, 8)                  # inode table
  data.putLe(sb + 72, 2000, 8)                  # directory table
  data.putLe(sb + 80, 3000, 8)                  # fragment table
  data.putLe(sb + 88, high(uint64), 8)          # no export table
  for i in 96 ..< BuiltPayloadBytes:            # payload bytes to tamper with
    data[sb + i] = char(i mod 251)
  result.data = data

proc save(dir, name, data: string): string =
  result = dir / name
  writeFile(result, data)

proc pinOf(path: string): string =
  fileShaHex(path, "sha256")

proc outcome(path, pin, cpu: string): string =
  ## "accepted", or the refusal's kind.
  try:
    discard inspectAppImage(path, pin, cpu)
    "accepted"
  except AppImageRefusal as e:
    $e.kind

proc mutated(base: Built; edit: proc (data: var string)): string =
  result = base.data
  edit(result)

suite "VAI-M1: a vendor AppImage is read only after its pin, and never run":
  test "test_vai_tampered_appimage_is_refused_before_it_is_read":
    let dir = createTempDir("vai_m1_tamper_", "")
    defer: removeDir(dir)
    let base = build()
    let good = save(dir, "good.AppImage", base.data)
    let pin = pinOf(good)
    check outcome(good, pin, "x86_64") == "accepted"
    check outcome(good, pin.toUpperAscii(), "x86_64") == "accepted"

    let flipped = save(dir, "flipped.AppImage", base.mutated(
      proc (d: var string) =
        let at = base.payloadOffset + 200
        d[at] = char(ord(d[at]) xor 1)))
    check outcome(flipped, pin, "x86_64") == $airDigestMismatch

    # Also destroy the ELF identification: still the digest, because the
    # digest is compared first.
    let destroyed = save(dir, "destroyed.AppImage", base.mutated(
      proc (d: var string) =
        let at = base.payloadOffset + 200
        d[at] = char(ord(d[at]) xor 1)
        for i in 0 ..< 4: d[i] = '\0'))
    check outcome(destroyed, pin, "x86_64") == $airDigestMismatch
    # The structural check exists: re-pinned, the same file is not ELF.
    check outcome(destroyed, pinOf(destroyed), "x86_64") == $airNotElf

    check outcome(good, "abc", "x86_64") == $airMalformedPin
    check outcome(good, repeat('z', 64), "x86_64") == $airMalformedPin
    check outcome(dir / "absent.AppImage", pin, "x86_64") == $airUnreadable

  test "test_vai_appimage_structure_refusals_are_named":
    let dir = createTempDir("vai_m1_structure_", "")
    defer: removeDir(dir)
    let base = build()

    # The control: the unmodified image, with exactly the facts it was built
    # with. Without it every refusal below could be vacuous.
    let good = save(dir, "good.AppImage", base.data)
    let facts = inspectAppImage(good, pinOf(good), "x86_64")
    check facts.payloadOffset == uint64(base.payloadOffset)
    check facts.fileSize == uint64(base.data.len)
    check facts.elfMachine == 62'u16
    check facts.compression == sqcZstd
    check facts.blockSize == 131072'u32
    check facts.inodeCount == BuiltInodes
    check facts.payloadBytesUsed == uint64(BuiltPayloadBytes)
    check facts.digestSection.present and facts.digestSection.size == 16'u64
    check facts.updateInformationSection.size == 1024'u64
    check facts.signatureSection.size == 1024'u64
    check facts.signingKeySection.size == 8192'u64
    check facts.updateInformation == ""
    check facts.signature == ""
    check facts.signingKey == ""

    let sb = base.payloadOffset
    let sigKeyHeader = base.headerAt[4]
    let cases: seq[(string, AppImageRefusalKind, proc (d: var string))] = @[
      ("not ELF", airNotElf,
        proc (d: var string) = d[1] = 'X'),
      ("type 1", airTypeOne,
        proc (d: var string) = d[10] = '\x01'),
      ("no AppImage marker", airNotTypeTwo,
        proc (d: var string) =
          d[8] = '\0'
          d[9] = '\0'
          d[10] = '\0'),
      ("ELF32", airNotElf64LittleEndian,
        proc (d: var string) = d[4] = '\x01'),
      ("big-endian", airNotElf64LittleEndian,
        proc (d: var string) = d[5] = '\x02'),
      ("e_shentsize 40", airMalformedElf,
        proc (d: var string) = d.putLe(58, 40, 2)),
      ("e_shnum 0", airMalformedElf,
        proc (d: var string) = d.putLe(60, 0, 2)),
      ("section header table past the end", airMalformedElf,
        proc (d: var string) = d.putLe(40, uint64(d.len - 64), 8)),
      ("e_shstrndx names no section", airMalformedElf,
        proc (d: var string) = d.putLe(62, 6, 2)),
      (".sig_key outside the file", airMalformedElf,
        proc (d: var string) = d.putLe(sigKeyHeader + 0x18, uint64(d.len), 8)),
      (".sig_key wrapping past 2^64", airMalformedElf,
        proc (d: var string) =
          d.putLe(sigKeyHeader + 0x18, high(uint64) - 0xff'u64, 8)
          d.putLe(sigKeyHeader + 0x20, 0x200, 8)),
      ("two sections named .sha256_sig", airMalformedElf,
        proc (d: var string) =
          let sigName = d[base.headerAt[3] ..< base.headerAt[3] + 4]
          for i in 0 ..< 4: d[sigKeyHeader + i] = sigName[i]),
      ("a section name outside the name table", airMalformedElf,
        proc (d: var string) = d.putLe(sigKeyHeader, 0xffff, 4)),
      ("no squashfs magic", airNotSquashfs,
        proc (d: var string) = d[sb] = 'x'),
      ("squashfs 3.1", airUnsupportedSquashfs,
        proc (d: var string) =
          d.putLe(sb + 28, 3, 2)
          d.putLe(sb + 30, 1, 2)),
      ("unknown compression id 9", airUnsupportedSquashfs,
        proc (d: var string) = d.putLe(sb + 20, 9, 2)),
      ("block size contradicting block_log", airUnsupportedSquashfs,
        proc (d: var string) = d.putLe(sb + 12, 65536, 4)),
      ("no inodes", airUnsupportedSquashfs,
        proc (d: var string) = d.putLe(sb + 4, 0, 4)),
      ("inode table outside the image", airUnsupportedSquashfs,
        proc (d: var string) = d.putLe(sb + 64, uint64(BuiltPayloadBytes), 8)),
      ("bytes_used past the end of the file", airTruncatedPayload,
        proc (d: var string) =
          d.putLe(sb + 40, uint64(BuiltPayloadBytes + 1), 8)),
      ("superblock cut off", airTruncatedPayload,
        proc (d: var string) = d.setLen(sb + 50)),
      ("nothing after the ELF image", airNoPayload,
        proc (d: var string) = d.setLen(sb)),
    ]
    for (label, expected, edit) in cases:
      let path = save(dir, "defect.AppImage", base.mutated(edit))
      let got = outcome(path, pinOf(path), "x86_64")
      checkpoint label
      check got == $expected

  test "test_vai_appimage_for_the_other_architecture_is_refused":
    let dir = createTempDir("vai_m1_arch_", "")
    defer: removeDir(dir)
    let x86 = save(dir, "x86_64.AppImage", build(machine = 62'u16).data)
    let arm = save(dir, "aarch64.AppImage", build(machine = 183'u16).data)
    check outcome(x86, pinOf(x86), "x86_64") == "accepted"
    check outcome(x86, pinOf(x86), "aarch64") == $airWrongMachine
    check outcome(arm, pinOf(arm), "aarch64") == "accepted"
    check outcome(arm, pinOf(arm), "x86_64") == $airWrongMachine
    check outcome(x86, pinOf(x86), "armv7") == $airUnsupportedCpu
    check outcome(x86, pinOf(x86), "any") == $airUnsupportedCpu

  test "test_vai_signed_message_digest_zeroes_signature_sections":
    let dir = createTempDir("vai_m1_signed_", "")
    defer: removeDir(dir)
    let base = build()
    let unsigned = save(dir, "unsigned.AppImage", base.data)
    let unsignedFacts = inspectAppImage(unsigned, pinOf(unsigned), "x86_64")
    let message = appImageSignedMessage(unsignedFacts)
    check message == pinOf(unsigned)

    const
      Signature = "-----BEGIN PGP SIGNATURE-----\nnot a real one\n" &
        "-----END PGP SIGNATURE-----\n"
      Key = "-----BEGIN PGP PUBLIC KEY BLOCK-----\nnot a real one\n" &
        "-----END PGP PUBLIC KEY BLOCK-----\n"
      Update = "gh-releases-zsync|owner|repo|latest|Example-*x86_64.AppImage.zsync"
    let signed = save(dir, "signed.AppImage", base.mutated(
      proc (d: var string) =
        for i, c in Signature: d[base.contentAt[3] + i] = c
        for i, c in Key: d[base.contentAt[4] + i] = c))
    let signedFacts = inspectAppImage(signed, pinOf(signed), "x86_64")
    check pinOf(signed) != pinOf(unsigned)
    check appImageSignedMessage(signedFacts) == message
    check signedFacts.signature == Signature
    check signedFacts.signingKey == Key

    let updated = save(dir, "updated.AppImage", base.mutated(
      proc (d: var string) =
        for i, c in Update: d[base.contentAt[2] + i] = c))
    let updatedFacts = inspectAppImage(updated, pinOf(updated), "x86_64")
    check updatedFacts.updateInformation == Update
    check appImageSignedMessage(updatedFacts) == pinOf(updated)
    check appImageSignedMessage(updatedFacts) != message

    # The message is the pinned bytes' message: the same path holding other
    # bytes after inspection is refused, not hashed.
    writeFile(unsigned, base.mutated(
      proc (d: var string) =
        let at = base.payloadOffset + 300
        d[at] = char(ord(d[at]) xor 1)))
    let afterChange =
      try:
        discard appImageSignedMessage(unsignedFacts)
        "computed"
      except AppImageRefusal as e:
        $e.kind
    check afterChange == $airDigestMismatch

  test "test_vai_vendor_appimage_payload_is_inspected_from_its_pin":
    let tool = findExe("appimagetool")
    if tool.len == 0:
      skip("no appimagetool on PATH: this case reads the vendor AppImage " &
        "the stdlib pins (appimagetool 1.9.1 for x86_64), and nothing " &
        "else here provides that file")
    else:
      checkpoint "the appimagetool on PATH: " & tool
      let actual = pinOf(tool)
      # Not a skip: the facts below were measured on this asset only.
      check actual == VendorAppImageSha256
      if actual == VendorAppImageSha256:
        let facts = inspectAppImage(tool, VendorAppImageSha256, "x86_64")
        check facts.fileSize == 15_092_216'u64
        check facts.elfMachine == 62'u16
        check facts.payloadOffset == 944_632'u64
        check facts.compression == sqcZstd
        check facts.blockSize == 131_072'u32
        check facts.inodeCount == 21'u32
        check facts.payloadBytesUsed == 14_145_941'u64
        check facts.digestSection.present
        check facts.updateInformation == ""
        check facts.signature == ""
        check facts.signingKey == ""
        check appImageSignedMessage(facts) == VendorAppImageSha256

        let dir = createTempDir("vai_m1_vendor_", "")
        defer: removeDir(dir)
        var bytes = readFile(tool)
        let at = 944_632 + 100_000
        bytes[at] = char(ord(bytes[at]) xor 1)
        let tampered = save(dir, "tampered.AppImage", bytes)
        check outcome(tampered, VendorAppImageSha256, "x86_64") ==
          $airDigestMismatch
        check outcome(tool, VendorAppImageSha256, "aarch64") ==
          $airWrongMachine
