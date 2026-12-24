## `ar` archive reader: static libraries (`.a`), Rust `.rlib`s and COFF
## import/static libraries (`.lib`).
##
## The common format is `!<arch>\n` followed by members, each a 60-byte
## header and its data padded to an even offset. The dialects differ only in
## how a member's name longer than the 16-byte header field is stored:
##
## - GNU / System V (and COFF `.lib`, and Rust rlibs on Linux): the name
##   field is `/<decimal offset>` into the long-name table, a member named
##   `//`. GNU terminates each name with `/\n`, the COFF librarian with NUL.
##   Short names end with `/`. Symbol indexes are `/` (32-bit) and
##   `/SYM64/`; a COFF `.lib` carries two `/` linker members.
## - BSD (macOS `ar`, `libtool`, `llvm-ar --format=darwin`): the name field
##   is `#1/<decimal length>` and the name is the first `length` bytes of
##   the member data, NUL-padded. Symbol indexes are `__.SYMDEF`,
##   `__.SYMDEF SORTED`, `__.SYMDEF_64`.
##
## Thin archives (`!<thin>\n`) keep only headers; their members are listed
## with `external = true` and the path their name gives, relative to the
## archive's directory. `memberData` reads such a member only when its name
## stays inside that directory: an absolute name, or one whose `..`
## components climb out of it, is refused (`ArchiveMemberPathError`). A
## linker follows those names; an analyzer has no reason to, and a crafted
## thin archive would otherwise make it read any file the user can.
##
## Every structural defect raises `ValueError`: an archive whose member list
## could not be read must never be reported as an archive with no members.
## No header field reaches arithmetic unchecked: every decimal is capped
## (`parseDecimal`'s `limit`) at the bytes that remain, so a size near
## `high(int)` is refused before `dataStart + size` could overflow.

import std/[os, strutils]
from repro_core/paths import extendedPath

type
  ArchiveMemberPathError* = object of ValueError
    ## A thin archive names a member outside the archive's directory.

  ArchiveFormat* = enum
    afGnu = "gnu"
    afBsd = "bsd"
    afCoff = "coff"
    afThin = "thin"

  ArchiveMember* = object
    name*: string
    dataOffset*: int ## offset of the member's own bytes in the archive
    size*: int       ## size of the member's own bytes (BSD name excluded)
    external*: bool  ## thin archive: the bytes live in a separate file

  Archive* = object
    path*: string
    format*: ArchiveFormat
    members*: seq[ArchiveMember]
    symbolIndexes*: seq[string] ## the index members seen, by header name

const
  ArMagic* = "!<arch>\n"
  ThinMagic* = "!<thin>\n"
  HeaderSize = 60

proc isArchiveData*(data: string): bool =
  data.startsWith(ArMagic) or data.startsWith(ThinMagic)

proc isSymbolIndexName(name: string): bool =
  name == "/" or name == "/SYM64/" or name.startsWith("__.SYMDEF") or
    name == "/<ECSYMBOLS>/"

proc parseDecimal(field, what, path: string; limit: int): int =
  ## The decimal header field, refused unless it is in `0 .. limit`.
  let text = field.strip()
  if text.len == 0:
    raise newException(ValueError, "empty " & what & " in archive header: " & path)
  try:
    result = parseInt(text)
  except ValueError:
    raise newException(ValueError,
      "malformed " & what & " '" & text & "' in archive header: " & path)
  if result < 0:
    raise newException(ValueError, "negative " & what & " in archive: " & path)
  if result > limit:
    raise newException(ValueError, what & " " & $result & " exceeds the " &
      $limit & " bytes that remain in the archive: " & path)

proc longName(table: string; offset: int; path: string): string =
  if offset < 0 or offset >= table.len:
    raise newException(ValueError,
      "long-name offset " & $offset & " is outside the long-name table (" &
      $table.len & " bytes): " & path)
  var i = offset
  while i < table.len and table[i] notin {'\n', '\0'}:
    result.add table[i]
    inc i
  if result.endsWith("/"):
    result.setLen(result.len - 1)

proc parseArchive*(data: string; path = ""): Archive =
  ## The member list of an archive held in memory.
  result.path = path
  let thin = data.startsWith(ThinMagic)
  if not thin and not data.startsWith(ArMagic):
    raise newException(ValueError, "not an ar archive: " & path)
  result.format = if thin: afThin else: afGnu
  var longNames = ""
  var sawLongNameTable = false
  var linkerMembers = 0
  var bsd = false
  var pos = ArMagic.len
  while pos < data.len:
    if data.len - pos == 1 and data[pos] == '\n':
      break # a trailing pad byte
    if pos + HeaderSize > data.len:
      raise newException(ValueError,
        "truncated archive member header at " & $pos & ": " & path)
    if data[pos + 58] != '`' or data[pos + 59] != '\n':
      raise newException(ValueError,
        "bad archive member header terminator at " & $pos & ": " & path)
    let rawName = data[pos ..< pos + 16]
    let dataStart = pos + HeaderSize
    let trimmed = rawName.strip(leading = false, trailing = true)
    # Thin archives keep only their index and long-name members inline.
    let special = trimmed == "//" or isSymbolIndexName(trimmed)
    let inline = not thin or special
    # An inline member's bytes must fit in what remains: the cap is
    # `len - dataStart`, so `dataStart + size` below cannot overflow or run
    # past the end. A thin member's size describes a separate file, and its
    # size never enters arithmetic here, so only the decimal's range binds it.
    let size = parseDecimal(data[pos + 48 ..< pos + 58], "member size", path,
      if inline: data.len - dataStart else: high(int))
    var member = ArchiveMember(dataOffset: dataStart, size: size,
                               external: not inline)
    if isSymbolIndexName(trimmed):
      result.symbolIndexes.add trimmed
      if trimmed == "/":
        inc linkerMembers
      if trimmed.startsWith("__.SYMDEF"):
        bsd = true
    elif trimmed == "//":
      longNames = data[dataStart ..< dataStart + size]
      sawLongNameTable = true
    elif trimmed.startsWith("#1/"):
      bsd = true
      let nameLen = parseDecimal(trimmed[3 .. ^1], "BSD name length", path,
        data.len - dataStart)
      if nameLen > size:
        raise newException(ValueError,
          "BSD member name length " & $nameLen & " exceeds member size " &
          $size & ": " & path)
      var name = data[dataStart ..< dataStart + nameLen]
      let nul = name.find('\0')
      if nul >= 0:
        name.setLen(nul)
      member.name = name
      member.dataOffset = dataStart + nameLen
      member.size = size - nameLen
      if isSymbolIndexName(name):
        result.symbolIndexes.add name # `__.SYMDEF` under a `#1/` name
      else:
        result.members.add member
    elif trimmed.len > 1 and trimmed[0] == '/' and trimmed[1] in Digits:
      if not sawLongNameTable:
        raise newException(ValueError,
          "member name " & trimmed & " refers to a long-name table that " &
          "precedes no member: " & path)
      let offset = parseDecimal(trimmed[1 .. ^1], "long-name offset", path,
        data.len)
      member.name = longName(longNames, offset, path)
      result.members.add member
    elif trimmed == "/<HEADER>/":
      discard # COFF hybrid (ARM64X) header member: not code
    else:
      var name = trimmed
      if name.endsWith("/"):
        name.setLen(name.len - 1)
      member.name = name
      result.members.add member
    pos = if inline: dataStart + size else: dataStart
    if (pos and 1) == 1:
      inc pos
  if not thin:
    if bsd:
      result.format = afBsd
    elif linkerMembers >= 2:
      result.format = afCoff

proc readArchive*(path: string): (Archive, string) =
  ## The member list of the archive at `path`, and its bytes.
  let data = readFile(extendedPath(path))
  (parseArchive(data, path), data)

proc thinMemberPath*(archive: Archive; member: ArchiveMember): string =
  ## The file a thin archive's member names, under the archive's directory.
  ## Raises `ArchiveMemberPathError` for an absolute name (`/x`, `\\x`,
  ## `C:x`) and for one whose `..` components leave the directory.
  let name = member.name
  if name.len == 0 or isAbsolute(name) or name[0] in {'/', '\\'} or
      (name.len >= 2 and name[1] == ':'):
    raise newException(ArchiveMemberPathError, "thin-archive member name '" &
      name & "' is absolute: " & archive.path)
  var depth = 0
  for part in name.split({'/', '\\'}):
    case part
    of "", ".": discard
    of "..":
      dec depth
      if depth < 0:
        raise newException(ArchiveMemberPathError, "thin-archive member " &
          "name '" & name & "' leaves the archive's directory: " & archive.path)
    else: inc depth
  archive.path.parentDir / name

proc memberData*(archive: Archive; data: string; member: ArchiveMember): string =
  ## The member's own bytes. A thin archive's member is read from the file its
  ## name gives, under the archive's directory (`thinMemberPath`).
  if member.external:
    return readFile(extendedPath(thinMemberPath(archive, member)))
  data[member.dataOffset ..< member.dataOffset + member.size]

proc memberLabel*(archive: Archive; member: ArchiveMember): string =
  ## `archive.a(member.o)`, the form `nm` and linkers use.
  archive.path & "(" & member.name & ")"
