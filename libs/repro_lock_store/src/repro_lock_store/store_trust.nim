## Verifying record-store commits on read.
##
## Workspace-Manifests.md, "Verifying record-store commits on read". A reader
## of a git-checkout record store that the host pins relies on a record only
## through commits signed by keys the host pins, never through a file a
## non-root user can write:
##
## - the host trust file is at a fixed path, compiled in. Every component of
##   its path, and of every file it names, is owned by root and not group- or
##   other-writable (the Nix store directory's exact ``root:nixbld 1775``
##   shape is the one exception). The data files are opened without following
##   a link and without blocking, and checked on the descriptor that is read;
## - only ``ENOENT`` means "no trust file". Any other error refuses;
## - every read and every verification runs in a private bare repository
##   filled from the store clone over ``file://``. ``index-pack`` recomputes
##   every object id there, so bytes swapped under a signed id in the clone,
##   or a forged commit-graph, never reach a reader;
## - every commit above the adoption boundary is verified: an SSH signature
##   by a pinned key, a signer allowed to write every path it changes, no
##   merges, owner-by-creator for registry entries, and retired keys only at
##   or below the tip recorded at the switch.
##
## Git and ``ssh-keygen`` are the programs the trust file names, run with an
## environment built from scratch.
##
## A build with ``-d:reproStoreTrustTestSeam`` reads the trust file's path,
## the directory its path walk starts from, and one more accepted owner uid
## from ``REPRO_TEST_STORE_TRUST_*``, so that unprivileged tests can own their
## fixtures. Without the define those variables do not exist.

import std/[options, os, osproc, posix, sets, strtabs, streams, strutils,
  tables, tempfiles]
import nimcrypto/[sha, sha2]

export options

var
  oNoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
  oCloexec {.importc: "O_CLOEXEC", header: "<fcntl.h>".}: cint

proc cRename(oldPath, newPath: cstring): cint {.importc: "rename",
  header: "<stdio.h>".}

const
  HostTrustFile* = "/etc/reprobuild/record-store-trust.toml"
    ## The host trust file. Compiled in; nothing a workspace, a user's
    ## configuration or the environment says moves it.
  TrustSchema = "reprobuild.record-store-trust.v1"
  MaxPinnedBytes = 64 * 1024
  MaxLinkDepth = 32
  NixStoreDir = "/nix/store"

type
  HostTrustKind* = enum
    htAbsent    ## no trust file (ENOENT only)
    htRefused   ## a trust file that cannot be used: every read refuses
    htPresent

  StoreGrant* = object
    principal*: string
    mayWrite*: seq[string]
    ownerByCreator*: bool
    retired*: bool
    onlyAtOrBelow*: string
    successor*: string     ## retired only: who owns its paths above the tip

  TrustedStore* = object
    url*: string
    unsigned*: bool
    allowedSigners*: string
    allowedSignersSha256*: string
    signedSince*: string
    resetEpoch*: int        ## raised by root for an operator-approved reset
    resetTo*: string        ## the commit the store was reset to
    grants*: seq[StoreGrant]

  HostTrust* = object
    kind*: HostTrustKind
    path*: string
    reason*: string
    sha256*: string        ## of the trust file's bytes
    git*: string
    sshKeygen*: string
    stores*: seq[TrustedStore]

  StoreView* = object
    ## A store verified up to ``tip``, readable from ``repo``.
    ok*: bool
    reason*: string
    tip*: string
    repo: string
    tmpRoot: string
    git: string
    env: StringTableRef

# ---------------------------------------------------------------------------
# The test seam
# ---------------------------------------------------------------------------

when defined(reproStoreTrustTestSeam):
  proc trustFilePath(): string =
    getEnv("REPRO_TEST_STORE_TRUST_FILE", HostTrustFile)
  proc seamAnchor(): string = getEnv("REPRO_TEST_STORE_TRUST_ANCHOR")
  proc seamUid(): int =
    let v = getEnv("REPRO_TEST_STORE_TRUST_UID")
    if v.len > 0: parseInt(v) else: -1
else:
  proc trustFilePath(): string = HostTrustFile
  proc seamAnchor(): string = ""
  proc seamUid(): int = -1

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

proc sha256Hex*(data: string): string = toLowerAscii($sha256.digest(data))

proc errnoName(e: cint): string =
  case e
  of ENOENT: "ENOENT"
  of EACCES: "EACCES"
  of ENOTDIR: "ENOTDIR"
  of ELOOP: "ELOOP"
  of EIO: "EIO"
  of EPERM: "EPERM"
  else: "errno " & $e

proc errnoText(e: cint): string = errnoName(e) & ": " & $strerror(e)

proc isHex(s: string; lens: openArray[int]): bool =
  if s.len notin lens: return false
  for c in s:
    if c notin {'0' .. '9', 'a' .. 'f'}: return false
  true

proc nixbldGid(): int =
  let g = getgrnam("nixbld")
  if g == nil: -1 else: g.gr_gid.int

proc acceptedOwner(uid: Uid; production: bool): bool =
  uid == 0 or (not production and seamUid() >= 0 and uid.int == seamUid())

# ---------------------------------------------------------------------------
# The path chain
# ---------------------------------------------------------------------------

proc walkChain(path: string; production: bool; depth: int;
    real: var string): string =
  ## "" when every component of ``path`` is acceptable; ``real`` is then the
  ## link-free path. Otherwise the refusal.
  if depth > MaxLinkDepth:
    return "too many symbolic links (ELOOP) resolving " & path
  if not path.isAbsolute:
    return "not an absolute path: " & path
  if depth == 0 and ".." in path.split('/'):
    return "a '..' component in " & path
  let norm = normalizedPath(path)
  var start = "/"
  let anchor = if production: "" else: seamAnchor()
  if anchor.len > 0 and (norm == anchor or norm.startsWith(anchor & "/")):
    start = anchor
  var comps: seq[string]
  if norm.len > start.len:
    for c in norm[start.len .. ^1].split('/'):
      if c.len > 0 and c != ".": comps.add c
  var cur = start
  var idx = -1
  while true:
    var st: Stat
    if lstat(cur.cstring, st) != 0:
      return errnoText(errno) & " at " & cur
    if not acceptedOwner(st.st_uid, production):
      return cur & " is owned by uid " & $st.st_uid & ", not root"
    if S_ISLNK(st.st_mode):
      var buf = newString(4096)
      let n = readlink(cur.cstring, buf.cstring, buf.len)
      if n < 0: return errnoText(errno) & " reading link " & cur
      buf.setLen(n)
      let target =
        if buf.isAbsolute: buf
        else: parentDir(cur) / buf
      var rest = target
      for c in comps[idx + 1 .. ^1]: rest = rest / c
      return walkChain(rest, production, depth + 1, real)
    let mode = st.st_mode.int
    if S_ISDIR(st.st_mode):
      if (mode and 0o022) != 0:
        let nixShape = cur == NixStoreDir and st.st_uid == 0 and
          st.st_gid.int == nixbldGid() and (mode and 0o7777) == 0o1775
        if not nixShape:
          return cur & " is group- or other-writable (mode " &
            toOct(mode and 0o7777, 4) & ")"
    elif idx < comps.len - 1:
      return errnoText(ENOTDIR) & " at " & cur
    else:
      if (mode and 0o022) != 0:
        return cur & " is group- or other-writable (mode " &
          toOct(mode and 0o7777, 4) & ")"
    inc idx
    if idx >= comps.len: break
    if comps[idx] == "..":
      return "a '..' component in " & path
    cur = if cur == "/": "/" & comps[idx] else: cur / comps[idx]
  real = cur
  ""

proc pathChainRefusal*(path: string; production = false): string =
  ## "" when ``path`` and every directory and link on the way to it are
  ## owned by root and not group- or other-writable. ``production`` ignores
  ## the test seam.
  var real: string
  walkChain(path, production, 0, real)

proc readPinned(path: string; what: string; err: var string): string =
  ## A pinned data file's bytes, checked on the descriptor that is read.
  var real: string
  let chain = walkChain(path, false, 0, real)
  if chain.len > 0:
    err = what & " " & path & ": " & chain
    return ""
  let fd = posix.open(real.cstring, O_RDONLY or oNoFollow or O_NONBLOCK or
    oCloexec)
  if fd < 0:
    err = what & " " & path & ": " & errnoText(errno)
    return ""
  defer: discard posix.close(fd)
  var st: Stat
  if fstat(fd, st) != 0:
    err = what & " " & path & ": " & errnoText(errno)
    return ""
  if not S_ISREG(st.st_mode):
    err = what & " " & path & " is not a regular file"
    return ""
  if not acceptedOwner(st.st_uid, false):
    err = what & " " & path & " is owned by uid " & $st.st_uid & ", not root"
    return ""
  let groupOk = st.st_gid == 0 or
    (seamUid() >= 0 and st.st_uid.int == seamUid())
  if not groupOk:
    err = what & " " & path & " has group " & $st.st_gid & ", not root"
    return ""
  if (st.st_mode.int and 0o022) != 0:
    err = what & " " & path & " is group- or other-writable"
    return ""
  if st.st_size > MaxPinnedBytes:
    err = what & " " & path & " is larger than 64 KiB"
    return ""
  var buf = newString(MaxPinnedBytes + 1)
  var got = 0
  while got < buf.len:
    let n = posix.read(fd, addr buf[got], buf.len - got)
    if n < 0:
      err = what & " " & path & ": " & errnoText(errno)
      return ""
    if n == 0: break
    got += n
  if got > MaxPinnedBytes:
    err = what & " " & path & " is larger than 64 KiB"
    return ""
  buf.setLen(got)
  buf

proc checkProgram(path, pin, what: string; real: var string): string =
  ## "" when the pinned program is acceptable; ``real`` is then the link-free
  ## path that was checked, the one to run.
  let chain = walkChain(path, false, 0, real)
  if chain.len > 0: return what & " " & path & ": " & chain
  var st: Stat
  if stat(real.cstring, st) != 0:
    return what & " " & path & ": " & errnoText(errno)
  if not S_ISREG(st.st_mode) or (st.st_mode.int and 0o111) == 0:
    return what & " " & path & " is not an executable regular file"
  if not real.startsWith(NixStoreDir & "/") and pin.len == 0:
    return what & " " & path & " is outside /nix/store and has no sha256 pin"
  if pin.len > 0:
    var bytes: string
    try: bytes = readFile(real)
    except IOError, OSError:
      return what & " " & path & " cannot be read to check its sha256"
    if sha256Hex(bytes) != pin:
      return what & " " & path & " does not match its pinned sha256"
  ""

# ---------------------------------------------------------------------------
# The trust file: an exact grammar
# ---------------------------------------------------------------------------

type
  TomlValueKind = enum tvString, tvBool, tvArray, tvInt
  TomlValue = object
    case kind: TomlValueKind
    of tvString: s: string
    of tvBool: b: bool
    of tvArray: list: seq[string]
    of tvInt: n: int
  Section = object
    header: string
    keys: OrderedTable[string, TomlValue]

proc parseString(s: string; i: var int; err: var string): string =
  ## A basic string with no escapes: a backslash is refused.
  if i >= s.len or s[i] != '"':
    err = "expected a string"
    return
  inc i
  while i < s.len and s[i] != '"':
    if s[i] in {'\\', '\n', '\r'} or s[i].ord < 0x20:
      err = "a string may not hold a backslash or control character"
      return
    result.add s[i]
    inc i
  if i >= s.len:
    err = "unterminated string"
    return
  inc i

proc skipSpace(s: string; i: var int; newlines: bool) =
  while i < s.len:
    if s[i] in {' ', '\t'} or (newlines and s[i] in {'\n', '\r'}): inc i
    elif newlines and s[i] == '#':
      while i < s.len and s[i] != '\n': inc i
    else: break

proc parseTrustText(text: string; err: var string): seq[Section] =
  var i = 0
  result.add Section(header: "")
  while i < text.len:
    skipSpace(text, i, true)
    if i >= text.len: break
    if text[i] == '[':
      let e = text.find('\n', i)
      let line = (if e < 0: text[i .. ^1] else: text[i ..< e]).strip()
      if line notin ["[[store]]", "[[store.signer]]", "[[store.retired]]"]:
        err = "unknown table " & line
        return
      result.add Section(header: line[2 ..^ 3])
      i = (if e < 0: text.len else: e + 1)
      continue
    var key = ""
    while i < text.len and text[i] in {'a' .. 'z', '0' .. '9', '_'}:
      key.add text[i]
      inc i
    if key.len == 0:
      err = "unexpected character '" & text[i] & "'"
      return
    skipSpace(text, i, false)
    if i >= text.len or text[i] != '=':
      err = "expected '=' after " & key
      return
    inc i
    skipSpace(text, i, false)
    var v: TomlValue
    if i < text.len and text[i] == '"':
      v = TomlValue(kind: tvString, s: parseString(text, i, err))
    elif text.continuesWith("true", i):
      v = TomlValue(kind: tvBool, b: true)
      i += 4
    elif text.continuesWith("false", i):
      v = TomlValue(kind: tvBool, b: false)
      i += 5
    elif i < text.len and text[i] in {'0' .. '9'}:
      var digits = ""
      while i < text.len and text[i] in {'0' .. '9'}:
        digits.add text[i]
        inc i
      if digits.len > 9 or (digits.len > 1 and digits[0] == '0'):
        err = "an unusable integer for " & key
        return
      v = TomlValue(kind: tvInt, n: parseInt(digits))
    elif i < text.len and text[i] == '[':
      inc i
      v = TomlValue(kind: tvArray)
      while true:
        skipSpace(text, i, true)
        if i < text.len and text[i] == ']':
          inc i
          break
        v.list.add parseString(text, i, err)
        if err.len > 0: return
        skipSpace(text, i, true)
        if i < text.len and text[i] == ',':
          inc i
        elif i < text.len and text[i] == ']':
          inc i
          break
        else:
          err = "expected ',' or ']' in the array for " & key
          return
    else:
      err = "unsupported value for " & key
      return
    if err.len > 0: return
    skipSpace(text, i, false)
    if i < text.len and text[i] == '#':
      while i < text.len and text[i] != '\n': inc i
    if i < text.len and text[i] notin {'\n', '\r'}:
      err = "trailing text after " & key
      return
    if result[^1].keys.hasKey(key):
      err = "duplicate key " & key
      return
    result[^1].keys[key] = v

proc getStr(sec: Section; key: string; err: var string; required = true): string =
  if not sec.keys.hasKey(key):
    if required and err.len == 0: err = "missing key " & key
    return ""
  let v = sec.keys[key]
  if v.kind != tvString:
    if err.len == 0: err = key & " must be a string"
    return ""
  v.s

proc onlyKeys(sec: Section; allowed: openArray[string]; err: var string) =
  for k in sec.keys.keys:
    if k notin allowed and err.len == 0:
      err = "unknown key " & k &
        (if sec.header.len > 0: " in [[" & sec.header & "]]" else: "")

proc validPrincipal(p: string): bool =
  p.len > 0 and p.allCharsInSet({'a' .. 'z', 'A' .. 'Z', '0' .. '9', '.',
    '_', '-', '@'})

proc validPrefix(p: string): bool =
  p.len > 0 and not p.startsWith("/") and "\\" notin p and
    ".." notin p.split('/') and "//" notin p

proc pathCovered(prefix, path: string): bool =
  ## A prefix ending in "/" covers a directory; any other names one file.
  if prefix.endsWith("/"): path.startsWith(prefix) else: path == prefix

proc prefixesOverlap(a, b: string): bool =
  pathCovered(a, b) or pathCovered(b, a) or
    (a.endsWith("/") and b.endsWith("/") and
      (a.startsWith(b) or b.startsWith(a)))

proc normUrl(u: string): string =
  result = u.strip()
  while result.endsWith("/"): result.setLen(result.len - 1)
  if result.endsWith(".git"): result.setLen(result.len - 4)

proc refusedTrust(path, reason: string): HostTrust =
  HostTrust(kind: htRefused, path: path, reason: reason)

proc loadHostTrust*(): HostTrust =
  ## The host's trust file. ``htAbsent`` only on ENOENT; any other failure is
  ## ``htRefused``, which refuses every read of every store.
  let path = trustFilePath()
  var st: Stat
  if lstat(path.cstring, st) != 0:
    let e = errno
    if e != ENOENT:
      return refusedTrust(path, "trust file " & path & ": " & errnoText(e))
    # Absent only when nobody but root could have removed it: the nearest
    # existing ancestor's chain must itself be clean.
    var anc = parentDir(path)
    var ast: Stat
    while anc.len > 1 and lstat(anc.cstring, ast) != 0 and errno == ENOENT:
      anc = parentDir(anc)
    var real: string
    let chain = walkChain(anc, false, 0, real)
    if chain.len > 0:
      return refusedTrust(path, "trust file " & path &
        " is missing under a directory that is not root's: " & chain)
    return HostTrust(kind: htAbsent, path: path)
  var err = ""
  let bytes = readPinned(path, "trust file", err)
  if err.len > 0: return refusedTrust(path, err)
  let secs = parseTrustText(bytes, err)
  if err.len > 0: return refusedTrust(path, "trust file " & path & ": " & err)
  result = HostTrust(kind: htPresent, path: path, sha256: sha256Hex(bytes))
  let top = secs[0]
  top.onlyKeys(["schema", "git", "ssh_keygen", "git_sha256",
    "ssh_keygen_sha256"], err)
  if top.getStr("schema", err) != TrustSchema and err.len == 0:
    err = "schema must be " & TrustSchema
  result.git = top.getStr("git", err)
  result.sshKeygen = top.getStr("ssh_keygen", err)
  let gitPin = top.getStr("git_sha256", err, required = false)
  let keygenPin = top.getStr("ssh_keygen_sha256", err, required = false)
  var realGit, realKeygen: string
  if err.len == 0: err = checkProgram(result.git, gitPin, "git", realGit)
  if err.len == 0:
    err = checkProgram(result.sshKeygen, keygenPin, "ssh_keygen", realKeygen)
  # Run exactly what was checked.
  result.git = realGit
  result.sshKeygen = realKeygen
  var urls = initHashSet[string]()
  for sec in secs[1 .. ^1]:
    if err.len > 0: break
    case sec.header
    of "store":
      sec.onlyKeys(["url", "unsigned", "allowed_signers",
        "allowed_signers_sha256", "signed_since", "reset_epoch", "reset_to"],
        err)
      var s = TrustedStore(url: sec.getStr("url", err))
      if normUrl(s.url) in urls and err.len == 0:
        err = "store " & s.url & " is listed twice"
      urls.incl normUrl(s.url)
      if sec.keys.hasKey("unsigned"):
        let v = sec.keys["unsigned"]
        s.unsigned = v.kind == tvBool and v.b
        if v.kind != tvBool or not v.b:
          if err.len == 0: err = "unsigned may only be true"
      if not s.unsigned:
        s.allowedSigners = sec.getStr("allowed_signers", err)
        s.allowedSignersSha256 = sec.getStr("allowed_signers_sha256", err)
        if err.len == 0 and not isHex(s.allowedSignersSha256, [64]):
          err = "allowed_signers_sha256 must be lower-case hex"
        s.signedSince = sec.getStr("signed_since", err, required = false)
        if s.signedSince.len > 0 and not isHex(s.signedSince, [40, 64]) and
            err.len == 0:
          err = "signed_since must be a full commit id"
        if sec.keys.hasKey("reset_epoch"):
          let e = sec.keys["reset_epoch"]
          if (e.kind != tvInt or e.n < 1) and err.len == 0:
            err = "reset_epoch must be a positive integer"
          elif e.kind == tvInt:
            s.resetEpoch = e.n
          s.resetTo = sec.getStr("reset_to", err)
          if err.len == 0 and not isHex(s.resetTo, [40, 64]):
            err = "reset_to must be a full commit id"
        elif sec.keys.hasKey("reset_to") and err.len == 0:
          err = "reset_to needs reset_epoch"
      elif sec.keys.len > 2 and err.len == 0:
        err = "an unsigned store names nothing but its url"
      result.stores.add s
    of "store.signer", "store.retired":
      if result.stores.len == 0:
        if err.len == 0: err = "[[" & sec.header & "]] before any [[store]]"
        break
      let retired = sec.header == "store.retired"
      if retired:
        sec.onlyKeys(["principal", "may_write", "owner", "only_at_or_below",
          "successor"], err)
      else:
        sec.onlyKeys(["principal", "may_write", "owner"], err)
      var g = StoreGrant(principal: sec.getStr("principal", err), retired: retired)
      if err.len == 0 and not validPrincipal(g.principal):
        err = "principal '" & g.principal & "' is not a plain name"
      if sec.keys.hasKey("may_write") and
          sec.keys["may_write"].kind == tvArray:
        g.mayWrite = sec.keys["may_write"].list
      elif err.len == 0:
        err = "may_write must be an array of path prefixes"
      for p in g.mayWrite:
        if not validPrefix(p) and err.len == 0:
          err = "may_write entry '" & p & "' is not a relative path prefix"
      if g.mayWrite.len == 0 and err.len == 0:
        err = "may_write is empty for " & g.principal
      if sec.keys.hasKey("owner"):
        if sec.getStr("owner", err) != "creator" and err.len == 0:
          err = "owner may only be \"creator\""
        g.ownerByCreator = true
      if retired:
        g.onlyAtOrBelow = sec.getStr("only_at_or_below", err)
        if err.len == 0 and not isHex(g.onlyAtOrBelow, [40, 64]):
          err = "only_at_or_below must be a full commit id"
        g.successor = sec.getStr("successor", err, required = false)
      if result.stores[^1].unsigned and err.len == 0:
        err = "an unsigned store has no signers"
      for other in result.stores[^1].grants:
        if other.principal == g.principal and err.len == 0:
          err = "principal " & g.principal & " has two grants"
      result.stores[^1].grants.add g
    else: discard
  # No principal may write under an owner-by-creator prefix it does not own.
  # (A retired principal's grant may carry owner = "creator" too.)
  for s in result.stores:
    for a in s.grants:
      if not a.ownerByCreator: continue
      for b in s.grants:
        if b.ownerByCreator: continue
        for pa in a.mayWrite:
          for pb in b.mayWrite:
            if prefixesOverlap(pa, pb) and err.len == 0:
              err = "grant of " & b.principal & " (" & pb & ") overlaps " &
                "the owner-by-creator prefix " & pa
  # Succession: named only here, by root; each chain a single acyclic line
  # of known principals, each successor's grant covering every
  # owner-by-creator prefix its predecessor's covers.
  for s in result.stores:
    var byName = initTable[string, StoreGrant]()
    var ownerPrefixes: seq[string]
    for g in s.grants:
      byName[g.principal] = g
      if g.ownerByCreator: ownerPrefixes.add g.mayWrite
    for g in s.grants:
      if g.successor.len == 0 or err.len > 0: continue
      if g.successor == g.principal:
        err = "principal " & g.principal & " names itself as its successor"
      elif g.successor notin byName:
        err = "successor " & g.successor & " of " & g.principal &
          " has no entry"
      else:
        let succ = byName[g.successor]
        for pre in g.mayWrite:
          var owned = false
          for op in ownerPrefixes:
            if prefixesOverlap(op, pre): owned = true
          if not owned: continue
          var covered = false
          for sp in succ.mayWrite:
            if pathCovered(sp, pre) or sp == pre: covered = true
          if not covered and err.len == 0:
            err = "successor " & g.successor & " of " & g.principal &
              " does not cover the owner-by-creator prefix " & pre
        var seen = initHashSet[string]()
        var cur = g.principal
        while err.len == 0 and cur in byName and
            byName[cur].successor.len > 0:
          if cur in seen:
            err = "the succession from " & g.principal & " has a cycle"
          seen.incl cur
          cur = byName[cur].successor
  if err.len > 0: return refusedTrust(path, "trust file " & path & ": " & err)
proc findStore*(trust: HostTrust; url: string): Option[TrustedStore] =
  ## The store the trust file lists for ``url``, matched after dropping a
  ## trailing "/" and ".git".
  for s in trust.stores:
    if normUrl(s.url) == normUrl(url): return some(s)
  none(TrustedStore)

# ---------------------------------------------------------------------------
# The allowed_signers file
# ---------------------------------------------------------------------------

proc checkSigners(text: string): string =
  ## "" when every entry is one ed25519 key with at most namespaces="git".
  var entries = 0
  var keys = initHashSet[string]()
  for raw in text.splitLines:
    let line = raw.strip()
    if line.len == 0 or line.startsWith("#"): continue
    let parts = line.splitWhitespace()
    if parts.len < 3: return "a malformed allowed_signers entry: " & line
    if not validPrincipal(parts[0]):
      return "allowed_signers principal '" & parts[0] & "' is not a plain name"
    var k = 1
    if not (parts[1].startsWith("ssh-") or parts[1].startsWith("ecdsa-") or
        parts[1].startsWith("sk-")):
      if parts[1] != "namespaces=\"git\"":
        return "allowed_signers option '" & parts[1] &
          "' is refused (only namespaces=\"git\")"
      k = 2
    if parts.len <= k + 1 or parts[k] != "ssh-ed25519":
      return "allowed_signers key for " & parts[0] & " is not ssh-ed25519"
    if parts[k + 1] in keys:
      return "allowed_signers lists one key twice (again for " & parts[0] &
        ")"
    keys.incl parts[k + 1]
    inc entries
  if entries == 0: return "allowed_signers holds no entry"
  ""

# ---------------------------------------------------------------------------
# Running the pinned git
# ---------------------------------------------------------------------------

const RefusedProgram = "/nonexistent/reprobuild-refuses-this-program"

proc drainBoth(p: Process): tuple[output, err: string] =
  ## Read the child's stdout and stderr together until BOTH reach end of
  ## input (a zero-byte read), never stopping at a short read, and never
  ## blocking on one pipe while the child is blocked writing the other.
  var fds = [TPollfd(fd: cint(outputHandle(p)), events: POLLIN),
             TPollfd(fd: cint(errorHandle(p)), events: POLLIN)]
  var bufs: array[2, string]
  var buf: array[65536, char]
  var open = 2
  while open > 0:
    if poll(addr fds[0], Tnfds(2), -1) < 0:
      if errno == EINTR: continue
      raiseOSError(osLastError())
    for i in 0 .. 1:
      if fds[i].fd < 0 or fds[i].revents == 0: continue
      let n = read(fds[i].fd, addr buf[0], buf.len)
      if n > 0:
        let at = bufs[i].len
        bufs[i].setLen(at + n)
        copyMem(addr bufs[i][at], addr buf[0], n)
      elif n == 0 or (errno != EINTR and errno != EAGAIN):
        fds[i].fd = -1
        dec open
  (bufs[0], bufs[1])

proc run(v: StoreView; args: openArray[string]): tuple[code: int,
    output, err: string] =
  ## The pinned git, in the private directory, never reading a repository
  ## above it, never running gc, maintenance or any signature program but
  ## the pinned ssh-keygen. ``output`` is stdout only; ``err`` is stderr.
  var full = @["--no-replace-objects", "-c", "core.commitGraph=false",
    "-c", "gc.auto=0", "-c", "maintenance.auto=false",
    "-c", "gpg.program=" & RefusedProgram,
    "-c", "gpg.x509.program=" & RefusedProgram]
  for a in args: full.add a
  try:
    let p = startProcess(v.git, workingDir = v.tmpRoot, args = full,
      env = v.env, options = {})
    close(p.inputStream)
    let (output, err) = drainBoth(p)
    let code = p.waitForExit()
    p.close()
    (code, output, err)
  except OSError, IOError:
    (127, "", getCurrentExceptionMsg())

proc inRepo(v: StoreView; args: varargs[string]): tuple[code: int,
    output, err: string] =
  v.run(@["-C", v.repo] & @args)

proc said(r: tuple[code: int, output, err: string]): string =
  (r.err & r.output).strip().replace("\n", "; ")

proc close*(v: var StoreView) =
  if v.tmpRoot.len > 0:
    try: removeDir(v.tmpRoot)
    except OSError: discard
    v.tmpRoot = ""

proc fail(v: var StoreView; reason: string): StoreView =
  ## A refusal; the private directory goes with it.
  v.close()
  v.ok = false
  v.reason = reason
  v

# ---------------------------------------------------------------------------
# The store clone
# ---------------------------------------------------------------------------

proc cloneRefusal(v: StoreView; gitDir: string; publisherClone: bool): string =
  var st: Stat
  if lstat(gitDir.cstring, st) != 0 or not S_ISDIR(st.st_mode):
    return "the store clone's .git is not a directory: " & gitDir
  for f in ["info/grafts", "shallow", "objects/info/alternates"]:
    if fileExists(gitDir / f) or symlinkExists(gitDir / f):
      return "the store clone has " & f & ", which can substitute history"
  if dirExists(gitDir / "refs/replace"):
    for _ in walkDirRec(gitDir / "refs/replace"):
      return "the store clone holds replace refs"
  if fileExists(gitDir / "packed-refs"):
    for line in readFile(gitDir / "packed-refs").splitLines:
      if " refs/replace/" in line:
        return "the store clone holds replace refs"
  if lstat((gitDir / "config").cstring, st) != 0 or not S_ISREG(st.st_mode):
    return "the store clone's configuration is not a regular file"
  let cfg = v.run(["config", "--file", gitDir / "config", "--no-includes",
    "--list"])
  if cfg.code != 0:
    return "the store clone's configuration cannot be read: " & cfg.said
  for line in cfg.output.splitLines:
    if line.len == 0: continue
    let eq = line.find('=')
    let key = (if eq < 0: line else: line[0 ..< eq]).toLowerAscii
    let value = if eq < 0: "" else: line[eq + 1 .. ^1]
    let parts = key.split('.')
    var allowed = key in ["core.repositoryformatversion", "core.filemode",
      "core.bare", "core.logallrefupdates", "core.ignorecase",
      "core.precomposeunicode", "extensions.objectformat"]
    if parts.len >= 3 and parts[0] == "remote" and parts[^1] in ["url",
        "fetch"]: allowed = true
    if parts.len >= 3 and parts[0] == "branch" and parts[^1] in ["remote",
        "merge"]: allowed = true
    if publisherClone:
      if key in ["user.name", "user.email", "user.signingkey",
          "commit.gpgsign"]: allowed = true
      if key == "gpg.format" and value == "ssh": allowed = true
    if not allowed:
      return "the store clone's configuration holds " & key &
        ", which is not allowed"
  ""

# ---------------------------------------------------------------------------
# Commits
# ---------------------------------------------------------------------------

proc signatureRefusal(v: StoreView; commit: string; signers: string;
    keygen: string; principal: var string): string =
  let obj = v.inRepo("cat-file", "commit", commit)
  if obj.code != 0: return "commit " & commit & " cannot be read"
  var sig = ""
  var inSig = false
  var headers = 0
  for line in obj.output.splitLines:
    if line.len == 0: break
    if inSig:
      if line.startsWith(" "):
        sig.add line[1 .. ^1] & "\n"
        continue
      inSig = false
    if line.startsWith("gpgsig ") or line.startsWith("gpgsig-sha256 "):
      sig = line[line.find(' ') + 1 .. ^1] & "\n"
      inSig = true
      inc headers
  if headers == 0: return "commit " & commit & " is unsigned"
  if headers > 1:
    return "commit " & commit & " carries more than one signature"
  if not sig.startsWith("-----BEGIN SSH SIGNATURE-----"):
    return "commit " & commit & " carries a signature that is not SSH"
  let r = v.inRepo("-c", "gpg.format=ssh",
    "-c", "gpg.ssh.allowedSignersFile=" & signers,
    "-c", "gpg.ssh.program=" & keygen,
    "-c", "gpg.minTrustLevel=fully",
    "verify-commit", "--raw", commit)
  const marker = "Good \"git\" signature for "
  let report = r.err & r.output
  let at = report.find(marker)
  if r.code != 0 or at < 0:
    return "commit " & commit & " is signed by no pinned key (" & r.said & ")"
  let rest = report[at + marker.len .. ^1]
  principal = rest.split({' ', '\n'})[0]
  if not validPrincipal(principal):
    return "commit " & commit & " names an unusable principal"
  ""

proc isAncestor(v: StoreView; a, b: string): bool =
  v.inRepo("merge-base", "--is-ancestor", a, b).code == 0

proc actsFor(v: StoreView; grants: Table[string, StoreGrant];
    principal, owner, commit: string): bool =
  ## Whether ``principal`` may change or delete ``owner``'s paths in
  ## ``commit``: it is the owner, or a successor named along the owner's
  ## chain, with ``commit`` above every switch tip on the way.
  if principal == owner: return true
  var cur = owner
  var steps = 0
  while cur in grants and grants[cur].retired and
      grants[cur].successor.len > 0 and steps <= grants.len:
    let g = grants[cur]
    if v.isAncestor(commit, g.onlyAtOrBelow): return false
    if g.successor == principal: return true
    cur = g.successor
    inc steps
  false

type OwnedPath = object
  owner: string
  exists: bool
  released: bool

proc releasedPath(ownerPrefixes: seq[string]; marker: string): string =
  ## The owned path a released marker frees: ``<area>/released/<name>``
  ## frees ``<area>/branches/<name>.toml`` and nothing else. "" when the
  ## path is no marker.
  for pre in ownerPrefixes:
    if not pre.endsWith("/branches/"): continue
    let area = pre[0 ..< pre.len - "branches/".len]
    if marker.startsWith(area & "released/"):
      let name = marker[area.len + "released/".len .. ^1]
      if name.len > 0 and '/' notin name:
        return pre & name & ".toml"
  ""

proc badComponent(path: string): bool =
  for c in path.split('/'):
    if c.len == 0 or c == "." or c == "..": return true
  false

proc privateDir(err: var string): string =
  ## A fresh directory only this process's user can enter, under a parent
  ## nobody else can rename it out of.
  let parent = getTempDir().normalizedPath
  var st: Stat
  if lstat(parent.cstring, st) != 0 or not S_ISDIR(st.st_mode):
    err = "the temporary directory " & parent & " is not a directory"
    return ""
  let mode = st.st_mode.int
  if st.st_uid != 0 and st.st_uid != geteuid():
    err = "the temporary directory " & parent & " belongs to another user"
    return ""
  if (mode and 0o022) != 0 and (mode and 0o1000) == 0:
    err = "the temporary directory " & parent &
      " is writable by others and not sticky"
    return ""
  var tmpl = parent / "repro-store-verify-XXXXXX"
  if mkdtemp(tmpl.cstring) == nil:
    err = "cannot create a private directory: " & errnoText(errno)
    return ""
  if lstat(tmpl.cstring, st) != 0 or not S_ISDIR(st.st_mode) or
      st.st_uid != geteuid() or (st.st_mode.int and 0o077) != 0:
    err = "the private directory " & tmpl & " is not private"
    return ""
  tmpl

# ---------------------------------------------------------------------------
# The reader's high-water mark
# ---------------------------------------------------------------------------

const MaxMarkBytes = 4096

proc defaultMarkDir*(): string =
  ## Where this account keeps its marks: root's under /var/lib, any other
  ## account's under its XDG state directory.
  if geteuid() == 0: return "/var/lib/reprobuild/record-store-marks"
  var base = getEnv("XDG_STATE_HOME")
  if base.len == 0 or not base.isAbsolute:
    base = getHomeDir() / ".local" / "state"
  base / "reprobuild" / "record-store-marks"

proc markDirRefusal(dir: string): string =
  ## Creates what is missing (0700), then "" when every component of
  ## ``dir`` is a directory, not a link, owned by root or this account and
  ## not group- or other-writable.
  if not dir.isAbsolute or ".." in dir.split('/'):
    return "the mark directory " & dir & " is not a plain absolute path"
  let norm = normalizedPath(dir)
  var start = "/"
  let anchor = seamAnchor()
  if anchor.len > 0 and norm.startsWith(anchor & "/"): start = anchor
  var cur = start
  var comps: seq[string]
  for c in norm[start.len .. ^1].split('/'):
    if c.len > 0: comps.add c
  var idx = -1
  while true:
    var st: Stat
    if lstat(cur.cstring, st) != 0:
      if errno != ENOENT or idx < 0:
        return "the mark directory " & cur & ": " & errnoText(errno)
      if mkdir(cur.cstring, Mode(0o700)) != 0 and errno != EEXIST:
        return "cannot create the mark directory " & cur & ": " &
          errnoText(errno)
      continue
    if not S_ISDIR(st.st_mode):
      return "the mark directory's component " & cur &
        " is not a directory (links are refused)"
    if st.st_uid != 0 and st.st_uid != geteuid():
      return "the mark directory's component " & cur &
        " belongs to another account"
    if (st.st_mode.int and 0o022) != 0 and
        not (st.st_uid == 0 and (st.st_mode.int and 0o1000) != 0 and
          idx < comps.len - 1):
      return "the mark directory's component " & cur &
        " is group- or other-writable"
    inc idx
    if idx >= comps.len: break
    cur = if cur == "/": "/" & comps[idx] else: cur / comps[idx]
  ""

type StoreMark = object
  found: bool
  commit: string
  epoch: int

proc markPath(dir: string; store: TrustedStore): string =
  dir / sha256Hex(store.url)

proc readMark(dir: string; store: TrustedStore; err: var string): StoreMark =
  let path = markPath(dir, store)
  let fd = posix.open(path.cstring, O_RDONLY or oNoFollow or O_NONBLOCK or
    oCloexec)
  if fd < 0:
    if errno == ENOENT: return StoreMark()
    err = "the mark " & path & ": " & errnoText(errno)
    return
  defer: discard posix.close(fd)
  var st: Stat
  if fstat(fd, st) != 0 or not S_ISREG(st.st_mode) or
      st.st_uid != geteuid() or (st.st_mode.int and 0o022) != 0 or
      st.st_size > MaxMarkBytes:
    err = "the mark " & path &
      " is not a regular file of this account that only it can write"
    return
  var buf = newString(MaxMarkBytes)
  let n = posix.read(fd, addr buf[0], buf.len)
  if n < 0:
    err = "the mark " & path & ": " & errnoText(errno)
    return
  buf.setLen(n)
  var url, commit, epoch: string
  for line in buf.splitLines:
    if line.len == 0: continue
    let eq = line.find(" = ")
    if eq < 0:
      err = "the mark " & path & " does not parse"
      return
    case line[0 ..< eq]
    of "url": url = line[eq + 3 .. ^1]
    of "commit": commit = line[eq + 3 .. ^1]
    of "epoch": epoch = line[eq + 3 .. ^1]
    else:
      err = "the mark " & path & " does not parse"
      return
  if url != store.url or not isHex(commit, [40, 64]) or epoch.len == 0 or
      epoch.len > 9 or not epoch.allCharsInSet({'0' .. '9'}):
    err = "the mark " & path & " does not parse"
    return
  StoreMark(found: true, commit: commit, epoch: parseInt(epoch))

proc writeMark(dir: string; store: TrustedStore; commit: string;
    epoch: int): string =
  ## Replaces the mark atomically; "" on success.
  let path = markPath(dir, store)
  let tmp = path & ".tmp-" & $getpid()
  discard posix.unlink(tmp.cstring)
  let fd = posix.open(tmp.cstring, O_WRONLY or O_CREAT or O_EXCL or
    oNoFollow or oCloexec, Mode(0o600))
  if fd < 0: return "cannot write the mark " & tmp & ": " & errnoText(errno)
  let text = "url = " & store.url & "\ncommit = " & commit & "\nepoch = " &
    $epoch & "\n"
  var ok = posix.write(fd, unsafeAddr text[0], text.len) == text.len
  ok = ok and fsync(fd) == 0
  ok = posix.close(fd) == 0 and ok
  if not ok or cRename(tmp.cstring, path.cstring) != 0:
    let e = errno
    discard posix.unlink(tmp.cstring)
    return "cannot write the mark " & path & ": " & errnoText(e)
  let dfd = posix.open(dir.cstring, O_RDONLY or oCloexec)
  if dfd >= 0:
    discard fsync(dfd)
    discard posix.close(dfd)
  ""

proc failWith(v: var StoreView; reason: string): bool =
  discard v.fail(reason)
  false

proc verifyInto(v: var StoreView; trust: HostTrust;
    store: TrustedStore; cloneRoot, remoteName, branch: string;
    publisherClone: bool; markDir: string): bool

proc openVerifiedStore*(trust: HostTrust; store: TrustedStore;
    cloneRoot, remoteName, branch: string;
    publisherClone = false; markDir = ""): StoreView =
  ## Fetch the store clone into a private repository and verify every commit
  ## above the store's adoption boundary. ``ok`` false carries the refusal,
  ## and then nothing of the private repository is left behind.
  ##
  ## ``store`` must be the entry for the URL the caller's own configuration
  ## names for the store, never one read from the clone (its
  ## ``remote.<name>.url`` is the clone's to say).
  ##
  ## The read must descend from this account's mark for the store, kept in
  ## ``markDir`` (``defaultMarkDir()`` when empty), never in the clone. The
  ## mark moves to the verified tip only after the whole verification.
  result = StoreView(git: trust.git)
  try:
    discard verifyInto(result, trust, store, cloneRoot, remoteName, branch,
      publisherClone, markDir)
  except CatchableError as e:
    discard result.fail("verifying the store failed: " & e.msg)

proc verifyInto(v: var StoreView; trust: HostTrust;
    store: TrustedStore; cloneRoot, remoteName, branch: string;
    publisherClone: bool; markDir: string): bool =
  if trust.kind != htPresent:
    return failWith(v, "no usable trust file: " & trust.reason)
  if store.unsigned:
    return failWith(v, "store " & store.url & " is not signed on this host")
  var err = ""
  let signersText = readPinned(store.allowedSigners, "allowed_signers", err)
  if err.len > 0: return failWith(v, err)
  if sha256Hex(signersText) != store.allowedSignersSha256:
    return failWith(v, "allowed_signers " & store.allowedSigners &
      " does not match its pinned sha256")
  let signersProblem = checkSigners(signersText)
  if signersProblem.len > 0: return failWith(v, signersProblem)

  v.tmpRoot = privateDir(err)
  if err.len > 0: return failWith(v, err)
  let home = v.tmpRoot / "home"
  createDir(home)
  v.repo = v.tmpRoot / "repo.git"
  let signersCopy = v.tmpRoot / "allowed_signers"
  writeFile(signersCopy, signersText)
  setFilePermissions(signersCopy, {fpUserRead, fpUserWrite})
  v.env = newStringTable(modeCaseSensitive)
  v.env["PATH"] = parentDir(trust.git) & ":" & parentDir(trust.sshKeygen)
  v.env["HOME"] = home
  v.env["GIT_CONFIG_NOSYSTEM"] = "1"
  v.env["GIT_CONFIG_GLOBAL"] = "/dev/null"
  v.env["GIT_NO_REPLACE_OBJECTS"] = "1"
  v.env["GIT_TERMINAL_PROMPT"] = "0"
  v.env["LC_ALL"] = "C"
  v.env["GIT_CEILING_DIRECTORIES"] = parentDir(v.tmpRoot)

  let cloneProblem = v.cloneRefusal(cloneRoot / ".git", publisherClone)
  if cloneProblem.len > 0: return failWith(v, cloneProblem)

  let init = v.run(["init", "-q", "--bare", "--template=",
    "--shared=0600", v.repo])
  if init.code != 0:
    return failWith(v, "cannot create the private repository: " &
      init.said)
  let fetch = v.inRepo("-c", "fetch.fsckObjects=true",
    "-c", "transfer.fsckObjects=true", "-c", "fetch.writeCommitGraph=false",
    "-c", "fetch.fsck.hasDot=error", "-c", "fetch.fsck.hasDotdot=error",
    "-c", "fetch.fsck.hasDotgit=error", "-c", "fetch.fsck.fullPathname=error",
    "-c", "fetch.fsck.emptyName=error", "-c", "fetch.fsck.zeroPaddedFilemode=error",
    "-c", "protocol.file.allow=always",
    "fetch", "--quiet", "--no-tags", "--no-write-commit-graph",
    "file://" & absolutePath(cloneRoot),
    "+HEAD:refs/verify/tip",
    "+refs/remotes/" & remoteName & "/" & branch & ":refs/verify/remote")
  if fetch.code != 0:
    return failWith(v,
      "fetching the store into a private repository failed: " & fetch.said)
  let tip = v.inRepo("rev-parse", "--verify", "refs/verify/tip^{commit}")
  let remote = v.inRepo("rev-parse", "--verify",
    "refs/verify/remote^{commit}")
  if tip.code != 0 or remote.code != 0:
    return failWith(v, "the store clone has no HEAD or no " & remoteName &
      "/" & branch)
  v.tip = tip.output.strip()
  if not v.isAncestor(remote.output.strip(), v.tip):
    return failWith(v, "the store clone is rewound below " & remoteName &
      "/" & branch)

  # The reader's own mark: only forward from it, whatever the clone says.
  let mdir = if markDir.len > 0: markDir else: defaultMarkDir()
  let mdirProblem = markDirRefusal(mdir)
  if mdirProblem.len > 0: return failWith(v, mdirProblem)
  var markErr = ""
  let mark = readMark(mdir, store, markErr)
  if markErr.len > 0: return failWith(v, markErr)
  if mark.found:
    if store.resetEpoch < mark.epoch:
      return failWith(v, "the trust file's reset_epoch " &
        $store.resetEpoch & " is lower than the reader's mark's " &
        $mark.epoch)
    elif store.resetEpoch > mark.epoch:
      if v.inRepo("cat-file", "-e", store.resetTo & "^{commit}").code != 0 or
          not v.isAncestor(store.resetTo, v.tip):
        return failWith(v, "reset_to " & store.resetTo &
          " is not the store tip or an ancestor of it")
    elif v.inRepo("cat-file", "-e", mark.commit & "^{commit}").code != 0 or
        not v.isAncestor(mark.commit, v.tip):
      return failWith(v, "the store is rolled back: its tip " & v.tip &
        " does not descend from the reader's mark " & mark.commit)

  # The grants, and the commits to verify, oldest first.
  var grants = initTable[string, StoreGrant]()
  for g in store.grants: grants[g.principal] = g
  var ownerPrefixes: seq[string]
  for g in store.grants:
    if g.ownerByCreator:
      for p in g.mayWrite: ownerPrefixes.add p
  var listArgs = @["rev-list", "--reverse", "--topo-order", "--parents"]
  if store.signedSince.len > 0:
    if v.inRepo("cat-file", "-e", store.signedSince & "^{commit}").code !=
        0 or not v.isAncestor(store.signedSince, v.tip):
      return failWith(v, "signed_since " & store.signedSince &
        " is not an ancestor of the store tip")
    var boundaryPrincipal = ""
    let b = v.signatureRefusal(store.signedSince, signersCopy,
      trust.sshKeygen, boundaryPrincipal)
    if b.len > 0: return failWith(v, b)
    var boundaryGranted = false
    for g in store.grants:
      if g.principal == boundaryPrincipal and (not g.retired or
          v.isAncestor(store.signedSince, g.onlyAtOrBelow)):
        boundaryGranted = true
    if not boundaryGranted:
      return failWith(v, "signed_since " & store.signedSince &
        " is signed by " & boundaryPrincipal & ", which has no grant")
    let tree = v.inRepo("ls-tree", "-r", "--name-only", "-z",
      store.signedSince)
    if tree.code != 0:
      return failWith(v, "cannot list the tree at signed_since: " &
        tree.said)
    for p in tree.output.split('\0'):
      for pre in ownerPrefixes:
        if p.len > 0 and pathCovered(pre, p):
          return failWith(v, "registry entry " & p &
            " exists at signed_since; the registry must start empty")
    listArgs.add store.signedSince & ".." & v.tip
  else:
    listArgs.add v.tip
  let list = v.inRepo(listArgs)
  if list.code != 0:
    return failWith(v, "cannot list the store's commits: " & list.said)

  var owned = initTable[string, OwnedPath]()
  for line in list.output.splitLines:
    if line.len == 0: continue
    let ids = line.splitWhitespace()
    let c = ids[0]
    if ids.len > 2:
      return failWith(v, "commit " & c & " is a merge; a signed store's " &
        "history is linear")
    var principal = ""
    let sigProblem = v.signatureRefusal(c, signersCopy, trust.sshKeygen,
      principal)
    if sigProblem.len > 0: return failWith(v, sigProblem)
    if principal notin grants:
      return failWith(v, "commit " & c & " is signed by " & principal &
        ", which has no grant for this store")
    let g = grants[principal]
    if g.retired and not v.isAncestor(c, g.onlyAtOrBelow):
      return failWith(v, "commit " & c & " is signed by the retired key of " &
        principal & " above its recorded tip " & g.onlyAtOrBelow)
    var diffArgs = @["diff-tree", "-r", "--no-renames", "--no-commit-id",
      "--name-status", "-z"]
    if ids.len == 1: diffArgs.add "--root"
    else: diffArgs.add ids[1]
    diffArgs.add c
    let diff = v.inRepo(diffArgs)
    if diff.code != 0:
      return failWith(v, "cannot read the changes of " & c)
    let fields = diff.output.split('\0')
    var changes: seq[tuple[status: char, path: string]]
    var k = 0
    while k + 1 < fields.len:
      if fields[k].len > 0:
        changes.add((fields[k][0], fields[k + 1]))
      k += 2
    for (status, p) in changes:
      if badComponent(p):
        return failWith(v, "commit " & c & " writes the malformed path " &
          p.escape)
      var allowed = false
      for pre in g.mayWrite:
        if pathCovered(pre, p): allowed = true
      if not allowed:
        return failWith(v, "commit " & c & ": " & principal &
          " may not write " & p)
      var ownerPrefix = ""
      for pre in ownerPrefixes:
        if pathCovered(pre, p): ownerPrefix = pre
      if ownerPrefix.len > 0:
        var o = owned.getOrDefault(p)
        case status
        of 'A':
          if o.owner.len == 0 or o.released:
            o = OwnedPath(owner: principal, exists: true)
          elif o.owner != principal:
            return failWith(v, "commit " & c & ": " & p & " is owned by " &
              o.owner & "; " & principal & " may not re-create it")
          else:
            o.exists = true
        of 'D':
          if o.owner.len > 0 and
              not v.actsFor(grants, principal, o.owner, c):
            return failWith(v, "commit " & c & ": " & p & " is owned by " &
              o.owner & "; " & principal & " may not delete it")
          o.exists = false
          o.released = false
        else:
          if o.owner.len > 0 and
              not v.actsFor(grants, principal, o.owner, c):
            return failWith(v, "commit " & c & ": " & p & " is owned by " &
              o.owner & "; " & principal & " may not change it")
          if o.owner.len == 0: o.owner = principal
        owned[p] = o
    # Markers count after the commit's own entry changes, so a marker and a
    # re-creation in one commit release nothing. Only a principal that owns
    # nothing by creation (the queue) releases a name.
    if not g.ownerByCreator:
      for (status, p) in changes:
        if status notin {'A', 'M'}: continue
        let ownedPath = releasedPath(ownerPrefixes, p)
        if ownedPath.len == 0 or ownedPath notin owned: continue
        var o = owned[ownedPath]
        if not o.exists and o.owner.len > 0:
          o.released = true
          owned[ownedPath] = o
  let markProblem = writeMark(mdir, store, v.tip, store.resetEpoch)
  if markProblem.len > 0: return failWith(v, markProblem)
  v.ok = true
  true

proc blobId(data: string; hexLen: int): string =
  let framed = "blob " & $data.len & "\0" & data
  if hexLen == 64: toLowerAscii($sha256.digest(framed))
  else: toLowerAscii($sha1.digest(framed))

proc readRecord*(v: StoreView; relPath: string): Option[string] =
  ## The record at ``relPath`` in the verified tip, read from the private
  ## repository; none when it does not exist there, or when its bytes do not
  ## hash to the id the verified tree names (the object was changed after
  ## verification).
  if not v.ok or relPath.len == 0 or relPath.startsWith("-") or
      badComponent(relPath):
    return none(string)
  let spec = v.tip & ":" & relPath
  let id = v.inRepo("rev-parse", "--verify", "--quiet", spec)
  if id.code != 0: return none(string)
  let want = id.output.strip()
  if not isHex(want, [40, 64]): return none(string)
  let r = v.inRepo("cat-file", "blob", want)
  if r.code != 0 or blobId(r.output, want.len) != want: return none(string)
  some(r.output)
