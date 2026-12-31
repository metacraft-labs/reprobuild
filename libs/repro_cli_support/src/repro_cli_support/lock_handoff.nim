## ``reprobuild.lock-handoff.v1`` — the file a verify-only pre-push check
## writes instead of publishing, and the non-evaluating publisher reads
## (Unified-Locking-And-Hooks.md §18.3, §18.4).
##
## The file is UNTRUSTED INPUT to its reader: the process that wrote it may
## have run hostile code. Everything here is data handling only:
##
##   - a strict JSON reader (valid UTF-8, no duplicate key, no unknown key,
##     exact types) and the schema rules of §18.3;
##   - the binding of each record's TOML to its path (data only, no code);
##   - the writer: ``O_CREAT|O_EXCL|O_NOFOLLOW``, mode 0640, fsynced, never
##     over an existing path, never into a world-writable directory without
##     the sticky bit;
##   - the one-descriptor reader: ``O_RDONLY|O_NOFOLLOW|O_NONBLOCK``, then
##     every check on that same descriptor (``fstat``) before a byte is read,
##     and at most the limit plus one byte read.
##
## Nothing in this module reads a path twice: a check and the read it guards
## always use the same open descriptor.

import std/[json, parsejson, streams, strutils, posix, os, sets, options]
from std/unicode import validateUtf8
import nimcrypto/sha2
import repro_workspace_manifests/types
import repro_workspace_manifests/reader
import repro_workspace_manifests/lock_paths

const
  HandoffSchemaV1* = "reprobuild.lock-handoff.v1"
  HandoffMaxBytes* = 1024 * 1024
  HandoffMaxRecords* = 64
  HandoffMaxRecordBytes* = 256 * 1024
  HandoffProducerTool* = "repro"
  HandoffProducerMode* = "verify-only"

var
  ONoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
  ODirectory {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint

type
  HandoffError* = object of CatchableError
    ## A refusal: the file or its content is wrong. Never retried.

  HandoffPushed* = object
    refName*: string
    oldSha*: string
    newSha*: string

  HandoffRecord* = object
    path*: string
    sha256*: string
    content*: string

  HandoffProducer* = object
    tool*: string
    revision*: string
    mode*: string

  LockHandoff* = object
    repo*: string
    remoteUrl*: string
    pushed*: seq[HandoffPushed]
    records*: seq[HandoffRecord]
    producer*: HandoffProducer

  RecordPin* = object
    ## One ``[[repo]]`` entry of a record: a pin the record makes.
    name*: string
    path*: string
    remote*: string
    revision*: string

  RecordBinding* = object
    ## What a record's TOML says about itself, checked against its path.
    project*: string
    repoName*: string
    revision*: string
    ownRemote*: string      ## the record's own entry's ``remote`` (identity)
    pins*: seq[RecordPin]   ## every entry other than the record's own repo

proc refuse(msg: string) {.noreturn.} =
  raise newException(HandoffError, msg)

# ---- small predicates -------------------------------------------------------

proc isLowerHex(s: string): bool =
  if s.len == 0: return false
  for c in s:
    if c notin {'0'..'9', 'a'..'f'}: return false
  true

proc isSha1Hex*(s: string): bool =
  ## Exactly 40 lower-case hex digits: the only object name a lock record's
  ## pin carries today.
  s.len == 40 and isLowerHex(s)

proc isFullSha*(s: string): bool =
  ## A full git object id as §18 takes it: 40 lower-case hex digits (SHA-1).
  ## A SHA-256 name (64 digits) is refused everywhere, in record paths and
  ## pins alike: a SHA-256 repository fails closed until both admit it.
  isSha1Hex(s)

proc sha256Hex*(data: string): string =
  ($sha256.digest(data)).toLowerAscii()

const handoffSegmentChars = {'A'..'Z', 'a'..'z', '0'..'9', '.', '_', '-'}

proc handoffPathDiagnostic*(path: string): string =
  ## "" when ``path`` matches §18.3's record path rule:
  ## ``^locks/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*/<sha>\.toml$``
  ## with no ``..`` component. It must also be a canonical RA-32 record path
  ## (exactly ``locks/<project>/<repo>/<sha>.toml``), which every store
  ## reader requires; the stricter rule refuses no record a store accepts.
  if path.len == 0: return "empty record path"
  if path[0] == '/': return "absolute record path: " & path
  let parts = path.split('/')
  if parts.len < 4 or parts[0] != "locks":
    return "record path is not locks/<project>/<repo>/<sha>.toml: " & path
  for i in 1 ..< parts.len:
    let seg = parts[i]
    if seg.len == 0: return "empty component in record path: " & path
    if seg == ".." or seg == ".":
      return "'" & seg & "' component in record path: " & path
    for c in seg:
      if c notin handoffSegmentChars:
        return "bad character in record path: " & path
  let leaf = parts[^1]
  if not leaf.endsWith(".toml"):
    return "record path does not end in .toml: " & path
  let stem = leaf[0 ..< leaf.len - ".toml".len]
  if not isFullSha(stem):
    return "record path does not end in a full lower-case sha: " & path
  let parsed = parseLockRecordRelPath(path)
  if not parsed.ok:
    return parsed.diagnostic
  ""

proc recordDirectory*(path: string): string =
  ## ``locks/<project>/<repo>/`` of a valid record path.
  path[0 .. path.rfind('/')]

# ---- strict JSON ------------------------------------------------------------

proc strictParse(p: var JsonParser; depth: int): JsonNode =
  if depth > 8: refuse("handoff JSON nests too deeply")
  case p.tok
  of tkCurlyLe:
    result = newJObject()
    var seen = initHashSet[string]()
    discard p.getTok()
    if p.tok == tkCurlyRi:
      discard p.getTok()
      return
    while true:
      if p.tok != tkString:
        refuse("handoff JSON object key expected at line " & $p.getLine())
      let key = p.a
      if key in seen:
        refuse("handoff JSON has a duplicate key '" & key & "'")
      seen.incl(key)
      discard p.getTok()
      if p.tok != tkColon:
        refuse("handoff JSON ':' expected at line " & $p.getLine())
      discard p.getTok()
      result[key] = strictParse(p, depth + 1)
      if p.tok == tkComma:
        discard p.getTok()
        continue
      if p.tok == tkCurlyRi:
        discard p.getTok()
        return
      refuse("handoff JSON ',' or '}' expected at line " & $p.getLine())
  of tkBracketLe:
    result = newJArray()
    discard p.getTok()
    if p.tok == tkBracketRi:
      discard p.getTok()
      return
    while true:
      result.add(strictParse(p, depth + 1))
      if p.tok == tkComma:
        discard p.getTok()
        continue
      if p.tok == tkBracketRi:
        discard p.getTok()
        return
      refuse("handoff JSON ',' or ']' expected at line " & $p.getLine())
  of tkString:
    result = newJString(p.a)
    discard p.getTok()
  of tkError:
    refuse("handoff JSON is malformed at line " & $p.getLine())
  else:
    refuse("handoff JSON holds a value that is not a string, object or " &
      "array at line " & $p.getLine())

proc parseStrictJson*(text: string): JsonNode =
  ## Parse ``text`` as JSON, refusing invalid UTF-8, a duplicate key at any
  ## level, and any scalar other than a string (the schema has no other).
  if validateUtf8(text) != -1:
    refuse("handoff file is not valid UTF-8")
  var p: JsonParser
  p.open(newStringStream(text), "handoff")
  try:
    discard p.getTok()
    result = strictParse(p, 0)
    if p.tok != tkEof:
      refuse("handoff JSON has trailing content")
  finally:
    p.close()

# ---- schema -----------------------------------------------------------------

proc requireKeys(node: JsonNode; where: string; keys: openArray[string]) =
  if node.kind != JObject: refuse(where & " is not a JSON object")
  var allowed = initHashSet[string]()
  for k in keys: allowed.incl(k)
  for k, _ in node.pairs:
    if k notin allowed: refuse("unknown key '" & k & "' in " & where)
  for k in keys:
    if not node.hasKey(k): refuse("missing key '" & k & "' in " & where)

proc getS(node: JsonNode; key, where: string): string =
  let v = node[key]
  if v.kind != JString: refuse(where & "." & key & " is not a string")
  v.getStr()

proc decodeHandoff*(text: string): LockHandoff =
  ## Decode and check every §18.3 rule that needs no outside knowledge.
  ## Raises ``HandoffError`` on the first violation.
  if text.len > HandoffMaxBytes:
    refuse("handoff file is larger than " & $HandoffMaxBytes & " bytes")
  let root = parseStrictJson(text)
  requireKeys(root, "the handoff",
    ["schema", "repo", "remote_url", "pushed", "records", "producer"])
  if root.getS("schema", "handoff") != HandoffSchemaV1:
    refuse("handoff schema is not " & HandoffSchemaV1)
  result.repo = root.getS("repo", "handoff")
  result.remoteUrl = root.getS("remote_url", "handoff")
  if result.repo.len == 0: refuse("handoff repo is empty")
  if result.remoteUrl.len == 0: refuse("handoff remote_url is empty")

  let pushed = root["pushed"]
  if pushed.kind != JArray: refuse("handoff pushed is not an array")
  if pushed.len == 0: refuse("handoff pushed is empty")
  for i, u in pushed.elems:
    let where = "pushed[" & $i & "]"
    requireKeys(u, where, ["ref", "old", "new"])
    let upd = HandoffPushed(refName: u.getS("ref", where),
      oldSha: u.getS("old", where), newSha: u.getS("new", where))
    if not upd.refName.startsWith("refs/"):
      refuse(where & ".ref is not a full ref name")
    if not isFullSha(upd.oldSha): refuse(where & ".old is not a full sha")
    if not isFullSha(upd.newSha): refuse(where & ".new is not a full sha")
    result.pushed.add(upd)

  let records = root["records"]
  if records.kind != JArray: refuse("handoff records is not an array")
  if records.len == 0: refuse("handoff has no records")
  if records.len > HandoffMaxRecords:
    refuse("handoff has " & $records.len & " records, more than " &
      $HandoffMaxRecords)
  var paths = initHashSet[string]()
  var dir = ""
  for i, r in records.elems:
    let where = "records[" & $i & "]"
    requireKeys(r, where, ["path", "sha256", "content"])
    let rec = HandoffRecord(path: r.getS("path", where),
      sha256: r.getS("sha256", where), content: r.getS("content", where))
    let diag = handoffPathDiagnostic(rec.path)
    if diag.len > 0: refuse(where & ": " & diag)
    if rec.path in paths: refuse(where & ": duplicate record path " & rec.path)
    paths.incl(rec.path)
    if dir.len == 0: dir = recordDirectory(rec.path)
    elif recordDirectory(rec.path) != dir:
      refuse(where & ": record " & rec.path & " is outside the pushed " &
        "repo's directory " & dir)
    if rec.content.len > HandoffMaxRecordBytes:
      refuse(where & ": record content is larger than " &
        $HandoffMaxRecordBytes & " bytes")
    if rec.sha256.len != 64 or not isLowerHex(rec.sha256):
      refuse(where & ".sha256 is not 64 lower-case hex digits")
    if sha256Hex(rec.content) != rec.sha256:
      refuse(where & ": sha256 does not match the content of " & rec.path)
    result.records.add(rec)

  let prod = root["producer"]
  requireKeys(prod, "producer", ["tool", "revision", "mode"])
  result.producer = HandoffProducer(tool: prod.getS("tool", "producer"),
    revision: prod.getS("revision", "producer"),
    mode: prod.getS("mode", "producer"))
  if result.producer.tool != HandoffProducerTool:
    refuse("producer.tool is not '" & HandoffProducerTool & "'")
  if result.producer.mode != HandoffProducerMode:
    refuse("producer.mode is not '" & HandoffProducerMode & "'")

proc encodeHandoff*(h: LockHandoff): string =
  ## The writer's canonical rendering. It is decoded again before it is
  ## written, so the writer enforces exactly the rules the reader does.
  var pushed = newJArray()
  for u in h.pushed:
    pushed.add(%*{"ref": u.refName, "old": u.oldSha, "new": u.newSha})
  var records = newJArray()
  for r in h.records:
    records.add(%*{"path": r.path, "sha256": r.sha256, "content": r.content})
  let root = %*{
    "schema": HandoffSchemaV1,
    "repo": h.repo,
    "remote_url": h.remoteUrl,
    "pushed": pushed,
    "records": records,
    "producer": {"tool": h.producer.tool, "revision": h.producer.revision,
                 "mode": h.producer.mode}}
  result = pretty(root) & "\n"

proc newHandoffRecord*(path, content: string): HandoffRecord =
  HandoffRecord(path: path, sha256: sha256Hex(content), content: content)

# ---- record TOML binding (data only) ----------------------------------------

proc bindRecord*(rec: HandoffRecord): RecordBinding =
  ## Parse the record's TOML (data only, strict schema) and check that it
  ## names the repo and revision its path names. Every other entry is a pin.
  let parsed = parseLockRecordRelPath(rec.path)
  if not parsed.ok: refuse(parsed.diagnostic)
  var lock: Lock
  try:
    lock = readLockFromContent(rec.content, rec.path)
  except CatchableError as e:
    refuse("record " & rec.path & " is not a lock record: " & e.msg)
  except Defect as e:
    refuse("record " & rec.path & " is not a lock record: " & e.msg)
  if lock.lock.project != parsed.project:
    refuse("record " & rec.path & " names project '" & lock.lock.project &
      "', not the project its path names")
  result.project = parsed.project
  result.repoName = parsed.repo
  var own = 0
  for entry in lock.repo:
    if entry.name == parsed.repo:
      inc own
      if entry.revision != parsed.sha:
        refuse("record " & rec.path & " names revision " & entry.revision &
          " for " & parsed.repo & ", not the revision its path names")
      result.revision = entry.revision
      result.ownRemote = entry.remote
    else:
      result.pins.add(RecordPin(name: entry.name, path: entry.path,
        remote: entry.remote, revision: entry.revision))
  if own != 1:
    refuse("record " & rec.path & " has " & $own & " entries for repo '" &
      parsed.repo & "' (exactly one is required)")
  for pin in result.pins:
    if not isSha1Hex(pin.revision):
      refuse("record " & rec.path & " pins " & pin.name &
        " at a revision that is not a full lower-case sha")

# ---- the writer ----------------------------------------------------------------

proc writeHandoffFile*(path: string; h: LockHandoff) =
  ## Write the handoff at ``path``: never over anything (``O_EXCL``), never
  ## through a link (``O_NOFOLLOW``), mode 0640 whatever the umask, fsynced.
  ## Refuses when the directory is world-writable without the sticky bit.
  ## On any failure the partial file is removed and ``HandoffError`` raised.
  let text = encodeHandoff(h)
  discard decodeHandoff(text)    # the writer enforces the reader's rules
  if text.len > HandoffMaxBytes:
    refuse("handoff would be larger than " & $HandoffMaxBytes & " bytes")
  if not path.isAbsolute: refuse("handoff path is not absolute: " & path)
  let dir = path.parentDir
  var dst: Stat
  if lstat(dir.cstring, dst) != 0:
    refuse("handoff directory " & dir & ": " & $strerror(errno))
  if not S_ISDIR(dst.st_mode):
    refuse("handoff directory " & dir & " is not a directory")
  if (dst.st_mode.cint and S_IWOTH.cint) != 0 and
      (dst.st_mode.cint and S_ISVTX.cint) == 0:
    refuse("handoff directory " & dir &
      " is world-writable without the sticky bit")
  let fd = posix.open(path.cstring,
    O_WRONLY or O_CREAT or O_EXCL or ONoFollow or O_CLOEXEC, 0o640.Mode)
  if fd < 0:
    refuse("cannot create handoff " & path & ": " & $strerror(errno))
  var ok = false
  try:
    if fchmod(fd, 0o640.Mode) != 0:
      refuse("cannot set mode 0640 on " & path & ": " & $strerror(errno))
    var off = 0
    while off < text.len:
      let n = posix.write(fd, unsafeAddr text[off], text.len - off)
      if n < 0:
        if errno == EINTR: continue
        refuse("cannot write handoff " & path & ": " & $strerror(errno))
      off += n
    if fsync(fd) != 0:
      refuse("cannot fsync handoff " & path & ": " & $strerror(errno))
    ok = true
  finally:
    discard posix.close(fd)
    if not ok: discard posix.unlink(path.cstring)
  let dfd = posix.open(dir.cstring, O_RDONLY or ODirectory or O_CLOEXEC)
  if dfd >= 0:
    discard fsync(dfd)
    discard posix.close(dfd)

proc removePartialHandoff*(path: string) =
  ## A refusing check leaves no handoff: remove what it may have written.
  ## Only a regular file is removed; nothing is followed.
  var st: Stat
  if path.len > 0 and lstat(path.cstring, st) == 0 and S_ISREG(st.st_mode):
    discard posix.unlink(path.cstring)

# ---- the one-descriptor reader ---------------------------------------------

type
  HandoffFileExpectation* = object
    uid*: Uid
    gid*: Gid
    mode*: int        ## permission bits, e.g. 0o600
    limit*: int       ## bytes; HandoffMaxBytes by default

proc parseFileMode*(text: string): int =
  ## ``0600`` / ``600`` / ``0o600`` as octal permission bits.
  var t = text
  if t.startsWith("0o"): t = t[2 .. ^1]
  if t.len == 0 or t.len > 4: refuse("bad --file-mode '" & text & "'")
  for c in t:
    if c notin {'0'..'7'}: refuse("bad --file-mode '" & text & "'")
  result = parseOctInt(t)
  if (result and 0o7000) != 0:
    refuse("--file-mode '" & text & "' has setuid, setgid or sticky bits")

proc lookupUid*(name: string): Uid =
  let pw = getpwnam(name.cstring)
  if pw == nil: refuse("unknown --file-owner '" & name & "'")
  pw.pw_uid

proc lookupGid*(name: string): Gid =
  let gr = getgrnam(name.cstring)
  if gr == nil: refuse("unknown --file-group '" & name & "'")
  gr.gr_gid

proc readBoundedFd*(fd: cint; limit: int; label: string): string =
  ## Read at most ``limit + 1`` bytes from ``fd``. Reaching ``limit + 1``
  ## refuses: the file grew past the limit after it was checked.
  result = newString(limit + 1)
  var got = 0
  while got < limit + 1:
    let n = posix.read(fd, addr result[got], limit + 1 - got)
    if n < 0:
      if errno == EINTR: continue
      refuse("cannot read handoff " & label & ": " & $strerror(errno))
    if n == 0: break
    got += n
  if got > limit:
    refuse("handoff " & label & " grew past " & $limit & " bytes while " &
      "it was read")
  result.setLen(got)

proc readHandoffBytes*(path: string; want: HandoffFileExpectation): string =
  ## Open ``path`` once with ``O_RDONLY|O_NOFOLLOW|O_NONBLOCK`` (a FIFO cannot
  ## hang it, a link is never followed), check on THAT descriptor that it is
  ## a regular file with the expected owner, group and mode, one link and a
  ## size within the limit, then read at most limit + 1 bytes from it. A file
  ## that reaches limit + 1 (one that grew while it was read) is refused.
  let limit = if want.limit > 0: want.limit else: HandoffMaxBytes
  let fd = posix.open(path.cstring,
    O_RDONLY or ONoFollow or O_NONBLOCK or O_CLOEXEC or O_NOCTTY)
  if fd < 0:
    let e = errno
    if e == ELOOP:
      refuse("handoff " & path & " is a symbolic link")
    refuse("cannot open handoff " & path & ": " & $strerror(e))
  try:
    var st: Stat
    if fstat(fd, st) != 0:
      refuse("cannot fstat handoff " & path & ": " & $strerror(errno))
    if not S_ISREG(st.st_mode):
      refuse("handoff " & path & " is not a regular file")
    if st.st_uid != want.uid:
      refuse("handoff " & path & " has owner uid " & $st.st_uid &
        ", not " & $want.uid)
    if st.st_gid != want.gid:
      refuse("handoff " & path & " has group gid " & $st.st_gid &
        ", not " & $want.gid)
    let perm = st.st_mode.int and 0o7777
    if (perm and 0o004) != 0:
      refuse("handoff " & path & " is world-readable")
    if perm != want.mode:
      refuse("handoff " & path & " has mode " & toOct(perm, 4) &
        ", not " & toOct(want.mode, 4))
    if st.st_nlink != 1:
      refuse("handoff " & path & " has " & $st.st_nlink &
        " links (exactly one is required)")
    if st.st_size.int > limit:
      refuse("handoff " & path & " is larger than " & $limit & " bytes")
    result = readBoundedFd(fd, limit, path)
  finally:
    discard posix.close(fd)

# ---- remote URL comparison ----------------------------------------------------

proc gitUrlMatchNormalize*(url: string): string =
  ## Normalise ``url`` the way git normalises URLs for ``url.<base>``
  ## matching (``url_normalize``): lower-case scheme and host, the default
  ## port dropped, ``%XX`` escapes upper-cased and unreserved ones decoded,
  ## ``.`` and ``..`` path segments resolved, an empty path made ``/``.
  ## Userinfo, path case, query and fragment are kept. A string that is not
  ## a ``scheme://`` URL (an scp-style or local path) is returned unchanged,
  ## as git leaves it unmatched.
  let sep = url.find("://")
  if sep <= 0: return url
  let scheme = url[0 ..< sep].toLowerAscii()
  for c in scheme:
    if c notin {'a'..'z', '0'..'9', '+', '-', '.'}: return url
  var rest = url[sep + 3 .. ^1]
  var pathStart = rest.len
  for i, c in rest:
    if c in {'/', '?', '#'}:
      pathStart = i
      break
  var authority = rest[0 ..< pathStart]
  var tail = rest[pathStart .. ^1]
  var userinfo = ""
  let at = authority.rfind('@')
  if at >= 0:
    userinfo = authority[0 .. at]
    authority = authority[at + 1 .. ^1]
  var host = authority
  var port = ""
  if not authority.startsWith("["):
    let colon = authority.rfind(':')
    if colon >= 0:
      host = authority[0 ..< colon]
      port = authority[colon + 1 .. ^1]
  else:
    let close = authority.find(']')
    if close >= 0 and close + 1 < authority.len and authority[close + 1] == ':':
      host = authority[0 .. close]
      port = authority[close + 2 .. ^1]
  host = host.toLowerAscii()
  if (scheme == "https" and port == "443") or (scheme == "http" and
      port == "80") or (scheme == "ssh" and port == "22") or
      (scheme == "git" and port == "9418") or port.len == 0:
    port = ""
  var path = tail
  var suffix = ""
  for i, c in tail:
    if c in {'?', '#'}:
      path = tail[0 ..< i]
      suffix = tail[i .. ^1]
      break
  # percent-escapes: upper-case hex, decode unreserved characters
  var decoded = ""
  var i = 0
  while i < path.len:
    if path[i] == '%' and i + 2 <= path.high and
        path[i + 1] in HexDigits and path[i + 2] in HexDigits:
      let ch = char(parseHexInt(path[i + 1 .. i + 2]))
      if ch in {'A'..'Z', 'a'..'z', '0'..'9', '-', '.', '_', '~'}:
        decoded.add(ch)
      else:
        decoded.add('%' & path[i + 1 .. i + 2].toUpperAscii())
      i += 3
    else:
      decoded.add(path[i])
      inc i
  var segs: seq[string]
  let parts = decoded.split('/')
  for j, s in parts:
    if j == 0 and s.len == 0: continue
    if s == ".":
      if j == parts.high: segs.add("")
      continue
    if s == "..":
      if segs.len > 0: discard segs.pop()
      if j == parts.high: segs.add("")
      continue
    segs.add(s)
  let normPath = "/" & segs.join("/")
  scheme & "://" & userinfo & host & (if port.len > 0: ":" & port else: "") &
    normPath & suffix

proc sameRemoteUrl*(a, b: string): bool =
  gitUrlMatchNormalize(a) == gitUrlMatchNormalize(b)

# ---- path probes for callers that keep std/posix out of their namespace -------

type PathProbe* = object
  exists*: bool        ## lstat succeeded
  missing*: bool       ## lstat failed with ENOENT (and only then)
  isRegular*: bool     ## a regular file (never a link: lstat)
  errText*: string     ## strerror of any other failure

proc probePath*(path: string): PathProbe =
  var st: Stat
  if lstat(path.cstring, st) == 0:
    return PathProbe(exists: true, isRegular: S_ISREG(st.st_mode))
  let e = errno
  if e == ENOENT: return PathProbe(missing: true)
  PathProbe(errText: $strerror(e))

# ---- the gate host's runner file (root-owned) ------------------------------------

const
  GateRunnerPath* = "/etc/reprobuild/gate-runner.toml"
    ## Compiled in. Nothing a workspace, a user or the environment says can
    ## move it (Unified-Locking-And-Hooks.md §18.2).
  GateRunnerSchemaV1* = "reprobuild.gate-runner.v1"
  GateRunnerMaxBytes = 16 * 1024

type
  GateRunner* = object
    present*: bool          ## false: this host runs no gate user (ENOENT)
    gateUid*: Uid
    exchangeRoot*: string
    ownerUid*: Uid          ## the owner its directories must have: root

proc requireRootOwnedDir(path: string; ownerUid: Uid) =
  ## ``path`` and every directory above it: a real directory (never a link),
  ## owned by root, writable by neither group nor others.
  var cur = path
  while true:
    var st: Stat
    if lstat(cur.cstring, st) != 0:
      refuse("cannot check " & cur & ": " & $strerror(errno))
    if not S_ISDIR(st.st_mode):
      refuse(cur & " is not a directory")
    if st.st_uid != ownerUid and st.st_uid != 0.Uid:
      refuse(cur & " is not owned by root")
    if (st.st_mode.int and 0o022) != 0:
      refuse(cur & " is writable by its group or by others")
    if cur == "/": break
    cur = cur.parentDir
    if cur.len == 0: cur = "/"

proc parseGateRunner(text, path: string): GateRunner =
  ## Strict: exactly ``schema``, ``gate_uid`` and ``exchange_root``, each
  ## once; comments and blank lines; anything else refuses.
  if validateUtf8(text) != -1: refuse(path & " is not valid UTF-8")
  var seen = initHashSet[string]()
  var schema = ""
  for raw in text.splitLines():
    let line = raw.strip()
    if line.len == 0 or line.startsWith("#"): continue
    let eq = line.find('=')
    if eq <= 0: refuse(path & ": not a key = value line: " & line)
    let key = line[0 ..< eq].strip()
    var value = line[eq + 1 .. ^1].strip()
    let hash = value.find(" #")
    if hash >= 0 and not value.startsWith("\""): value = value[0 ..< hash].strip()
    if key in seen: refuse(path & ": duplicate key " & key)
    seen.incl(key)
    proc quoted(v: string): string =
      var v2 = v
      let close = v2.rfind('"')
      if not v2.startsWith("\"") or close <= 0:
        refuse(path & ": " & key & " is not a string")
      let tail = v2[close + 1 .. ^1].strip()
      if tail.len > 0 and not tail.startsWith("#"):
        refuse(path & ": trailing content after " & key)
      v2 = v2[1 ..< close]
      if '\\' in v2 or '"' in v2: refuse(path & ": " & key & " has escapes")
      v2
    case key
    of "schema": schema = quoted(value)
    of "gate_uid":
      if value.len == 0 or value.len > 10: refuse(path & ": bad gate_uid")
      for c in value:
        if c notin {'0'..'9'}: refuse(path & ": bad gate_uid")
      let n = parseBiggestInt(value)
      if n <= 0 or n > high(int32): refuse(path & ": bad gate_uid")
      result.gateUid = n.Uid
    of "exchange_root": result.exchangeRoot = quoted(value)
    else: refuse(path & ": unknown key " & key)
  for k in ["schema", "gate_uid", "exchange_root"]:
    if k notin seen: refuse(path & ": missing key " & k)
  if schema != GateRunnerSchemaV1:
    refuse(path & ": schema is not " & GateRunnerSchemaV1)
  let root = result.exchangeRoot
  if not root.isAbsolute or root.endsWith("/") or "//" in root:
    refuse(path & ": exchange_root is not a normal absolute path")
  for seg in root.split('/'):
    if seg == "." or seg == "..": refuse(path & ": exchange_root has " & seg)
  result.present = true

proc loadGateRunnerAt*(path: string; ownerUid = 0.Uid): GateRunner =
  ## ``ownerUid`` is root in every caller but the module's own unit test,
  ## which cannot create root-owned files.
  ## Only ENOENT (on the file or a directory above it) means "no gate user
  ## on this host". Any other failure refuses: a misdeploy never turns the
  ## gate's checks off.
  var st: Stat
  if lstat(path.cstring, st) != 0:
    let e = errno
    if e == ENOENT: return GateRunner(present: false)
    refuse("cannot read " & path & ": " & $strerror(e))
  requireRootOwnedDir(path.parentDir, ownerUid)
  let fd = posix.open(path.cstring,
    O_RDONLY or ONoFollow or O_NONBLOCK or O_CLOEXEC or O_NOCTTY)
  if fd < 0: refuse("cannot open " & path & ": " & $strerror(errno))
  var text = ""
  try:
    var fst: Stat
    if fstat(fd, fst) != 0: refuse("cannot fstat " & path)
    if not S_ISREG(fst.st_mode): refuse(path & " is not a regular file")
    if fst.st_uid != ownerUid: refuse(path & " is not owned by root")
    if (fst.st_mode.int and 0o022) != 0:
      refuse(path & " is writable by its group or by others")
    if fst.st_nlink != 1: refuse(path & " has more than one link")
    text = readBoundedFd(fd, GateRunnerMaxBytes, path)
  finally:
    discard posix.close(fd)
  result = parseGateRunner(text, path)
  result.ownerUid = ownerUid

proc loadGateRunner*(): GateRunner = loadGateRunnerAt(GateRunnerPath)

const HandoffSubdir* = "handoff"

proc isAttemptId*(s: string): bool =
  ## ``^[0-9a-f]{40}-[0-9a-f]{32}$``
  if s.len != 73 or s[40] != '-': return false
  for i, c in s:
    if i == 40: continue
    if c notin {'0'..'9', 'a'..'f'}: return false
  true

proc requireNoSymlinkComponent(path: string) =
  ## Every existing component of ``path`` (and the directories above it) is
  ## a real directory, never a symbolic link.
  var cur = path
  while cur.len > 0 and cur != "/":
    var st: Stat
    if lstat(cur.cstring, st) == 0 and S_ISLNK(st.st_mode):
      refuse("handoff path component " & cur & " is a symbolic link")
    cur = cur.parentDir

proc checkHandoffPath*(path: string; runner: GateRunner) =
  ## §18.2 "repro checks the path it is given". Raises ``HandoffError``.
  if path.len == 0: refuse("--verify-only has an empty value")
  if not path.isAbsolute: refuse("the handoff path is not absolute: " & path)
  for seg in path.split('/')[1 .. ^1]:
    if seg.len == 0 or seg == "." or seg == "..":
      refuse("the handoff path is not normal: " & path)
  requireNoSymlinkComponent(path.parentDir)
  var st: Stat
  if lstat(path.cstring, st) == 0:
    refuse("the handoff path already exists: " & path)
  if errno != ENOENT:
    refuse("cannot check the handoff path " & path & ": " & $strerror(errno))
  if runner.present:
    # <exchange_root>/handoff/<attempt id>.json, agreed with the queue spec.
    let handoffDir = runner.exchangeRoot / HandoffSubdir
    if path.parentDir != handoffDir:
      refuse("the handoff path " & path & " is not directly in " & handoffDir)
    let name = path.extractFilename
    if not (name.endsWith(".json") and
        isAttemptId(name[0 ..< name.len - ".json".len])):
      refuse("the handoff file name " & name & " is not an attempt id " &
        "followed by .json")
    requireRootOwnedDir(runner.exchangeRoot, runner.ownerUid)
    var hst: Stat
    if lstat(handoffDir.cstring, hst) != 0:
      refuse("cannot check " & handoffDir & ": " & $strerror(errno))
    if not S_ISDIR(hst.st_mode):
      refuse(handoffDir & " is not a directory")
    if hst.st_uid != runner.gateUid:
      refuse(handoffDir & " is not owned by the gate user")
    if (hst.st_mode.int and 0o2000) == 0:
      refuse(handoffDir & " has no setgid bit, so the handoff would not " &
        "carry the queue group")
    if (hst.st_mode.int and 0o002) != 0:
      refuse(handoffDir & " is world-writable")

proc checkRefsFilePath*(path: string; runner: GateRunner) =
  ## §18.2: with a runner file, a verify-only ``--refs-file`` lives in a
  ## root-owned directory of the exchange that the gate user cannot write,
  ## and is itself owned by root and writable by nobody else, so the ref
  ## lines cannot change between the reads repro makes of them.
  if not runner.present: return
  if not path.isAbsolute: refuse("the refs file is not absolute: " & path)
  for seg in path.split('/')[1 .. ^1]:
    if seg.len == 0 or seg == "." or seg == "..":
      refuse("the refs file path is not normal: " & path)
  requireRootOwnedDir(path.parentDir, runner.ownerUid)
  var st: Stat
  if lstat(path.cstring, st) != 0:
    refuse("cannot check the refs file " & path & ": " & $strerror(errno))
  if not S_ISREG(st.st_mode):
    refuse("the refs file " & path & " is not a regular file")
  if st.st_uid != runner.ownerUid and st.st_uid != 0.Uid:
    refuse("the refs file " & path & " is not owned by root")
  if (st.st_mode.int and 0o022) != 0:
    refuse("the refs file " & path & " is writable by its group or others")

proc realUid*(): Uid = getuid()

proc gateUserVerifyOnlyRefusalFor*(runner: GateRunner; uid: Uid;
                                   verifyOnly: string): string =
  ## The decision of ``gateUserVerifyOnlyRefusal`` for a runner file already
  ## loaded and a given real uid: "" when the pre-push may go on.
  if not runner.present: return ""
  if verifyOnly.len == 0 and uid == runner.gateUid:
    return "this is the gate user (" & GateRunnerPath & ") and the call has " &
      "no --verify-only; refusing, and publishing nothing"
  ""

proc gateUserVerifyOnlyRefusal*(verifyOnly: string): string =
  ## §18.2: "" when this pre-push may go on. On a host whose root-owned
  ## runner file names a gate user, the gate user's pre-push without
  ## ``--verify-only`` refuses before any stage runs; and a runner file that
  ## cannot be read or checked (anything but ENOENT) refuses every pre-push.
  ## The signal is the real uid and the root-owned file only.
  var runner: GateRunner
  try:
    runner = loadGateRunner()
  except HandoffError as e:
    return e.msg & "; refusing every pre-push on this host"
  gateUserVerifyOnlyRefusalFor(runner, realUid(), verifyOnly)
