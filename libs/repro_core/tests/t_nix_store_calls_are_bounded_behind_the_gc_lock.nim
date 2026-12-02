## A host `nix-store` call that waits for Nix's garbage collector finishes
## in bounded time, and says why it was stopped.
##
## The defect: on a host whose free space is below Nix's `min-free`, every
## store operation starts an automatic collection (`running auto-GC to free
## <n> bytes`) and then waits for the global GC lock while any other
## collection holds it (`waiting for the big garbage collector lock...`). Every `nix-store` call reprobuild made waited
## for that with no bound and no report: root registration
## (`rootStorePaths`) hung for as long as another process's collection ran.
##
## What this file shows:
##
## * `rootStorePaths` against a `nix-store` that prints both lines and then
##   waits returns within the GC-wait bound with a `NixStoreRootError` that
##   quotes the line and names the host condition;
## * the same lines followed by completion within the bound root the path;
## * `runHostNix`'s overall bound reports a call that stalls WITHOUT a GC
##   line as a stall, not as the garbage collector;
## * a fast call is unaffected (output, exit code, no bound tripped);
## * output larger than a pipe buffer, on stdout and stderr at once and with
##   a large stdin, does not deadlock.
##
## MOCK POLICY — a FAKE `nix-store` (a `/bin/sh` script) is used, and is
## justified: the condition under test is "another garbage collection holds
## Nix's GC lock while this call needs it". Producing that with the real Nix
## on a shared host means running a real collection, which deletes every
## unrooted store path of every user on the machine, and holding it open for
## the length of the test; that is not acceptable on a developer or CI host,
## and a host below `min-free` cannot be arranged safely either. The fake
## prints exactly the lines Nix 2.34.8 printed on such a host
## and then waits as the real call did. Everything else is real: the
## production rooting code, the real process, pipes, signals and the real
## filesystem. The real-Nix rooting path is covered by
## `t_nix_store_roots_large_closure` and `t_nix_gc_roots_cover_working_tree_outputs`.

import std/[monotimes, os, strutils, tempfiles, times, unittest]

import repro_core/host_nix_calls
import repro_core/nix_store_roots

const
  GcLines = "echo 'running auto-GC to free 76000710656 bytes' >&2\n" &
    "echo 'waiting for the big garbage collector lock...' >&2\n"
    ## What Nix 2.34.8 printed before each blocked store call on a host
    ## below `min-free`.
  FakeWaitSeconds = 300
    ## How long a fake that "waits for the lock" sleeps. Far past every bound
    ## the cases use, so only a bound ends it.

proc writeScript(dir, name, body: string): string =
  ## An executable `/bin/sh` script `dir/name`.
  result = dir / name
  writeFile(result, "#!/bin/sh\n" & body)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

proc fakeStore(root: string): tuple[storeDir, path: string] =
  ## A store directory with one "store path" in it, shaped as Nix names
  ## them, for the production code's existence and shape checks.
  result.storeDir = root / "store"
  createDir(result.storeDir)
  result.path = result.storeDir / (repeat('a', 32) & "-gc-lock-probe")
  writeFile(result.path, "probe\n")

proc withGcWaitLimit(seconds: string; body: proc ()) =
  ## Run `body` with `REPRO_NIX_GC_WAIT_LIMIT_S` set, restoring it after.
  let had = existsEnv(NixGcWaitLimitEnv)
  let saved = getEnv(NixGcWaitLimitEnv)
  putEnv(NixGcWaitLimitEnv, seconds)
  try:
    body()
  finally:
    if had: putEnv(NixGcWaitLimitEnv, saved) else: delEnv(NixGcWaitLimitEnv)

suite "nix-store calls behind the garbage collector":

  test "root registration that waits for the GC lock fails within the bound, naming the wait":
    let dir = createTempDir("repro-nix-gc-wait-", "")
    defer: removeDir(dir)
    let store = fakeStore(dir)
    let fake = writeScript(dir, "nix-store",
      GcLines & "exec sleep " & $FakeWaitSeconds & "\n")
    var message = ""
    var raised = false
    let start = getMonoTime()
    withGcWaitLimit("2", proc () =
      try:
        discard rootStorePaths(dir / "roots", [store.path], label = "probe",
          nixStore = fake, storeDir = store.storeDir)
      except NixStoreRootError as e:
        raised = true
        message = e.msg)
    let elapsed = getMonoTime() - start
    checkpoint("elapsed " & $elapsed.inMilliseconds & " ms; message: " &
      message)
    # 2 s bound + at most `NixStopGrace` (5 s) for SIGTERM to land, with
    # slack for a loaded host; the unbounded call took FakeWaitSeconds.
    check elapsed < initDuration(seconds = 30)
    check raised
    check "waiting for the big garbage collector lock" in message
    check "min-free" in message
    check "GC lock" in message
    check NixGcWaitLimitEnv in message
    check fake in message

  test "a GC wait that ends within the bound still roots the path":
    let dir = createTempDir("repro-nix-gc-brief-", "")
    defer: removeDir(dir)
    let store = fakeStore(dir)
    # `--realise --add-root <link> <path>…`: make the links the way
    # `nix-store` names them (`<link>`, `<link>-2`, …) after a short wait.
    let fake = writeScript(dir, "nix-store", GcLines & "sleep 1\n" &
      "link=\"$3\"; shift 3; n=1\n" &
      "for p in \"$@\"; do\n" &
      "  if [ $n -eq 1 ]; then l=\"$link\"; else l=\"$link-$n\"; fi\n" &
      "  ln -s \"$p\" \"$l\" && echo \"$l\"; n=$((n+1))\n" &
      "done\n")
    var outcome: NixRootOutcome
    withGcWaitLimit("30", proc () =
      outcome = rootStorePaths(dir / "roots", [store.path], label = "probe",
        nixStore = fake, storeDir = store.storeDir))
    check outcome.rooted == @[store.path]
    check outcome.nixStoreCalls == 1

  test "a stall without a GC line trips the overall bound and is not blamed on the GC":
    let dir = createTempDir("repro-nix-stall-", "")
    defer: removeDir(dir)
    let fake = writeScript(dir, "nix-store",
      "echo \"copying path '/nix/store/x' from 'https://cache.example'...\" >&2\n" &
      "exec sleep " & $FakeWaitSeconds & "\n")
    let r = runHostNix(fake, ["--realise", "/nix/store/x"],
      overallLimit = initDuration(milliseconds = 1500),
      gcWaitLimit = initDuration(seconds = 1))
    let diag = boundDiagnostic(r)
    checkpoint(diag)
    check r.tripped == hnbOverall
    check r.gcWaitLine.len == 0
    check r.elapsed < initDuration(seconds = 30)
    check "did not finish within its overall bound of 1.5 s" in diag
    check "not what it was waiting for" in diag
    check "GC lock" notin diag
    check "copying path" in diag
    # The same call through the raising form.
    expect HostNixBoundError:
      discard runHostNixOrRaise(fake, ["--realise", "/nix/store/x"],
        overallLimit = initDuration(milliseconds = 500))

  test "a GC line under the overall bound is reported as the GC wait":
    let dir = createTempDir("repro-nix-gc-overall-", "")
    defer: removeDir(dir)
    let fake = writeScript(dir, "nix-store",
      GcLines & "exec sleep " & $FakeWaitSeconds & "\n")
    let r = runHostNix(fake, ["--add", "/tmp/x"],
      overallLimit = initDuration(seconds = 1),
      gcWaitLimit = initDuration(seconds = 60))
    let diag = boundDiagnostic(r)
    checkpoint(diag)
    check r.tripped == hnbOverall
    check r.gcWaitLine == "running auto-GC to free 76000710656 bytes"
    check "its overall bound of 1.0 s" in diag
    check "min-free" in diag

  test "a fast call is unaffected":
    let dir = createTempDir("repro-nix-fast-", "")
    defer: removeDir(dir)
    let ok = writeScript(dir, "ok", "echo /nix/store/abc-x\n")
    let r = runHostNix(ok, ["-qR", "/nix/store/abc-x"],
      overallLimit = DefaultCheapNixCallLimit)
    check r.tripped == hnbNone
    check r.exitCode == 0
    check r.output.strip() == "/nix/store/abc-x"
    check boundDiagnostic(r) == ""
    check r.elapsed < initDuration(seconds = 10)
    let failing = writeScript(dir, "failing",
      "echo 'error: path is not valid' >&2\nexit 3\n")
    let f = runHostNix(failing, ["--check-validity", "/nix/store/abc-x"],
      mergeStderr = false)
    check f.tripped == hnbNone
    check f.exitCode == 3
    check f.output == ""
    check f.errorOutput.strip() == "error: path is not valid"
    # A GC line that was printed by a call that completed is recorded, not
    # treated as a failure.
    let brief = writeScript(dir, "brief", GcLines & "echo done\n")
    let b = runHostNix(brief, ["--add", "/tmp/x"])
    check b.tripped == hnbNone
    check b.exitCode == 0
    check b.gcWaitLine.len > 0

  test "output and input larger than a pipe buffer do not deadlock":
    let dir = createTempDir("repro-nix-big-", "")
    defer: removeDir(dir)
    # 1 MiB on stdout and 512 KiB on stderr, interleaved by the shell: a
    # reader that drained one pipe to its end before the other would block
    # the child on the second.
    let big = writeScript(dir, "big",
      "i=0\nwhile [ $i -lt 16 ]; do\n" &
      "  head -c 65536 /dev/zero | tr '\\0' 'o'\n" &
      "  head -c 32768 /dev/zero | tr '\\0' 'e' >&2\n" &
      "  i=$((i+1))\ndone\n")
    let r = runHostNix(big, [], mergeStderr = false,
      overallLimit = initDuration(seconds = 60))
    check r.tripped == hnbNone
    check r.exitCode == 0
    check r.output.len == 16 * 65536
    check r.errorOutput.len == 16 * 32768
    let merged = runHostNix(big, [], overallLimit = initDuration(seconds = 60))
    check merged.tripped == hnbNone
    check merged.output.len == 16 * (65536 + 32768)
    # 1 MiB through stdin to a child that echoes as it reads (`--load-db`
    # reads its registration from stdin): writing all of it before reading
    # would fill both pipes and hang.
    let echo = writeScript(dir, "echo", "exec cat\n")
    var payload = newString(1 shl 20)
    for i in 0 ..< payload.len:
      payload[i] = char(ord('a') + i mod 26)
    let e = runHostNix(echo, [], stdinData = payload,
      overallLimit = initDuration(seconds = 60))
    check e.tripped == hnbNone
    check e.exitCode == 0
    check e.output == payload

  test "a child that never reads its stdin does not kill the caller":
    let dir = createTempDir("repro-nix-nostdin-", "")
    defer: removeDir(dir)
    let deaf = writeScript(dir, "deaf", "exec 0<&-\necho closed\nexit 0\n")
    let r = runHostNix(deaf, [], stdinData = repeat('x', 1 shl 20),
      overallLimit = initDuration(seconds = 60))
    check r.tripped == hnbNone
    check r.exitCode == 0
    check r.output.strip() == "closed"

suite "the GC-wait bound's override":

  test "REPRO_NIX_GC_WAIT_LIMIT_S is read as seconds; a malformed value keeps the default":
    check parseGcWaitLimit("") == DefaultNixGcWaitLimit
    check parseGcWaitLimit("2") == initDuration(seconds = 2)
    check parseGcWaitLimit(" 0.5 ") == initDuration(milliseconds = 500)
    check parseGcWaitLimit("0") == DefaultNixGcWaitLimit
    check parseGcWaitLimit("-3") == DefaultNixGcWaitLimit
    check parseGcWaitLimit("soon") == DefaultNixGcWaitLimit
    withGcWaitLimit("7", proc () =
      check nixGcWaitLimit() == initDuration(seconds = 7))
