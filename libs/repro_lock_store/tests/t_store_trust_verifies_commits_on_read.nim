## A signed record store is read only through commits its pinned keys signed.
##
## Workspace-Manifests.md, "Verifying record-store commits on read": every
## reader of a signed git-checkout record store verifies each commit it relies
## on against the host's pinned ``allowed_signers`` file, never one taken from
## the store, and refuses otherwise.
##
## What these cases pin, each against real ``git`` and ``ssh-keygen`` and real
## signed commits (no mocks):
##
## - a commit signed by the pinned key is accepted, and its record is read;
## - an unsigned commit, a commit signed by another key, and a commit that
##   writes a kind of record its signer may not write are refused;
## - a missing, tampered, mis-owned or unreadable trust file or signers file
##   refuses; only ENOENT means "no trust file";
## - bytes swapped under a signed object id in the store clone (loose or
##   packed) and a forged commit-graph never reach a reader, because every
##   read happens in a private repository filled through ``index-pack``;
## - merges above the adoption boundary, a rewound checkout, replace refs and
##   a clone configuration that names its own signature program are refused;
## - owner-by-creator: only the principal that created a registry entry may
##   change or delete it, and only the queue's released marker frees a name;
## - a retired key is accepted only at or below the tip recorded at the
##   switch, whatever date its commit carries.
##
## The host trust file's path and the owner it must have are compiled in.
## This test is built with ``-d:reproStoreTrustTestSeam``, which lets the
## REPRO_TEST_STORE_TRUST_* variables point them at a fixture owned by the
## test's own user; a build without the define has no such variables.

import std/[options, os, osproc, posix, strutils, tempfiles, unittest]
import nimcrypto/sha2

import repro_lock_store/store_trust

when not defined(reproStoreTrustTestSeam):
  {.error: "build this test with -d:reproStoreTrustTestSeam".}

# ---------------------------------------------------------------------------
# Fixture helpers
# ---------------------------------------------------------------------------

proc sh(cmd: string; cwd = ""): string =
  let (output, code) = execCmdEx(cmd, workingDir = cwd)
  if code != 0:
    raise newException(OSError, "command failed (" & $code & "): " & cmd &
      "\n" & output)
  output.strip()

proc q(s: string): string = quoteShell(s)

proc realExe(name: string): string =
  ## The resolved, link-free path of a program on PATH, as the trust file must
  ## name it.
  let found = findExe(name)
  doAssert found.len > 0, name & " is not on PATH"
  var buf = newString(4096)
  let r = realpath(found.cstring, buf.cstring)
  doAssert r != nil, "realpath failed for " & found
  $r

proc sha256Hex(data: string): string = toLowerAscii($sha256.digest(data))

proc python(script: string; args: openArray[string]) =
  var cmd = "python3 -I -c " & q(script)
  for a in args: cmd.add(" " & q(a))
  discard sh(cmd)

proc zlibCompress(data: string): string =
  ## Bytes compressed as git compresses an object (zlib, default level).
  let dir = createTempDir("zlib-", "")
  defer: removeDir(dir)
  writeFile(dir / "in", data)
  python("import sys,zlib;open(sys.argv[2],'wb').write(" &
    "zlib.compress(open(sys.argv[1],'rb').read()))", [dir / "in", dir / "out"])
  readFile(dir / "out")

const ForgeCommitGraph = """
import hashlib, struct, sys
path, child, newparent = sys.argv[1], sys.argv[2], sys.argv[3]
data = bytearray(open(path, 'rb').read())
assert data[:4] == b'CGPH'
nchunks = data[6]
chunks = {}
for i in range(nchunks + 1):
    off = 8 + 12 * i
    cid = bytes(data[off:off + 4]); pos = struct.unpack('>Q', data[off + 4:off + 12])[0]
    chunks[cid] = pos
n = struct.unpack('>I', data[chunks[b'OIDF'] + 255 * 4:chunks[b'OIDF'] + 256 * 4])[0]
oids = [bytes(data[chunks[b'OIDL'] + 20 * i:chunks[b'OIDL'] + 20 * (i + 1)]).hex() for i in range(n)]
ci, pi = oids.index(child), oids.index(newparent)
rec = chunks[b'CDAT'] + 36 * ci
data[rec + 20:rec + 24] = struct.pack('>I', pi)
body = bytes(data[:-20])
data[-20:] = hashlib.sha1(body).digest()
open(path, 'wb').write(bytes(data))
"""

type Fixture = object
  root: string           ## the seam anchor: every pinned file lives below it
  trustFile: string
  signers: string
  origin: string         ## the store's "server"
  work: string           ## where the writers commit
  clone: string          ## the reader's store clone
  queueKey, otherKey, regAKey, regBKey, oldKey: string

proc pubLine(principal, key: string): string =
  principal & " namespaces=\"git\" " & readFile(key & ".pub").strip()

proc writeSigners(f: Fixture; lines: openArray[string]) =
  writeFile(f.signers, lines.join("\n") & "\n")
  setFilePermissions(f.signers, {fpUserRead, fpUserWrite, fpGroupRead,
    fpOthersRead})

proc trustText(f: Fixture; extraStore = ""; signedSince = "";
    extraTop = ""): string =
  let git = realExe("git")
  let keygen = realExe("ssh-keygen")
  result = "schema = \"reprobuild.record-store-trust.v1\"\n" &
    "ssh_keygen = \"" & keygen & "\"\n" &
    "git = \"" & git & "\"\n"
  if not keygen.startsWith("/nix/store/"):
    result.add("ssh_keygen_sha256 = \"" & sha256Hex(readFile(keygen)) & "\"\n")
  if not git.startsWith("/nix/store/"):
    result.add("git_sha256 = \"" & sha256Hex(readFile(git)) & "\"\n")
  result.add(extraTop)
  result.add("\n[[store]]\n" &
    "url = \"" & f.origin & "\"\n" &
    "allowed_signers = \"" & f.signers & "\"\n" &
    "allowed_signers_sha256 = \"" & sha256Hex(readFile(f.signers)) & "\"\n")
  if signedSince.len > 0:
    result.add("signed_since = \"" & signedSince & "\"\n")
  result.add("\n[[store.signer]]\n" &
    "principal = \"queue\"\n" &
    "may_write = [\"locks/\", \"landing/r/landed/\", \"landing/r/released/\"]\n" &
    "\n[[store.signer]]\n" &
    "principal = \"reg-a\"\n" &
    "may_write = [\"landing/r/branches/\"]\n" &
    "owner = \"creator\"\n" &
    "\n[[store.signer]]\n" &
    "principal = \"reg-b\"\n" &
    "may_write = [\"landing/r/branches/\"]\n" &
    "owner = \"creator\"\n")
  result.add(extraStore)

proc writeTrust(f: Fixture; text: string) =
  writeFile(f.trustFile, text)
  setFilePermissions(f.trustFile, {fpUserRead, fpUserWrite, fpGroupRead,
    fpOthersRead})

proc commitAs(f: Fixture; key, relPath, content: string; message = "record";
    delete = false; date = ""): string =
  ## One commit in the writers' checkout, signed with ``key`` ("" = unsigned),
  ## pushed to the store's server.
  let w = f.work
  if delete:
    discard sh("git rm -q -- " & q(relPath), w)
  else:
    createDir(w / relPath.parentDir)
    writeFile(w / relPath, content)
    discard sh("git add -- " & q(relPath), w)
  var cmd = "git"
  if key.len > 0:
    cmd.add(" -c gpg.format=ssh -c user.signingkey=" & q(key) &
      " commit -q -S")
  else:
    cmd.add(" -c commit.gpgsign=false commit -q")
  cmd.add(" -m " & q(message))
  if date.len > 0:
    putEnv("GIT_COMMITTER_DATE", date)
    putEnv("GIT_AUTHOR_DATE", date)
  try:
    discard sh(cmd, w)
  finally:
    if date.len > 0:
      delEnv("GIT_COMMITTER_DATE")
      delEnv("GIT_AUTHOR_DATE")
  discard sh("git push -q origin HEAD:main", w)
  sh("git rev-parse HEAD", w)

proc refreshClone(f: Fixture) =
  discard sh("git fetch -q origin", f.clone)
  discard sh("git reset -q --hard origin/main", f.clone)

proc newFixture(): Fixture =
  # The test's own git calls take no user or system configuration.
  putEnv("GIT_CONFIG_NOSYSTEM", "1")
  putEnv("GIT_CONFIG_GLOBAL", "/dev/null")
  putEnv("GIT_AUTHOR_NAME", "t")
  putEnv("GIT_AUTHOR_EMAIL", "t@example.invalid")
  putEnv("GIT_COMMITTER_NAME", "t")
  putEnv("GIT_COMMITTER_EMAIL", "t@example.invalid")
  let root = createTempDir("store-trust-", "")
  setFilePermissions(root, {fpUserRead, fpUserWrite, fpUserExec,
    fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})
  result.root = root
  createDir(root / "etc")
  setFilePermissions(root / "etc", {fpUserRead, fpUserWrite, fpUserExec,
    fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})
  result.trustFile = root / "etc" / "record-store-trust.toml"
  result.signers = root / "etc" / "store.allowed_signers"
  let keys = root / "keys"
  createDir(keys)
  for name in ["queue", "other", "reg-a", "reg-b", "old"]:
    discard sh("ssh-keygen -q -t ed25519 -N '' -C " & name & " -f " &
      q(keys / name))
  result.queueKey = keys / "queue"
  result.otherKey = keys / "other"
  result.regAKey = keys / "reg-a"
  result.regBKey = keys / "reg-b"
  result.oldKey = keys / "old"
  result.origin = root / "origin.git"
  discard sh("git init -q --bare -b main " & q(result.origin))
  result.work = root / "work"
  discard sh("git init -q -b main " & q(result.work))
  discard sh("git remote add origin " & q(result.origin), result.work)
  result.writeSigners([pubLine("queue", result.queueKey),
    pubLine("reg-a", result.regAKey), pubLine("reg-b", result.regBKey)])
  putEnv("REPRO_TEST_STORE_TRUST_FILE", result.trustFile)
  putEnv("REPRO_TEST_STORE_TRUST_ANCHOR", root)
  putEnv("REPRO_TEST_STORE_TRUST_UID", $getuid())
  # Each fixture's reader keeps its marks in its own state directory.
  putEnv("XDG_STATE_HOME", root / "state")

proc cloneStore(f: var Fixture) =
  f.clone = f.root / "clone"
  discard sh("git clone -q -b main " & q(f.origin) & " " & q(f.clone))

proc open(f: Fixture): StoreView =
  let trust = loadHostTrust()
  doAssert trust.kind == htPresent, "trust file refused: " & trust.reason
  let store = findStore(trust, f.origin)
  doAssert store.isSome, "the fixture store is not listed"
  openVerifiedStore(trust, store.get, f.clone, "origin", "main")

proc refusal(f: Fixture): string =
  ## Why the clone is refused, or "ACCEPTED" when it is not, for a case to
  ## assert on in its own body (``check f.refusal().contains(...)``). The
  ## reason is recorded with ``checkpoint`` so a failing check prints it.
  var v = f.open()
  defer: v.close()
  result = if v.ok: "ACCEPTED" else: v.reason
  checkpoint("refusal: " & result)

const LockA = "locks/p/r/" & "a".repeat(40) & ".toml"

proc baseStore(): Fixture =
  ## A store with one record committed by the queue's key, a reader clone of
  ## it, and a trust file pinning it.
  result = newFixture()
  discard result.commitAs(result.queueKey, LockA, "rev = 1\n")
  result.cloneStore()
  result.writeTrust(result.trustText())

# ---------------------------------------------------------------------------
# The cases
# ---------------------------------------------------------------------------

suite "a signed record store is read only through verified commits":

  test "the pinned key's commit is accepted and its record is read":
    let f = baseStore()
    var v = f.open()
    defer: v.close()
    check v.ok
    if not v.ok: echo "  reason: ", v.reason
    check v.readRecord(LockA) == some("rev = 1\n")

  test "an unsigned commit is refused":
    let f = baseStore()
    discard f.commitAs("", LockA, "rev = 2\n")
    f.refreshClone()
    check f.refusal().contains("unsigned")

  test "a commit signed by a key that is not pinned is refused":
    let f = baseStore()
    discard f.commitAs(f.otherKey, LockA, "rev = 2\n")
    f.refreshClone()
    check f.refusal().contains("no pinned key")

  test "a signer writing a record kind it may not write is refused":
    let f = baseStore()
    discard f.commitAs(f.regAKey, "locks/p/r/" & "b".repeat(40) & ".toml",
      "rev = 3\n")
    f.refreshClone()
    check f.refusal().contains("may not write")

  test "a deleted record under an unsigned commit is refused":
    let f = baseStore()
    discard f.commitAs("", LockA, "", delete = true)
    f.refreshClone()
    check f.refusal().contains("unsigned")

  test "a merge above the boundary is refused even when every commit is signed":
    var f = baseStore()
    let base = sh("git rev-parse HEAD", f.work)
    discard sh("git checkout -q -b side", f.work)
    writeFile(f.work / "locks/p/r" / ("c".repeat(40) & ".toml"), "x\n")
    discard sh("git add -A", f.work)
    discard sh("git -c gpg.format=ssh -c user.signingkey=" & q(f.queueKey) &
      " commit -q -S -m side", f.work)
    discard sh("git checkout -q main", f.work)
    writeFile(f.work / "locks/p/r" / ("d".repeat(40) & ".toml"), "y\n")
    discard sh("git add -A", f.work)
    discard sh("git -c gpg.format=ssh -c user.signingkey=" & q(f.queueKey) &
      " commit -q -S -m main", f.work)
    discard sh("git -c gpg.format=ssh -c user.signingkey=" & q(f.queueKey) &
      " merge -q -S --no-ff -m merge side", f.work)
    discard sh("git push -q origin HEAD:main", f.work)
    discard base
    f.refreshClone()
    check f.refusal().contains("merge")

suite "the pinned files":

  test "no trust file at all is absent, not refused":
    let f = newFixture()
    check loadHostTrust().kind == htAbsent
    discard f

  test "a listed store whose signers file is missing refuses":
    let f = baseStore()
    removeFile(f.signers)
    check f.refusal().contains("allowed_signers")

  test "a signers file whose bytes differ from its pinned sha256 refuses":
    let f = baseStore()
    writeFile(f.signers, readFile(f.signers) & "# appended\n")
    check f.refusal().contains("sha256")

  test "a group- or other-writable signers file refuses":
    let f = baseStore()
    setFilePermissions(f.signers, {fpUserRead, fpUserWrite, fpGroupRead,
      fpOthersRead, fpOthersWrite})
    check f.refusal().contains("writable")

  test "a group-writable directory on the trust file's path refuses":
    let f = baseStore()
    setFilePermissions(f.root / "etc", {fpUserRead, fpUserWrite, fpUserExec,
      fpGroupRead, fpGroupWrite, fpGroupExec, fpOthersRead, fpOthersExec})
    let trust = loadHostTrust()
    check trust.kind == htRefused
    check "writable" in trust.reason

  test "a signers entry with a date option, or a key that is not ed25519, refuses":
    let f = baseStore()
    f.writeSigners([pubLine("queue", f.queueKey).replace(
      "namespaces=\"git\"", "namespaces=\"git\",valid-before=\"20991231\"")])
    f.writeTrust(f.trustText())
    check f.refusal().contains("option")

  test "an unreadable trust file refuses instead of counting as absent":
    let f = baseStore()
    setFilePermissions(f.root / "etc", {})
    let trust = loadHostTrust()
    setFilePermissions(f.root / "etc", {fpUserRead, fpUserWrite, fpUserExec,
      fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})
    check trust.kind == htRefused
    check "EACCES" in trust.reason

  test "a path component that is a file refuses (ENOTDIR)":
    let f = newFixture()
    writeFile(f.root / "notadir", "")
    putEnv("REPRO_TEST_STORE_TRUST_FILE", f.root / "notadir" / "trust.toml")
    let trust = loadHostTrust()
    check trust.kind == htRefused
    check "ENOTDIR" in trust.reason

  test "a symbolic-link loop refuses (ELOOP)":
    let f = newFixture()
    createSymlink(f.root / "loop-b", f.root / "loop-a")
    createSymlink(f.root / "loop-a", f.root / "loop-b")
    putEnv("REPRO_TEST_STORE_TRUST_FILE", f.root / "loop-a")
    let trust = loadHostTrust()
    check trust.kind == htRefused
    check "ELOOP" in trust.reason

  test "an unknown key in the trust file refuses":
    let f = baseStore()
    f.writeTrust(f.trustText(extraTop = "verify = false\n"))
    let trust = loadHostTrust()
    check trust.kind == htRefused
    check "unknown key" in trust.reason

  test "a queue grant overlapping an owner-by-creator prefix refuses":
    let f = baseStore()
    f.writeTrust(f.trustText().replace(
      "may_write = [\"locks/\", \"landing/r/landed/\", \"landing/r/released/\"]",
      "may_write = [\"locks/\", \"landing/\"]"))
    let trust = loadHostTrust()
    check trust.kind == htRefused
    check "overlap" in trust.reason

  test "/nix/store's own root:nixbld 1775 shape is the one writable ancestor accepted":
    let git = realExe("git")
    if git.startsWith("/nix/store/"):
      check pathChainRefusal(git, production = true) == ""
    let fixtureDir = createTempDir("nix-shape-", "")
    setFilePermissions(fixtureDir, {fpUserRead, fpUserWrite, fpUserExec,
      fpGroupRead, fpGroupWrite, fpGroupExec, fpOthersRead, fpOthersExec})
    discard sh("chmod +t " & q(fixtureDir))
    writeFile(fixtureDir / "f", "x")
    putEnv("REPRO_TEST_STORE_TRUST_ANCHOR", fixtureDir)
    check "writable" in pathChainRefusal(fixtureDir / "f")

suite "the store clone cannot substitute what the signatures cover":

  test "a record blob swapped in a loose object is refused":
    let f = baseStore()
    let blob = sh("git rev-parse HEAD:" & LockA, f.clone)
    let path = f.clone / ".git/objects" / blob[0 .. 1] / blob[2 .. ^1]
    let forged = "forged\n"
    setFilePermissions(path, {fpUserRead, fpUserWrite})
    writeFile(path, zlibCompress("blob " & $forged.len & "\0" & forged))
    # The swap is real: the clone itself now serves the forged bytes under
    # the id the signed commit names.
    check sh("git cat-file blob HEAD:" & LockA, f.clone) == "forged"
    check f.refusal().contains("fetch")

  test "a record blob swapped inside a pack is refused":
    let f = baseStore()
    discard sh("git repack -q -a -d", f.clone)
    let packs = sh("ls " & q(f.clone / ".git/objects/pack") & "/*.pack")
    let pack = packs.splitLines()[0]
    # Same-length forgery: equal-length text compresses to an equal-length
    # zlib stream, so the pack's offsets and its index still hold, and the
    # index still names the original id.
    let packed = zlibCompress("rev = 1\n")
    let replacement = zlibCompress("rev = 9\n")
    check packed.len == replacement.len
    let data = readFile(pack)
    let at = data.find(packed)
    check at >= 0
    if at >= 0 and packed.len == replacement.len:
      var patched = data
      patched[at ..< at + packed.len] = replacement
      setFilePermissions(pack, {fpUserRead, fpUserWrite})
      writeFile(pack, patched)
      check f.refusal().contains("fetch")

  test "a forged commit-graph cannot hide an unsigned commit":
    let f = baseStore()
    let signedBase = sh("git rev-parse HEAD", f.work)
    let unsigned = f.commitAs("", LockA, "rev = 2\n")
    let tip = f.commitAs(f.queueKey, LockA, "rev = 3\n")
    f.refreshClone()
    discard sh("git -c core.commitGraph=true commit-graph write --reachable",
      f.clone)
    # Rewrite the graph so that the signed tip's parent is the signed base:
    # the unsigned commit between them disappears from any walk that trusts
    # the graph.
    let graph = f.clone / ".git/objects/info/commit-graph"
    setFilePermissions(graph, {fpUserRead, fpUserWrite})
    python(ForgeCommitGraph, [graph, tip, signedBase])
    let walked = sh("git -c core.commitGraph=true rev-list HEAD", f.clone)
    check unsigned notin walked
    var v = f.open()
    defer: v.close()
    check not v.ok
    check "unsigned" in v.reason or "fetch" in v.reason
    if v.ok: echo "  forged graph accepted"

  test "replace refs in the clone are refused":
    let f = baseStore()
    let blob = sh("git rev-parse HEAD:" & LockA, f.clone)
    let forged = sh("printf 'forged\\n' | git hash-object -w --stdin", f.clone)
    discard sh("git replace " & blob & " " & forged, f.clone)
    check f.refusal().contains("replace")

  test "a clone configuration naming its own signature program is refused":
    let f = baseStore()
    let marker = f.root / "marker"
    let prog = f.root / "fake-keygen.sh"
    writeFile(prog, "#!/bin/sh\ntouch " & q(marker) & "\nexit 0\n")
    setFilePermissions(prog, {fpUserRead, fpUserWrite, fpUserExec})
    discard sh("git config gpg.ssh.program " & q(prog), f.clone)
    check f.refusal().contains("configuration")
    check not fileExists(marker)

  test "a checkout rewound below its remote-tracking ref is refused":
    let f = baseStore()
    discard f.commitAs(f.queueKey, LockA, "rev = 2\n")
    f.refreshClone()
    discard sh("git reset -q --hard HEAD~1", f.clone)
    check f.refusal().contains("rewound")

suite "owner-by-creator and retired keys":

  const EntryA = "landing/r/branches/a.toml"
  const MarkerA = "landing/r/released/a"

  test "only the creating principal may change an entry":
    let f = baseStore()
    discard f.commitAs(f.regAKey, EntryA, "session = 1\n")
    discard f.commitAs(f.regBKey, EntryA, "session = 2\n")
    f.refreshClone()
    check f.refusal().contains("owned by reg-a")

  test "a deleted entry is re-created only by its owner, until a release":
    let f = baseStore()
    discard f.commitAs(f.regAKey, EntryA, "session = 1\n")
    discard f.commitAs(f.regAKey, EntryA, "", delete = true)
    discard f.commitAs(f.regBKey, EntryA, "session = 2\n")
    f.refreshClone()
    check f.refusal().contains("owned by reg-a")

  test "after the queue's released marker the next creator owns the entry":
    let f = baseStore()
    discard f.commitAs(f.regAKey, EntryA, "session = 1\n")
    discard f.commitAs(f.regAKey, EntryA, "", delete = true)
    discard f.commitAs(f.queueKey, MarkerA, "released\n")
    discard f.commitAs(f.regBKey, EntryA, "session = 2\n")
    discard f.commitAs(f.regBKey, EntryA, "session = 3\n")
    f.refreshClone()
    var v = f.open()
    defer: v.close()
    check v.ok
    if not v.ok: echo "  reason: ", v.reason

  test "a marker written before the deletion releases nothing":
    let f = baseStore()
    discard f.commitAs(f.regAKey, EntryA, "session = 1\n")
    discard f.commitAs(f.queueKey, MarkerA, "released\n")
    discard f.commitAs(f.regAKey, EntryA, "", delete = true)
    discard f.commitAs(f.regBKey, EntryA, "session = 2\n")
    f.refreshClone()
    check f.refusal().contains("owned by reg-a")

  test "a retired key is accepted only at or below its recorded tip":
    var f = newFixture()
    f.writeSigners([pubLine("queue", f.queueKey), pubLine("old", f.oldKey)])
    let early = f.commitAs(f.oldKey, LockA, "rev = 1\n")
    discard f.commitAs(f.queueKey, LockA, "rev = 2\n")
    # The stolen old key backdates a commit to before the switch.
    discard f.commitAs(f.oldKey, LockA, "rev = 3\n",
      date = "2001-01-01T00:00:00Z")
    f.cloneStore()
    f.writeTrust(f.trustText(extraStore = "\n[[store.retired]]\n" &
      "principal = \"old\"\n" &
      "may_write = [\"locks/\"]\n" &
      "only_at_or_below = \"" & early & "\"\n"))
    check f.refusal().contains("retired")

suite "a retired registrant's paths follow its named successor":

  const EntryA = "landing/r/branches/a.toml"

  proc retiredEntry(principal, tip, successor: string): string =
    "\n[[store.retired]]\n" &
      "principal = \"" & principal & "\"\n" &
      "may_write = [\"landing/r/branches/\"]\n" &
      "owner = \"creator\"\n" &
      "only_at_or_below = \"" & tip & "\"\n" &
      (if successor.len > 0: "successor = \"" & successor & "\"\n" else: "")

  proc successionFixture(): Fixture =
    ## "old" is a registrant whose key is retired; "mid" (the spare key) is
    ## a second retired registrant for chains. reg-a and reg-b stay live.
    result = newFixture()
    result.writeSigners([pubLine("queue", result.queueKey),
      pubLine("reg-a", result.regAKey), pubLine("reg-b", result.regBKey),
      pubLine("old", result.oldKey), pubLine("mid", result.otherKey)])
    discard result.commitAs(result.queueKey, LockA, "rev = 1\n")

  proc refusedTrust(f: Fixture; extraStore: string): HostTrust =
    f.writeTrust(f.trustText(extraStore = extraStore))
    loadHostTrust()

  test "the successor changes and deletes its predecessor's entry above the switch":
    var f = successionFixture()
    let tip = f.commitAs(f.oldKey, EntryA, "session = 1\n")
    discard f.commitAs(f.regAKey, EntryA, "session = 2\n")
    discard f.commitAs(f.regAKey, EntryA, "", delete = true)
    f.cloneStore()
    f.writeTrust(f.trustText(extraStore = retiredEntry("old", tip, "reg-a")))
    var v = f.open()
    defer: v.close()
    check v.ok
    if not v.ok: echo "  reason: ", v.reason

  test "succession follows the named chain":
    var f = successionFixture()
    let t1 = f.commitAs(f.oldKey, EntryA, "session = 1\n")
    let t2 = f.commitAs(f.otherKey, EntryA, "session = 2\n")
    discard f.commitAs(f.regAKey, EntryA, "session = 3\n")
    f.cloneStore()
    f.writeTrust(f.trustText(extraStore = retiredEntry("old", t1, "mid") &
      retiredEntry("mid", t2, "reg-a")))
    var v = f.open()
    defer: v.close()
    check v.ok
    if not v.ok: echo "  reason: ", v.reason

  test "a successor may not re-create a deleted entry without a release":
    var f = successionFixture()
    let tip = f.commitAs(f.oldKey, EntryA, "session = 1\n")
    discard f.commitAs(f.regAKey, EntryA, "", delete = true)
    discard f.commitAs(f.regAKey, EntryA, "session = 2\n")
    f.cloneStore()
    f.writeTrust(f.trustText(extraStore = retiredEntry("old", tip, "reg-a")))
    check f.refusal().contains("owned by old")

  test "a successor's commit at or below the switch tip is refused":
    var f = successionFixture()
    discard f.commitAs(f.oldKey, EntryA, "session = 1\n")
    discard f.commitAs(f.regAKey, EntryA, "session = 2\n")
    let tip = f.commitAs(f.oldKey, LockA.replace("locks/", "landing/r/branches/x/"),
      "session = 3\n")
    f.cloneStore()
    f.writeTrust(f.trustText(extraStore = retiredEntry("old", tip, "reg-a")))
    check f.refusal().contains("owned by old")

  test "a principal that is not the successor is refused":
    var f = successionFixture()
    let tip = f.commitAs(f.oldKey, EntryA, "session = 1\n")
    discard f.commitAs(f.regBKey, EntryA, "session = 2\n")
    f.cloneStore()
    f.writeTrust(f.trustText(extraStore = retiredEntry("old", tip, "reg-a")))
    check f.refusal().contains("owned by old")

  test "with no successor the entry is frozen above the switch":
    var f = successionFixture()
    let tip = f.commitAs(f.oldKey, EntryA, "session = 1\n")
    discard f.commitAs(f.regAKey, EntryA, "session = 2\n")
    f.cloneStore()
    f.writeTrust(f.trustText(extraStore = retiredEntry("old", tip, "")))
    check f.refusal().contains("owned by old")

  test "a successor named by a store record changes nothing":
    var f = successionFixture()
    let tip = f.commitAs(f.oldKey, EntryA, "session = 1\nsuccessor = \"reg-b\"\n")
    discard f.commitAs(f.regBKey, EntryA, "session = 2\n")
    f.cloneStore()
    f.writeTrust(f.trustText(extraStore = retiredEntry("old", tip, "")))
    check f.refusal().contains("owned by old")

  test "bad succession shapes refuse the trust file":
    let f = successionFixture()
    let tip = "b".repeat(40)
    var t = f.refusedTrust(retiredEntry("old", tip, "old"))
    check t.kind == htRefused
    check "names itself" in t.reason
    t = f.refusedTrust(retiredEntry("old", tip, "nobody"))
    check t.kind == htRefused
    check "has no entry" in t.reason
    t = f.refusedTrust(retiredEntry("old", tip, "mid") &
      retiredEntry("mid", tip, "old"))
    check t.kind == htRefused
    check "cycle" in t.reason
    t = f.refusedTrust("successor = \"reg-a\"\n")   # into the last signer
    check t.kind == htRefused
    check "unknown key successor" in t.reason

  test "a successor whose grant misses its predecessor's owner prefix refuses":
    let f = successionFixture()
    # The queue is never a registrant's successor: its grant cannot cover
    # landing/r/branches/.
    let t = f.refusedTrust(retiredEntry("old", "b".repeat(40), "queue"))
    check t.kind == htRefused
    check "does not cover" in t.reason

suite "the review's added cases":

  test "a retired key's commits at or below its tip are accepted":
    var f = newFixture()
    f.writeSigners([pubLine("queue", f.queueKey), pubLine("old", f.oldKey)])
    let early = f.commitAs(f.oldKey, LockA, "rev = 1\n")
    discard f.commitAs(f.queueKey, LockA, "rev = 2\n")
    f.cloneStore()
    f.writeTrust(f.trustText(extraStore = "\n[[store.retired]]\n" &
      "principal = \"old\"\n" &
      "may_write = [\"locks/\"]\n" &
      "only_at_or_below = \"" & early & "\"\n"))
    var v = f.open()
    defer: v.close()
    check v.ok
    if not v.ok: echo "  reason: ", v.reason
    check v.readRecord(LockA) == some("rev = 2\n")

  test "one key listed under two principals refuses":
    let f = baseStore()
    f.writeSigners([pubLine("queue", f.queueKey),
      pubLine("reg-a", f.queueKey)])
    f.writeTrust(f.trustText())
    check f.refusal().contains("twice")

  test "a missing trust file under a writable directory refuses":
    let f = newFixture()
    setFilePermissions(f.root / "etc", {fpUserRead, fpUserWrite, fpUserExec,
      fpGroupRead, fpGroupWrite, fpGroupExec, fpOthersRead, fpOthersExec})
    let trust = loadHostTrust()
    check trust.kind == htRefused
    check "not root's" in trust.reason

  test "a registry entry existing at signed_since refuses":
    var f = newFixture()
    discard f.commitAs(f.regAKey, "landing/r/branches/a.toml", "session = 1\n")
    let boundary = f.commitAs(f.queueKey, LockA, "rev = 1\n")
    f.cloneStore()
    f.writeTrust(f.trustText(signedSince = boundary))
    check f.refusal().contains("must start empty")

  test "a clone configuration with an include refuses":
    let f = baseStore()
    discard sh("git config include.path /dev/null", f.clone)
    check f.refusal().contains("include.path")

suite "a reader only moves forward from its own mark":

  proc markText(f: Fixture): string =
    let dir = f.root / "state" / "reprobuild" / "record-store-marks"
    for kind, path in walkDir(dir):
      if kind == pcFile and ".tmp-" notin path: return readFile(path)
    ""

  proc markCommit(f: Fixture): string =
    for line in f.markText.splitLines:
      if line.startsWith("commit = "): return line["commit = ".len .. ^1]
    ""

  proc rewindClone(f: Fixture; commit: string) =
    ## What an attacker who controls the clone does: HEAD and the
    ## remote-tracking ref both go back.
    discard sh("git reset -q --hard " & commit, f.clone)
    discard sh("git update-ref refs/remotes/origin/main " & commit, f.clone)

  proc withReset(text: string; epoch: int; to: string): string =
    ## The trust text with a reset in the store's own table (once).
    let at = text.find("allowed_signers_sha256 = ")
    let eol = text.find('\n', at)
    text[0 .. eol] & "reset_epoch = " & $epoch & "\nreset_to = \"" & to &
      "\"\n" & text[eol + 1 .. ^1]

  template accepted(f: Fixture) =
    block:
      var v = f.open()
      defer: v.close()
      check v.ok
      if not v.ok: echo "  reason: ", v.reason

  test "the first read adopts the verified tip, and a fast-forward moves it":
    var f = newFixture()
    let t1 = f.commitAs(f.queueKey, LockA, "rev = 1\n")
    f.cloneStore()
    f.writeTrust(f.trustText())
    check f.markText == ""
    f.accepted()
    check f.markCommit == t1
    let t2 = f.commitAs(f.queueKey, LockA, "rev = 2\n")
    f.refreshClone()
    f.accepted()
    check f.markCommit == t2

  test "a clone rewound to an older signed state is refused":
    var f = newFixture()
    let t1 = f.commitAs(f.queueKey, LockA, "rev = 1\n")
    let t2 = f.commitAs(f.queueKey, LockA, "rev = 2\n")
    f.cloneStore()
    f.writeTrust(f.trustText())
    f.accepted()
    check f.markCommit == t2
    f.rewindClone(t1)
    check f.refusal().contains("rolled back")
    check f.markCommit == t2

  test "a refused read leaves the mark where it was":
    var f = newFixture()
    let t1 = f.commitAs(f.queueKey, LockA, "rev = 1\n")
    f.cloneStore()
    f.writeTrust(f.trustText())
    f.accepted()
    discard f.commitAs("", LockA, "rev = 2\n")
    f.refreshClone()
    check f.refusal().contains("unsigned")
    check f.markCommit == t1

  test "an operator reset in the trust file is honoured, and only forward":
    var f = newFixture()
    let t1 = f.commitAs(f.queueKey, LockA, "rev = 1\n")
    let t2 = f.commitAs(f.queueKey, LockA, "rev = 2\n")
    f.cloneStore()
    f.writeTrust(f.trustText())
    f.accepted()
    f.rewindClone(t1)
    # A reset to a commit the tip does not descend from is refused.
    f.writeTrust(f.trustText().withReset(1, t2))
    check f.refusal().contains("reset_to")
    check f.markCommit == t2
    # The operator's reset to t1 is accepted and adopted with its epoch.
    f.writeTrust(f.trustText().withReset(1, t1))
    f.accepted()
    check f.markCommit == t1
    check "epoch = 1" in f.markText
    # A trust file rolled back to a lower epoch refuses.
    f.writeTrust(f.trustText())
    check f.refusal().contains("reset_epoch")

  test "a mark file anyone else can write refuses":
    var f = newFixture()
    discard f.commitAs(f.queueKey, LockA, "rev = 1\n")
    f.cloneStore()
    f.writeTrust(f.trustText())
    f.accepted()
    let dir = f.root / "state" / "reprobuild" / "record-store-marks"
    for kind, path in walkDir(dir):
      if kind == pcFile:
        setFilePermissions(path, {fpUserRead, fpUserWrite, fpGroupRead,
          fpGroupWrite})
    check f.refusal().contains("only it can write")
