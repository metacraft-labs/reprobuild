## Reading a vendor AppImage without running it.
##
## A vendor AppImage is admitted the way any pinned download is: its sha256
## must equal the package's pin. This module adds what an AppImage needs
## before anything is extracted from it: where its payload starts, what the
## payload is, and which of the format's optional sections (update
## information, an embedded signature and its key) it carries. An archive
## kind that unpacks AppImages is meant to call it first. Nothing in this
## module runs a byte of the file.
##
## ## What a type-2 AppImage is
##
## One file: a static ELF executable (the AppImage *runtime*, about 944 KB)
## with a squashfs image appended. The runtime marks itself by
## ``e_ident[8..10] = "AI\x02"`` (a type-1 AppImage carries ``"AI\x01"`` and
## an ISO 9660 image instead) and finds its payload where its own ELF image
## ends: the larger of the end of the section header table and the end of
## the LAST section header's ``sh_offset + sh_size`` (``read_elf64`` in
## ``AppImage/type2-runtime`` ``src/runtime/runtime.c``). It defines four
## sections a consumer reads: ``.upd_info`` (update information),
## ``.sha256_sig`` (an ASCII-armoured detached OpenPGP signature),
## ``.sig_key`` (the signer's public key) and ``.digest_md5``.
##
## Measured on the asset the stdlib's ``appimagetool`` package pins (1.9.1,
## x86_64, sha256 ``ed4ce84f…``): payload offset 944,632, which is the size
## of the pinned ``runtime-x86_64`` itself; squashfs 4.0, zstd, 128 KiB
## blocks, 21 inodes; ``.upd_info``, ``.sha256_sig`` and ``.sig_key`` all
## zero.
##
## ## The digest comes first
##
## ``inspectAppImage`` hashes the whole file and compares the digest with the
## package's pin BEFORE it reads a single structural field. A tampered file
## therefore fails as a digest mismatch even when its headers are also
## damaged: no parser ever sees bytes the pin did not vouch for. Every
## structural check after that is defence in depth against a pin that was
## taken over a bad file, and each failure has its own
## ``AppImageRefusalKind`` so a caller (and a test) can tell them apart.
##
## The digest is taken through the same open file the fields are then read
## from, so a path replaced after it was hashed is not the file that gets
## parsed. What one open file cannot exclude is a writer changing it in
## place meanwhile; the caller keeps the file where only realization writes
## (its download staging), as for any pinned archive.
## ``appImageSignedMessage`` hashes the file once more and refuses it unless
## that same pass still yields the pin, so the message it returns is always
## the pinned bytes' message.
##
## ## Why never the runtime's own answers
##
## The runtime answers ``--appimage-offset``, ``--appimage-signature`` and
## ``--appimage-updateinformation`` itself, and ``--appimage-extract`` would
## unpack the payload. Each of those executes the vendor's stub, which the
## pin describes only as part of one opaque file. Everything here is read
## from the bytes instead.

import std/[os, strutils]
import nimcrypto/[hash, sha2]
from repro_core/paths import extendedPath

type
  AppImageRefusalKind* = enum
    ## Why an AppImage was refused. One kind per condition, so the
    ## realization's message, and the test that pins it, name the cause.
    airUnreadable = "unreadable"
      ## The file cannot be opened or read.
    airMalformedPin = "malformed-pin"
      ## The package's sha256 is not 64 hexadecimal digits.
    airDigestMismatch = "digest-mismatch"
      ## The file's sha256 differs from the pin. Checked first.
    airUnsupportedCpu = "unsupported-cpu"
      ## The arm's ``cpu`` is not one an AppImage is read for here.
    airNotElf = "not-elf"
      ## No ELF identification at the start of the file.
    airTypeOne = "type-1"
      ## A type-1 (ISO 9660) AppImage: not supported.
    airNotTypeTwo = "not-type-2"
      ## An ELF file without the type-2 AppImage marker.
    airNotElf64LittleEndian = "not-elf64-little-endian"
      ## ELF32, big-endian, or an unknown class or data encoding.
    airWrongMachine = "wrong-machine"
      ## ``e_machine`` is not the arm's ``cpu``: an AppImage built for one
      ## architecture is refused for the other.
    airMalformedElf = "malformed-elf"
      ## The section header table, a section, a section name or one of the
      ## AppImage sections is inconsistent or outside the file.
    airNoPayload = "no-payload"
      ## Nothing follows the runtime's ELF image.
    airNotSquashfs = "not-squashfs"
      ## The payload does not start with a squashfs superblock.
    airUnsupportedSquashfs = "unsupported-squashfs"
      ## Not squashfs 4.0, an unknown compression, a block size that
      ## contradicts ``block_log``, or a superblock whose tables lie outside
      ## the image.
    airTruncatedPayload = "truncated-payload"
      ## The superblock, or the image it describes, runs past the end of the
      ## file.

  AppImageRefusal* = object of OSError
    ## A vendor AppImage this module will not vouch for. Realization fails;
    ## nothing is extracted or sealed.
    kind*: AppImageRefusalKind

  SquashfsCompression* = enum
    ## The squashfs 4.0 compression ids (``squashfs_fs.h``).
    sqcGzip = 1
    sqcLzma = 2
    sqcLzo = 3
    sqcXz = 4
    sqcLz4 = 5
    sqcZstd = 6

  AppImageSection* = object
    ## Where one of the format's sections lies in the file.
    present*: bool
    offset*: uint64
    size*: uint64

  AppImagePayload* = object
    ## What ``inspectAppImage`` vouches for. Every field was read from bytes
    ## whose sha256 equals ``sha256``.
    path*: string
    sha256*: string
      ## Lower-case hex; equal to the pin.
    fileSize*: uint64
    cpu*: string
      ## The arm's ``cpu`` the ELF machine was checked against.
    elfMachine*: uint16
    payloadOffset*: uint64
      ## Where the squashfs image starts: the runtime's own rule.
    compression*: SquashfsCompression
    blockSize*: uint32
    inodeCount*: uint32
    payloadBytesUsed*: uint64
      ## The squashfs superblock's ``bytes_used``.
    updateInformation*: string
      ## ``.upd_info`` up to its first NUL; empty when absent or blank.
      ## Recorded, never followed: a newer release is a new pin in the
      ## package, not something this file may fetch.
    signature*: string
      ## ``.sha256_sig`` up to its first NUL; empty when unsigned.
    signingKey*: string
      ## ``.sig_key`` up to its first NUL. Never a trust anchor on its own:
      ## a key the file carries can only vouch for the file that carries it.
    updateInformationSection*: AppImageSection
    signatureSection*: AppImageSection
    signingKeySection*: AppImageSection
    digestSection*: AppImageSection

const
  ElfHeaderSize = 64
  ElfSectionHeaderSize = 64'u16
  ShtNobits = 8'u32
  SquashfsMagic = 0x73717368'u32
  SquashfsSuperblockSize = 96
  MaxSectionNameTableSize = 1 shl 20
    ## A bound on the bytes read for section names. The type-2 runtime's
    ## name table is a few hundred bytes.
  MaxAppImageSectionSize = 1 shl 20
    ## A bound on the bytes read from one AppImage section. The format's own
    ## sections are 16 to 8,192 bytes.
  EmX8664 = 62'u16
  EmAarch64 = 183'u16

proc refuse(kind: AppImageRefusalKind; path, detail: string) {.noreturn.} =
  var e = newException(AppImageRefusal, "tool-resolution failed: AppImage" &
    (if path.len > 0: " " & path else: "") & ": " & $kind & ": " & detail)
  e.kind = kind
  raise e

proc elfMachineForCpu*(cpu: string; path = ""): uint16 =
  ## The ``e_machine`` an AppImage for the arm's ``cpu`` carries. Only the
  ## two architectures ReproOS targets, x86_64 and aarch64, are read; an
  ## AppImage for anything else is refused rather than guessed at.
  case cpu
  of "x86_64": EmX8664
  of "aarch64": EmAarch64
  else:
    refuse(airUnsupportedCpu, path, "an AppImage arm's cpu must be " &
      "x86_64 or aarch64, not " & escape(cpu))

proc normalizedPin(pin, path: string): string =
  result = pin.toLowerAscii()
  if result.len != 64:
    refuse(airMalformedPin, path, "the sha256 pin has " & $result.len &
      " characters, not 64")
  for c in result:
    if c notin HexDigits:
      refuse(airMalformedPin, path,
        "the sha256 pin is not hexadecimal: " & escape(pin))

func le16(b: openArray[byte]; at: int): uint16 =
  uint16(b[at]) or (uint16(b[at + 1]) shl 8)

func le32(b: openArray[byte]; at: int): uint32 =
  uint32(b[at]) or (uint32(b[at + 1]) shl 8) or (uint32(b[at + 2]) shl 16) or
    (uint32(b[at + 3]) shl 24)

func le64(b: openArray[byte]; at: int): uint64 =
  for i in countdown(7, 0):
    result = (result shl 8) or uint64(b[at + i])

func fitsIn(offset, size, total: uint64): bool =
  ## ``offset + size <= total`` without overflowing.
  offset <= total and size <= total - offset

proc readAt(f: File; path: string; offset: uint64; count: int): seq[byte] =
  ## Exactly ``count`` bytes at ``offset``; the caller has already checked
  ## that they lie inside the file.
  result = newSeq[byte](count)
  if count == 0:
    return
  try:
    f.setFilePos(int64(offset))
    if f.readBytes(result, 0, count) != count:
      refuse(airUnreadable, path, "short read of " & $count & " bytes at " &
        $offset)
  except IOError as e:
    refuse(airUnreadable, path, e.msg)

func textUpToNul(bytes: openArray[byte]): string =
  ## The bytes up to the first NUL.
  for b in bytes:
    if b == 0:
      break
    result.add(char(b))

proc openForReading(path: string): File =
  if not fileExists(extendedPath(path)):
    refuse(airUnreadable, path, "no such file")
  if not open(result, extendedPath(path), fmRead):
    refuse(airUnreadable, path, "cannot open")

proc hashWholeFile(f: File; path: string;
    zeroed: openArray[(uint64, uint64)] = []): tuple[plain, withZeroes: string;
    size: uint64] =
  ## One pass over ``f`` from its start: the lower-case hex sha256 of its
  ## bytes, the same with the byte ranges ``zeroed`` (``[first, stop)``)
  ## read as zeros, and the number of bytes read.
  var plain, withZeroes: sha256
  plain.init()
  withZeroes.init()
  var buffer = newSeq[byte](1 shl 20)
  var position = 0'u64
  try:
    f.setFilePos(0)
    while true:
      let got = f.readBytes(buffer, 0, buffer.len)
      if got <= 0:
        break
      plain.update(buffer.toOpenArray(0, got - 1))
      let chunkEnd = position + uint64(got)
      for (first, stop) in zeroed:
        let a = max(first, position)
        let b = min(stop, chunkEnd)
        if a < b:
          for i in int(a - position) ..< int(b - position):
            buffer[i] = 0
      withZeroes.update(buffer.toOpenArray(0, got - 1))
      position = chunkEnd
  except IOError as e:
    refuse(airUnreadable, path, e.msg)
  result = (toLowerAscii($plain.finish()), toLowerAscii($withZeroes.finish()),
    position)
  plain.clear()
  withZeroes.clear()

proc inspectAppImage*(path, pinnedSha256, cpu: string): AppImagePayload =
  ## Vouch for the vendor AppImage at ``path`` as the arm declares it, or
  ## raise ``AppImageRefusal``. The sha256 pin is compared first, over the
  ## whole file; only then is any header parsed, through the same open file.
  ## Nothing is executed and nothing is written.
  let pin = normalizedPin(pinnedSha256, path)
  let machine = elfMachineForCpu(cpu, path)
  var f = openForReading(path)
  defer: close(f)
  let whole = hashWholeFile(f, path)
  if whole.plain != pin:
    refuse(airDigestMismatch, path, "sha256 is " & whole.plain &
      ", the pin is " & pin)
  let fileSize = whole.size
  if uint64(getFileSize(f)) != fileSize:
    refuse(airDigestMismatch, path, "the file changed while it was hashed")

  # Pinned. From here on every byte read is one the pin vouched for.
  result.path = path
  result.sha256 = whole.plain
  result.cpu = cpu
  result.fileSize = fileSize

  # ELF identification, then the AppImage marker, then class and encoding.
  if fileSize < 16'u64:
    refuse(airNotElf, path, "the file has " & $fileSize & " bytes")
  let ident = readAt(f, path, 0, 16)
  if ident[0] != 0x7f'u8 or ident[1] != byte('E') or ident[2] != byte('L') or
      ident[3] != byte('F'):
    refuse(airNotElf, path, "no ELF identification")
  if ident[8] == byte('A') and ident[9] == byte('I') and ident[10] == 1'u8:
    refuse(airTypeOne, path, "a type-1 (ISO 9660) AppImage is not supported")
  if ident[8] != byte('A') or ident[9] != byte('I') or ident[10] != 2'u8:
    refuse(airNotTypeTwo, path,
      "an ELF file without the type-2 AppImage marker AI\\x02")
  if ident[4] != 2'u8 or ident[5] != 1'u8:
    refuse(airNotElf64LittleEndian, path, "EI_CLASS " & $ident[4] &
      ", EI_DATA " & $ident[5] & "; a supported AppImage is ELF64 " &
      "little-endian")
  if fileSize < uint64(ElfHeaderSize):
    refuse(airMalformedElf, path, "shorter than an ELF64 header")
  let header = readAt(f, path, 0, ElfHeaderSize)
  result.elfMachine = le16(header, 0x12)
  if result.elfMachine != machine:
    refuse(airWrongMachine, path, "e_machine is " & $result.elfMachine &
      ", the arm declares " & cpu & " (" & $machine & ")")

  # The section header table.
  let shoff = le64(header, 0x28)
  let shentsize = le16(header, 0x3A)
  let shnum = le16(header, 0x3C)
  let shstrndx = le16(header, 0x3E)
  if shentsize != ElfSectionHeaderSize:
    refuse(airMalformedElf, path, "e_shentsize is " & $shentsize & ", not 64")
  if shnum == 0'u16:
    # Extended section numbering (the count in section 0's sh_size) is not
    # what the runtime reads either; it would compute a different payload.
    refuse(airMalformedElf, path, "e_shnum is 0")
  let tableSize = uint64(shnum) * uint64(shentsize)
  if shoff < uint64(ElfHeaderSize) or not fitsIn(shoff, tableSize, fileSize):
    refuse(airMalformedElf, path, "the section header table (" & $shnum &
      " entries at " & $shoff & ") is not inside the file")
  if shstrndx >= shnum:
    refuse(airMalformedElf, path, "e_shstrndx " & $shstrndx &
      " names no section")
  let table = readAt(f, path, shoff, int(tableSize))

  type SectionHeader = object
    name, kind: uint32
    offset, size: uint64
  var sections = newSeq[SectionHeader](int(shnum))
  for i in 0 ..< int(shnum):
    let at = i * int(shentsize)
    sections[i] = SectionHeader(name: le32(table, at), kind: le32(table, at + 4),
      offset: le64(table, at + 0x18), size: le64(table, at + 0x20))
    if sections[i].kind != ShtNobits and
        not fitsIn(sections[i].offset, sections[i].size, fileSize):
      refuse(airMalformedElf, path, "section " & $i & " (" &
        $sections[i].size & " bytes at " & $sections[i].offset &
        ") is not inside the file")

  # The payload starts where the runtime's ELF image ends, by the runtime's
  # own rule: the larger of the table's end and the last section's end.
  let tableEnd = shoff + tableSize
  let last = sections[^1]
  if not fitsIn(last.offset, last.size, fileSize):
    refuse(airMalformedElf, path, "the last section ends past the file")
  let lastEnd = last.offset + last.size
  result.payloadOffset = max(tableEnd, lastEnd)

  # Section names, and the four sections the format defines.
  let names = sections[int(shstrndx)]
  if names.kind == ShtNobits or names.size > uint64(MaxSectionNameTableSize):
    refuse(airMalformedElf, path, "the section name table is not a " &
      "readable table of at most " & $MaxSectionNameTableSize & " bytes")
  let nameTable = readAt(f, path, names.offset, int(names.size))
  proc sectionName(index: int): string =
    let start = int(sections[index].name)
    if sections[index].name >= uint32(nameTable.len):
      refuse(airMalformedElf, path, "section " & $index &
        "'s name is outside the name table")
    var stop = start
    while stop < nameTable.len and nameTable[stop] != 0:
      inc stop
    if stop == nameTable.len:
      refuse(airMalformedElf, path, "section " & $index &
        "'s name is not terminated")
    for i in start ..< stop:
      result.add(char(nameTable[i]))

  proc readSection(index: int; name: string): (AppImageSection, string) =
    let s = sections[index]
    if s.kind == ShtNobits:
      refuse(airMalformedElf, path, name & " occupies no bytes of the file")
    if s.size > uint64(MaxAppImageSectionSize):
      refuse(airMalformedElf, path, name & " has " & $s.size &
        " bytes, more than " & $MaxAppImageSectionSize)
    let bytes = readAt(f, path, s.offset, int(s.size))
    (AppImageSection(present: true, offset: s.offset, size: s.size),
      textUpToNul(bytes))

  var seen: seq[string]
  for i in 0 ..< int(shnum):
    let name = sectionName(i)
    case name
    of ".upd_info", ".sha256_sig", ".sig_key", ".digest_md5":
      if name in seen:
        refuse(airMalformedElf, path, "two sections are named " & name)
      seen.add(name)
      let (where, text) = readSection(i, name)
      case name
      of ".upd_info":
        result.updateInformationSection = where
        result.updateInformation = text
      of ".sha256_sig":
        result.signatureSection = where
        result.signature = text
      of ".sig_key":
        result.signingKeySection = where
        result.signingKey = text
      else:
        result.digestSection = where
    else:
      discard

  # The payload: a squashfs 4.0 superblock, and an image inside the file.
  if result.payloadOffset >= fileSize:
    refuse(airNoPayload, path, "the ELF image ends at " &
      $result.payloadOffset & ", the file at " & $fileSize)
  let available = fileSize - result.payloadOffset
  if available < 4'u64:
    refuse(airNotSquashfs, path, "only " & $available &
      " bytes follow the ELF image")
  let magic = le32(readAt(f, path, result.payloadOffset, 4), 0)
  if magic != SquashfsMagic:
    refuse(airNotSquashfs, path, "no squashfs magic at " &
      $result.payloadOffset)
  if available < uint64(SquashfsSuperblockSize):
    refuse(airTruncatedPayload, path, "the squashfs superblock at " &
      $result.payloadOffset & " is cut off by the end of the file")
  let sb = readAt(f, path, result.payloadOffset, SquashfsSuperblockSize)
  let inodes = le32(sb, 4)
  let blockSize = le32(sb, 12)
  let compression = le16(sb, 20)
  let blockLog = le16(sb, 22)
  let major = le16(sb, 28)
  let minor = le16(sb, 30)
  let bytesUsed = le64(sb, 40)
  let inodeTableStart = le64(sb, 64)
  let directoryTableStart = le64(sb, 72)
  if major != 4'u16 or minor != 0'u16:
    refuse(airUnsupportedSquashfs, path, "squashfs " & $major & "." &
      $minor & ", not 4.0")
  if compression < uint16(ord(low(SquashfsCompression))) or
      compression > uint16(ord(high(SquashfsCompression))):
    refuse(airUnsupportedSquashfs, path, "unknown squashfs compression id " &
      $compression)
  if blockLog < 12'u16 or blockLog > 20'u16 or
      blockSize != (1'u32 shl blockLog):
    refuse(airUnsupportedSquashfs, path, "block size " & $blockSize &
      " with block_log " & $blockLog)
  if inodes == 0'u32:
    refuse(airUnsupportedSquashfs, path, "a squashfs image with no inodes")
  if bytesUsed < uint64(SquashfsSuperblockSize) or
      not fitsIn(result.payloadOffset, bytesUsed, fileSize):
    refuse(airTruncatedPayload, path, "the squashfs image claims " &
      $bytesUsed & " bytes; " & $available & " follow the ELF image")
  if inodeTableStart >= bytesUsed or directoryTableStart >= bytesUsed:
    refuse(airUnsupportedSquashfs, path, "the squashfs inode or directory " &
      "table starts outside the image")
  result.compression = SquashfsCompression(compression)
  result.blockSize = blockSize
  result.inodeCount = inodes
  result.payloadBytesUsed = bytesUsed

proc appImageSignedMessage*(payload: AppImagePayload): string =
  ## The message an embedded signature signs: the lower-case hex SHA-256 of
  ## the whole file with the bytes of ``.sha256_sig`` and ``.sig_key`` read
  ## as zeros, which is what they were when ``appimagetool --sign`` hashed
  ## the file (``calculate_sha256_hex_digest`` in ``appimagetool_sign.c``,
  ## called before either section is written). Verifying a signature over
  ## it, against a key the package pins rather than the one in ``.sig_key``,
  ## is the caller's; this module only computes the message. For an
  ## unsigned file it equals the file's sha256.
  ##
  ## The same pass hashes the file as it is, and a file that no longer
  ## matches ``payload.sha256`` (changed since it was inspected) is refused
  ## as ``digest-mismatch``: the message is never computed over bytes the
  ## pin did not vouch for.
  var zeroed: seq[(uint64, uint64)]
  for s in [payload.signatureSection, payload.signingKeySection]:
    if s.present and s.size > 0'u64:
      zeroed.add((s.offset, s.offset + s.size))
  var f = openForReading(payload.path)
  defer: close(f)
  let whole = hashWholeFile(f, payload.path, zeroed)
  if whole.plain != payload.sha256 or whole.size != payload.fileSize:
    refuse(airDigestMismatch, payload.path, "sha256 is now " & whole.plain &
      ", it was inspected as " & payload.sha256)
  result = whole.withZeroes
