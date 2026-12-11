## The host key that tags each system generation envelope this host records.
##
## `repro system rollback` re-applies the profile text a generation's
## envelope embeds. Before this key, an envelope carried only a BLAKE3
## checksum, which detects damage but not where the file came from: any
## file named `generations/<id>/pointer.bin` that parsed was a generation,
## and the default rollback target was simply the newest one by the
## timestamp it stated about itself. Every envelope `repro` writes now ends
## in an HMAC-SHA256 tag under this key, and only an envelope whose tag
## verifies -- one this host recorded -- is a rollback target.
##
## The key is 32 random bytes at `<state-dir>/keys/generation.key`, created
## once, exclusively and never through a link. On POSIX the directory is
## 0700 and the file 0600, owned by the account that applies (root for the
## default state directory); a key file another account owns, or can read,
## is not used. On Windows the file is created with a protected DACL that
## grants SYSTEM and Administrators alone, so only an elevated process can
## create or read it; a process that cannot read it records nothing and
## finds no generation it recorded.

import std/[os, strutils, sysrand]
when defined(posix):
  import std/posix
else:
  import std/winlean

import nimcrypto/[hmac, sha2]

from repro_core/private_state import ensurePrivateDir
when defined(posix):
  from repro_core/private_state import writeAllFd

import ./errors

const
  GenerationKeyDirName* = "keys"
  GenerationKeyFileName* = "generation.key"
  GenerationKeySize* = 32
  GenerationTagSize* = 32

proc generationKeyPath*(stateDir: string): string =
  stateDir / GenerationKeyDirName / GenerationKeyFileName

when defined(posix):
  var KeyOpenNoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint

  proc keyFileProblem(st: Stat): string =
    ## Why a key file with these facts may not be used; "" when it may.
    if not S_ISREG(st.st_mode):
      return "it is not a regular file"
    if st.st_uid != geteuid() and st.st_uid != 0:
      return "it belongs to uid " & $st.st_uid
    if (int(st.st_mode) and 0o077) != 0:
      return "other accounts can read or change it (mode 0" &
        $(int(st.st_mode) and 0o777).toOct(3) & ")"
    if int64(st.st_size) != GenerationKeySize:
      return "it is not " & $GenerationKeySize & " bytes long"
    ""

  proc readKeyAt(path: string; problem: var string): seq[byte] =
    ## The key at `path`, or @[] with `problem` saying why not ("" when the
    ## file simply does not exist).
    problem = ""
    let fd = posix.open(path.cstring, O_RDONLY or O_CLOEXEC or KeyOpenNoFollow)
    if fd < 0:
      let err = errno
      if err != ENOENT:
        problem = "it cannot be opened: " & osErrorMsg(osLastError())
      return
    defer: discard posix.close(fd)
    var st: Stat
    if fstat(fd, st) != 0:
      problem = "it cannot be examined: " & osErrorMsg(osLastError())
      return
    problem = keyFileProblem(st)
    if problem.len > 0:
      return
    result = newSeq[byte](GenerationKeySize)
    var got = 0
    while got < GenerationKeySize:
      let n = pread(fd, addr result[got], GenerationKeySize - got, Off(got))
      if n < 0 and errno == EINTR: continue
      if n <= 0:
        problem = "it could not be read in full"
        return @[]
      got += n
else:
  const KeySddl = "O:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)"
    ## Owned by Administrators; SYSTEM and Administrators alone may open it.

  proc keyConvertSddl(sddl: WideCString; revision: uint32; sd: var pointer;
                      size: pointer): WINBOOL
    {.stdcall, dynlib: "advapi32",
      importc: "ConvertStringSecurityDescriptorToSecurityDescriptorW".}
  proc keyLocalFree(p: pointer): pointer
    {.stdcall, dynlib: "kernel32", importc: "LocalFree".}

  proc readKeyAt(path: string; problem: var string): seq[byte] =
    problem = ""
    if not fileExists(path):
      return
    try:
      let raw = readFile(path)
      if raw.len != GenerationKeySize:
        problem = "it is not " & $GenerationKeySize & " bytes long"
        return
      result = newSeq[byte](raw.len)
      for i, ch in raw: result[i] = byte(ord(ch))
    except IOError, OSError:
      problem = "it cannot be read by this process: " &
        getCurrentExceptionMsg()

proc readGenerationKey*(stateDir: string): seq[byte] =
  ## The host's generation key, or @[] when there is none this process may
  ## use (absent, unreadable, or failing the checks in the module header).
  ## Envelopes then read as not recorded by this host.
  var problem: string
  readKeyAt(generationKeyPath(stateDir), problem)

proc createKeyFile(path: string; key: openArray[byte]): bool =
  ## Create the key file exclusively; false when one already exists.
  when defined(posix):
    let fd = posix.open(path.cstring, O_WRONLY or O_CREAT or O_EXCL or
      O_CLOEXEC or KeyOpenNoFollow, Mode(0o600))
    if fd < 0:
      if errno == EEXIST: return false
      raiseOSError(osLastError(), "create " & path)
    try:
      if fchmod(fd, Mode(0o600)) != 0:
        raiseOSError(osLastError(), "fchmod 0600 " & path)
      var s = newString(key.len)
      for i, b in key: s[i] = char(b)
      writeAllFd(fd, s, path)
      if fsync(fd) != 0:
        raiseOSError(osLastError(), "fsync " & path)
    finally:
      discard posix.close(fd)
    true
  else:
    var sd: pointer
    if keyConvertSddl(newWideCString(KeySddl), 1, sd, nil) == 0:
      raiseOSError(osLastError(), "access control list for " & path)
    defer: discard keyLocalFree(sd)
    var sa = SECURITY_ATTRIBUTES(nLength: int32(sizeof(SECURITY_ATTRIBUTES)),
      lpSecurityDescriptor: sd, bInheritHandle: 0)
    # CREATE_NEW and FILE_FLAG_OPEN_REPARSE_POINT: nothing at the path is
    # opened or followed, a link included.
    let h = createFileW(newWideCString(path), GENERIC_WRITE, 0, addr sa,
      CREATE_NEW, FILE_ATTRIBUTE_NORMAL or 0x0020_0000'i32, 0)
    if h == INVALID_HANDLE_VALUE:
      if osLastError().int32 == 80'i32:        # ERROR_FILE_EXISTS
        return false
      raiseOSError(osLastError(), "create " & path &
        " (only an elevated process can create the generation key)")
    defer: discard closeHandle(h)
    var written: int32
    if writeFile(h, unsafeAddr key[0], int32(key.len), addr written, nil) == 0 or
        written != int32(key.len):
      raiseOSError(osLastError(), "write " & path)
    true

proc loadOrCreateGenerationKey*(stateDir: string): seq[byte] =
  ## The host's generation key, created on first use. Raises
  ## `ESystemStateDirInvalid` when a key file exists that may not be used:
  ## an envelope tagged with a key another account knows would prove
  ## nothing.
  let path = generationKeyPath(stateDir)
  ensurePrivateDir(stateDir)
  ensurePrivateDir(parentDir(path))
  for attempt in 0 ..< 2:
    var problem: string
    result = readKeyAt(path, problem)
    if result.len == GenerationKeySize:
      return
    if problem.len > 0:
      raiseSystemStateDirInvalid("refusing to record a generation with the " &
        "generation key " & path & ": " & problem & "; move it aside if it " &
        "is not this host's own (the generations it tagged then stop being " &
        "rollback targets)")
    let fresh = urandom(GenerationKeySize)
    if createKeyFile(path, fresh):
      return fresh
  raiseSystemStateDirInvalid("cannot create the generation key " & path)

proc generationTag*(key, message: openArray[byte]): array[GenerationTagSize, byte] =
  ## HMAC-SHA256 of `message` under `key`.
  var ctx: HMAC[sha256]
  ctx.init(key)
  ctx.update(message)
  let digest = ctx.finish()
  for i in 0 ..< GenerationTagSize:
    result[i] = digest.data[i]

proc tagsEqual*(a, b: openArray[byte]): bool =
  ## Constant-time comparison of two tags.
  if a.len != b.len:
    return false
  var acc = 0'u8
  for i in 0 ..< a.len:
    acc = acc or (a[i] xor b[i])
  acc == 0
