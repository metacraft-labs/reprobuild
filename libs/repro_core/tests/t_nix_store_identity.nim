## `nix_store_identity` names a `/nix/store` access by its store path and the
## NAR hash the store registered for it (Edge-Derived-Identities.md § 3.2,
## the amendment of 2026-11-29 "the Nix store root", items 3 to 5).
##
## MOCK POLICY. The registered cases run the host's real Nix against the
## host's real store, and compare with an independent oracle the module does
## not use: `nix-store --query --hash` (Nix's base-32 form), converted to SRI
## by `nix hash convert`. Some cases put something else where `nix` is
## expected, and none of them is a mock of Nix:
##
## * `false` (the coreutils binary) stands in for a Nix that fails, the one
##   behaviour of a broken or unreachable store a test can produce without
##   breaking the host's daemon. The same binary is also a TRIPWIRE in the
##   cases that must not ask the store at all: any start of it would turn
##   the answer unqueryable, and `storeQueries` / `nixStarts` count it;
## * a path that does not exist (`/nonexistent/…`), for a Nix that cannot be
##   started;
## * a counting wrapper script that records each start in a file and then
##   execs the REAL `nix` with the same arguments. It changes nothing Nix
##   sees; it only lets the test count the store queries instead of inferring
##   memoisation from elapsed time (the pattern `REPRO_FOREIGN_ENV_NIX`
##   exists for).
##
## Without Nix on the host the registered cases are skipped and say so; the
## classification cases need no Nix.

import std/[atomics, os, osproc, strutils, tempfiles, unittest]

import repro_core/nix_store_identity
from repro_core/nix_store_roots import nixStoreDir
import repro_test_support/reasoned_skip

const NoNixReason =
  "nix not on PATH; this case asks the host's real Nix store"

const
  Store = "/nix/store"
  FakeHash = "00000000000000000000000000000000"
    ## 32 valid base-32 characters that name no registered path.
  LetterHash = "m1kwp7bxnlri7nm9x9x8br0d4zlr95f9"
    ## A valid hash with letters in it, so its uppercase form differs.
  SriA = "sha256-" & repeat('A', 43) & "="
  SriB = "sha256-" & repeat('B', 43) & "="
    ## Well-formed sha256 SRI hashes (base64 of 32 bytes).

proc hostNix(): string = findExe("nix")

proc storePathOfProgram(name: string): string =
  ## The store path the host's `name` lives in, or "" off Nix.
  let exe = findExe(name)
  if exe.len == 0:
    return ""
  let resolved = expandFilename(exe)
  if not resolved.startsWith(Store & "/"):
    return ""
  let rest = resolved[Store.len + 1 .. ^1]
  Store & "/" & rest.split('/')[0]

type GatedNix = object
  ## A `nix` held in flight: the wrapper script records that it started,
  ## then waits until the test releases it, then execs the REAL `nix` with
  ## the same arguments. It changes nothing Nix sees; it only lets a test
  ## act while a query is certainly running, instead of racing a ~150 ms
  ## call.
  dir: string
  wrapper: string

proc newGatedNix(): GatedNix =
  result.dir = createTempDir("repro-nix-gate-", "")
  result.wrapper = result.dir / "nix"
  writeFile(result.wrapper, "#!/bin/sh\n" &
    "echo x >> " & quoteShell(result.dir / "started") & "\n" &
    "while [ ! -e " & quoteShell(result.dir / "release") & " ]; do\n" &
    "  sleep 0.01\ndone\n" &
    "exec " & quoteShell(hostNix()) & " \"$@\"\n")
  setFilePermissions(result.wrapper, {fpUserRead, fpUserWrite, fpUserExec})

proc waitStarted(g: GatedNix; timeoutMs = 10_000): bool =
  var waited = 0
  while not fileExists(g.dir / "started") and waited < timeoutMs:
    sleep(5)
    waited += 5
  fileExists(g.dir / "started")

proc release(g: GatedNix) = writeFile(g.dir / "release", "")

proc starts(g: GatedNix): int =
  if fileExists(g.dir / "started"):
    readFile(g.dir / "started").countLines() - 1
  else: 0

proc close(g: GatedNix) =
  g.release()  # never leave a wrapper waiting
  removeDir(g.dir)

proc oracleNarHash(storePath: string): string =
  ## The registered NAR hash in SRI form, by two Nix commands the module does
  ## not run.
  let (b32, c1) = execCmdEx("nix-store --query --hash " &
    quoteShell(storePath))
  doAssert c1 == 0, b32
  let (sri, c2) = execCmdEx("nix hash convert --hash-algo sha256 --to sri " &
    quoteShell(b32.strip()))
  doAssert c2 == 0, sri
  sri.strip()

suite "classifying a store access":

  test "a path outside the store is outside the store":
    let q = storePathName("/usr/lib/libc.so.6", Store)
    check not q.ok
    check q.failure.kind == nsqOutsideStore
    check "/usr/lib/libc.so.6" in q.failure.detail

  test "a path that only shares the store's prefix is outside the store":
    check storePathName("/nix/storefront/x", Store).failure.kind ==
      nsqOutsideStore

  test "a deep read names its store path's basename":
    let q = storePathName(Store & "/" & FakeHash &
      "-glibc-2.42-61/lib/ld-linux-x86-64.so.2", Store)
    check q.ok
    check q.basename == FakeHash & "-glibc-2.42-61"

  test "the store path itself names its basename":
    let q = storePathName(Store & "/" & FakeHash & "-glibc-2.42-61", Store)
    check q.ok
    check q.basename == FakeHash & "-glibc-2.42-61"

  test "the store directory itself is refused":
    for p in [Store, Store & "/"]:
      let q = storePathName(p, Store)
      check not q.ok
      check q.failure.kind == nsqRefused
      check Store in q.failure.detail

  test "store-internal paths are refused":
    for (p, name) in [(Store & "/.links/0abc", ".links"),
                      (Store & "/.links", ".links"),
                      (Store & "/trash/x", "trash"), (Store & "/trash", "trash")]:
      let q = storePathName(p, Store)
      check not q.ok
      check q.failure.kind == nsqRefused
      check name in q.failure.detail

  test "a name that is not <hash>-<name> is not a store path":
    for bad in ["short-x", FakeHash, FakeHash & "-",
                "e" & FakeHash[1 .. ^1] & "-x",       # e is not base-32
                LetterHash.toUpperAscii() & "-x",
                FakeHash & "-a b",
                # Nix's checkName: `.` and `..`, alone or as the first
                # dash-separated component.
                FakeHash & "-.", FakeHash & "-..", FakeHash & "-.-x",
                FakeHash & "-..-x"]:
      let q = storePathName(Store & "/" & bad & "/f", Store)
      check not q.ok
      check q.failure.kind == nsqNotStorePath

  test "a name that starts with a dot is a store path, as Nix allows":
    # Real store paths are named like this (`…-.gitignore`, `…-.yarnrc.yml`).
    for good in [FakeHash & "-.gitignore", FakeHash & "-.hidden",
                 FakeHash & "-..x", FakeHash & "-.x-y"]:
      let q = storePathName(Store & "/" & good & "/f", Store)
      check q.ok
      check q.basename == good

  test "a path with '.' or '..' beneath the store is refused, not renamed":
    for unresolved in [
        Store & "/" & FakeHash & "-x/../../etc/passwd",
        Store & "/" & FakeHash & "-x/../" & LetterHash & "-y/lib",
        Store & "/" & FakeHash & "-x/./lib",
        Store & "/" & FakeHash & "-x//lib",
        Store & "/../etc"]:
      let q = storePathName(unresolved, Store)
      check not q.ok
      check q.failure.kind == nsqRefused
      check "not a resolved path" in q.failure.detail

  test "a default-constructed answer binds nothing":
    check default(NixStoreQuery).kind != nsqBound
    check NixStorePathName(ok: true).failure.kind != nsqBound

  test "another store directory is classified against itself":
    let q = storePathName("/opt/st/" & FakeHash & "-x/bin/y", "/opt/st")
    check q.ok
    check q.basename == FakeHash & "-x"
    check storePathName(Store & "/" & FakeHash & "-x", "/opt/st").failure.kind ==
      nsqOutsideStore

suite "the NAR hash of a store path":

  test "a registered path is bound by the store's registered NAR hash":
    if hostNix().len == 0:
      skip(NoNixReason)
    else:
      let p = storePathOfProgram("nix")
      require p.len > 0
      let ids = newNixStoreIdentities(Store)
      let q = ids.identityOf(p.extractFilename)
      check q.kind == nsqBound
      check q.basename == p.extractFilename
      check q.narHash == oracleNarHash(p)
      check q.narHash.startsWith("sha256-")

  test "an unregistered path is unregistered, and names the path":
    if hostNix().len == 0:
      skip(NoNixReason)
    else:
      let ids = newNixStoreIdentities(Store)
      let q = ids.identityOf(FakeHash & "-nothing")
      check q.kind == nsqUnregistered
      check q.narHash.len == 0
      check (FakeHash & "-nothing") in q.detail

  test "one batched query answers a mix, each path for itself":
    if hostNix().len == 0:
      skip(NoNixReason)
    else:
      let a = storePathOfProgram("nix")
      let b = storePathOfProgram("bash")
      require a.len > 0 and b.len > 0
      let ids = newNixStoreIdentities(Store)
      ids.prefetch([a.extractFilename, FakeHash & "-nothing",
                    b.extractFilename])
      check ids.storeQueries == 1
      check ids.identityOf(a.extractFilename).narHash == oracleNarHash(a)
      check ids.identityOf(b.extractFilename).narHash == oracleNarHash(b)
      check ids.identityOf(FakeHash & "-nothing").kind == nsqUnregistered
      check ids.storeQueries == 1

  test "a path is asked of the store once per run":
    if hostNix().len == 0:
      skip(NoNixReason)
    else:
      let dir = createTempDir("repro-nix-identity-", "")
      defer: removeDir(dir)
      let counter = dir / "starts"
      let wrapper = dir / "nix"
      writeFile(wrapper, "#!/bin/sh\necho x >> " & quoteShell(counter) &
        "\nexec " & quoteShell(hostNix()) & " \"$@\"\n")
      setFilePermissions(wrapper, {fpUserRead, fpUserWrite, fpUserExec})
      let p = storePathOfProgram("nix")
      let ids = newNixStoreIdentities(Store, nix = wrapper)
      for _ in 0 ..< 3:
        check ids.identityOf(p.extractFilename).kind == nsqBound
      ids.prefetch([p.extractFilename])
      check ids.storeQueries == 1
      # Every start of `nix` is counted twice over: by the module, and by the
      # wrapper outside it. They must agree, and on a Nix that knows
      # `--json-format` (2.34.8 here) there is exactly one.
      let starts = readFile(counter).countLines() - 1
      check starts == ids.nixStarts
      check starts == 1

  test "a store that cannot be queried says so, for every path asked":
    let falseExe = findExe("false")
    require falseExe.len > 0
    let ids = newNixStoreIdentities(Store, nix = falseExe)
    let q = ids.identityOf(FakeHash & "-x")
    check q.kind == nsqStoreUnqueryable
    check q.detail.len > 0
    let missing = newNixStoreIdentities(Store,
      nix = "/nonexistent/reprobuild-test/nix")
    check missing.identityOf(FakeHash & "-x").kind == nsqStoreUnqueryable

  test "a realised output answers without asking the store":
    let falseExe = findExe("false")
    let ids = newNixStoreIdentities(Store, nix = falseExe)
    check ids.noteRealisedOutput(FakeHash & "-tool", SriA).kind == nsqBound
    let q = ids.identityOf(FakeHash & "-tool")
    check q.kind == nsqBound
    check q.narHash == SriA
    check ids.storeQueries == 0

  test "a realised output is held to the same rules as the store's answer":
    let tripwire = findExe("false")
    # A store not at /nix/store binds nothing, whoever supplies the hash.
    let other = newNixStoreIdentities("/opt/st", nix = tripwire)
    check other.noteRealisedOutput(FakeHash & "-tool", SriA).kind == nsqRefused
    check other.identityOf(FakeHash & "-tool").kind == nsqRefused
    let ids = newNixStoreIdentities(Store, nix = tripwire)
    # A malformed or store-internal name binds nothing.
    check ids.noteRealisedOutput("x", SriA).kind == nsqNotStorePath
    check ids.noteRealisedOutput(".links", SriA).kind == nsqRefused
    check ids.identityOf("x").kind == nsqNotStorePath
    check ids.storeQueries == 0
    # A hash that is not sha256 in SRI form binds nothing, and is not
    # recorded: the next question asks the store (here the tripwire, which
    # answers unqueryable), as if no report had come.
    var asked = 0
    for bad in ["", "sha256-AAAA", "sha1-" & repeat('A', 27) & "=",
                "sha256:" & FakeHash & FakeHash[0 .. 19],
                "sha256-" & repeat('!', 43) & "="]:
      let b = FakeHash & "-bad" & $bad.len
      let noted = ids.noteRealisedOutput(b, bad)
      check noted.kind == nsqRefused
      check "not recorded" in noted.detail
      check ids.identityOf(b).kind == nsqStoreUnqueryable
      inc asked
      check ids.storeQueries == asked

  test "a realised output never changes a binding already held":
    let ids = newNixStoreIdentities(Store, nix = findExe("false"))
    let b = FakeHash & "-tool"
    check ids.noteRealisedOutput(b, SriA).kind == nsqBound
    # The same hash again is a no-op.
    check ids.noteRealisedOutput(b, SriA).narHash == SriA
    # A different one: one build must not name one path two ways.
    let clash = ids.noteRealisedOutput(b, SriB)
    check clash.kind == nsqRefused
    check SriA in clash.detail and SriB in clash.detail
    check ids.identityOf(b).kind == nsqRefused
    # And a refused path stays refused.
    check ids.noteRealisedOutput(b, SriA).kind == nsqRefused

  test "a realised output replaces an answer that bound nothing":
    if hostNix().len == 0:
      skip(NoNixReason)
    else:
      let ids = newNixStoreIdentities(Store)
      let b = FakeHash & "-realised-later"
      check ids.identityOf(b).kind == nsqUnregistered
      check ids.noteRealisedOutput(b, SriA).kind == nsqBound
      check ids.identityOf(b).narHash == SriA

  test "a bad basename is answered without asking the store":
    let ids = newNixStoreIdentities(Store, nix = findExe("false"))
    check ids.identityOf(".links").kind == nsqRefused
    for bad in ["x", FakeHash & "-a/b", FakeHash & "-..-x"]:
      check ids.identityOf(bad).kind == nsqNotStorePath
    check ids.storeQueries == 0

  test "a store directory with a trailing slash is the same directory":
    if hostNix().len == 0:
      skip(NoNixReason)
    else:
      let p = storePathOfProgram("nix")
      let ids = newNixStoreIdentities(Store & "/")
      check ids.identityOf(p.extractFilename).narHash == oracleNarHash(p)

  test "concurrent askers of one path share one query, and all get it":
    if hostNix().len == 0:
      skip(NoNixReason)
    else:
      let p = storePathOfProgram("nix")
      let expected = oracleNarHash(p)
      let gate = newGatedNix()
      defer: gate.close()
      let ids = newNixStoreIdentities(Store, nix = gate.wrapper)
      # The workers get the view (no reference count), as the module doc
      # tells a caller to. Each records whether ITS answer was the binding;
      # a waiter that returned before the query finished would record a
      # non-binding fallback.
      var right: Atomic[int]
      type Ask = tuple[ids: NixStoreIdentitiesView; basename: cstring;
                       expected: cstring; right: ptr Atomic[int]]
      proc ask(arg: Ask) {.thread.} =
        let q = arg.ids.identityOf($arg.basename)
        if q.kind == nsqBound and q.narHash == $arg.expected:
          discard arg.right[].fetchAdd(1)
      let basename = p.extractFilename
      var threads: array[4, Thread[Ask]]
      for t in threads.mitems:
        createThread(t, ask, (ids.view, basename.cstring, expected.cstring,
          addr right))
      # `nix` is held in flight until every thread has had time to arrive,
      # so they overlap whatever the scheduler does: one asks, the other
      # three find the path in flight and wait.
      require gate.waitStarted()
      sleep(300)
      check ids.storeQueries == 1
      gate.release()
      joinThreads(threads)
      check right.load == threads.len
      check ids.storeQueries == 1
      check gate.starts == 1

  test "a realised output noted while the store is being asked wins":
    if hostNix().len == 0:
      skip(NoNixReason)
    else:
      # The store would answer unregistered (the path is made up); the edge
      # reports it realised while that query is held in flight. Source 1
      # comes first, so the binding is the edge's, for the asker too, and the
      # store's answer arriving afterwards must not replace it.
      let gate = newGatedNix()
      defer: gate.close()
      let ids = newNixStoreIdentities(Store, nix = gate.wrapper)
      let b = FakeHash & "-noted-in-flight"
      type Ask = tuple[ids: NixStoreIdentitiesView; basename: cstring;
                       got: ptr NixStoreQuery]
      proc ask(arg: Ask) {.thread.} =
        arg.got[] = arg.ids.identityOf($arg.basename)
      var got: NixStoreQuery
      var t: Thread[Ask]
      createThread(t, ask, (ids.view, b.cstring, addr got))
      require gate.waitStarted()
      # The query is in flight, and stays so until released.
      check ids.noteRealisedOutput(b, SriA).kind == nsqBound
      gate.release()
      joinThread(t)
      check got.kind == nsqBound
      check got.narHash == SriA
      check ids.identityOf(b).narHash == SriA

  test "a stock Nix without nix-command enabled is still asked":
    if hostNix().len == 0:
      skip(NoNixReason)
    else:
      # `nix path-info` needs the `nix-command` feature, still experimental
      # upstream. A host whose configuration enables only `flakes` (or
      # nothing) must not turn every store path unqueryable.
      let p = storePathOfProgram("nix")
      # The oracle runs `nix hash convert`, a `nix-command` subcommand too, so
      # it runs before the feature is turned off.
      let expected = oracleNarHash(p)
      let had = existsEnv("NIX_CONFIG")
      let saved = getEnv("NIX_CONFIG")
      putEnv("NIX_CONFIG", "experimental-features = flakes")
      defer:
        if had: putEnv("NIX_CONFIG", saved) else: delEnv("NIX_CONFIG")
      let ids = newNixStoreIdentities(Store)
      let q = ids.identityOf(p.extractFilename)
      check q.kind == nsqBound
      check q.narHash == expected

  test "the store asked is the local one, whatever NIX_REMOTE or nix.conf say":
    if hostNix().len == 0:
      skip(NoNixReason)
    else:
      # The bytes an action reads are this host's `/nix/store`. A store
      # chosen elsewhere (`NIX_REMOTE`, `store = ...` in the configuration:
      # a chroot store, an ssh builder) still names its paths
      # `/nix/store/<base>` and could have registered other bytes there, so
      # its hash must never bind this host's path. Here that other store is
      # an empty chroot store, which knows no path.
      let p = storePathOfProgram("nix")
      let expected = oracleNarHash(p)
      let elsewhere = createTempDir("repro-nix-remote-", "")
      defer: removeDir(elsewhere)
      for (key, value) in [("NIX_REMOTE", "local?root=" & elsewhere),
          ("NIX_CONFIG", "store = local?root=" & elsewhere)]:
        let had = existsEnv(key)
        let saved = getEnv(key)
        putEnv(key, value)
        defer:
          if had: putEnv(key, saved) else: delEnv(key)
        checkpoint(key)
        let ids = newNixStoreIdentities(Store)
        let q = ids.identityOf(p.extractFilename)
        check q.kind == nsqBound
        check q.narHash == expected

  test "a store not at /nix/store refuses every path, even a registered one":
    # The basename of a path registered in THIS host's /nix/store, asked of
    # a store said to be elsewhere: the answer must not come from Nix.
    let p = storePathOfProgram("nix")
    let basename =
      if p.len > 0: p.extractFilename else: FakeHash & "-x"
    let ids = newNixStoreIdentities("/opt/other-store",
      nix = if hostNix().len > 0: hostNix() else: findExe("false"))
    let q = ids.identityOf(basename)
    check q.kind == nsqRefused
    check "/opt/other-store" in q.detail
    check ids.storeQueries == 0

suite "the store directory, as Nix chooses it":
  # `StoreDirSetting` in Nix's src/libstore/store-api.cc: NIX_STORE_DIR when
  # non-empty, else NIX_STORE when non-empty, else the default. An empty
  # value counts as unset.

  proc withStoreEnv(storeDir, store: string; body: proc ()) =
    let saved = [("NIX_STORE_DIR", existsEnv("NIX_STORE_DIR"),
                  getEnv("NIX_STORE_DIR")),
                 ("NIX_STORE", existsEnv("NIX_STORE"), getEnv("NIX_STORE"))]
    try:
      for (name, value) in [("NIX_STORE_DIR", storeDir), ("NIX_STORE", store)]:
        if value == "<unset>": delEnv(name) else: putEnv(name, value)
      body()
    finally:
      for (name, had, value) in saved:
        if had: putEnv(name, value) else: delEnv(name)

  test "unset or empty means /nix/store":
    for (dir, legacy) in [("<unset>", "<unset>"), ("", "<unset>"), ("", "")]:
      withStoreEnv(dir, legacy, proc () = check nixStoreDir() == "/nix/store")

  test "NIX_STORE applies when NIX_STORE_DIR is unset or empty":
    for dir in ["<unset>", ""]:
      withStoreEnv(dir, "/opt/legacy", proc () =
        check nixStoreDir() == "/opt/legacy")

  test "NIX_STORE_DIR wins, without its trailing slash":
    withStoreEnv("/opt/st/", "/opt/legacy", proc () =
      check nixStoreDir() == "/opt/st")
