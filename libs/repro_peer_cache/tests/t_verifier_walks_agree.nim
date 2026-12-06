## The three verifier walks -- local, portable and peer -- give the SAME
## verdict (unchanged, or changed) for every case of one shared corpus.
##
## Spec: Edge-Derived-Identities.md §3.5, owner decision 2026-10-27 (decision
## 12 in §10): there is exactly one function that maps a resolved path and
## the kind of observation to an identity, all three walks call it, and "a
## differential test runs the three walks over one shared corpus and
## requires every walk to give the same verdict". The corpus is the one that
## rider lists: symbolic links to a file, to a directory, dangling,
## retargeted to equal bytes, and replaced by a regular file with the
## target's bytes; an absent path that becomes an empty file; a changed
## executable bit; a directory that gains an entry; a special file.
##
## Every case states the verdict it expects, and every case first checks the
## unmutated state, which must be "unchanged" on every walk (the positive
## control): a walk that called everything "changed" -- or recorded nothing
## and so could not tell -- cannot pass. One case expects "unchanged" after
## its mutation, for the same reason.
##
## THE WALKS, each driven through its production entry point:
##   * local: `recordActionResult` then `lookupActionResult`, under each of
##     the three input-check policies. The local record carries no access
##     kind, so every local input is a READ (an enumerated directory is
##     recorded through `enumeratedDirectories`).
##   * portable: `portable_memo.currentIdentity` of a `pikRead` (or
##     `pikEnumeration`) path-set entry, before and after, under a tracked
##     `project` root.
##   * peer: `two_phase.observedIdentity`, before and after.
##
## MOCK POLICY: none. Real files, symbolic links, directories and FIFOs in a
## temporary directory.

import std/[options, os, strutils, tempfiles, times, unittest]
when defined(posix):
  import std/posix

import repro_hash
import repro_local_store
import repro_local_store/portable_fingerprint
import repro_local_store/portable_memo
import repro_peer_cache/two_phase

type
  Walk = enum
    wLocal = "local"
    wPortable = "portable"
    wPeer = "peer"

  Corpus = object
    name: string
    enumerated: bool
    expectChanged: bool
    setup: proc (dir: string): string {.closure.}
      ## Builds the case under `dir`; returns the observed path.
    mutate: proc (dir, input: string) {.closure.}

proc weakFor(text: string): ContentDigest =
  var payload = newSeq[byte](text.len)
  for i, ch in text:
    payload[i] = byte(ord(ch))
  blake3DomainDigest(payload, hdActionFingerprint)

when defined(posix):
  # `std/posix` does not bind `utimensat(2)`, and `setLastModificationTime`
  # rounds through `times.Time`; a case that restores an mtime needs it
  # bit-exact, or the local walk sees a metadata change the case did not make.
  let atFdCwd {.importc: "AT_FDCWD", header: "<fcntl.h>".}: cint
  proc utimensatRaw(dirfd: cint; path: cstring; times: ptr Timespec;
                    flags: cint): cint
    {.importc: "utimensat", header: "<sys/stat.h>".}

  proc keepingTimes(path: string; body: proc ()) =
    ## Runs `body`, then puts `path`'s atime and mtime back to the
    ## nanosecond.
    var saved: Stat
    doAssert stat(path.cstring, saved) == 0
    body()
    var ts: array[2, Timespec]
    ts[0] = saved.st_atim
    ts[1] = saved.st_mtim
    doAssert utimensatRaw(atFdCwd, path.cstring, addr ts[0], 0) == 0

proc settle() =
  ## Lets the clock move, so a timestamp-policy comparison is not decided by
  ## two writes landing in one tick.
  sleep(15)

proc relink(target, link: string) =
  removeFile(link)
  createSymlink(target, link)

proc localVerdict(c: Corpus; policy: FileFingerprintPolicy;
                  mutated: bool): bool =
  ## Whether the local walk, under `policy`, calls the case's input changed.
  let dir = createTempDir("repro-walks-agree-", "")
  defer: removeDir(dir)
  let input = c.setup(dir)
  var cache = openActionCache(dir / ".cache", attachShm = false)
  let cas = openLocalCas(dir / ".cas")
  let weak = weakFor(c.name & "/" & $policy)
  discard cache.recordActionResult(cas, weak, policy, [input], [],
    outputRoot = dir, storeOutputBlobs = false,
    enumeratedDirectories =
      (if c.enumerated: @[input] else: newSeq[string]()))
  settle()
  if mutated:
    c.mutate(dir, input)
  let found = cache.lookupActionResult(cas, weak, policy,
    verifyOutputBlobs = false, outputRoot = dir)
  checkpoint("local lookup: " & $found.status & " " & found.message)
  found.status != aclHit

proc verdict(walk: Walk; c: Corpus; mutated: bool): bool =
  ## Whether `walk` calls the case's input changed, with the mutation applied
  ## when `mutated`. A fresh tree per call, so no walk sees another's state.
  ## The LOCAL leg is the content-keyed comparison (`ffpChecksum`), the one
  ## that evaluates an identity for every input. Under `ffpTimestamp`, and
  ## under `ffpHybrid` while metadata is unchanged, the local walk trusts a
  ## file's (or a link's own) size and mtime by the policies' design
  ## (Incremental-Invalidation.md §"Symlink inputs", last paragraph), so a
  ## case such as "the file behind an unchanged link changes" is not an
  ## identity question there; those policies are covered for the kind and
  ## the executable bit by the separate test below.
  if walk == wLocal:
    return localVerdict(c, ffpChecksum, mutated)
  let dir = createTempDir("repro-walks-agree-", "")
  defer: removeDir(dir)
  let input = c.setup(dir)
  case walk
  of wLocal:
    false   # answered above
  of wPortable:
    let roots = [LogicalRoot(label: "project", path: dir, kind: lrkTracked)]
    let logical = toLogicalPath(roots, input)
    require logical.kind == lpkTracked
    let entry = PathSetEntry(
      kind: (if c.enumerated: pikEnumeration else: pikRead),
      path: logical.label & ":" & logical.rel, role: irObserved)
    let before = currentIdentity(roots, entry)
    require before.isSome
    # The identity the shared function produced is one the published record
    # codec (`rbpm-v3`) parses and re-emits unchanged: the grammar is spelled
    # in `input_identity` (producing) and in `portable_fingerprint`'s
    # `identityParts` / `identityFromParts` (codec), and this keeps the two
    # from drifting apart.
    var parts: IdentityParts
    check identityParts(entry.kind, before.get(), parts)
    var reemitted = ""
    check identityFromParts(entry.kind, parts, reemitted)
    check reemitted == before.get()
    settle()
    if mutated:
      c.mutate(dir, input)
    currentIdentity(roots, entry) != before
  of wPeer:
    let before = observedIdentity(input, c.enumerated)
    settle()
    if mutated:
      c.mutate(dir, input)
    observedIdentity(input, c.enumerated) != before

proc corpus(): seq[Corpus] =
  result.add Corpus(name: "a file's content changes", expectChanged: true,
    setup: proc (dir: string): string =
      writeFile(dir / "f.txt", "one")
      dir / "f.txt",
    mutate: proc (dir, input: string) = writeFile(input, "two"))

  result.add Corpus(
    name: "a file rewritten with identical bytes and its mtime restored",
    expectChanged: false,
    setup: proc (dir: string): string =
      writeFile(dir / "f.txt", "same")
      dir / "f.txt",
    mutate: proc (dir, input: string) =
      when defined(posix):
        keepingTimes(input, proc () = writeFile(input, "same"))
      else:
        let t = getLastModificationTime(input)
        writeFile(input, "same")
        setLastModificationTime(input, t))

  result.add Corpus(name: "an absent path becomes an empty file",
    expectChanged: true,
    setup: proc (dir: string): string = dir / "absent.h",
    mutate: proc (dir, input: string) = writeFile(input, ""))

  result.add Corpus(name: "a directory the action enumerated gains an entry",
    enumerated: true, expectChanged: true,
    setup: proc (dir: string): string =
      createDir(dir / "d")
      writeFile(dir / "d" / "a", "a")
      dir / "d",
    mutate: proc (dir, input: string) = writeFile(input / "b", "b"))

  result.add Corpus(
    name: "a member of an enumerated directory becomes a directory",
    enumerated: true, expectChanged: true,
    setup: proc (dir: string): string =
      createDir(dir / "d")
      writeFile(dir / "d" / "a", "a")
      dir / "d",
    mutate: proc (dir, input: string) =
      removeFile(input / "a")
      createDir(input / "a"))

  when defined(posix):
    # Membership is which entries exist and which are directories
    # (`input_identity.membershipName`); whether a non-directory member is a
    # file or a link to one is the member's own identity, read or probed.
    # The local walk used to digest `walkDir`'s four-way kind, so it alone
    # called this changed.
    result.add Corpus(
      name: "a member file of an enumerated directory becomes a link to a file",
      enumerated: true, expectChanged: false,
      setup: proc (dir: string): string =
        createDir(dir / "d")
        writeFile(dir / "d" / "a", "a")
        writeFile(dir / "elsewhere", "a")
        dir / "d",
      mutate: proc (dir, input: string) =
        removeFile(input / "a")
        createSymlink(dir / "elsewhere", input / "a"))

  when defined(posix):
    result.add Corpus(name: "a file's executable bit is set",
      expectChanged: true,
      setup: proc (dir: string): string =
        writeFile(dir / "tool", "#!/bin/sh\n")
        dir / "tool",
      mutate: proc (dir, input: string) =
        setFilePermissions(input, getFilePermissions(input) + {fpUserExec}))

    result.add Corpus(
      name: "a link to a file is retargeted at another file with equal bytes",
      expectChanged: true,
      setup: proc (dir: string): string =
        writeFile(dir / "a.txt", "payload")
        writeFile(dir / "b.txt", "payload")
        createSymlink("a.txt", dir / "link")
        dir / "link",
      mutate: proc (dir, input: string) = relink("b.txt", input))

    result.add Corpus(
      name: "a link to a file is replaced by a regular file with its bytes",
      expectChanged: true,
      setup: proc (dir: string): string =
        writeFile(dir / "a.txt", "payload")
        createSymlink("a.txt", dir / "link")
        dir / "link",
      mutate: proc (dir, input: string) =
        removeFile(input)
        writeFile(input, "payload"))

    result.add Corpus(name: "the file behind an unchanged link changes",
      expectChanged: true,
      setup: proc (dir: string): string =
        writeFile(dir / "a.txt", "one")
        createSymlink("a.txt", dir / "link")
        dir / "link",
      mutate: proc (dir, input: string) = writeFile(dir / "a.txt", "two"))

    result.add Corpus(
      name: "a link to a directory is retargeted at an equal directory",
      expectChanged: true,
      setup: proc (dir: string): string =
        for d in ["da", "db"]:
          createDir(dir / d)
          writeFile(dir / d / "x", "x")
        createSymlink("da", dir / "link")
        dir / "link",
      mutate: proc (dir, input: string) = relink("db", input))

    result.add Corpus(
      name: "a dangling link is retargeted at another absent target",
      expectChanged: true,
      setup: proc (dir: string): string =
        createSymlink("gone-1", dir / "link")
        dir / "link",
      mutate: proc (dir, input: string) = relink("gone-2", input))

    result.add Corpus(name: "a dangling link's target appears",
      expectChanged: true,
      setup: proc (dir: string): string =
        createSymlink("later", dir / "link")
        dir / "link",
      mutate: proc (dir, input: string) = writeFile(dir / "later", ""))

    result.add Corpus(name: "a special file is replaced by a regular file",
      expectChanged: true,
      setup: proc (dir: string): string =
        doAssert mkfifo(cstring(dir / "fifo"), 0o600) == 0
        dir / "fifo",
      mutate: proc (dir, input: string) =
        removeFile(input)
        writeFile(input, ""))

suite "t_verifier_walks_agree":
  for c in corpus():
    let c = c
    test "every walk agrees: " & c.name:
      for walk in Walk:
        checkpoint($walk)
        check not verdict(walk, c, mutated = false)
        check verdict(walk, c, mutated = true) == c.expectChanged

  when defined(posix):
    test "a PROBE of a link binds the link and what it lands on, never bytes":
      # Only the portable walk records probes (the local record has no access
      # kind; the peer PathSet has none either). A probe observed that a link
      # stands there, where it points, and what it lands on (`rbpm-v5`):
      # retargeting it is a change, and so is setting the executable bit of
      # its target (a tool testing execute permission follows the link); a
      # change to the bytes behind it is not (the shared function's PROBE
      # grammar).
      proc probeOf(dir, path: string): string =
        let roots = [LogicalRoot(label: "project", path: dir,
          kind: lrkTracked)]
        let entry = PathSetEntry(kind: pikProbe, path: "project:link",
          role: irObserved)
        currentIdentity(roots, entry).get()
      let dir = createTempDir("repro-walks-probe-", "")
      defer: removeDir(dir)
      writeFile(dir / "a.txt", "one")
      writeFile(dir / "b.txt", "one")
      createSymlink("a.txt", dir / "link")
      setFilePermissions(dir / "a.txt", {fpUserRead, fpUserWrite})
      let before = probeOf(dir, dir / "link")
      check before == "symlink:9:rel:a.txt=>file"
      writeFile(dir / "a.txt", "two")
      check probeOf(dir, dir / "link") == before
      setFilePermissions(dir / "a.txt", {fpUserRead, fpUserWrite, fpUserExec})
      check probeOf(dir, dir / "link") == "symlink:9:rel:a.txt=>exec"
      setFilePermissions(dir / "a.txt", {fpUserRead, fpUserWrite})
      relink("b.txt", dir / "link")
      check probeOf(dir, dir / "link") != before

    test "a PROBE of a regular file binds its executable bit":
      # A compiler driver searching for a helper (`gcc -B dir/` probing
      # `dir/as`) tests execute permission and runs the helper only when
      # the bit is set, without reading it. Setting the bit therefore
      # changes what the action does, and the probe's identity must move.
      proc probeOf(dir: string): string =
        let roots = [LogicalRoot(label: "project", path: dir,
          kind: lrkTracked)]
        let entry = PathSetEntry(kind: pikProbe, path: "project:as",
          role: irObserved)
        currentIdentity(roots, entry).get()
      let dir = createTempDir("repro-walks-probe-exec-", "")
      defer: removeDir(dir)
      writeFile(dir / "as", "#!/bin/sh\nexit 1\n")
      setFilePermissions(dir / "as", {fpUserRead, fpUserWrite})
      let plain = probeOf(dir)
      check plain == "file"
      setFilePermissions(dir / "as", {fpUserRead, fpUserWrite, fpUserExec})
      let executable = probeOf(dir)
      check executable == "exec"
      # The codec's parser and its inverse take the new form, and nothing
      # else: a probe still carries no digest.
      for identity in [plain, executable]:
        checkpoint(identity)
        var parts: IdentityParts
        require identityParts(pikProbe, identity, parts)
        check parts.entryKind == iekFile
        check parts.executable == (identity == "exec")
        var back = ""
        require identityFromParts(pikProbe, parts, back)
        check back == identity
      var withDigest = IdentityParts(entryKind: iekFile, executable: true,
        digest: repeat('a', 64))
      var refused = ""
      check not identityFromParts(pikProbe, withDigest, refused)
      # Only a regular file has an executable form.
      check not identityFromParts(pikProbe,
        IdentityParts(entryKind: iekDirectory, executable: true), refused)

    test "the local walk sees a link to a special file retargeted, under every policy":
      # Found by the independent review: a link that resolves to a device is
      # `ffkOther`, whose size and mtime are zeroed, so the LINK's own size
      # and mtime -- the only retarget signal a metadata-validated policy has
      # -- were thrown away, and `in -> /dev/null` retargeted at `/dev/zero`
      # compared equal under `ffpTimestamp` and an unchanged-metadata
      # `ffpHybrid`. Like a link to a directory (`linkedDirectoryIdentity`),
      # it now carries a digest of its target text.
      let c = Corpus(name: "a link to a device is retargeted at another device",
        expectChanged: true,
        setup: proc (dir: string): string =
          createSymlink("/dev/null", dir / "in")
          dir / "in",
        mutate: proc (dir, input: string) = relink("/dev/zero", input))
      for policy in [ffpTimestamp, ffpChecksum, ffpHybrid]:
        checkpoint($policy)
        check not localVerdict(c, policy, mutated = false)
        check localVerdict(c, policy, mutated = true)

    test "the local walk sees a changed executable bit under every policy":
      # D7 / §2.1's file-mode gap: `chmod` moves no size and no mtime, so a
      # metadata-validated policy sees it only if the recorded metadata
      # carries the bit; a content-keyed one only if the identity does.
      var c: Corpus
      for candidate in corpus():
        if candidate.name == "a file's executable bit is set":
          c = candidate
      require c.setup != nil
      for policy in [ffpTimestamp, ffpChecksum, ffpHybrid]:
        checkpoint($policy)
        check not localVerdict(c, policy, mutated = false)
        check localVerdict(c, policy, mutated = true)
