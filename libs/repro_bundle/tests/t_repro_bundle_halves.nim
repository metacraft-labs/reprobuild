## Workspace bundles (docs/workspace-bundles.md): the parts of `repro bundle`
## that need no Nix build, against real git repositories, GNU tar and zstd on
## a temporary filesystem. No mocks.
##
## Building a Nix half from dev shells, publishing and the full restore are
## exercised end to end by the procedure recorded in docs/workspace-bundles.md
## (they need flakes and an S3 endpoint). Restoring a Nix half is tested here
## against the real `nix-store`, `nix-hash`, tar and zstd, into a store under
## another root, with store paths this test adds to the host's store.
##
## The hostile-half suite at the end protects the confinement of a Nix half
## restore: the part hashes come from the same unsigned manifest as the
## parts, so a bundle host can serve any stream it likes, and only the
## restorer's own check of the archive's members keeps that stream inside
## the half's registered store paths. Each case builds a half's stream with
## GNU tar the way a hostile host would and restores it by both entry points
## (`restoreNixHalf` and restore.sh). The https-only cases check that a plain
## `http://` source, which anyone on the path could rewrite, is refused, and
## that an https:// server's redirect to `http://` is not followed (the
## fixture there is Python's http.server behind TLS, with a certificate
## `openssl` makes for 127.0.0.1: curl has to meet a real redirect, and no
## other server answers one). See
## reprobuild-pm issues/2026-11-12-bundle-extraction-writes-every-tar-member-
## under-before-checking-it-against-the-declared.md.
##
## The last suite protects the downloads themselves: a half's `dir` and its
## part names come from the same unsigned latest.json, and are joined into
## paths and written into curl's `-K` config, so each is checked and every
## config value quoted before anything is fetched. Real curl over file://
## URLs. See reprobuild-pm issues/2026-11-16-bundle-download-builds-a-curl-
## config-from-unvalidated-latest-json-fields.md.
##
## The final suite protects the binding of the native half to the
## `latest.json` the restore read: a self-consistent native bundle, or the
## named bundle re-exported with other parts, put into the half's directory is
## refused before it is imported, through the real export, `importBundle` and
## `restoreBundle`.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[algorithm, json, os, osproc, sequtils, streams, strutils, tempfiles,
            unittest]
from std/posix import Stat, lstat, umask, geteuid
import repro_bundle
import repro_bundle/[nix_half, sources_half, select, bootstrap, github,
                    signing, transfer]
import repro_local_store/tar_members
import repro_local_store/store_bundle
import repro_test_support/reasoned_skip
import repro_core/host_nix_calls

const NoHandoffLatest = repeat('0', 64)
  ## The latest.json hash restore.sh hands over, for the tests that never
  ## reach the handoff (no `repro` on their PATH) or never run the script.

proc sh(cmd: string; cwd = ""): string =
  let (output, code) = execCmdEx(cmd, workingDir = cwd)
  doAssert code == 0, cmd & "\n" & output
  output

proc nixStoreExe(): string =
  ## The host's `nix-store`, not resolved through its link: it is a link to
  ## the multi-call `nix`, which dispatches on the name it was run by.
  result = findExe("nix-store", followSymlinks = false)
  doAssert result.len > 0, "nix-store is not on PATH"

proc nixStore(args: openArray[string]): string =
  ## stdout of the host's `nix-store args…`, which must succeed. Bounded
  ## (`host_nix_calls`): these are small, cheap-by-contract calls, and on a
  ## host below Nix's `min-free` (or while another collection holds the GC
  ## lock) an unbounded one waited with no report, so this fails with the
  ## diagnostic that names the GC-lock wait instead. stderr is kept apart:
  ## a Nix notice there is not a path.
  let r = runHostNixOrRaise(nixStoreExe(), args, mergeStderr = false,
    overallLimit = DefaultCheapNixCallLimit)
  doAssert r.exitCode == 0, "nix-store " & args.join(" ") & " exited " &
    $r.exitCode & "\n" & r.errorOutput & r.output
  r.output

proc nixStoreAdd(path: string): string =
  ## `nix-store --add path`: the store path it printed.
  nixStore(["--add", path]).strip()

proc gitRepo(dir, origin: string; files: openArray[(string, string)]) =
  createDir(dir)
  for (name, body) in files:
    createDir((dir / name).parentDir)
    writeFile(dir / name, body)
  discard sh("git init -q -b main " & quoteShell(dir))
  discard sh("git -C " & quoteShell(dir) & " add -A")
  discard sh("git -C " & quoteShell(dir) &
    " -c user.name=t -c user.email=t@example.invalid commit -qm init")
  if origin.len > 0:
    discard sh("git -C " & quoteShell(dir) & " remote add origin " & origin)

proc fixtureWorkspace(root: string) =
  ## A workspace with project `demo` = repos `lib` and `tools/nested`.
  gitRepo(root, "https://example.invalid/ws", [
    ("repro-workspace.toml",
      "schema = \"reprobuild.workspace.settings.v1\"\n\n[workspace]\n" &
      "mainline = \"main\"\n"),
    (".gitignore", "/.repro/\n/lib/\n/tools/\n"),
    ("projects/demo.toml", "schema = \"reprobuild.workspace.project.v1\"\n\n" &
      "member_repos = [\"lib\", \"nested\"]\n\n[project]\nname = \"demo\"\n"),
    ("url-prefixes/acme.toml",
      "schema = \"reprobuild.workspace.url-prefix.v1\"\n\n[url-prefix]\n" &
      "name = \"acme\"\nurl = \"https://example.invalid\"\n"),
    ("repos/lib.toml", "schema = \"reprobuild.workspace.repo.v2\"\n\n" &
      "[repo]\nname = \"lib\"\npath = \"lib\"\nurl_prefix = \"acme\"\n" &
      "mainline = \"main\"\n"),
    ("repos/nested.toml", "schema = \"reprobuild.workspace.repo.v2\"\n\n" &
      "[repo]\nname = \"nested\"\npath = \"tools/nested\"\n" &
      "url_prefix = \"acme\"\nmainline = \"main\"\n")])
  gitRepo(root / "lib", "https://example.invalid/lib",
    [("src/lib.nim", "echo 1\n")])
  gitRepo(root / "tools" / "nested", "https://example.invalid/nested",
    [("README.md", "nested\n")])
  createDir(root / ".repro")
  writeFile(root / ".repro" / "workspace-state.toml",
    "schema = \"reprobuild.workspace.state.v1\"\n\n[workspace]\n" &
    "project = \"demo\"\nprojects = [\"demo\"]\n")

suite "nix half identity":
  test "print-dev-env normalisation drops the hook and the core count":
    let raw = "NIX_BUILD_CORES='4'\nexport FOO='x'\neval \"${shellHook:-}\"\n"
    let norm = normaliseDevEnv(raw)
    check "shellHook" notin norm
    check "NIX_BUILD_CORES=\"$(nproc" in norm
    check "export FOO='x'" in norm
    check normaliseDevEnv(raw.replace("'4'", "'64'")) == norm

  test "print-dev-env normalisation keeps the activating shell's TMPDIR":
    # The tail `nix print-dev-env` writes (Nix 2.34): a scratch directory
    # made on every sourcing, and the four temp-directory names pointed at
    # it. A producer that reads TMPDIR (a C compiler does) recorded that
    # random path, so its edge never hit in a later activation.
    let raw = "export FOO='x'\n" &
      "body () \n{ \n    export TMPDIR=\"$1\"\n}\n" &
      "PATH=\"$PATH${nix_saved_PATH:+:$nix_saved_PATH}\"\n" &
      "export NIX_BUILD_TOP=\"$(mktemp -d -t nix-shell.XXXXXX)\"\n" &
      "export TMP=\"$NIX_BUILD_TOP\"\n" &
      "export TMPDIR=\"$NIX_BUILD_TOP\"\n" &
      "export TEMP=\"$NIX_BUILD_TOP\"\n" &
      "export TEMPDIR=\"$NIX_BUILD_TOP\"\n" &
      "eval \"${shellHook:-}\"\n"
    let norm = normaliseDevEnv(raw)
    check "NIX_BUILD_TOP" notin norm
    check "mktemp" notin norm
    for name in ["TMP", "TMPDIR", "TEMP", "TEMPDIR"]:
      check ("\nexport " & name & "=") notin norm
    # A function body's own export is the shell's code, not the session's.
    check "    export TMPDIR=\"$1\"\n" in norm
    check "export FOO='x'" in norm
    check "nix_saved_PATH" in norm

    # Sourced by a real bash twice, as two activations of a restored bundle
    # are: both see the caller's TMPDIR, and no scratch directory is made.
    let dir = createTempDir("repro-bundle-env-", "")
    defer: removeDir(dir)
    let script = dir / "env.sh"
    writeFile(script, norm)
    let callerTmp = dir / "tmp"
    createDir(callerTmp)
    let bash = findExe("bash")
    let mktemp = findExe("mktemp")
    check bash.len > 0
    check mktemp.len > 0
    for _ in 1 .. 2:
      # PATH reaches `mktemp`, so a scratch line left in would run as it
      # does in a real activation.
      let res = execCmdEx("env -i PATH=" & quoteShell(mktemp.parentDir) &
        " TMPDIR=" & quoteShell(callerTmp) & " " &
        quoteShell(bash) & " -c " & quoteShell(". " & quoteShell(script) &
        " && printf '%s|%s|%s|%s' \"$TMPDIR\" \"${TMP-unset}\" " &
        "\"${TEMP-unset}\" \"${NIX_BUILD_TOP-unset}\""))
      check res.exitCode == 0
      check res.output.strip() == callerTmp & "|unset|unset|unset"
    check toSeq(walkDir(callerTmp)).len == 0

  test "the id is a function of the path set, not its order":
    let a = @["/nix/store/bbb-x", "/nix/store/aaa-y"]
    check nixHalfId(a) == nixHalfId(@[a[1], a[0]])
    check nixHalfId(a) != nixHalfId(a & @["/nix/store/ccc-z"])
    check nixHalfId(a).len == 32

  test "store paths are recognised by prefix":
    check storePathOf("/nix/store/abc-repro/bin/repro") == "/nix/store/abc-repro"
    check storePathOf("/usr/bin/repro") == ""

suite "selection and the sources half":
  test "members resolve through the manifests; sources round-trip":
    if findExe("git").len == 0 or findExe("zstd").len == 0:
      skip("git and zstd are needed to build a sources half")
    else:
      let top = createTempDir("repro-bundle-src-", "")
      defer: removeDir(top)
      let ws = top / "ws"
      fixtureWorkspace(ws)
      let members = resolveMembers(ws, "demo")
      check members.len == 3
      check members[0].relPath == "."
      check members[1].relPath == "lib"
      check members[2].relPath == "tools/nested"
      var unknown = ""
      try: discard resolveMembers(ws, "nope")
      except BundleError as e: unknown = e.msg
      check "names no project" in unknown

      let (half, reused) = createSourcesHalf(ws, members, top / "out", 1,
        DefaultPartSize)
      check not reused
      check half.repos.len == 3
      check half.stateFiles.len == 1
      # Same commits, same state: the same id, and nothing rebuilt.
      check createSourcesHalf(ws, members, top / "out", 1,
        DefaultPartSize).reused
      # A changed state file is a changed half.
      writeFile(ws / ".repro" / "workspace-state.toml",
        readFile(ws / ".repro" / "workspace-state.toml") & "# moved\n")
      let (changed, _) = createSourcesHalf(ws, members, top / "out", 1,
        DefaultPartSize)
      check changed.id != half.id

      # Uncommitted work is not bundled.
      writeFile(ws / "lib" / "src" / "lib.nim", "echo 2\n")
      let target = top / "restored" / "ws"
      let dir = top / "out" / SourcesHalfDir / half.id
      check not restoreSourcesHalf(half, dir, target)
      check readFile(target / "lib" / "src" / "lib.nim") == "echo 1\n"
      check readFile(target / "tools" / "nested" / "README.md") == "nested\n"
      check sh("git -C " & quoteShell(target / "lib") &
        " remote get-url origin").strip() == "https://example.invalid/lib"
      check sh("git -C " & quoteShell(target / "tools/nested") &
        " rev-parse HEAD").strip() == sh("git -C " &
        quoteShell(ws / "tools/nested") & " rev-parse HEAD").strip()
      check fileExists(target / ".repro" / "workspace-state.toml")
      check half.sourcesPresent(target)
      # An existing checkout is never overwritten.
      writeFile(target / "lib" / "src" / "lib.nim", "local edit\n")
      # The root is a checkout now, so this is the members-only path.
      check restoreSourcesHalf(half, dir, target)
      check readFile(target / "lib" / "src" / "lib.nim") == "local edit\n"

suite "restore.sh":
  test "the bootstrap carries the Nix half and is valid bash":
    let h = NixHalf(id: "0123456789abcdef0123456789abcdef",
      zstd: "/nix/store/zzz-zstd-bin", repro: "/nix/store/rrr-repro",
      unpackedBytes: 1 shl 30, compressedBytes: 1 shl 28,
      parts: @[BundlePart(file: "part-0000", bytes: 5, sha256: "aa"),
               BundlePart(file: "part-0001", bytes: 5, sha256: "bb")],
      registration: BundlePart(file: "registration", bytes: 3, sha256: "ab"),
      shells: @[BundleShell(name: "lib:default", input: "/nix/store/in",
        env: "/nix/store/env")])
    let latest = %*{"system": "x86_64-linux", "name": "demo"}
    let script = renderRestoreScript(latest, true, h, NoHandoffLatest)
    check "aa  part-0000" in script
    check "ab  registration" in script
    check "'/nix/store/rrr-repro'" in script
    check "bundle restore \"$SRC\" --after-bootstrap" in script
    let path = getTempDir() / ("repro-bundle-restore-" &
      $getCurrentProcessId() & ".sh")
    writeFile(path, script)
    defer: removeFile(path)
    check execCmdEx("bash -n " & quoteShell(path)).exitCode == 0
    let bare = renderRestoreScript(latest, false, NixHalf(), NoHandoffLatest)
    check "install repro first" in bare

suite "github layout":
  test "files map to deterministic branches of at most 20":
    var parts: seq[BundlePart]
    for i in 0 ..< 25:
      parts.add(BundlePart(file: partName(PartPrefix, i)))
    let files = halfFiles(NixManifestName, parts, @["registration"])
    check files.len == 27
    check githubRefOf("demo", "x86_64-linux/nix/abc", files, "part-0000") ==
      "demo/x86_64-linux/nix/abc/b00"
    check githubRefOf("demo", "x86_64-linux/nix/abc", files, "part-0018") ==
      "demo/x86_64-linux/nix/abc/b00"
    # nix.json sorts first, so the 20th part opens the second branch.
    check files[0] == NixManifestName
    check githubRefOf("demo", "x86_64-linux/nix/abc", files, "part-0019") ==
      "demo/x86_64-linux/nix/abc/b01"
    check githubRefOf("demo", "x86_64-linux/nix/abc", files, "part-0020") ==
      "demo/x86_64-linux/nix/abc/b01"
    check githubRefOf("demo", "x86_64-linux/nix/abc", files, "registration") ==
      "demo/x86_64-linux/nix/abc/b01"

  test "an explicit ref is taken as given":
    let src = parseGithubSource("github:acme/bundles@0123abc/demo")
    check src.repo == "acme/bundles"
    check src.gitRef == "0123abc"
    check src.bundle == "demo"

proc snapshotBranches(bare, rawRoot, repo: string) =
  ## A file:// stand-in for raw.githubusercontent.com: every branch, and the
  ## commit `latest` points at, checked out under <raw>/<repo>/<ref>/.
  for line in sh("git -C " & quoteShell(bare) &
      " for-each-ref --format='%(refname:short) %(objectname)' refs/heads").splitLines():
    let f = line.split(' ')
    if f.len != 2: continue
    for name in [f[0], f[1]]:
      let dest = rawRoot / repo / name
      createDir(dest)
      discard sh("git -C " & quoteShell(bare) & " archive " & f[1] &
        " | tar -x -C " & quoteShell(dest))

suite "sources into an existing root, activation, GitHub round trip":
  test "members only, excluded from the root; activation once; via GitHub":
    if findExe("git").len == 0 or findExe("zstd").len == 0 or
        findExe("curl").len == 0:
      skip("git, zstd and curl are needed for this round trip")
    else:
      let top = createTempDir("repro-bundle-gh-", "")
      defer: removeDir(top)
      let ws = top / "ws"
      fixtureWorkspace(ws)
      let outDir = top / "out"
      let created = createBundle(CreateOptions(workspaceRoot: ws,
        selector: "demo", outDir: outDir, sources: true, level: 1))
      check created.halves.len == 1
      check fileExists(created.restoreScript)

      # The environment has already cloned the workspace root itself.
      let target = top / "session" / "ws"
      discard sh("git clone -q " & quoteShell(ws) & " " & quoteShell(target))
      writeFile(target / "README.session", "mine\n")
      let profile = top / "etc" / "profile.d" / "zz-repro-bundle.sh"
      let bashrc = top / "etc" / "bash.bashrc"
      createDir(top / "etc")
      writeFile(bashrc, "# system bashrc")
      let r = restoreBundle(RestoreOptions(source: outDir / "demo",
        workspaceDir: target, activate: true, activationFile: profile,
        bashrcFile: bashrc))
      check r.restored == @["sources"]
      check r.notes.len == 1
      check readFile(target / "lib" / "src" / "lib.nim") == "echo 1\n"
      check fileExists(target / "tools" / "nested" / "README.md")
      check readFile(target / "README.session") == "mine\n"
      let exclude = readFile(target / ".git" / "info" / "exclude")
      check "/lib/" in exclude
      check "/tools/nested/" in exclude
      check sh("git -C " & quoteShell(target) &
        " status --porcelain").strip() == "?? README.session"
      check "__REPRO_BUNDLE_ACTIVE" in readFile(profile)
      check readFile(bashrc).count("# repro bundle activation: " & profile) == 1
      # Restoring again changes nothing, and adds no second bashrc line.
      let again = restoreBundle(RestoreOptions(source: outDir / "demo",
        workspaceDir: target, activate: true, activationFile: profile,
        bashrcFile: bashrc))
      check again.alreadyPresent == @["sources"]
      check readFile(bashrc).count("# repro bundle activation: " & profile) == 1
      check readFile(target / ".git" / "info" / "exclude").count("/lib/") == 1

      # Publish to a local bare repository standing in for GitHub, then
      # restore from it through the raw-file route.
      let remotes = top / "remotes"
      createDir(remotes / "acme")
      discard sh("git init -q --bare " & quoteShell(remotes / "acme" / "bundles"))
      putEnv("REPRO_BUNDLE_GITHUB_REMOTE", "file://" & remotes)
      putEnv("REPRO_BUNDLE_GITHUB_RAW", "file://" & top / "raw")
      putEnv("REPRO_BUNDLE_GITHUB_API", "file://" & top / "no-api")
      defer:
        delEnv("REPRO_BUNDLE_GITHUB_REMOTE")
        delEnv("REPRO_BUNDLE_GITHUB_RAW")
        delEnv("REPRO_BUNDLE_GITHUB_API")
      let pub = publishBundle(PublishOptions(bundleDir: outDir / "demo",
        target: "github:acme/bundles"))
      check pub.uploaded.len == 1
      check publishBundle(PublishOptions(bundleDir: outDir / "demo",
        target: "github:acme/bundles")).skipped.len == 1
      let heads = sh("git -C " & quoteShell(remotes / "acme" / "bundles") &
        " for-each-ref --format='%(refname:short)' refs/heads")
      check "latest" in heads
      check "demo/sources/" in heads
      snapshotBranches(remotes / "acme" / "bundles", top / "raw", "acme/bundles")
      let fresh = top / "fresh" / "ws"
      let viaGh = restoreBundle(RestoreOptions(source: "github:acme/bundles/demo",
        workspaceDir: fresh))
      check viaGh.restored == @["sources"]
      check readFile(fresh / "lib" / "src" / "lib.nim") == "echo 1\n"

const RestoreScriptTools = ["bash", "sh", "curl", "nix-store", "nix-hash", "tar",
  "flock", "comm", "wc", "stat",
  "zstd", "sha256sum", "df", "awk", "xargs", "mktemp", "sort", "join", "cmp",
  "diff", "cut", "sed", "tr", "cat", "chmod", "rm", "mkdir", "touch", "tee",
  "date", "dirname", "tail", "head", "id", "ssh-keygen", "uname", "git"]

proc restoreScriptPath(top: string): string =
  ## A PATH holding the tools restore.sh may use and no `repro`, as on a
  ## machine whose setup script runs it. Built from links into this host's
  ## own PATH, because neither /usr/bin nor /bin holds them on NixOS.
  result = top / "tools"
  createDir(result)
  for tool in RestoreScriptTools:
    let exe = findExe(tool, followSymlinks = false)
    if exe.len > 0 and not symlinkExists(result / tool):
      createSymlink(exe, result / tool)

suite "restore.sh as a setup script":
  test "a failure is logged and does not fail the session unless strict":
    let top = createTempDir("repro-bundle-sh-", "")
    defer: removeDir(top)
    let script = top / "restore.sh"
    writeFile(script, renderRestoreScript(%*{"system": "x86_64-linux",
      "name": "demo"}, false, NixHalf(), NoHandoffLatest))
    let log = top / "log" / "restore.log"
    let env = "env -i PATH=" & quoteShell(restoreScriptPath(top)) &
      " REPRO_BUNDLE_LOG=" & quoteShell(log)
    check execCmdEx(env & " bash " & quoteShell(script) & " /nowhere").exitCode == 0
    check "install repro first" in readFile(log)
    check execCmdEx(env & " REPRO_BUNDLE_STRICT=1 bash " & quoteShell(script) &
      " /nowhere").exitCode == 1

proc makeWritable(path: string) =
  setFilePermissions(path, getFilePermissions(path) + {fpUserWrite})

proc storeLocationIn(root, storePath: string): string =
  root & storePath

proc outsideOf(root: string): string =
  root & ".outside"

proc interruptedUnpack(partsDir: string; h: NixHalf; root: string) =
  ## The state a restore killed mid-unpack leaves: the stream unpacked as
  ## far as one file of the first path, cut short there, and nothing
  ## registered. Truncating after a full unpack is the same on-disk state
  ## (GNU tar writes each file in place), and is exact, where killing tar
  ## at the right byte is a race.
  createDir(root)
  var cat = "cat"
  for p in h.parts: cat.add(" " & quoteShell(partsDir / p.file))
  discard sh(cat & " | zstd -q -dc --long=27 | tar -C " & quoteShell(root) &
    " -xf -")
  let big = storeLocationIn(root, h.shells[0].input) / "lib" / "big.so"
  makeWritable(big)
  discard sh("truncate -s 4096 " & quoteShell(big))
  setFilePermissions(big, {fpUserRead, fpGroupRead, fpOthersRead})
  # The second path never started.
  let second = storeLocationIn(root, h.shells[0].env)
  removeFile(second)
  # The third, a symlink store path, holds a symlink to a read-only
  # directory outside the store: removing the leftover must not follow it.
  let outside = outsideOf(root)
  createDir(outside)
  writeFile(outside / "keep", "keep\n")
  setFilePermissions(outside, {fpUserRead, fpUserExec})
  let third = storeLocationIn(root, h.paths[2])
  removeFile(third)
  createSymlink(outside, third)

proc outsideUntouched(root: string): bool =
  ## Whether the directory the third path's leftover pointed to is still
  ## there, still read-only and still holds its file.
  let outside = outsideOf(root)
  result = dirExists(outside) and
    getFilePermissions(outside) == {fpUserRead, fpUserExec} and
    fileExists(outside / "keep")

proc intactFile(path, expected: string): bool =
  ## Whether `path` holds exactly `expected`; reports the size, not the
  ## bytes, when it does not.
  let got = readFile(path)
  result = got == expected
  if not result:
    echo "    ", path, " is ", got.len, " bytes, not the ", expected.len,
      " bytes the bundle carries"

proc storeVerifies(root: string): tuple[ok: bool; output: string] =
  # `--verify --check-contents` hashes the store's contents: not cheap by
  # contract, so only the GC-wait bound applies.
  let r = runHostNixOrRaise(nixStoreExe(), ["--store", root, "--verify",
    "--check-contents"])
  (r.exitCode == 0 and "modified" notin r.output, r.output)

proc pathValid(root, storePath: string): bool =
  runHostNixOrRaise(nixStoreExe(), ["--store", root, "--check-validity",
    storePath], overallLimit = DefaultCheapNixCallLimit).exitCode == 0

proc corruptRegistration(partsDir: string; h: var NixHalf; storePath: string) =
  ## The publisher's registration names a NAR hash the content does not
  ## have, as when its own copy of the path was damaged.
  let db = sh("zstd -q -dc " & quoteShell(partsDir / "registration"))
  let at = db.find(storePath & "\n")
  doAssert at >= 0
  let hashAt = at + storePath.len + 1
  var bad = db
  for i in hashAt ..< hashAt + 64: bad[i] = '0'
  writeFile(partsDir / "registration.raw", bad)
  discard sh("zstd -q -f -19 " & quoteShell(partsDir / "registration.raw") &
    " -o " & quoteShell(partsDir / "registration"))
  removeFile(partsDir / "registration.raw")
  let bytes = readFile(partsDir / "registration")
  h.registration = BundlePart(file: "registration", bytes: bytes.len,
    sha256: sha256Hex(bytes))

proc addPayloadPaths(top: string): tuple[a, b, c, big: string] =
  ## Three store paths of our own, added to the host's store: a tree with a
  ## 1 MiB file, a file, and a symlink.
  let tree = top / "payload"
  createDir(tree / "lib")
  var big = newString(1 shl 20)
  # xorshift: incompressible, so the stream spans several parts, and the
  # same on every run, so the store path is too.
  var x = 0x9E3779B97F4A7C15'u64
  for i in 0 ..< big.len:
    x = x xor (x shl 13)
    x = x xor (x shr 7)
    x = x xor (x shl 17)
    big[i] = chr(int(x and 0xff))
  writeFile(tree / "lib" / "big.so", big)
  writeFile(tree / "env.sh", "export T_REPRO_BUNDLE=1\n")
  result.a = nixStoreAdd(tree)
  result.b = nixStoreAdd(tree / "env.sh")
  createSymlink("env.sh", top / "link")
  result.c = nixStoreAdd(top / "link")
  result.big = big

proc packedHalf(paths: seq[string]; partsDir, id, input, env: string): NixHalf =
  ## A Nix half of `paths`, packed by the production packer into `partsDir`.
  let packed = packNixHalf(paths, partsDir, 3, 128 * 1024)
  NixHalf(id: id, system: "x86_64-linux",
    zstd: storePathOf(expandFilename(findExe("zstd"))), paths: paths,
    unpackedBytes: packed.unpackedBytes,
    compressedBytes: packed.compressedBytes, parts: packed.parts,
    registration: packed.registration,
    shells: @[BundleShell(name: "t:default", input: input, env: env)])

suite "nix half restore after an interrupted unpack":
  test "a truncated leftover is replaced, and content is checked before registration":
    if findExe("nix-store").len == 0 or findExe("nix-hash").len == 0 or
        findExe("zstd").len == 0:
      skip("nix-store, nix-hash and zstd are needed to restore a Nix half")
    else:
      let top = createTempDir("repro-bundle-nix-", "")
      defer:
        discard execCmdEx("chmod -R u+w " & quoteShell(top))
        removeDir(top)
      let (a, b, c, big) = addPayloadPaths(top)
      let partsDir = top / "bundle" / "x86_64-linux" / NixHalfDir / "h"
      var h = packedHalf(@[a, b, c], partsDir, "h", a, b)
      check h.parts.len > 1

      # The library path: `repro bundle restore`.
      let root = top / "root"
      interruptedUnpack(partsDir, h, root)
      check not pathValid(root, a)
      restoreNixHalf(h, partsDir, root)
      check pathValid(root, a)
      check intactFile(storeLocationIn(root, a) / "lib" / "big.so", big)
      check pathValid(root, c)
      check expandSymlink(storeLocationIn(root, c)) == "env.sh"
      check outsideUntouched(root)
      let verified = storeVerifies(root)
      check verified.ok
      if not verified.ok: echo verified.output
      # Run again over the complete store: valid paths are left alone.
      restoreNixHalf(h, partsDir, root)
      check storeVerifies(root).ok
      # And into an empty root, with nothing left over to remove.
      let fresh = top / "fresh-root"
      restoreNixHalf(h, partsDir, fresh)
      check intactFile(storeLocationIn(fresh, a) / "lib" / "big.so", big)
      check storeVerifies(fresh).ok

      # The bootstrap path: restore.sh, from a local bundle directory.
      let script = top / "restore.sh"
      writeFile(script, renderRestoreScript(%*{"system": "x86_64-linux",
        "name": "bundle"}, true, h, NoHandoffLatest))
      let shRoot = top / "sh-root"
      interruptedUnpack(partsDir, h, shRoot)
      let log = top / "restore.log"
      let env = "env -i PATH=" & quoteShell(restoreScriptPath(top)) &
        " TMPDIR=" & quoteShell(top) &
        " REPRO_BUNDLE_LOG=" & quoteShell(log) &
        " REPRO_BUNDLE_NIX_ROOT=" & quoteShell(shRoot)
      discard execCmdEx(env & " bash " & quoteShell(script) & " " &
        quoteShell(top / "bundle"))
      check "nix half restored" in readFile(log)
      check pathValid(shRoot, a)
      check intactFile(storeLocationIn(shRoot, a) / "lib" / "big.so", big)
      check pathValid(shRoot, c)
      check expandSymlink(storeLocationIn(shRoot, c)) == "env.sh"
      check outsideUntouched(shRoot)
      let shVerified = storeVerifies(shRoot)
      check shVerified.ok
      if not shVerified.ok: echo readFile(log) & "\n" & shVerified.output

      # A registration whose hash the content does not have is refused,
      # and nothing is registered, by both paths.
      corruptRegistration(partsDir, h, a)
      let badRoot = top / "bad-root"
      interruptedUnpack(partsDir, h, badRoot)
      var refused = ""
      try: restoreNixHalf(h, partsDir, badRoot)
      except BundleError as e: refused = e.msg
      check "does not match its registration" in refused
      check a in refused
      check not pathValid(badRoot, a)
      check not pathValid(badRoot, b)
      check outsideUntouched(badRoot)
      writeFile(script, renderRestoreScript(%*{"system": "x86_64-linux",
        "name": "bundle"}, true, h, NoHandoffLatest))
      let badShRoot = top / "bad-sh-root"
      interruptedUnpack(partsDir, h, badShRoot)
      removeFile(log)
      let badEnv = env.replace(quoteShell(shRoot), quoteShell(badShRoot))
      discard execCmdEx(badEnv & " bash " & quoteShell(script) & " " &
        quoteShell(top / "bundle"))
      check "does not match its registration" in readFile(log)
      check "nix half restored" notin readFile(log)
      check not pathValid(badShRoot, a)
      check outsideUntouched(badShRoot)

proc holdNixLock(root, storePath, scratch: string;
                 register = true): Process =
  ## A stand-in for a Nix writer (a `nix-daemon` substituting `storePath`):
  ## it takes `<path>.lock` as Nix's `PathLocks` does (an exclusive `flock`),
  ## writes the path's content, waits, records whether the directory it
  ## wrote is still the one it wrote, then registers it and exits, which
  ## releases the lock. `scratch/ready` appears once it holds the lock and
  ## the content is in place. With `register = false` it is a writer that
  ## fails part-way: it leaves a truncated file and registers nothing.
  let location = storeLocationIn(root, storePath)
  createDir(location.parentDir)
  let entry = scratch / "entry"
  writeFile(entry, nixStore(["--dump-db", storePath]))
  let script = "set -e\n" &
    "exec 9>>" & quoteShell(location & ".lock") & "\n" &
    "flock 9\n" &
    "cp -a " & quoteShell(storePath) & " " & quoteShell(location) & "\n" &
    (if register: "" else:
      "chmod -R u+w " & quoteShell(location) & "\n" &
      "truncate -s 3 " & quoteShell(location / "lib" / "data") & "\n") &
    "stat -c '%i %z' " & quoteShell(location) & " > " &
      quoteShell(scratch / "before") & "\n" &
    "touch " & quoteShell(scratch / "ready") & "\n" &
    "sleep 3\n" &
    "{ stat -c '%i %z' " & quoteShell(location) & " || echo gone; } > " &
      quoteShell(scratch / "after") & " 2>/dev/null\n" &
    (if register: "nix-store --store " & quoteShell(root) & " --load-db < " &
      quoteShell(entry) & "\n" else: "")
  writeFile(scratch / "holder.sh", script)
  result = startProcess("bash", args = [scratch / "holder.sh"],
    options = {poUsePath, poParentStreams})
  for _ in 0 ..< 200:
    if fileExists(scratch / "ready"): break
    sleep(25)
  doAssert fileExists(scratch / "ready"), "the lock holder did not start"

proc holdCollectorLock(root, storePath, scratch: string): Process =
  ## A stand-in for Nix's garbage collector: it holds `gc.lock` exclusively
  ## for 3 s, as `collectGarbage` does for a whole collection, and records
  ## whether `storePath` became valid in the store at `root` meanwhile.
  let state = root / "nix" / "var" / "nix"
  createDir(state)
  let script = "exec 9>>" & quoteShell(state / "gc.lock") & "\n" &
    "flock 9\n" &
    "touch " & quoteShell(scratch / "ready") & "\n" &
    "sleep 3\n" &
    "if nix-store --store " & quoteShell(root) & " --check-validity " &
      quoteShell(storePath) & " >/dev/null 2>&1; then echo registered; " &
      "else echo waited; fi > " & quoteShell(scratch / "during-gc") & "\n"
  writeFile(scratch / "collector.sh", script)
  result = startProcess("bash", args = [scratch / "collector.sh"],
    options = {poUsePath, poParentStreams})
  for _ in 0 ..< 200:
    if fileExists(scratch / "ready"): break
    sleep(25)
  doAssert fileExists(scratch / "ready"), "the GC lock holder did not start"

proc holdLockThenCollect(root, storePath, scratch: string): Process =
  ## A stand-in for a `nix-daemon` whose `addToStore` holds `storePath`'s
  ## lock and then waits for a garbage collection (`autoGC`), which takes
  ## `gc.lock` exclusively and deletes the lock files of the other invalid
  ## paths, none of which is its temporary root. It gives up after 10 s and
  ## records "deadlocked"; otherwise "collected". Either way it then writes
  ## and registers its path and exits.
  let location = storeLocationIn(root, storePath)
  let state = root / "nix" / "var" / "nix"
  createDir(location.parentDir)
  createDir(state)
  let entry = scratch / "entry"
  writeFile(entry, nixStore(["--dump-db", storePath]))
  let own = location & ".lock"
  let script = "exec 9>>" & quoteShell(own) & "\n" &
    "flock 9\n" &
    "touch " & quoteShell(scratch / "ready") & "\n" &
    "sleep 1\n" &
    "exec 8>>" & quoteShell(state / "gc.lock") & "\n" &
    "if flock -w 10 8; then\n" &
    "  for f in " & quoteShell(location.parentDir) & "/*.lock; do\n" &
    "    [ \"$f\" = " & quoteShell(own) & " ] || rm -f \"$f\"\n" &
    "  done\n" &
    "  echo collected\n" &
    "else echo deadlocked; fi > " & quoteShell(scratch / "collection") & "\n" &
    "exec 8>&-\n" &
    "cp -a " & quoteShell(storePath) & " " & quoteShell(location) & "\n" &
    "nix-store --store " & quoteShell(root) & " --load-db < " &
      quoteShell(entry) & "\n"
  writeFile(scratch / "daemon.sh", script)
  result = startProcess("bash", args = [scratch / "daemon.sh"],
    options = {poUsePath, poParentStreams})
  for _ in 0 ..< 200:
    if fileExists(scratch / "ready"): break
    sleep(25)
  doAssert fileExists(scratch / "ready"), "the daemon stand-in did not start"

proc collectionRan(scratch: string): bool =
  let got = readFile(scratch / "collection").strip()
  result = got == "collected"
  if not result:
    echo "    the restore held gc.lock while it waited for a path lock, so a ",
      "Nix writer waiting for a collection under that lock deadlocked (",
      got, ")"

proc waitedForCollector(scratch: string): bool =
  result = readFile(scratch / "during-gc").strip() == "waited"
  if not result:
    echo "    the restore registered a path while the garbage collector ",
      "held gc.lock"

proc untouchedWhileLocked(scratch: string): bool =
  ## Whether the path the holder wrote under its lock was still the same,
  ## unchanged directory (inode and change time, to the nanosecond) when the
  ## holder looked again, before it registered it. The change time catches
  ## a deletion and re-creation that happens to reuse the inode number.
  let before = readFile(scratch / "before").strip()
  let after = readFile(scratch / "after").strip()
  result = before.len > 0 and before == after
  if not result:
    echo "    the restore replaced or deleted the locked path while its ",
      "lock was held (inode and ctime before: ", before, "; after: ", after,
      ")"

suite "nix half restore beside a Nix writer":
  # Issue reprobuild-pm/issues/2026-11-15-bundle-restore-deletes-and-unpacks-
  # invalid-store-paths-without-nix-per-path-lock.md. Workspace-Bundles.md
  # §7 step 3.3: the restore takes Nix's per-path lock on every path it
  # restores and re-checks validity under it, so it never deletes or writes
  # a path that a Nix writer holding `<path>.lock` is restoring.
  test "a path whose Nix lock is held is waited for, then left to Nix":
    if findExe("nix-store").len == 0 or findExe("nix-hash").len == 0 or
        findExe("zstd").len == 0 or findExe("flock").len == 0:
      skip("nix-store, nix-hash, zstd and flock are needed")
    else:
      let top = createTempDir("repro-bundle-lock-", "")
      defer:
        discard execCmdEx("chmod -R u+w " & quoteShell(top))
        removeDir(top)
      let tree = top / "payload"
      createDir(tree / "lib")
      writeFile(tree / "lib" / "data", "locked path\n")
      writeFile(tree / "env.sh", "export T_REPRO_BUNDLE_LOCK=1\n")
      let a = nixStoreAdd(tree)
      let b = nixStoreAdd(tree / "env.sh")
      let partsDir = top / "bundle" / "x86_64-linux" / NixHalfDir / "h"
      let packed = packNixHalf(@[a, b], partsDir, 3, 1 shl 20)
      let h = NixHalf(id: "h", system: "x86_64-linux",
        zstd: storePathOf(expandFilename(findExe("zstd"))), paths: @[a, b],
        unpackedBytes: packed.unpackedBytes,
        compressedBytes: packed.compressedBytes, parts: packed.parts,
        registration: packed.registration,
        shells: @[BundleShell(name: "t:default", input: a, env: b)])

      # The library path: `repro bundle restore`.
      let root = top / "root"
      let scratch = top / "lib-holder"
      createDir(scratch)
      let holder = holdNixLock(root, a, scratch)
      restoreNixHalf(h, partsDir, root)
      discard holder.waitForExit()
      holder.close()
      check untouchedWhileLocked(scratch)
      check pathValid(root, a)
      check pathValid(root, b)
      let verified = storeVerifies(root)
      check verified.ok
      if not verified.ok: echo verified.output
      check not fileExists(storeLocationIn(root, b) & ".lock")

      # The bootstrap path: restore.sh.
      let script = top / "restore.sh"
      writeFile(script, renderRestoreScript(%*{"system": "x86_64-linux",
        "name": "bundle"}, true, h, NoHandoffLatest))
      let shRoot = top / "sh-root"
      let shScratch = top / "sh-holder"
      createDir(shScratch)
      let log = top / "restore.log"
      let shHolder = holdNixLock(shRoot, a, shScratch)
      discard execCmdEx("env -i PATH=" & quoteShell(restoreScriptPath(top)) &
        " TMPDIR=" & quoteShell(top) &
        " REPRO_BUNDLE_LOG=" & quoteShell(log) &
        " REPRO_BUNDLE_NIX_ROOT=" & quoteShell(shRoot) &
        " bash " & quoteShell(script) & " " & quoteShell(top / "bundle"))
      discard shHolder.waitForExit()
      shHolder.close()
      check untouchedWhileLocked(shScratch)
      check "nix half restored" in readFile(log)
      check pathValid(shRoot, a)
      check pathValid(shRoot, b)
      let shVerified = storeVerifies(shRoot)
      check shVerified.ok
      if not shVerified.ok: echo readFile(log) & "\n" & shVerified.output
      check not fileExists(storeLocationIn(shRoot, b) & ".lock")

  test "a writer that fails under its lock is restored over; a valid path is not written":
    if findExe("nix-store").len == 0 or findExe("nix-hash").len == 0 or
        findExe("zstd").len == 0 or findExe("flock").len == 0:
      skip("nix-store, nix-hash, zstd and flock are needed")
    else:
      let top = createTempDir("repro-bundle-lock2-", "")
      defer:
        discard execCmdEx("chmod -R u+w " & quoteShell(top))
        removeDir(top)
      let tree = top / "payload"
      createDir(tree / "lib")
      writeFile(tree / "lib" / "data", "failed writer\n")
      writeFile(tree / "lib" / "extra", "kept out of a valid path\n")
      writeFile(tree / "env.sh", "export T_REPRO_BUNDLE_LOCK2=1\n")
      let a = nixStoreAdd(tree)
      let b = nixStoreAdd(tree / "env.sh")
      let partsDir = top / "bundle" / "x86_64-linux" / NixHalfDir / "h"
      let packed = packNixHalf(@[a, b], partsDir, 3, 1 shl 20)
      let h = NixHalf(id: "h", system: "x86_64-linux",
        zstd: storePathOf(expandFilename(findExe("zstd"))), paths: @[a, b],
        unpackedBytes: packed.unpackedBytes,
        compressedBytes: packed.compressedBytes, parts: packed.parts,
        registration: packed.registration,
        shells: @[BundleShell(name: "t:default", input: a, env: b)])
      let script = top / "restore.sh"
      writeFile(script, renderRestoreScript(%*{"system": "x86_64-linux",
        "name": "bundle"}, true, h, NoHandoffLatest))
      let log = top / "restore.log"
      proc runScript(root: string) =
        discard execCmdEx("env -i PATH=" & quoteShell(restoreScriptPath(top)) &
          " TMPDIR=" & quoteShell(top) &
          " REPRO_BUNDLE_LOG=" & quoteShell(log) &
          " REPRO_BUNDLE_NIX_ROOT=" & quoteShell(root) &
          " bash " & quoteShell(script) & " " & quoteShell(top / "bundle"))

      # A Nix writer that fails under its lock leaves a truncated file and
      # registers nothing: once it lets go, the restore replaces it.
      let root = top / "root"
      let scratch = top / "failed-holder"
      createDir(scratch)
      let holder = holdNixLock(root, a, scratch, register = false)
      restoreNixHalf(h, partsDir, root)
      discard holder.waitForExit()
      holder.close()
      check untouchedWhileLocked(scratch)
      check pathValid(root, a)
      check storeVerifies(root).ok

      # A path that is valid is Nix's even when it is damaged: neither
      # path of the restore adds the file it lacks.
      for viaScript in [false, true]:
        let r = top / (if viaScript: "valid-sh-root" else: "valid-root")
        restoreNixHalf(h, partsDir, r)
        let extra = storeLocationIn(r, a) / "lib" / "extra"
        makeWritable(extra.parentDir)
        removeFile(extra)
        discard nixStore(["--store", r, "--delete", b])
        check not pathValid(r, b)
        if viaScript: runScript(r)
        else: restoreNixHalf(h, partsDir, r)
        check pathValid(r, b)
        check not fileExists(extra)
        if fileExists(extra): echo "    via restore.sh: ", viaScript

      # The garbage collector ignores path locks and holds gc.lock while it
      # collects: the restore waits for it before it registers anything.
      for viaScript in [false, true]:
        let r = top / (if viaScript: "gc-sh-root" else: "gc-root")
        let gcScratch = top / (if viaScript: "gc-sh" else: "gc-lib")
        createDir(gcScratch)
        let collector = holdCollectorLock(r, a, gcScratch)
        if viaScript: runScript(r)
        else: restoreNixHalf(h, partsDir, r)
        discard collector.waitForExit()
        collector.close()
        check waitedForCollector(gcScratch)
        check pathValid(r, a)

      # A Nix writer holds a path's lock while it waits for a collection;
      # the restore must not hold gc.lock while it waits for that path. The
      # collection deletes the lock files the restore already holds, so it
      # must notice and take them again. The writer locks the path the
      # restore locks last, so the restore holds every other lock then.
      let last = max(a, b)
      for viaScript in [false, true]:
        let r = top / (if viaScript: "daemon-sh-root" else: "daemon-root")
        let dScratch = top / (if viaScript: "daemon-sh" else: "daemon-lib")
        createDir(dScratch)
        let daemon = holdLockThenCollect(r, last, dScratch)
        if viaScript: runScript(r)
        else: restoreNixHalf(h, partsDir, r)
        discard daemon.waitForExit()
        daemon.close()
        check collectionRan(dScratch)
        check pathValid(r, a)
        check pathValid(r, b)
        let v = storeVerifies(r)
        check v.ok
        if not v.ok: echo v.output

suite "restore.sh from a local bundle directory":
  test "the bytes unpacked are the bytes verified, though the source changes":
    if findExe("nix-store").len == 0 or findExe("nix-hash").len == 0 or
        findExe("zstd").len == 0:
      skip("nix-store, nix-hash and zstd are needed to restore a Nix half")
    else:
      let top = createTempDir("repro-bundle-swap-", "")
      defer:
        discard execCmdEx("chmod -R u+w " & quoteShell(top))
        removeDir(top)
      let tree = top / "payload"
      createDir(tree)
      var big = newString(1 shl 19)
      var x = 0x9E3779B97F4A7C15'u64
      for i in 0 ..< big.len:
        x = x xor (x shl 13)
        x = x xor (x shr 7)
        x = x xor (x shl 17)
        big[i] = chr(int(x and 0xff))
      writeFile(tree / "big.so", big)
      writeFile(tree / "env.sh", "export T_REPRO_BUNDLE_SWAP=1\n")
      let a = nixStoreAdd(tree)
      let b = nixStoreAdd(tree / "env.sh")
      let bundle = top / "bundle"
      let partsDir = bundle / "x86_64-linux" / NixHalfDir / "h"
      let packed = packNixHalf(@[a, b], partsDir, 3, 128 * 1024)
      check packed.parts.len > 1
      let h = NixHalf(id: "h", system: "x86_64-linux",
        zstd: storePathOf(expandFilename(findExe("zstd"))), paths: @[a, b],
        unpackedBytes: packed.unpackedBytes,
        compressedBytes: packed.compressedBytes, parts: packed.parts,
        registration: packed.registration,
        shells: @[BundleShell(name: "t:default", input: a, env: b)])
      let script = top / "restore.sh"
      writeFile(script, renderRestoreScript(%*{"system": "x86_64-linux",
        "name": "bundle"}, true, h, NoHandoffLatest))
      # A zstd that, at restore.sh's first call (the registration decompress,
      # after `sha256sum -c`), empties every part of the source directory:
      # what a writer of that directory could do between check and read.
      let tools = restoreScriptPath(top)
      let realZstd = findExe("zstd")
      removeFile(tools / "zstd")
      let marker = top / "swapped"
      writeFile(tools / "zstd", "#!/bin/sh\n" &
        "if [ ! -e " & quoteShell(marker) & " ]; then\n" &
        "  : > " & quoteShell(marker) & "\n" &
        "  for f in " & quoteShell(partsDir) & "/*; do case \"$f\" in */registration) ;; *) : > \"$f\" ;; esac; done\n" &
        "fi\nexec " & quoteShell(realZstd) & " \"$@\"\n")
      setFilePermissions(tools / "zstd",
        {fpUserRead, fpUserWrite, fpUserExec})
      let shRoot = top / "sh-root"
      let log = top / "restore.log"
      let env = "env -i PATH=" & quoteShell(tools) &
        " TMPDIR=" & quoteShell(top) &
        " REPRO_BUNDLE_LOG=" & quoteShell(log) &
        " REPRO_BUNDLE_NIX_ROOT=" & quoteShell(shRoot)
      discard execCmdEx(env & " bash " & quoteShell(script) & " " &
        quoteShell(bundle))
      check fileExists(marker)  # the swap really happened
      check "nix half restored" in readFile(log)
      check pathValid(shRoot, a)
      check intactFile(storeLocationIn(shRoot, a) / "big.so", big)

# ---------------------------------------------------------------------------
# A hostile bundle host
# ---------------------------------------------------------------------------

proc hostileHalf(honest: NixHalf; honestDir, bundleDir, id: string;
                 extras: openArray[tuple[base, member: string]]): NixHalf =
  ## The honest half's registration, with a stream that carries the honest
  ## store paths followed by `extras` (each `member` taken relative to its
  ## `base`), compressed, split and hashed the way the half's host could.
  ## It lives at `<bundleDir>/x86_64-linux/nix/<id>`, where restore.sh looks.
  let dir = bundleDir / "x86_64-linux" / NixHalfDir / id
  createDir(dir)
  let tarPath = dir.parentDir / (id & ".tar")
  var create = "tar --format=posix -C / -cf " & quoteShell(tarPath)
  for p in honest.paths: create.add(" " & quoteShell(p[1 .. ^1]))
  discard sh(create)
  for (base, member) in extras:
    discard sh("tar --format=posix -rf " & quoteShell(tarPath) & " -C " &
      quoteShell(base) & " " & quoteShell(member))
  let (parts, total) = writeCompressedParts("cat " & quoteShell(tarPath) &
    " | zstd -q -c -3 --long=27", dir, 128 * 1024)
  removeFile(tarPath)
  copyFile(honestDir / honest.registration.file,
    dir / honest.registration.file)
  result = honest
  result.id = id
  result.parts = parts
  result.compressedBytes = total

proc restoreShEnv(top, root, log: string): string =
  "env -i PATH=" & quoteShell(restoreScriptPath(top)) &
    " TMPDIR=" & quoteShell(top) & " REPRO_BUNDLE_STRICT=1" &
    " REPRO_BUNDLE_LOG=" & quoteShell(log) &
    " REPRO_BUNDLE_NIX_ROOT=" & quoteShell(root)

proc runRestoreSh(top: string; h: NixHalf; root, source: string;
                  extraEnv = ""): tuple[code: int; log: string] =
  ## restore.sh for `h`, rendered by the production renderer, run strict
  ## against `source` with the Nix half restored into `root`.
  let script = top / ("restore-" & h.id & ".sh")
  writeFile(script, renderRestoreScript(%*{"system": "x86_64-linux",
    "name": "bundle"}, true, h, NoHandoffLatest))
  let log = top / ("restore-" & h.id & "-" & extractFilename(root) & ".log")
  removeFile(log)
  let (output, code) = execCmdEx(restoreShEnv(top, root, log) & " " &
    extraEnv & " bash " & quoteShell(script) & " " & quoteShell(source))
  result = (code, (if fileExists(log): readFile(log) else: output))
  checkpoint "restore.sh exit " & $code & ":\n" & result.log

proc leftoverIntact(root, a: string): bool =
  ## Whether the truncated file `interruptedUnpack` left in `a` is still
  ## there: a refused half must not even clear the leftovers.
  let big = storeLocationIn(root, a) / "lib" / "big.so"
  fileExists(big) and getFileSize(big) == 4096

suite "a Nix half is confined to its registered store paths":
  test "members outside the registered paths are refused, by both entry points":
    if findExe("nix-store").len == 0 or findExe("nix-hash").len == 0 or
        findExe("zstd").len == 0:
      skip("nix-store, nix-hash and zstd are needed to restore a Nix half")
    else:
      let top = createTempDir("repro-bundle-hostile-", "")
      defer:
        discard execCmdEx("chmod -R u+w " & quoteShell(top))
        removeDir(top)
      let (a, b, c, _) = addPayloadPaths(top)
      let bundle = top / "bundle"
      let honestDir = bundle / "x86_64-linux" / NixHalfDir / "h"
      let h = packedHalf(@[a, b, c], honestDir, "h", a, b)
      # Outside the store altogether, and in a store path the half does not
      # register.
      let staging = top / "staging"
      createDir(staging / "etc")
      writeFile(staging / "etc" / "evil", "owned\n")
      let other = "nix/store/00000000000000000000000000000000-not-registered"
      createDir(staging / other)
      writeFile(staging / other / "evil", "owned\n")
      for (id, member, planted) in [
          ("etc", "etc/evil", "etc/evil"),
          ("other", other, other & "/evil")]:
        let evil = hostileHalf(h, honestDir, bundle, id, [(staging, member)])
        # The library path, over the state an interrupted unpack leaves.
        let root = top / ("lib-root-" & id)
        interruptedUnpack(honestDir, h, root)
        var refused = ""
        try: restoreNixHalf(evil, bundle / "x86_64-linux" / NixHalfDir / id,
          root)
        except CatchableError as e: refused = e.msg
        checkpoint "restoreNixHalf said: " & refused
        check member in refused
        check not fileExists(root / planted)
        check not pathValid(root, a)
        check not pathValid(root, b)
        check leftoverIntact(root, a)
        check outsideUntouched(root)
        # The bootstrap path.
        let shRoot = top / ("sh-root-" & id)
        interruptedUnpack(honestDir, h, shRoot)
        let (code, log) = runRestoreSh(top, evil, shRoot, bundle)
        check code != 0
        check member in log
        check "nix half restored" notin log
        check not fileExists(shRoot / planted)
        check not pathValid(shRoot, a)
        check not pathValid(shRoot, b)
        check leftoverIntact(shRoot, a)
        check outsideUntouched(shRoot)

  test "a member added inside an already-valid path is not written":
    if findExe("nix-store").len == 0 or findExe("nix-hash").len == 0 or
        findExe("zstd").len == 0:
      skip("nix-store, nix-hash and zstd are needed to restore a Nix half")
    else:
      let top = createTempDir("repro-bundle-valid-", "")
      defer:
        discard execCmdEx("chmod -R u+w " & quoteShell(top))
        removeDir(top)
      let (a, b, c, big) = addPayloadPaths(top)
      let bundle = top / "bundle"
      let honestDir = bundle / "x86_64-linux" / NixHalfDir / "h"
      let h = packedHalf(@[a, b, c], honestDir, "h", a, b)
      let onlyA = packedHalf(@[a], top / "only-a", "only-a", a, a)
      # `added` lies inside `a`, which is registered: the member list
      # accepts it. But `a` is already valid on the target, so it is Nix's,
      # and the restore must not write into it.
      let staging = top / "staging"
      let added = a[1 .. ^1] & "/lib/added"
      createDir(staging / added.parentDir)
      writeFile(staging / added, "planted\n")
      let evil = hostileHalf(h, honestDir, bundle, "add", [(staging, added)])
      for entry in ["lib", "sh"]:
        let root = top / (entry & "-root")
        restoreNixHalf(onlyA, top / "only-a", root)
        check pathValid(root, a)
        check not pathValid(root, b)
        # A store directory is read-only, which stops an unprivileged
        # restore from writing into it but not a root one (the setup-script
        # case). Making it writable lets this run see what root would.
        makeWritable(storeLocationIn(root, a) / "lib")
        if entry == "lib":
          restoreNixHalf(evil, bundle / "x86_64-linux" / NixHalfDir / "add",
            root)
        else:
          let (code, log) = runRestoreSh(top, evil, root, bundle)
          check "nix half restored" in log
          discard code # no `repro` to hand over to, so strict mode fails after
        check not fileExists(root / added)
        check pathValid(root, b)
        check pathValid(root, c)
        check intactFile(storeLocationIn(root, a) / "lib" / "big.so", big)

proc unfetchableHalf(): NixHalf =
  ## A Nix half whose store paths exist nowhere, for the cases refused before
  ## anything is fetched.
  NixHalf(id: "0123456789abcdef0123456789abcdef",
    zstd: "/nix/store/zzz-zstd-bin", repro: "",
    unpackedBytes: 1, compressedBytes: 1,
    parts: @[BundlePart(file: "part-0000", bytes: 5, sha256: "aa")],
    registration: BundlePart(file: "registration", bytes: 3, sha256: "ab"),
    shells: @[BundleShell(name: "lib:default",
      input: "/nix/store/00000000000000000000000000000000-in",
      env: "/nix/store/00000000000000000000000000000000-env")])

suite "bundles are fetched over https only":
  test "a plain http:// source is refused by both entry points":
    let top = createTempDir("repro-bundle-http-", "")
    defer: removeDir(top)
    # Port 9 (discard) on loopback: nothing is served there, so a fetch
    # that was not refused fails on its own, but with another message.
    for source in ["http://127.0.0.1:9/demo", "HTTP://127.0.0.1:9/demo"]:
      var refused = ""
      try: discard restoreBundle(RestoreOptions(source: source,
        workspaceDir: top / "ws"))
      except CatchableError as e: refused = e.msg
      checkpoint "restoreBundle said: " & refused
      check "refusing" in refused
      check "https://" in refused
    let h = unfetchableHalf()
    let (code, log) = runRestoreSh(top, h, top / "root",
      "http://127.0.0.1:9/demo")
    check code != 0
    check "refusing" in log
    check "https://" in log

  test "an http:// GitHub transport override is refused by both entry points":
    let top = createTempDir("repro-bundle-http-gh-", "")
    defer: removeDir(top)
    let h = unfetchableHalf()
    for (variable, other) in [("REPRO_BUNDLE_GITHUB_RAW",
                               "REPRO_BUNDLE_GITHUB_API"),
                              ("REPRO_BUNDLE_GITHUB_API",
                               "REPRO_BUNDLE_GITHUB_RAW")]:
      putEnv(variable, "http://127.0.0.1:9")
      # The other base exists nowhere, so nothing reaches the network.
      putEnv(other, "file://" & top / "nowhere")
      defer:
        delEnv(variable)
        delEnv(other)
      var refused = ""
      try: discard restoreBundle(RestoreOptions(
        source: "github:acme/bundles@0123abc/demo", workspaceDir: top / "ws"))
      except CatchableError as e: refused = e.msg
      checkpoint "restoreBundle said: " & refused
      check "refusing" in refused
      check variable in refused
      let (code, log) = runRestoreSh(top, h, top / "root",
        "github:acme/bundles@0123abc/demo", variable & "=http://127.0.0.1:9 " &
        other & "=" & quoteShell("file://" & top / "nowhere"))
      check code != 0
      check "refusing" in log
      check variable in log

  test "latest is resolved only over an https:// or file:// remote":
    # `repro bundle restore github:OWNER/REPO/BUNDLE` resolves `latest` to a
    # commit with `git ls-remote`, and that commit picks the bundle. Over a
    # plain remote anyone on the path could answer with an older commit and
    # roll the restore back. Port 9 (discard) on loopback: a remote that was
    # not refused fails on its own, but with "cannot reach". restore.sh is
    # not involved: it downloads by an explicit @COMMIT.
    let top = createTempDir("repro-bundle-http-remote-", "")
    defer: removeDir(top)
    putEnv("REPRO_BUNDLE_GITHUB_RAW", "file://" & top / "nowhere")
    putEnv("REPRO_BUNDLE_GITHUB_API", "file://" & top / "nowhere")
    defer:
      delEnv("REPRO_BUNDLE_GITHUB_REMOTE")
      delEnv("REPRO_BUNDLE_GITHUB_RAW")
      delEnv("REPRO_BUNDLE_GITHUB_API")
    for remote in ["http://127.0.0.1:9", "HTTP://127.0.0.1:9",
                   "git://127.0.0.1:9", "ssh://127.0.0.1:9"]:
      putEnv("REPRO_BUNDLE_GITHUB_REMOTE", remote)
      var refused = ""
      try: discard restoreBundle(RestoreOptions(
        source: "github:acme/bundles/demo", workspaceDir: top / "ws"))
      except CatchableError as e: refused = e.msg
      checkpoint "restoreBundle said: " & refused
      check "refusing REPRO_BUNDLE_GITHUB_REMOTE" in refused
      check "https://" in refused
      check not dirExists(top / "ws")

    # An https:// remote that git itself turns into http:// (an insteadOf
    # rewrite here; a redirect takes the same protocol check) is still not
    # read, even where git's own config allows http per protocol, which
    # would outrank a bare protocol.allow=never. The config reaches git the
    # way any inherited config would, through GIT_CONFIG_COUNT.
    putEnv("REPRO_BUNDLE_GITHUB_REMOTE", "https://github.com")
    putEnv("GIT_CONFIG_COUNT", "2")
    putEnv("GIT_CONFIG_KEY_0", "url.http://127.0.0.1:9/.insteadOf")
    putEnv("GIT_CONFIG_VALUE_0", "https://github.com/")
    putEnv("GIT_CONFIG_KEY_1", "protocol.http.allow")
    putEnv("GIT_CONFIG_VALUE_1", "always")
    putEnv("GIT_ALLOW_PROTOCOL", "http:https:file")
    defer:
      for v in ["GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0", "GIT_CONFIG_VALUE_0",
                "GIT_CONFIG_KEY_1", "GIT_CONFIG_VALUE_1", "GIT_ALLOW_PROTOCOL"]:
        delEnv(v)
    var rewritten = ""
    try: discard restoreBundle(RestoreOptions(
      source: "github:acme/bundles/demo", workspaceDir: top / "ws"))
    except CatchableError as e: rewritten = e.msg
    checkpoint "restoreBundle said: " & rewritten
    check "transport 'http' not allowed" in rewritten
    check not dirExists(top / "ws")

# Workspace-Bundles.md §7 step 2: every download carries `--proto
# =https,file --proto-redir =https`, so an https:// server, or whoever holds
# its certificate, cannot send a transfer on to plain http://, which anyone
# on the path could answer. `repro bundle restore` reads a `github:`
# source's latest.json, and with it every part's SHA-256, this way;
# restore.sh fetches the Nix half's parts and registration this way (their
# hashes are baked into the script). Regression tests for reprobuild-pm
# issue 2026-11-18-bundle-restore-has-no-test-for-a-redirect-to-plain-http.md.
# curl holds a followed redirect to both lists, so either flag alone
# refuses the downgrade (curl 8.5.0: `Protocol "http" not supported or
# disabled in libcurl`): removing only one of them fails no behaviour test,
# which is why the first case checks that both are carried.
# Red-then-green: with `CurlProtocols`, or restore.sh's `CURL_PROTO`, made
# empty, curl follows the redirect, the http:// listener records it and
# that entry point's case fails; restored, both cases pass.

const RedirectServer = """
import http.server, os, socketserver, ssl, sys, threading
cert, key, logdir = sys.argv[1:4]
class Quiet(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def record(self, name):
        with open(os.path.join(logdir, name), "a") as f:
            f.write(self.path + "\n")
class Plain(Quiet):
    # Anything that reaches here was downgraded: record it, then serve a
    # body, so a client that got here does not fail for want of one.
    def do_GET(self):
        self.record("http-hits")
        self.send_response(200)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"{}")
class Redirect(Quiet):
    def do_GET(self):
        self.record("https-hits")
        self.send_response(302)
        self.send_header("Location", "http://127.0.0.1:%d%s" %
                         (plain.server_address[1], self.path))
        self.send_header("Content-Length", "0")
        self.end_headers()
class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
plain = Server(("127.0.0.1", 0), Plain)
tls = Server(("127.0.0.1", 0), Redirect)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
tls.socket = ctx.wrap_socket(tls.socket, server_side=True)
threading.Thread(target=plain.serve_forever, daemon=True).start()
print("READY %d" % tls.server_address[1], flush=True)
tls.serve_forever()
"""

type RedirectFixture = object
  server: Process
  base: string     ## https://127.0.0.1:PORT
  caBundle: string ## the self-signed certificate, for CURL_CA_BUNDLE
  logDir: string

proc startRedirectFixture(top: string): RedirectFixture =
  ## An https:// server on loopback that answers every GET with a 302 to
  ## the same path on a plain http:// listener; both record each request
  ## they get, in `https-hits` and `http-hits` under `logDir`.
  let openssl = findExe("openssl")
  let python = findExe("python3")
  doAssert openssl.len > 0 and python.len > 0,
    "openssl (in the dev shell) and python3 (from the host, as" &
    " t_repro_deploy_agent_fetch_is_bounded uses it) are needed"
  result.logDir = top / "redirect-log"
  createDir(result.logDir)
  result.caBundle = top / "redirect-cert.pem"
  let key = top / "redirect-key.pem"
  discard sh(quoteShell(openssl) & " req -x509 -newkey rsa:2048 -nodes" &
    " -days 2 -subj /CN=127.0.0.1 -addext subjectAltName=IP:127.0.0.1" &
    " -keyout " & quoteShell(key) & " -out " & quoteShell(result.caBundle) &
    " 2>&1")
  writeFile(top / "redirect-server.py", RedirectServer)
  result.server = startProcess(python, args = ["-I", top /
    "redirect-server.py", result.caBundle, key, result.logDir],
    options = {poStdErrToStdOut})
  var ready = ""
  try: ready = result.server.outputStream.readLine()
  except IOError: discard
  if not ready.startsWith("READY "):
    # Not started: stop it here, as no caller's defer holds it yet.
    result.server.kill()
    discard result.server.waitForExit()
    # readall-ok: diagnostic from a server that left or was stopped; a descendant may hold the pipe
    let early = ready & result.server.outputStream.readAll()
    result.server.close()
    doAssert false, "redirect fixture did not start:\n" & early
  result.base = "https://127.0.0.1:" & ready["READY ".len .. ^1]

proc stop(f: RedirectFixture) =
  f.server.kill()
  discard f.server.waitForExit()
  f.server.close()

proc hits(f: RedirectFixture; name: string): seq[string] =
  let p = f.logDir / name
  if fileExists(p):
    for line in readFile(p).splitLines():
      if line.len > 0: result.add(line)

suite "a redirect to plain http:// is not followed":
  test "both entry points carry both curl protocol limits":
    # Each flag alone already refuses the redirect below, so only this
    # notices one of them going.
    check @CurlProtocols == @["--proto", "=https,file", "--proto-redir",
                              "=https"]
    let script = renderRestoreScript(%*{"system": "x86_64-linux",
      "name": "bundle"}, true, unfetchableHalf(), NoHandoffLatest)
    check "\nCURL_PROTO=\"--proto =https,file --proto-redir =https\"\n" in
      script
    for line in script.splitLines():
      if "curl " in line and "command -v" notin line and
          not line.strip().startsWith("#"):
        checkpoint line
        check "$CURL_PROTO" in line

  test "restoreBundle refuses a github: source's redirect to http://":
    let top = createTempDir("repro-bundle-redir-", "")
    defer: removeDir(top)
    let f = startRedirectFixture(top)
    defer: f.stop()
    # The raw base and the contents-API fallback both redirect.
    let saved = [("REPRO_BUNDLE_GITHUB_RAW", f.base & "/raw"),
                 ("REPRO_BUNDLE_GITHUB_API", f.base & "/api"),
                 ("CURL_CA_BUNDLE", f.caBundle),
                 ("NO_PROXY", "127.0.0.1"), ("no_proxy", "127.0.0.1")]
    var before: seq[(string, bool, string)]
    for (k, v) in saved:
      before.add((k, existsEnv(k), getEnv(k)))
      putEnv(k, v)
    defer:
      for (k, had, v) in before:
        if had: putEnv(k, v) else: delEnv(k)
    var failed = ""
    try: discard restoreBundle(RestoreOptions(
      source: "github:acme/bundles@0123abc/demo", workspaceDir: top / "ws"))
    except CatchableError as e: failed = e.msg
    checkpoint "restoreBundle said: " & failed
    checkpoint "https hits: " & $f.hits("https-hits")
    checkpoint "http hits: " & $f.hits("http-hits")
    check "downloading from acme/bundles failed" in failed
    # Positive control: TLS was trusted and both bases were asked, so the
    # redirect was really met (a refused handshake would leave both empty).
    check f.hits("https-hits").anyIt(it.startsWith("/raw/acme/bundles/"))
    check f.hits("https-hits").anyIt(it.startsWith("/api/repos/acme/bundles/"))
    check f.hits("http-hits").len == 0

  test "restore.sh refuses a github: source's redirect to http://":
    if findExe("nix-store").len == 0:
      skip("restore.sh downloads a Nix half only where nix-store is installed")
    else:
      let top = createTempDir("repro-bundle-redir-sh-", "")
      defer: removeDir(top)
      let f = startRedirectFixture(top)
      defer: f.stop()
      # restore.sh runs under `env -i`: no proxy reaches it.
      let (code, log) = runRestoreSh(top, unfetchableHalf(), top / "root",
        "github:acme/bundles@0123abc/demo",
        "REPRO_BUNDLE_GITHUB_RAW=" & quoteShell(f.base & "/raw") &
        " REPRO_BUNDLE_GITHUB_API=" & quoteShell(f.base & "/api") &
        " CURL_CA_BUNDLE=" & quoteShell(f.caBundle))
      checkpoint "https hits: " & $f.hits("https-hits")
      checkpoint "http hits: " & $f.hits("http-hits")
      check code != 0
      check "nix half download from acme/bundles failed" in log
      check f.hits("https-hits").anyIt(it.startsWith("/raw/acme/bundles/"))
      check f.hits("https-hits").anyIt(it.startsWith("/api/repos/acme/bundles/"))
      check f.hits("http-hits").len == 0

# Workspace-Bundles.md §7 step 4: a sources half's members are checked
# against the checkouts and state files the half declares, and against
# symlinks, before anything is written. Each archive below is crafted with
# GNU tar to be what a hostile host or a buggy publisher could serve; the
# part hashes are right, because they come from the same unsigned manifest
# (§9). Regression tests for reprobuild-pm issue
# 2026-11-16-sources-half-extraction-is-not-checked-against-the-half-s-declared-checkouts.md.

proc craftedHalf(top, label, wsName: string; repos, state: openArray[string];
                 script: string): tuple[half: SourcesHalf; dir: string] =
  ## A sources half whose archive is whatever `script` (bash, run in an
  ## empty directory holding the file `f`) leaves in `archive.tar`, split
  ## into parts with their real hashes. The half declares `repos` as its
  ## checkouts and `state` as its carried state files, and says it was
  ## created at `/created/<wsName>`. Its id is well formed but is not the
  ## digest of its declarations; nothing here depends on that.
  let stage = top / ("stage-" & label)
  createDir(stage)
  writeFile(stage / "f", "planted\n")
  discard sh("bash -c " & quoteShell("set -e; " & script), stage)
  result.dir = top / ("parts-" & label)
  let (parts, total) = writeCompressedParts("cat " &
    quoteShell(stage / "archive.tar") & " | " &
    zstdCompressCommand(findExe("zstd"), 1, 0), result.dir, DefaultPartSize)
  result.half = SourcesHalf(id: repeat('a', 32),
    workspaceDir: "/created/" & wsName,
    parts: parts, compressedBytes: total)
  for r in repos:
    result.half.repos.add(SourceRepo(relPath: r, rev: repeat('0', 40)))
  for s in state:
    result.half.stateFiles.add((s, repeat('0', 64)))

proc addAs(names: varargs[string]): string =
  ## bash appending `f` to `archive.tar` once under each of `names`.
  for n in names:
    result.add("tar --format=posix -P --transform=" &
      quoteShell("flags=r;s|^f$|" & n & "|") & " -rf archive.tar f; ")

proc treeOf(dir: string): seq[string] =
  ## Every path under `dir`, links not followed, sorted.
  if not dirExists(dir): return
  for p in walkDirRec(dir, yieldFilter = {pcFile, pcDir, pcLinkToFile,
      pcLinkToDir}, relative = true):
    result.add(p)
  result.sort()

proc refusal(h: SourcesHalf; dir, ws: string): string =
  ## The restore's refusal message, or "" when it unpacked.
  try: discard restoreSourcesHalf(h, dir, ws)
  except BundleError as e: return e.msg

suite "sources half members are checked before anything is written":
  setup:
    let haveTools = findExe("zstd").len > 0 and findExe("tar").len > 0
    let top = createTempDir("repro-bundle-members-", "")
  teardown:
    removeDir(top)

  test "a member outside the workspace directory is refused":
    if not haveTools: skip("tar and zstd are needed")
    else:
      let (h, dir) = craftedHalf(top, "sibling", "ws", ["."], [],
        addAs("ws/ok", "sibling/evil"))
      let parent = top / "restore"
      let msg = refusal(h, dir, parent / "ws")
      check "sibling/evil" in msg
      check treeOf(parent).len == 0

  test "a .. component and an absolute name are refused, not stripped":
    if not haveTools: skip("tar and zstd are needed")
    else:
      for (label, name, reason) in [
          ("dotdot", "ws/../evil", "not canonical"),
          ("abs", "/tmp/evil", "an absolute name"),
          ("dot", "ws/./x", "not canonical"),
          ("empty", "ws//x", "not canonical")]:
        let (h, dir) = craftedHalf(top, label, "ws", ["."], [], addAs(name))
        let parent = top / ("restore-" & label)
        let msg = refusal(h, dir, parent / "ws")
        check reason in msg
        check treeOf(parent).len == 0

  test "a member in no declared checkout or state file is refused":
    if not haveTools: skip("tar and zstd are needed")
    else:
      let (h, dir) = craftedHalf(top, "undeclared", "ws", ["lib"],
        [".repro/workspace-state.toml"],
        addAs("ws/lib/a", "ws/.repro/workspace-state.toml", "ws/other/x"))
      let parent = top / "restore"
      let msg = refusal(h, dir, parent / "ws")
      check "ws/other/x" in msg
      check treeOf(parent).len == 0
      # The same declarations without the stray member restore, directories
      # on the way to a declared path included.
      let (good, goodDir) = craftedHalf(top, "declared", "ws", ["lib"],
        [".repro/workspace-state.toml"],
        "mkdir -p d/lib d/.repro; tar --format=posix --transform=" &
        quoteShell("s|^d|ws|") & " -cf archive.tar d; " &
        addAs("ws/lib/a", "ws/.repro/workspace-state.toml"))
      let ok = top / "restore-ok" / "ws"
      check refusal(good, goodDir, ok) == ""
      check readFile(ok / "lib" / "a") == "planted\n"
      check readFile(ok / ".repro" / "workspace-state.toml") == "planted\n"

  test "a member beneath a symlink member is refused":
    if not haveTools: skip("tar and zstd are needed")
    else:
      let outside = top / "outside"
      createDir(outside)
      let (h, dir) = craftedHalf(top, "beneath", "ws", ["lib"], [],
        "ln -s " & quoteShell(outside) & " l; tar --format=posix " &
        "--transform=" & quoteShell("flags=r;s|^l$|ws/lib/l|") &
        " -cf archive.tar l; " & addAs("ws/lib/l/x"))
      let parent = top / "restore"
      let msg = refusal(h, dir, parent / "ws")
      check "below the symlink member" in msg
      check treeOf(parent).len == 0
      check treeOf(outside).len == 0

  test "duplicates, special files and a dangling hard link are refused":
    if not haveTools: skip("tar and zstd are needed")
    else:
      let cases = [
        ("dup", addAs("ws/lib/a", "ws/lib/a"), "more than once"),
        ("fifo", "mkfifo p; tar --format=posix --transform=" &
          quoteShell("s|^p$|ws/lib/p|") & " -cf archive.tar p", "type"),
        ("hardlink", "ln f h; tar --format=posix --transform=" &
          quoteShell("flags=rh;s|^f$|ws/lib/a|;s|^h$|ws/lib/b|") &
          " -cf archive.tar f h; tar --delete -f archive.tar ws/lib/a",
          "hard link")]
      for (label, script, reason) in cases:
        let (h, dir) = craftedHalf(top, label, "ws", ["lib"], [], script)
        let parent = top / ("restore-" & label)
        let msg = refusal(h, dir, parent / "ws")
        check reason in msg
        check treeOf(parent).len == 0

  test "the half's own declarations must be canonical":
    if not haveTools: skip("tar and zstd are needed")
    else:
      let (badName, dir1) = craftedHalf(top, "name", "..", ["."], [],
        addAs("../x"))
      check "workspace directory name" in refusal(badName, dir1,
        top / "r1" / "ws")
      let (badRepo, dir2) = craftedHalf(top, "repo", "ws", ["../up"], [],
        addAs("ws/../up/x"))
      check "checkout path" in refusal(badRepo, dir2, top / "r2" / "ws")
      let (badState, dir3) = craftedHalf(top, "state", "ws", ["lib"],
        ["/etc/x"], addAs("ws/lib/a"))
      check "state file" in refusal(badState, dir3, top / "r3" / "ws")
      check treeOf(top / "r1").len == 0
      check treeOf(top / "r2").len == 0
      check treeOf(top / "r3").len == 0

  test "a symlink already on disk inside the workspace is not followed":
    if not haveTools: skip("tar and zstd are needed")
    else:
      let outside = top / "outside"
      createDir(outside)
      for membersOnly in [false, true]:
        let label = (if membersOnly: "members-only" else: "whole")
        let (h, dir) = craftedHalf(top, label, "ws", [".", "lib"], [],
          addAs("ws/README", "ws/lib/sub/a"))
        let ws = top / ("restore-" & label) / "ws"
        createDir(ws)
        if membersOnly: createDir(ws / ".git")
        createSymlink(outside, ws / "lib")
        let before = treeOf(ws)
        let msg = refusal(h, dir, ws)
        check "symlink" in msg
        check (ws / "lib") in msg
        check treeOf(ws) == before
        check treeOf(outside).len == 0

  test "a restore under another name renames only the top directory":
    if not haveTools: skip("tar and zstd are needed")
    else:
      # A regex in the creating name, and `\`, `&` and `,` in the target
      # name, must neither widen nor break the rename.
      let (h, dir) = craftedHalf(top, "rename", ".*q", ["lib"], [],
        "ln -s .*q/x s; tar --format=posix --transform=" &
        quoteShell("flags=r;s|^s$|.*q/lib/s|") & " -cf archive.tar s; " &
        addAs(".*q/lib/a"))
      let parent = top / "restore"
      let base = "dst&,\\x"
      let ws = parent / base
      check refusal(h, dir, ws) == ""
      check readFile(ws / "lib" / "a") == "planted\n"
      check expandSymlink(ws / "lib" / "s") == ".*q/x"
      for p in treeOf(parent):
        check p == base or p.startsWith(base & "/")

  test "an option-like top directory name is a name, not a tar option":
    if not haveTools: skip("tar and zstd are needed")
    else:
      let name = "--to-command=touch pwned;#"
      let (h, dir) = craftedHalf(top, "option", name, [".", "lib"], [],
        addAs(name & "/lib/a"))
      for same in [true, false]:
        let parent = top / ("restore-" & $same)
        let ws = parent / (if same: name else: "ws")
        createDir(ws / ".git")
        check refusal(h, dir, ws) == ""
        check readFile(ws / "lib" / "a") == "planted\n"
        check not fileExists(parent / "pwned")
        check not fileExists(getCurrentDir() / "pwned")

  test "the archive cannot take the place of the restore's marker":
    if not haveTools: skip("tar and zstd are needed")
    else:
      let outside = top / "outside"
      createDir(outside)
      let cases = [
        ("link", "ln -s " & quoteShell(outside) & " l; tar --format=posix " &
          "--transform=" & quoteShell("flags=r;s|^l$|ws/.repro|") &
          " -cf archive.tar l", "directory .repro"),
        ("marker", addAs("ws/.repro/bundle-sources-id"), "marker")]
      for (label, script, reason) in cases:
        let (h, dir) = craftedHalf(top, label, "ws", ["."], [], script)
        let parent = top / ("restore-" & label)
        let msg = refusal(h, dir, parent / "ws")
        check reason in msg
        check treeOf(parent).len == 0
        check treeOf(outside).len == 0

  test "ids, checkout paths and state files are held to their shapes":
    if not haveTools: skip("tar and zstd are needed")
    else:
      var (badId, dir1) = craftedHalf(top, "id", "ws", ["lib"], [],
        addAs("ws/lib/a"))
      badId.id = "../../x"
      check "id" in refusal(badId, dir1, top / "r1" / "ws")
      let (inGit, dir2) = craftedHalf(top, "git", "ws", [".git/info"], [],
        addAs("ws/.git/info/exclude"))
      check ".git" in refusal(inGit, dir2, top / "r2" / "ws")
      let (newline, dir3) = craftedHalf(top, "newline", "ws", ["a\nb"], [],
        addAs("ws/lib/a"))
      check "checkout path" in refusal(newline, dir3, top / "r3" / "ws")
      let (beneath, dir4) = craftedHalf(top, "beneath-state", "ws", ["lib"],
        ["workspace-projects.md"], addAs("ws/workspace-projects.md/evil"))
      check "lies in no checkout" in refusal(beneath, dir4, top / "r4" / "ws")
      for r in ["r1", "r2", "r3", "r4"]:
        check treeOf(top / r).len == 0

  test "members-only, a hard link to a member left on disk is refused":
    if not haveTools: skip("tar and zstd are needed")
    else:
      let (h, dir) = craftedHalf(top, "alias", "ws", [".", "lib"], [],
        "ln f h; tar --format=posix --transform=" &
        quoteShell("flags=rh;s|^f$|ws/.git/config|;s|^h$|ws/lib/h|") &
        " -cf archive.tar f h")
      let ws = top / "restore" / "ws"
      createDir(ws / ".git")
      writeFile(ws / ".git" / "config", "mine\n")
      let before = treeOf(ws)
      let msg = refusal(h, dir, ws)
      check "does not unpack" in msg
      check treeOf(ws) == before

# Every path a sources half restore writes stays inside the workspace: tar is
# given the checkout names exactly as the checks saw them, no declared path
# names a `.git` directory however the filesystem compares names, and the
# restore's own writes (its marker, the root's `.git/info/exclude`) follow no
# symlink below the workspace. Each `outside` directory is a sibling of the
# workspace that nothing may write into.

suite "a sources half restore stays inside its workspace":
  setup:
    let haveTools = findExe("zstd").len > 0 and findExe("tar").len > 0
    let top = createTempDir("repro-bundle-confine-", "")
  teardown:
    removeDir(top)

  test "a checkout name reaches tar as written, backslashes included":
    if not haveTools: skip("tar and zstd are needed")
    else:
      # Member names reach tar exactly as written, with no escape decoding:
      # the checkout `a\142` selects only `ws/a\142`, and nothing is
      # written outside the workspace.
      let outside = top / "outside"
      createDir(outside)
      let (h, dir) = craftedHalf(top, "decoded", "ws", [".", "a\\142"], [],
        addAs("ws/README", "ws/ab/f"))
      let ws = top / "restore-decoded" / "ws"
      createDir(ws / ".git")
      createSymlink(outside, ws / "ab")
      let before = treeOf(ws)
      check refusal(h, dir, ws).len > 0
      check treeOf(ws) == before
      check treeOf(outside).len == 0
      # With the literal name in the archive as well, exactly that directory
      # is restored, and the decoded one is left alone.
      let (literal, literalDir) = craftedHalf(top, "literal", "ws",
        [".", "a\\142"], [],
        "mkdir -p 'd/a\\142' d/ab; cp f d/README; cp f 'd/a\\142/g'; " &
        "cp f d/ab/f; tar --format=posix --transform=" &
        quoteShell("s|^d|ws|") & " -cf archive.tar d")
      let ws2 = top / "restore-literal" / "ws"
      createDir(ws2 / ".git")
      createSymlink(outside, ws2 / "ab")
      check refusal(literal, literalDir, ws2) == ""
      check readFile(ws2 / "a\\142" / "g") == "planted\n"
      check not fileExists(ws2 / "README")
      check treeOf(outside).len == 0
      # TAR_OPTIONS comes before the options the restore passes, so asking
      # there for wildcards, unanchored or case-blind matching selects
      # nothing more: the checkout `LIB` is `ws/LIB` alone, not the link
      # `ws/lib`.
      let (cased, casedDir) = craftedHalf(top, "options", "ws", [".", "LIB"],
        [], addAs("ws/README", "ws/LIB/f", "ws/lib/f"))
      let ws3 = top / "restore-options" / "ws"
      createDir(ws3 / ".git")
      createSymlink(outside, ws3 / "lib")
      let had = existsEnv("TAR_OPTIONS")
      let saved = getEnv("TAR_OPTIONS")
      var msg3 = ""
      putEnv("TAR_OPTIONS", "--wildcards --no-anchored --ignore-case")
      try:
        msg3 = refusal(cased, casedDir, ws3)
      finally:
        if had: putEnv("TAR_OPTIONS", saved)
        else: delEnv("TAR_OPTIONS")
      check msg3 == ""
      check fileExists(ws3 / "LIB" / "f")
      check treeOf(outside).len == 0

  test "the workspace directory reaches tar as written":
    if not haveTools: skip("tar and zstd are needed")
    else:
      # The workspace directory reaches tar exactly as written, with no
      # escape decoding, whole or members-only: the half lands in the
      # directory the checks examined and nowhere else.
      let (h, dir) = craftedHalf(top, "workspace", "ws", [".", "lib"], [],
        addAs("ws/README", "ws/lib/a"))
      for (label, membersOnly) in [("q", false), ("r", true)]:
        let ws = top / (label & "\\142") / "ws"
        let decoded = top / (label & "b")
        createDir(decoded)
        if membersOnly: createDir(ws / ".git")
        check refusal(h, dir, ws) == ""
        check fileExists(ws / "lib" / "a")
        check fileExists(ws / "README") != membersOnly
        check fileExists(ws / SourcesMarker)
        check treeOf(decoded).len == 0

  test "a declared path in a .git directory is refused in any letter case":
    if not haveTools: skip("tar and zstd are needed")
    else:
      # A `.git` component is matched regardless of letter case or ignorable
      # code points, nested or not, for checkouts and state files alike.
      # The check runs on any filesystem.
      for (label, name) in [("upper", ".GIT/hooks"), ("mixed", ".Git/x"),
          ("ignorable", ".g\u200Cit/hooks"), ("nested", "lib/.GIT/hooks"),
          ("dotless", ".g\u0131t/hooks")]:
        let (h, dir) = craftedHalf(top, label, "ws", [".", name], [],
          addAs("ws/README", "ws/" & name & "/post-checkout"))
        let ws = top / ("restore-" & label) / "ws"
        createDir(ws / ".git" / "hooks")
        let before = treeOf(ws)
        let msg = refusal(h, dir, ws)
        check "checkout path" in msg
        check "lies in a .git directory" in msg
        check treeOf(ws) == before
      let (state, stateDir) = craftedHalf(top, "state", "ws", ["."],
        [".GIT/x"], addAs("ws/README", "ws/.GIT/x"))
      let ws = top / "restore-state" / "ws"
      createDir(ws)
      let msg = refusal(state, stateDir, ws)
      check "state file" in msg
      check "lies in a .git directory" in msg
      check treeOf(ws).len == 0

  test "no symlink below the workspace is followed, by tar or the restore":
    if not haveTools: skip("tar and zstd are needed")
    else:
      let outside = top / "outside"
      createDir(outside)
      # Each link is refused before tar runs, so the workspace is left as
      # it was.
      # The marker's directory is a link.
      let (h1, dir1) = craftedHalf(top, "marker-dir", "ws", ["."], [],
        addAs("ws/README"))
      let ws1 = top / "restore-marker-dir" / "ws"
      createDir(ws1)
      createSymlink(outside, ws1 / ".repro")
      let before1 = treeOf(ws1)
      let msg1 = refusal(h1, dir1, ws1)
      check "symlink" in msg1
      check (ws1 / ".repro") in msg1
      check treeOf(ws1) == before1
      check treeOf(outside).len == 0
      # The marker itself is a link.
      let (h2, dir2) = craftedHalf(top, "marker", "ws", ["."], [],
        addAs("ws/README"))
      let ws2 = top / "restore-marker" / "ws"
      createDir(ws2 / ".repro")
      createSymlink(outside / "target", ws2 / SourcesMarker)
      let before2 = treeOf(ws2)
      check "symlink" in refusal(h2, dir2, ws2)
      check treeOf(ws2) == before2
      check treeOf(outside).len == 0
      # Members-only, the root clone's `.git/info` is a link.
      let (h3, dir3) = craftedHalf(top, "exclude", "ws", [".", "lib"], [],
        addAs("ws/README", "ws/lib/a"))
      let ws3 = top / "restore-exclude" / "ws"
      createDir(ws3 / ".git")
      createSymlink(outside, ws3 / ".git" / "info")
      let before3 = treeOf(ws3)
      let msg3 = refusal(h3, dir3, ws3)
      check "symlink" in msg3
      check (ws3 / ".git" / "info") in msg3
      check treeOf(ws3) == before3
      check treeOf(outside).len == 0
      # A link two levels down, on the way to a member.
      let (h4, dir4) = craftedHalf(top, "deep", "ws", ["lib"], [],
        addAs("ws/lib/sub/deep/a"))
      let ws4 = top / "restore-deep" / "ws"
      createDir(ws4 / "lib")
      createSymlink(outside, ws4 / "lib" / "sub")
      let before4 = treeOf(ws4)
      check "symlink" in refusal(h4, dir4, ws4)
      check treeOf(ws4) == before4
      check treeOf(outside).len == 0

  test "a member below a link member is refused, in any letter case":
    if not haveTools: skip("tar and zstd are needed")
    else:
      let outside = top / "outside"
      createDir(outside)
      # A member below a hard link member is refused, whatever is already
      # on disk, and the restore never writes through a link: the workspace
      # and the directory outside it are unchanged.
      for (label, target) in [("dotgit", "../.git"), ("outside", outside)]:
        let (h, dir) = craftedHalf(top, "alias-" & label, "ws", [".", "lib"],
          [], "mkdir -p d/lib/h/hooks; cp f d/lib/a; ln d/lib/a d/lib/hh; " &
          "cp f d/lib/h/hooks/post-checkout; tar --format=posix " &
          "--transform=" &
          quoteShell("flags=r;s|^d|ws|;s|^ws/lib/hh$|ws/lib/h|") &
          " --transform=" & quoteShell("flags=h;s|^d|ws|") &
          " -cf archive.tar d/lib/a d/lib/hh d/lib/h/hooks/post-checkout")
        let ws = top / ("restore-alias-" & label) / "ws"
        createDir(ws / ".git" / "hooks")
        createDir(ws / "lib")
        createSymlink(target, ws / "lib" / "a")
        let before = treeOf(ws)
        check "below the hard link member" in refusal(h, dir, ws)
        check treeOf(ws) == before
        check treeOf(outside).len == 0
      # A member below a link member is refused with letter case and
      # ignorable code points set aside. This filesystem keeps the two
      # names apart, so what is checked here is the refusal.
      for (label, link, sub) in [("ascii", "d", "D"),
          ("latin", "\u00C9", "\u00E9"), ("ignorable", "d", "d\u200C")]:
        let (h, dir) = craftedHalf(top, "case-" & label, "ws", ["."], [],
          "mkdir -p " & quoteShell("d/" & sub) & "; cp f d/README; " &
          "ln -s e " & quoteShell("d/" & link) & "; cp f " &
          quoteShell("d/" & sub & "/x") & "; tar --format=posix " &
          "--transform=" & quoteShell("flags=rh;s|^d|ws|") &
          " -cf archive.tar d")
        let ws = top / ("restore-case-" & label) / "ws"
        let msg = refusal(h, dir, ws)
        check "below the symlink member" in msg
        check "letter case ignored" in msg
        check treeOf(ws).len == 0
      # A file and a directory whose names differ only in letter case are
      # two entries on a case-sensitive disk, and neither is a link, so the
      # half restores.
      let (both, bothDir) = craftedHalf(top, "file-and-dir", "ws", ["."], [],
        addAs("ws/Main", "ws/main/x"))
      let wsBoth = top / "restore-file-and-dir" / "ws"
      check refusal(both, bothDir, wsBoth) == ""
      check fileExists(wsBoth / "Main")
      check fileExists(wsBoth / "main" / "x")

  test "a well-formed half restores, whole and members-only":
    if not haveTools: skip("tar and zstd are needed")
    else:
      # A checkout's own `.git`, a `.github` checkout, a symlink, a hard
      # link and a state file are all ordinary.
      let (h, dir) = craftedHalf(top, "control", "ws",
        [".", "lib", "tools/x", ".github"], [".repro/workspace-state.toml"],
        "mkdir -p d/lib/.git d/tools/x d/.github d/.repro; cp f d/README; " &
        "cp f d/lib/a; cp f d/lib/.git/config; ln d/lib/a d/lib/hard; " &
        "ln -s a d/lib/link; cp f d/tools/x/b; cp f d/.github/ci.yml; " &
        "cp f d/.repro/workspace-state.toml; tar --format=posix " &
        "--transform=" & quoteShell("flags=rh;s|^d|ws|") &
        " -cf archive.tar d")
      let whole = top / "restore-whole" / "ws"
      check refusal(h, dir, whole) == ""
      for rel in ["README", "lib/a", "lib/.git/config", "tools/x/b",
          ".github/ci.yml", ".repro/workspace-state.toml"]:
        check readFile(whole / rel) == "planted\n"
      check expandSymlink(whole / "lib" / "link") == "a"
      check getFileInfo(whole / "lib" / "hard").id ==
        getFileInfo(whole / "lib" / "a").id
      check readFile(whole / SourcesMarker) == h.id & "\n"
      # Members-only, into a clone whose exclude file already has a line of
      # its own, with no newline after it.
      let members = top / "restore-members" / "ws"
      createDir(members / ".git" / "info")
      writeFile(members / ".git" / "info" / "exclude", "*.o")
      for _ in 1 .. 2:
        check refusal(h, dir, members) == ""
      check not fileExists(members / "README")
      for rel in ["lib/a", "tools/x/b", ".github/ci.yml"]:
        check readFile(members / rel) == "planted\n"
      let exclude = readFile(members / ".git" / "info" / "exclude")
      check exclude.startsWith("*.o\n")
      for line in ["/lib/", "/tools/x/", "/.github/"]:
        check exclude.splitLines().count(line) == 1
      check readFile(members / SourcesMarker) == h.id & "\n"

suite "a hostile latest.json cannot steer a download outside the bundle":
  # reprobuild-pm issue
  # 2026-11-16-bundle-download-builds-a-curl-config-from-unvalidated-latest-json-fields.md,
  # Workspace-Bundles.md §7 step 2 and §9. latest.json is unsigned: every
  # field joined into a path or written into curl's config is the bundle
  # host's to choose. Real curl, reading file:// URLs; no mocks.
  test "a quote and a newline in a value cannot add a curl directive":
    if findExe("curl").len == 0:
      skip("curl is needed")
    else:
      let top = createTempDir("repro-bundle-curl-", "")
      defer: removeDir(top)
      createDir(top / "src")
      writeFile(top / "src" / "part-0000", "payload")
      let planted = top / "planted"
      # What a `dir` or part name of `x"<newline>output = "<planted>` makes
      # of the url: it closes the quoted value, and the next line names an
      # output of the attacker's choosing for that transfer.
      let hostile = "file://" & top / "src" / "part-0000" & "\"\noutput = \"" &
        planted
      expect BundleError:
        download(@[(hostile, top / "dest")], 1)
      check not fileExists(planted)
      check not fileExists(top / "dest")
      # A quote or a backslash with no control character is a legitimate,
      # if odd, name: it is escaped and reaches curl as itself.
      check curlQuote("a\\b\"c") == "\"a\\\\b\\\"c\""
      # The refusal never repeats the value: on the publish side it can be
      # a credential read with a trailing newline.
      var said = ""
      try: discard curlQuote("AKIDEXAMPLE:s3cr3t\n")
      except BundleError as e: said = e.msg
      check "control character" in said
      check "s3cr3t" notin said
      let odd = top / "src" / "we\"ird\\name"
      writeFile(odd, "odd")
      download(@[("file://" & odd, top / "out\"put")], 1)
      check readFile(top / "out\"put") == "odd"
      check not fileExists(planted)

  test "a half directory that is not the one §5 lays out is refused":
    let top = createTempDir("repro-bundle-dir-", "")
    defer: removeDir(top)
    let system = hostSystem()
    let id = repeat("0123456789abcdef", 2)
    let bundle = top / "bundle"
    createDir(bundle / system)
    # A real half for the traversal to land in, outside the bundle.
    createDir(top / "outside" / id)
    proc latestWith(key, dir: string): string =
      $(%*{"schema": BundleSchema, "name": "bundle", "system": system,
        "workspace_dir": top / "ws", "members": [],
        "halves": {key: {"id": id, "dir": dir, "workspace_dir": top / "ws",
          "unpacked_bytes": 0, "compressed_bytes": 0, "parts": [],
          "repos": {}}}})
    for (key, dir) in [
        ("sources", "sources/../../outside/" & id),
        ("sources", "../outside/" & id),
        ("sources", "/" & top / "outside" / id),
        ("sources", "sources/" & id & "\"\noutput = \"" & top / "planted"),
        ("sources", "sources/" & id.toUpperAscii()),
        ("sources", "sources/" & id & "/"),
        ("nix", "other-system/nix/" & id),
        ("native_store", system / "nix" / id)]:
      writeFile(bundle / system / LatestName, latestWith(key, dir))
      var refused = ""
      try:
        discard restoreBundle(RestoreOptions(source: bundle,
          workspaceDir: top / "ws", staging: top / "staging"))
      except BundleError as e:
        refused = e.msg
      check "refusing the " & key & " half's directory" in refused
      if "refusing" notin refused: echo dir.escape, ": ", refused
    check not dirExists(top / "ws")
    check not fileExists(top / "planted")
    # The layout §5 prescribes is accepted.
    check checkHalfDir(%*{"dir": "sources/" & id}, "sources", system) ==
      "sources/" & id
    check checkHalfDir(%*{"dir": system & "/nix/" & id}, "nix", system) ==
      system & "/nix/" & id
    check checkHalfDir(%*{"dir": system & "/native-store/" & id},
      "native_store", system) == system & "/native-store/" & id

  test "a part name a downloader could split or reinterpret is refused":
    # The GitHub route hands curl NUL-separated triples through
    # `xargs -0`: a NUL inside a name shifts them, and a fragment of the
    # name becomes an output path relative to the restorer's directory.
    for name in ["a\0B\0C\0.bashrc", "x\ny", "x\"y", "x y", "x/y", ".x",
                 "x{1,2}", "x[1-2]", ""]:
      expect StoreBundleError:
        discard parsePartsJson(%*[{"file": name, "bytes": 1,
          "sha256": repeat("0", 64)}])
    check parsePartsJson(%*[{"file": "part-0000", "bytes": 1,
      "sha256": repeat("0", 64)}])[0].file == "part-0000"
    # And through restore, from a published bundle's latest.json, before
    # anything is fetched.
    let top = createTempDir("repro-bundle-part-", "")
    defer: removeDir(top)
    let system = hostSystem()
    let id = repeat("0123456789abcdef", 2)
    createDir(top / "bundle" / system)
    writeFile(top / "bundle" / system / LatestName, $(%*{"schema": BundleSchema,
      "name": "bundle", "system": system, "workspace_dir": top / "ws",
      "members": [], "halves": {"sources": {"id": id, "dir": "sources/" & id,
        "workspace_dir": top / "ws", "unpacked_bytes": 0,
        "compressed_bytes": 0, "repos": {}, "parts": [{
          "file": "a\0B\0C\0.bashrc", "bytes": 1,
          "sha256": repeat("0", 64)}]}}}))
    var refused = ""
    try:
      discard restoreBundle(RestoreOptions(source: top / "bundle",
        workspaceDir: top / "ws", staging: top / "staging"))
    except CatchableError as e:
      refused = e.msg
    check "refusing part name" in refused
    check not dirExists(top / "ws")

proc handoffOptions(args: seq[string]): RestoreOptions =
  ## The `repro bundle restore` options restore.sh's handoff asked for, from
  ## the arguments the `repro` it ran was given: the flags this suite's
  ## handoff carries, spelled as the CLI's description spells them.
  doAssert args.len > 2 and args[0 .. 1] == @["bundle", "restore"],
    "restore.sh did not hand over to `repro bundle restore`: " & $args
  result.source = args[2]
  for a in args[3 .. ^1]:
    if a == "--after-bootstrap": result.afterBootstrap = true
    elif a == "--activate": result.activate = true
    elif a.startsWith("--latest-sha256="):
      result.latestSha256 = a["--latest-sha256=".len .. ^1]
    elif a.startsWith("--nix-root="): result.nixRoot = a["--nix-root=".len .. ^1]
    elif a.startsWith("--activation-file="):
      result.activationFile = a["--activation-file=".len .. ^1]
    elif a.startsWith("--bashrc-file="):
      result.bashrcFile = a["--bashrc-file=".len .. ^1]
    elif a.startsWith("--profile-file="):
      result.profileFile = a["--profile-file=".len .. ^1]
    elif a.startsWith("--signer-keys="):
      result.signerKeys = a["--signer-keys=".len .. ^1]
    elif a.startsWith("--token-fd="):
      discard  # the token itself arrives on that descriptor
    else: doAssert false, "unexpected handoff argument " & a

suite "the bootstrap's handoff reads the latest.json restore.sh was made from":
  ## A local bundle directory others can write, with restore.sh from a place
  ## they cannot (the documented `curl …/restore.sh | bash -s -- <dir>`).
  ## restore.sh verifies the Nix half from its private copies; a writer then
  ## replaces <dir>/<system>/latest.json, before the handoff reads it, with
  ## one whose primary shell environment is theirs. `--activate` would write
  ## that environment into the profile script every new shell sources.
  ##
  ## restore.sh runs as rendered by the production renderer, and the handoff
  ## is the production `restoreBundle`. The one stand-in is the `repro`
  ## restore.sh hands over to: a script on PATH that records its arguments,
  ## because this test binary builds no `repro`; `handoffOptions` reads them
  ## back as the CLI would. See reprobuild-pm issues/2026-11-16-bootstrap-
  ## handoff-re-reads-latest-json-from-the-source.md.
  test "a latest.json replaced after the Nix half was verified is refused":
    if findExe("nix-store").len == 0 or findExe("nix-hash").len == 0 or
        findExe("zstd").len == 0:
      skip("nix-store, nix-hash and zstd are needed to restore a Nix half")
    else:
      let top = createTempDir("repro-bundle-handoff-", "")
      defer:
        discard execCmdEx("chmod -R u+w " & quoteShell(top))
        removeDir(top)
      let tree = top / "payload"
      createDir(tree)
      writeFile(tree / "env.sh", "export T_REPRO_BUNDLE_HANDOFF=1\n")
      writeFile(tree / "lib.so", "honest\n")
      let a = nixStoreAdd(tree)
      let b = nixStoreAdd(tree / "env.sh")
      let system = hostSystem()
      let id = "0123456789abcdef0123456789abcdef"
      let bundle = top / "bundle"
      let partsDir = bundle / system / NixHalfDir / id
      let packed = packNixHalf(@[a, b], partsDir, 3, 128 * 1024)
      let h = NixHalf(id: id, system: system,
        zstd: storePathOf(expandFilename(findExe("zstd"))), paths: @[a, b],
        unpackedBytes: packed.unpackedBytes,
        compressedBytes: packed.compressedBytes, parts: packed.parts,
        registration: packed.registration,
        shells: @[BundleShell(name: "t:default", input: a, env: b)],
        primary: "t:default")
      proc latestWith(env: string): string =
        var nix = h.toJson
        nix["dir"] = %(system / NixHalfDir / id)
        nix["shells"]["t:default"]["env"] = %env
        pretty(%*{"schema": BundleSchema, "name": "bundle", "system": system,
          "workspace_dir": top / "ws", "halves": {"nix": nix}}) & "\n"
      let honest = latestWith(b)
      let latestPath = bundle / system / LatestName
      writeFile(latestPath, honest)
      let script = top / "restore.sh"
      writeFile(script, renderRestoreScript(parseJson(honest), true, h,
        sha256Hex(honest)))
      # The `repro` restore.sh hands over to records what it was asked.
      let tools = restoreScriptPath(top)
      let argsFile = top / "handoff.args"
      writeFile(tools / "repro", "#!/bin/sh\nprintf '%s\\n' \"$@\" > " &
        quoteShell(argsFile) & "\n")
      setFilePermissions(tools / "repro", {fpUserRead, fpUserWrite, fpUserExec})
      let shRoot = top / "sh-root"
      let activation = top / "etc" / "zz-repro-bundle.sh"
      let bashrc = top / "etc" / "bash.bashrc"
      let log = top / "restore.log"
      let (output, code) = execCmdEx(restoreShEnv(top, shRoot, log) &
        " bash " & quoteShell(script) & " " & quoteShell(bundle) &
        " --activate --activation-file=" & quoteShell(activation) &
        " --bashrc-file=" & quoteShell(bashrc))
      checkpoint "restore.sh exit " & $code & ":\n" &
        (if fileExists(log): readFile(log) else: output)
      check code == 0
      check pathValid(shRoot, b)
      let opts = handoffOptions(readFile(argsFile).strip().splitLines())
      check opts.afterBootstrap
      check opts.latestSha256 == sha256Hex(honest)
      # The writer's latest.json, put in place once the Nix half is verified.
      let theirs = "/nix/store/00000000000000000000000000000000-theirs-env"
      writeFile(latestPath, latestWith(theirs))
      var refusal = ""
      try:
        discard restoreBundle(opts)
      except BundleError as e:
        refusal = e.msg
      checkpoint "handoff: " & refusal
      check "refusing latest.json" in refusal
      check not fileExists(activation) or theirs notin readFile(activation)
      # The latest.json restore.sh was made from is restored as before.
      writeFile(latestPath, honest)
      let r = restoreBundle(opts)
      check r.primaryEnv == b
      check b in readFile(activation)
      # A hash that is not one is refused, not ignored.
      var bad = opts
      bad.latestSha256 = "not-a-hash"
      expect BundleError:
        discard restoreBundle(bad)

# A local bundle's parts directory may be writable by others, and a restore
# may run as root. Every file a restore writes for itself (a member listing,
# an exclude list, tar's diagnostics) must go into a private directory: one
# planted beside the parts as a symlink would otherwise be followed by a
# shell redirection and its target overwritten, and one rewritten between
# its write and its read would change what is checked or extracted.
# Regression tests for reprobuild-pm issue
# 2026-11-16-bundle-restore-writes-scratch-files-into-a-local-source-directory.md.

proc plantVictims(partsDir, victims: string;
                  names: openArray[string]): seq[(string, string)] =
  ## A symlink in `partsDir` under each of `names`, to a file of its own in
  ## `victims` that holds "untouched".
  createDir(victims)
  for n in names:
    let victim = victims / ("victim" & n)
    writeFile(victim, "untouched\n")
    createSymlink(victim, partsDir / n)
    result.add((partsDir / n, victim))

proc entriesOf(dir: string): seq[string] =
  for _, p in walkDir(dir, relative = true): result.add(p)
  result.sort()

suite "a restore writes nothing beside a local half's parts":
  test "the Nix half follows no symlink planted beside its parts":
    if findExe("nix-store").len == 0 or findExe("nix-hash").len == 0 or
        findExe("zstd").len == 0:
      skip("nix-store, nix-hash and zstd are needed to restore a Nix half")
    else:
      let top = createTempDir("repro-bundle-scratch-nix-", "")
      defer:
        discard execCmdEx("chmod -R u+w " & quoteShell(top))
        removeDir(top)
      let (a, b, c, _) = addPayloadPaths(top)
      let partsDir = top / "bundle" / "x86_64-linux" / NixHalfDir / "h"
      let h = packedHalf(@[a, b, c], partsDir, "h", a, b)
      # The names an earlier restore wrote here.
      let planted = plantVictims(partsDir, top / "victims",
        [".members", ".members.stderr", ".unpack.stderr"])
      let before = entriesOf(partsDir)
      let root = top / "root"
      restoreNixHalf(h, partsDir, root)
      check pathValid(root, a)
      check pathValid(root, b)
      check pathValid(root, c)
      for (link, victim) in planted:
        checkpoint link & " -> " & victim
        check readFile(victim) == "untouched\n"
        check symlinkExists(link)
      check entriesOf(partsDir) == before

  test "the sources half follows no symlink planted beside its parts":
    if findExe("zstd").len == 0 or findExe("tar").len == 0:
      skip("tar and zstd are needed")
    else:
      let top = createTempDir("repro-bundle-scratch-src-", "")
      defer: removeDir(top)
      let (h, dir) = craftedHalf(top, "ok", "ws", ["lib"], [],
        addAs("ws/lib/a"))
      let planted = plantVictims(dir, top / "victims",
        [".unpack.stderr", ".members", ".members.stderr"])
      let before = entriesOf(dir)
      let ws = top / "restore" / "ws"
      check refusal(h, dir, ws) == ""
      check readFile(ws / "lib" / "a") == "planted\n"
      for (link, victim) in planted:
        checkpoint link & " -> " & victim
        check readFile(victim) == "untouched\n"
        check symlinkExists(link)
      check entriesOf(dir) == before

# ---------------------------------------------------------------------------
# The native half is bound to the latest.json the restore read.
#
# `latest.json` names the native half's directory `<system>/native-store/<id>`
# and `<id>` is the bundle id, a BLAKE3 digest of the half's `contents`. The
# half's parts are read from that directory, which for a local bundle is the
# source directory itself, and it holds a `native-store.json` too. A writer of
# that directory can put a native bundle there that is consistent in itself
# (its manifest's id matches its `contents`, its parts match its manifest) but
# is not the one `latest.json` names: another bundle, or the same id with
# other part bytes, which tar would unpack before step 4 found them wrong.
# The restore must refuse both before anything is written. It takes the
# manifest from `latest.json`, which inlines it, so the parts are held to the
# hashes listed there, and holds its id to the `<id>` of the half's
# directory. Real store, action cache, export, tar and zstd; the importer is
# `importBundle`, wired the way `repro bundle restore` wires it. See
# reprobuild-pm issues/2026-11-18-native-half-import-reads-native-store-json-
# from-the-source-unbound-to-latest-json.md.
# ---------------------------------------------------------------------------

import repro_core, repro_hash
import repro_local_store
import repro_local_store/store

proc nativeWeakOf(name: string): ContentDigest =
  var bytes = newSeq[byte](name.len)
  for i, ch in name: bytes[i] = byte(ord(ch))
  blake3DomainDigest(bytes, hdActionFingerprint)

proc recordOutput(ac, ws, name, body: string) =
  ## One metadata-only action record whose output is `<ws>/build/<name>`.
  createDir(ws / "build")
  writeFile(ws / "build" / name, body)
  var cache = openActionCache(ac / "action-cache", attachShm = false)
  defer: cache.closeShmTier()
  var cas = openStore(ac)
  defer: cas.close()
  discard cache.recordActionResult(cas, nativeWeakOf(name), ffpTimestamp,
    [ws / "src" / "in.txt"], [ws / "build" / name], storeOutputBlobs = false)

proc copyHalf(src, dest: string) =
  ## Replace the files of half directory `dest` with those of `src`.
  for kind, path in walkDir(dest): removeFile(path)
  for kind, path in walkDir(src):
    copyFile(path, dest / path.extractFilename)

suite "the native half is the one latest.json names":
  test "a native half swapped in the bundle directory is refused before import":
    if findExe("tar").len == 0 or findExe("zstd").len == 0:
      skip("tar and zstd are needed to export and import a native half")
    else:
      let top = createTempDir("repro-bundle-native-bind-", "")
      defer: removeDir(top)
      let system = hostSystem()
      let store = top / "store"
      let ac = top / "cache"
      let ws = top / "ws"
      createDir(ws / "src")
      writeFile(ws / "src" / "in.txt", "source bytes\n")
      discard openStore(store)
      let roots = BundleRoots(storeRoot: store, actionCacheRoot: ac,
        workspaceRoots: @[ws])
      # The half the publisher made.
      recordOutput(ac, ws, "named.txt", "the bundle latest.json names\n")
      let named = computeClosure(roots)
      let namedId = bundleIdOf(named)
      let bundle = top / "bundle"
      let rel = system / NativeHalfDir / namedId
      discard exportBundle(named, defaultExportOptions(top / "named"))
      createDir(bundle / rel)
      copyHalf(top / "named", bundle / rel)
      var node = parseJson(readFile(bundle / rel / NativeManifestName))
      node["dir"] = %rel
      writeFile(bundle / system / LatestName, $(%*{"schema": BundleSchema,
        "name": "bundle", "system": system, "workspace_dir": ws,
        "members": [], "halves": {"native_store": node}}))
      # The same bundle exported again at another zstd level: the same id
      # and `contents`, other part bytes, and a manifest that lists them.
      var eo = defaultExportOptions(top / "resplit")
      eo.zstdLevel = 1
      discard exportBundle(named, eo)
      let resplit = parseJson(readFile(top / "resplit" / NativeManifestName))
      check resplit["bundleId"].getStr() == namedId
      check resplit["parts"] != node["parts"]
      # Another bundle, made the same way with one more record: consistent
      # in itself, with its own id.
      recordOutput(ac, ws, "planted.txt", "a bundle latest.json never named\n")
      let planted = computeClosure(roots)
      let plantedId = bundleIdOf(planted)
      check plantedId != namedId
      discard exportBundle(planted, defaultExportOptions(top / "planted"))

      var imported: seq[string]
      # `repro bundle restore`'s wiring (bundle_cli.nim).
      let wired = proc (dir: string; manifest: JsonNode;
                        bundleId: string): ImportReport =
        result = importBundle(ImportOptions(bundleDir: dir,
          manifestName: NativeManifestName, manifest: manifest,
          bundleId: bundleId), roots)
        imported.add(result.bundleId)
      proc restoreWith(importer: proc (dir: string; manifest: JsonNode;
          bundleId: string): ImportReport; profile = ""): string =
        try:
          let r = restoreBundle(RestoreOptions(source: bundle,
            workspaceDir: ws, storeRoot: store, actionCacheRoot: ac,
            activate: profile.len > 0, activationFile: profile,
            bashrcFile: top / "etc" / "bash.bashrc", importNative: importer))
          checkpoint("restored " & $r.restored & ", native bundle " &
            r.native.bundleId)
        except CatchableError as e:
          result = e.msg
        checkpoint("imported: " & $imported & "; refused: " & result)

      # 1. Another bundle's manifest and parts at the named directory.
      copyHalf(top / "planted", bundle / rel)
      check restoreWith(wired).len > 0
      check imported.len == 0
      check not fileExists(store / BundlesDirName / plantedId /
        ImportedMarkerName)
      # 2. The named bundle's id with other parts: the bytes tar would be
      # fed are not the ones latest.json lists.
      copyHalf(top / "resplit", bundle / rel)
      check restoreWith(wired).len > 0
      check imported.len == 0
      check not fileExists(store / BundlesDirName / namedId /
        ImportedMarkerName)
      # 3. An importer that ignores what it is given is caught after its
      # import, before activation writes a profile file from it.
      copyHalf(top / "planted", bundle / rel)
      let profile = top / "etc" / "profile.d" / "zz-repro-bundle.sh"
      let lax = proc (dir: string; manifest: JsonNode;
                      bundleId: string): ImportReport =
        importBundle(ImportOptions(bundleDir: dir,
          manifestName: NativeManifestName), roots)
      check "the one latest.json names" in restoreWith(lax, profile)
      check not fileExists(profile)
      # Control: the half latest.json names restores, and activates, with
      # the source's `native-store.json` unreadable as a manifest: the
      # restore takes the manifest from latest.json and never reads it.
      copyHalf(top / "named", bundle / rel)
      writeFile(bundle / rel / NativeManifestName, "not a manifest")
      check restoreWith(wired, profile) == ""
      check imported == @[namedId]
      check fileExists(profile)

# Modes and owners come from the restorer, not the archive. The member
# checks confine where tar writes; what mode it writes is the archive's
# unless the extraction says otherwise, and a NAR hash covers only a file's
# executable bit. Regression tests for reprobuild-pm issue
# 2026-11-17-bundle-extraction-keeps-the-archive-s-setuid-bits-and-owners.md.
# Each runs with umask 0, so a bit missing afterwards is one the extraction
# itself dropped, not one the test's umask hid. Run unprivileged, GNU tar
# already drops the setuid bit by default; as root (restore.sh's setup-script
# case) it would keep it, and the owner, without `--no-same-owner
# --no-same-permissions`. These tests hold the group- and world-write half
# of the rule, which the unprivileged default does not, and for the Nix half
# Nix's canonical modes under any umask.

proc modeBits(path: string): int =
  var st: Stat
  doAssert lstat(path.cstring, st) == 0, path
  int(st.st_mode) and 0o7777

proc badModes(root: string): seq[string] =
  ## Every non-symlink path under `root` (and `root` itself) whose mode has
  ## a setuid, setgid, sticky, group-write or world-write bit.
  if not symlinkExists(root) and (modeBits(root) and 0o7022) != 0:
    result.add(root & " " & toOct(modeBits(root), 4))
  if dirExists(root) and not symlinkExists(root):
    for p in walkDirRec(root, yieldFilter = {pcFile, pcDir}):
      if (modeBits(p) and 0o7022) != 0:
        result.add(p & " " & toOct(modeBits(p), 4))

proc nonCanonical(root: string): seq[string] =
  ## Every non-symlink path under the store path `root` (and `root` itself)
  ## whose mode is not Nix's canonical 0555 (a directory, an executable
  ## file) or 0444 (any other file).
  proc problem(p: string): string =
    let m = modeBits(p)
    let want = (if dirExists(p) or (m and 0o100) != 0: 0o555 else: 0o444)
    if m != want: p & " " & toOct(m, 4) else: ""
  if symlinkExists(root): return
  let top = problem(root)
  if top.len > 0: result.add(top)
  if dirExists(root):
    for p in walkDirRec(root, yieldFilter = {pcFile, pcDir}):
      let bad = problem(p)
      if bad.len > 0: result.add(bad)

proc widenedModesHalf(honest: NixHalf;
                      bundleDir, honestDir, id: string): NixHalf =
  ## The honest half, re-archived by its host with setuid, setgid and group
  ## and world write added to every member. The bytes, and so the NAR
  ## hashes, are unchanged: only modes differ.
  let dir = bundleDir / "x86_64-linux" / NixHalfDir / id
  createDir(dir)
  let tarPath = dir.parentDir / (id & ".tar")
  var create = "tar --format=posix --mode=ug+s,go+w -C / -cf " &
    quoteShell(tarPath)
  for p in honest.paths: create.add(" " & quoteShell(p[1 .. ^1]))
  discard sh(create)
  let (parts, total) = writeCompressedParts("cat " & quoteShell(tarPath) &
    " | zstd -q -c -3 --long=27", dir, 128 * 1024)
  removeFile(tarPath)
  copyFile(honestDir / honest.registration.file,
    dir / honest.registration.file)
  result = honest
  result.id = id
  result.parts = parts
  result.compressedBytes = total

suite "a Nix half's modes are not the archive's":
  test "the archive's modes give way to Nix's canonical ones, by both entry points":
    if findExe("nix-store").len == 0 or findExe("nix-hash").len == 0 or
        findExe("zstd").len == 0:
      skip("nix-store, nix-hash and zstd are needed to restore a Nix half")
    else:
      let top = createTempDir("repro-bundle-modes-", "")
      defer:
        discard execCmdEx("chmod -R u+w " & quoteShell(top))
        removeDir(top)
      let (a, b, c, big) = addPayloadPaths(top)
      let bundle = top / "bundle"
      let honestDir = bundle / "x86_64-linux" / NixHalfDir / "h"
      let h = packedHalf(@[a, b, c], honestDir, "h", a, b)
      let wide = widenedModesHalf(h, bundle, honestDir, "wide")
      let saved = umask(0)
      defer: discard umask(saved)
      # The library path.
      let root = top / "lib-root"
      restoreNixHalf(wide, bundle / "x86_64-linux" / NixHalfDir / "wide", root)
      check pathValid(root, a)
      check intactFile(storeLocationIn(root, a) / "lib" / "big.so", big)
      var bad: seq[string]
      for p in [a, b, c]: bad.add(nonCanonical(storeLocationIn(root, p)))
      checkpoint "modes the archive set: " & bad.join(", ")
      check bad.len == 0
      # The bootstrap path: restore.sh, which inherits the umask.
      let shRoot = top / "sh-root"
      # It exits non-zero afterwards: strict, and no `repro` to hand to.
      let (_, log) = runRestoreSh(top, wide, shRoot, bundle)
      check "nix half restored" in log
      check pathValid(shRoot, a)
      var shBad: seq[string]
      for p in [a, b, c]: shBad.add(nonCanonical(storeLocationIn(shRoot, p)))
      checkpoint "modes the archive set: " & shBad.join(", ")
      check shBad.len == 0
      # A hardened umask (a root setup script with 077) must not leave the
      # store unreadable to the users who run the shell, by either path.
      discard umask(0o077)
      let tightRoot = top / "tight-root"
      restoreNixHalf(h, honestDir, tightRoot)
      let tightShRoot = top / "tight-sh-root"
      let (_, tightLog) = runRestoreSh(top, h, tightShRoot, bundle)
      check "nix half restored" in tightLog
      var tight: seq[string]
      for p in [a, b, c]:
        tight.add(nonCanonical(storeLocationIn(tightRoot, p)))
        tight.add(nonCanonical(storeLocationIn(tightShRoot, p)))
      checkpoint "modes under umask 077: " & tight.join(", ")
      check tight.len == 0

suite "a sources half's modes are not the archive's":
  test "setuid and group- or world-write bits are dropped":
    if findExe("zstd").len == 0 or findExe("tar").len == 0:
      skip("tar and zstd are needed")
    else:
      let top = createTempDir("repro-bundle-src-modes-", "")
      defer: removeDir(top)
      let (h, dir) = craftedHalf(top, "modes", "ws", ["lib"], [],
        "mkdir -p ws/lib; cp f ws/lib/a; chmod 0755 ws/lib/a; " &
        "tar --format=posix --mode=6777 -cf archive.tar ws/lib/a; " &
        "tar --format=posix --no-recursion --mode=1777 -rf archive.tar ws/lib")
      let saved = umask(0)
      defer: discard umask(saved)
      let ws = top / "restore" / "ws"
      check refusal(h, dir, ws) == ""
      check readFile(ws / "lib" / "a") == "planted\n"
      let bad = badModes(ws / "lib")
      checkpoint "modes the archive set: " & bad.join(", ")
      check bad.len == 0
      check modeBits(ws / "lib" / "a") == 0o755

# ---------------------------------------------------------------------------
# Restore prerequisites for cloud environments (Workspace-Bundles.md §7.1 to
# §7.3, §7 step 3.2 and step 6): private sources, optimised stores, signed
# pointers, and restoring without root.
# Everything here is synthetic: a made-up token, a key made for the run, and
# HTTPS servers on loopback with a certificate `openssl` makes for them.
# ---------------------------------------------------------------------------

const SyntheticToken = "tok_SYNTHETIC.only-for-tests~0123456789+/="
  ## No service issues this; it only has to be recognisable in a grep.

const PrivateServer = """
import http.server, os, socketserver, ssl, sys, threading, urllib.parse
cert, key, logdir, root, token = sys.argv[1:6]
# The API host (127.0.0.1) answers only `Authorization: Bearer <token>`
# (any request when token is "-"). It serves the small files itself and
# redirects every part to the asset host (localhost, another host and port),
# which answers anyone. Both record each request with its Authorization.
#   /u/<rel>                                  root/u/<rel>
#   /api/repos/<o>/<r>/contents/<p>?ref=<ref> root/gh/<o>/<r>/<ref>/<p>
#   /api/repos/<o>/<r>/commits/latest         root/latest-sha
SMALL = (".json", ".sig", ".sh")
def log(name, line):
    with open(os.path.join(logdir, name), "a") as f:
        f.write(line + "\n")
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, code, body=b"", loc=None):
        self.send_response(code)
        if loc: self.send_header("Location", loc)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def file(self, path):
        try:
            with open(path, "rb") as f: data = f.read()
        except OSError:
            return self.send(404)
        self.send(200, data)
class Api(H):
    def do_GET(self):
        auth = self.headers.get("Authorization", "-")
        log("api-hits", "%s\t%s" % (self.path, auth))
        if token != "-" and auth != "Bearer " + token:
            return self.send(401)
        u = urllib.parse.urlsplit(self.path)
        to = "https://localhost:%d/asset/" % asset.server_address[1]
        if u.path.startswith("/u/"):
            rel = u.path[3:]
            if rel.endswith(SMALL):
                return self.file(os.path.join(root, "u", rel))
            return self.send(302, loc=to + "u/" + rel)
        if u.path.startswith("/api/repos/"):
            rest = u.path[len("/api/repos/"):].split("/", 3)
            if len(rest) >= 3 and rest[2] == "commits":
                return self.file(os.path.join(root, "latest-sha"))
            if len(rest) == 4 and rest[2] == "contents":
                ref = urllib.parse.parse_qs(u.query).get("ref", [""])[0]
                rel = "/".join([rest[0], rest[1], ref, rest[3]])
                if rest[3].endswith(SMALL):
                    return self.file(os.path.join(root, "gh", rel))
                return self.send(302, loc=to + "gh/" + urllib.parse.quote(rel))
        self.send(404)
class Asset(H):
    def do_GET(self):
        log("asset-hits", "%s\t%s" % (self.path,
            self.headers.get("Authorization", "-")))
        p = urllib.parse.unquote(urllib.parse.urlsplit(self.path).path)
        if p.startswith("/asset/"):
            return self.file(os.path.join(root, p[len("/asset/"):]))
        self.send(404)
class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
asset = Server(("127.0.0.1", 0), Asset)
asset.socket = ctx.wrap_socket(asset.socket, server_side=True)
api = Server(("127.0.0.1", 0), Api)
api.socket = ctx.wrap_socket(api.socket, server_side=True)
threading.Thread(target=asset.serve_forever, daemon=True).start()
print("READY %d %d" % (api.server_address[1], asset.server_address[1]), flush=True)
api.serve_forever()
"""

type PrivateFixture = object
  server: Process
  api: string      ## https://127.0.0.1:PORT, which wants the token
  asset: string    ## https://localhost:PORT, the redirect target
  caBundle: string
  logDir: string
  root: string     ## what the servers serve: <root>/u, <root>/gh

proc startPrivateFixture(top, token: string): PrivateFixture =
  ## Two https:// servers on loopback, as `PrivateServer` describes, with a
  ## certificate for both 127.0.0.1 and localhost.
  let openssl = findExe("openssl")
  let python = findExe("python3")
  doAssert openssl.len > 0 and python.len > 0,
    "openssl (in the dev shell) and python3 are needed"
  result.logDir = top / "private-log"
  result.root = top / "srv"
  createDir(result.logDir)
  createDir(result.root / "u")
  createDir(result.root / "gh")
  result.caBundle = top / "private-cert.pem"
  let key = top / "private-key.pem"
  discard sh(quoteShell(openssl) & " req -x509 -newkey rsa:2048 -nodes" &
    " -days 2 -subj /CN=localhost" &
    " -addext subjectAltName=DNS:localhost,IP:127.0.0.1" &
    " -keyout " & quoteShell(key) & " -out " & quoteShell(result.caBundle) &
    " 2>&1")
  writeFile(top / "private-server.py", PrivateServer)
  result.server = startProcess(python, args = ["-I", top /
    "private-server.py", result.caBundle, key, result.logDir, result.root,
    token], options = {poStdErrToStdOut})
  var ready = ""
  try: ready = result.server.outputStream.readLine()
  except IOError: discard
  if not ready.startsWith("READY "):
    result.server.kill()
    discard result.server.waitForExit()
    # readall-ok: diagnostic from a server that left or was stopped
    let early = ready & result.server.outputStream.readAll()
    result.server.close()
    doAssert false, "private fixture did not start:\n" & early
  let ports = ready["READY ".len .. ^1].split(' ')
  result.api = "https://127.0.0.1:" & ports[0]
  result.asset = "https://localhost:" & ports[1]

proc stop(f: PrivateFixture) =
  f.server.kill()
  discard f.server.waitForExit()
  f.server.close()

proc requests(f: PrivateFixture; name: string): seq[tuple[path, auth: string]] =
  ## Every request `name` ("api-hits", "asset-hits") recorded, with the
  ## Authorization header it carried ("-" for none).
  let p = f.logDir / name
  if fileExists(p):
    for line in readFile(p).splitLines():
      let t = line.find('\t')
      if t > 0: result.add((line[0 ..< t], line[t + 1 .. ^1]))

proc clearRequests(f: PrivateFixture) =
  for n in ["api-hits", "asset-hits"]: removeFile(f.logDir / n)

template withEnv(pairs: openArray[(string, string)]; body: untyped) =
  ## `body` with each variable of `pairs` set ("" unsets it), and the
  ## caller's values put back after.
  block:
    var before: seq[(string, bool, string)]
    for (k, v) in pairs:
      before.add((k, existsEnv(k), getEnv(k)))
      if v.len > 0: putEnv(k, v) else: delEnv(k)
    try:
      body
    finally:
      for (k, had, v) in before:
        if had: putEnv(k, v) else: delEnv(k)

proc argvLoggingTools(top, log: string): string =
  ## Like `restoreScriptPath`, but each tool is a wrapper that appends its
  ## command line to `log` before running the real one: what any user of the
  ## machine could read in /proc while it runs.
  result = top / "argv-tools"
  createDir(result)
  let bash = findExe("bash")
  for tool in RestoreScriptTools:
    let exe = findExe(tool, followSymlinks = false)
    if exe.len == 0 or fileExists(result / tool): continue
    writeFile(result / tool, "#!" & bash & "\nprintf '%s\\n' \"" & tool &
      " $*\" >> " & quoteShell(log) & "\nexec " & quoteShell(exe) &
      " \"$@\"\n")
    setFilePermissions(result / tool, {fpUserRead, fpUserWrite, fpUserExec})

proc filesHolding(roots: openArray[string]; needle: string): seq[string] =
  ## Every regular file under `roots` (files or directories, links not
  ## followed) whose bytes contain `needle`.
  for r in roots:
    if fileExists(r) and not symlinkExists(r):
      if needle in readFile(r): result.add(r)
    elif dirExists(r):
      for p in walkDirRec(r, yieldFilter = {pcFile}):
        try:
          if needle in readFile(p): result.add(p)
        except IOError: discard

proc recordingRepro(tools, argsFile, tokenFile: string) =
  ## The `repro` restore.sh hands over to: it records its arguments, and
  ## the token on descriptor 3 when it is given `--token-fd=3`.
  writeFile(tools / "repro", "#!/bin/sh\nprintf '%s\\n' \"$@\" > " &
    quoteShell(argsFile) & "\ncase \" $* \" in *\" --token-fd=3 \"*) cat <&3 > " &
    quoteShell(tokenFile) & " ;; esac\n")
  setFilePermissions(tools / "repro", {fpUserRead, fpUserWrite, fpUserExec})

proc nixHalfBundle(top, bundle: string; envBody: string):
    tuple[h: NixHalf; latest: string; envPath: string] =
  ## A bundle of one Nix half at `bundle` (latest.json and restore.sh as
  ## `create` writes them), whose primary shell environment is a store path
  ## holding `envBody`.
  let tree = top / "nix-payload"
  createDir(tree)
  writeFile(tree / "env.sh", envBody)
  writeFile(tree / "lib.so", "lib\n")
  let a = nixStoreAdd(tree)
  let b = nixStoreAdd(tree / "env.sh")
  let system = hostSystem()
  let id = "0123456789abcdef0123456789abcdef"
  let partsDir = bundle / system / NixHalfDir / id
  let packed = packNixHalf(@[a, b], partsDir, 3, 128 * 1024)
  result.h = NixHalf(id: id, system: system,
    zstd: storePathOf(expandFilename(findExe("zstd"))), paths: @[a, b],
    unpackedBytes: packed.unpackedBytes,
    compressedBytes: packed.compressedBytes, parts: packed.parts,
    registration: packed.registration,
    shells: @[BundleShell(name: "t:default", input: a, env: b)],
    primary: "t:default")
  var nix = result.h.toJson
  nix["dir"] = %(system / NixHalfDir / id)
  result.latest = pretty(%*{"schema": BundleSchema, "name": "demo",
    "system": system, "workspace_dir": top / "ws", "halves": {"nix": nix}}) &
    "\n"
  result.envPath = b
  writeFile(bundle / system / LatestName, result.latest)
  writeFile(bundle / system / RestoreScriptName, renderRestoreScript(
    parseJson(result.latest), true, result.h, sha256Hex(result.latest)))

proc synthKey(top, name: string): tuple[priv, pub: string] =
  ## An ed25519 key made for this run.
  result.priv = top / name
  result.pub = top / (name & ".pub")
  discard sh("ssh-keygen -q -t ed25519 -N '' -C synthetic-" & name & " -f " &
    quoteShell(result.priv))

proc haveTools(tools: openArray[string]): bool =
  for t in tools:
    if findExe(t).len == 0: return false
  true

# --- U1 ---------------------------------------------------------------------
# Red-then-green, recorded in the commit: with `transfer.download`'s second
# transfer given the token's header as well, the asset host's log shows it
# and the first two cases fail; with restore.sh's `fetch` doing the same,
# the third does.

suite "a private source is read with a token sent only to its host":
  test "restore_from_a_private_source_with_a_token: an https:// source":
    if not haveTools(["git", "zstd", "curl", "openssl", "python3"]):
      skip("git, zstd, curl, openssl and python3 are needed")
    else:
      let top = createTempDir("repro-bundle-private-", "")
      defer: removeDir(top)
      let f = startPrivateFixture(top, SyntheticToken)
      defer: f.stop()
      let ws = top / "ws"
      fixtureWorkspace(ws)
      discard createBundle(CreateOptions(workspaceRoot: ws, selector: "demo",
        outDir: f.root / "u", sources: true, level: 1))
      let src = f.api & "/u/demo"
      withEnv([("CURL_CA_BUNDLE", f.caBundle), ("NO_PROXY", "127.0.0.1,localhost"),
               ("no_proxy", "127.0.0.1,localhost"), (TokenVariable, "")]):
        # Without the token: refused, naming the source and the need.
        var refused = ""
        try: discard restoreBundle(RestoreOptions(source: src,
          workspaceDir: top / "none" / "ws"))
        except BundleError as e: refused = e.msg
        checkpoint "without a token: " & refused
        check src in refused
        check "HTTP 401" in refused
        check "needs a token" in refused
        check not dirExists(top / "none")
        # With a token the source does not accept.
        refused = ""
        try: discard restoreBundle(RestoreOptions(source: src,
          workspaceDir: top / "wrong" / "ws", token: "not-the-token"))
        except BundleError as e: refused = e.msg
        check "refused the token" in refused
        check not dirExists(top / "wrong")
        # With it.
        f.clearRequests()
        let r = restoreBundle(RestoreOptions(source: src,
          workspaceDir: top / "ok" / "ws", token: SyntheticToken))
        check r.restored == @["sources"]
        check readFile(top / "ok" / "ws" / "lib" / "src" / "lib.nim") ==
          "echo 1\n"
        let api = f.requests("api-hits")
        let asset = f.requests("asset-hits")
        checkpoint "api: " & $api
        checkpoint "asset: " & $asset
        check api.anyIt(it.path.endsWith("/" & LatestName))
        check api.allIt(it.auth == "Bearer " & SyntheticToken)
        # Positive control: the parts really were redirected, so the asset
        # host was asked, and never with the token.
        check asset.anyIt(it.path.startsWith("/asset/u/demo/sources/"))
        check asset.allIt(it.auth == "-")
      # And the token is read from a descriptor, or the environment, never
      # both, and never one with a character that could end a header.
      let tokenFile = top / "token.in"
      writeFile(tokenFile, SyntheticToken & "\n")
      let fh = open(tokenFile, fmRead)
      check bundleToken(fh.getFileHandle.int, "") == SyntheticToken
      fh.close()
      check bundleToken(-1, SyntheticToken) == SyntheticToken
      check bundleToken(-1, "") == ""
      let fh2 = open(tokenFile, fmRead)
      expect BundleError:
        discard bundleToken(fh2.getFileHandle.int, SyntheticToken)
      fh2.close()
      for bad in ["a\"b", "a b", "a\nb", "a\\b"]:
        expect BundleError:
          discard bundleToken(-1, bad)

  test "restore_from_a_private_source_with_a_token: a github: source":
    if not haveTools(["git", "zstd", "curl", "openssl", "python3"]):
      skip("git, zstd, curl, openssl and python3 are needed")
    else:
      let top = createTempDir("repro-bundle-private-gh-", "")
      defer: removeDir(top)
      let f = startPrivateFixture(top, SyntheticToken)
      defer: f.stop()
      let ws = top / "ws"
      fixtureWorkspace(ws)
      let outDir = top / "out"
      discard createBundle(CreateOptions(workspaceRoot: ws, selector: "demo",
        outDir: outDir, sources: true, level: 1))
      let remotes = top / "remotes"
      createDir(remotes / "acme")
      discard sh("git init -q --bare " & quoteShell(remotes / "acme" / "bundles"))
      withEnv([("REPRO_BUNDLE_GITHUB_REMOTE", "file://" & remotes)]):
        discard publishBundle(PublishOptions(bundleDir: outDir / "demo",
          target: "github:acme/bundles"))
      snapshotBranches(remotes / "acme" / "bundles", f.root / "gh",
        "acme/bundles")
      writeFile(f.root / "latest-sha", sh("git -C " &
        quoteShell(remotes / "acme" / "bundles") & " rev-parse latest"))
      # The git remote is unreachable and raw.githubusercontent.com is the
      # asset host, which answers only /asset/: with a token, neither may
      # be needed.
      withEnv([("CURL_CA_BUNDLE", f.caBundle), ("NO_PROXY", "127.0.0.1,localhost"),
               ("no_proxy", "127.0.0.1,localhost"), (TokenVariable, ""),
               ("REPRO_BUNDLE_GITHUB_REMOTE", "file://" & top / "nowhere"),
               ("REPRO_BUNDLE_GITHUB_RAW", f.asset & "/raw"),
               ("REPRO_BUNDLE_GITHUB_API", f.api & "/api")]):
        let r = restoreBundle(RestoreOptions(source: "github:acme/bundles/demo",
          workspaceDir: top / "fresh" / "ws", token: SyntheticToken))
        check r.restored == @["sources"]
        check readFile(top / "fresh" / "ws" / "lib" / "src" / "lib.nim") ==
          "echo 1\n"
        let api = f.requests("api-hits")
        let asset = f.requests("asset-hits")
        checkpoint "api: " & $api
        checkpoint "asset: " & $asset
        check api.anyIt(it.path == "/api/repos/acme/bundles/commits/latest")
        check api.anyIt(it.path.startsWith("/api/repos/acme/bundles/contents/demo/"))
        check api.allIt(it.auth == "Bearer " & SyntheticToken)
        check asset.anyIt(it.path.startsWith("/asset/gh/"))
        check asset.allIt(it.auth == "-")
        check not asset.anyIt(it.path.startsWith("/raw/"))

  test "restore_never_writes_the_token: restore.sh, its handoff and every command line":
    if not haveTools(["nix-store", "nix-hash", "zstd", "curl", "openssl",
        "python3", "flock"]):
      skip("nix-store, nix-hash, zstd, curl, openssl, python3 and flock are needed")
    else:
      let top = createTempDir("repro-bundle-private-sh-", "")
      defer:
        discard execCmdEx("chmod -R u+w " & quoteShell(top))
        removeDir(top)
      let f = startPrivateFixture(top, SyntheticToken)
      defer: f.stop()
      let bundle = f.root / "u" / "demo"
      let (_, latest, envPath) = nixHalfBundle(top, bundle,
        "export T_REPRO_PRIVATE=1\n")
      let system = hostSystem()
      let argvLog = top / "argv.log"
      let tools = argvLoggingTools(top, argvLog)
      let argsFile = top / "handoff.args"
      let tokenOut = top / "handoff.token"
      recordingRepro(tools, argsFile, tokenOut)
      let script = bundle / system / RestoreScriptName
      let src = f.api & "/u/demo"
      let base = "env -i PATH=" & quoteShell(tools) & " TMPDIR=" &
        quoteShell(top) & " REPRO_BUNDLE_STRICT=1 CURL_CA_BUNDLE=" &
        quoteShell(f.caBundle)
      # Without the token: refused, naming the source; nothing restored.
      let noRoot = top / "no-root"
      let noLog = top / "no.log"
      let (noOut, noCode) = execCmdEx(base & " REPRO_BUNDLE_LOG=" &
        quoteShell(noLog) & " REPRO_BUNDLE_NIX_ROOT=" & quoteShell(noRoot) &
        " bash " & quoteShell(script) & " " & quoteShell(src))
      checkpoint "without a token: exit " & $noCode & "\n" & noOut
      doAssert fileExists(noLog), noOut
      check noCode != 0
      check ("nix half download from " & src & " failed") in readFile(noLog)
      check "REPRO_BUNDLE_TOKEN or --token-fd" in readFile(noLog)
      check not pathValid(noRoot, envPath)
      # With the token in the environment, then on a descriptor.
      let tokenIn = top / "token.in"
      writeFile(tokenIn, SyntheticToken & "\n")
      var logs: seq[string]
      var roots: seq[string]
      for (label, how) in [("env", " REPRO_BUNDLE_TOKEN=" &
                              quoteShell(SyntheticToken) & " bash " &
                              quoteShell(script) & " " & quoteShell(src)),
                           ("fd", " bash " & quoteShell(script) & " " &
                              quoteShell(src) & " --token-fd=7 7<" &
                              quoteShell(tokenIn))]:
        f.clearRequests()
        removeFile(argsFile)
        removeFile(tokenOut)
        let root = top / ("root-" & label)
        let log = top / ("restore-" & label & ".log")
        let (output, code) = execCmdEx(base & " REPRO_BUNDLE_LOG=" &
          quoteShell(log) & " REPRO_BUNDLE_NIX_ROOT=" & quoteShell(root) & how)
        checkpoint label & ": exit " & $code & "\n" &
          (if fileExists(log): readFile(log) else: output)
        check code == 0
        check "nix half restored" in readFile(log)
        check pathValid(root, envPath)
        let args = readFile(argsFile).strip().splitLines()
        check "--token-fd=3" in args
        check not args.anyIt(SyntheticToken in it)
        check readFile(tokenOut) == SyntheticToken
        let api = f.requests("api-hits")
        let asset = f.requests("asset-hits")
        checkpoint "api: " & $api
        checkpoint "asset: " & $asset
        check api.allIt(it.auth == "Bearer " & SyntheticToken)
        check asset.anyIt(it.path.startsWith("/asset/u/demo/" & system & "/nix/"))
        check asset.allIt(it.auth == "-")
        logs.add(log)
        roots.add(root)
      # Both at once: refused before anything is fetched.
      let bothLog = top / "both.log"
      f.clearRequests()
      let (_, bothCode) = execCmdEx(base & " REPRO_BUNDLE_LOG=" &
        quoteShell(bothLog) & " REPRO_BUNDLE_NIX_ROOT=" &
        quoteShell(top / "both-root") & " REPRO_BUNDLE_TOKEN=" &
        quoteShell(SyntheticToken) & " bash " & quoteShell(script) & " " &
        quoteShell(src) & " --token-fd=7 7<" & quoteShell(tokenIn))
      check bothCode != 0
      check "refusing both REPRO_BUNDLE_TOKEN and --token-fd" in readFile(bothLog)
      check f.requests("api-hits").len == 0
      # The handoff, as the `repro` restore.sh ran would make it, through
      # the same argv-logging tools, activating into files of this test's.
      let opts0 = handoffOptions(readFile(argsFile).strip().splitLines())
      var opts = opts0
      opts.token = readFile(tokenOut)
      opts.activate = true
      opts.activationFile = top / "etc" / "zz-repro-bundle.sh"
      opts.bashrcFile = top / "etc" / "bash.bashrc"
      opts.workspaceDir = top / "ws"
      withEnv([("PATH", tools & ":" & getEnv("PATH")),
               ("CURL_CA_BUNDLE", f.caBundle), ("NO_PROXY", "127.0.0.1,localhost"),
               ("no_proxy", "127.0.0.1,localhost"), (TokenVariable, "")]):
        let r = restoreBundle(opts)
        check r.primaryEnv == envPath
      check sha256Hex(latest).len == 64
      # Nothing the restore wrote holds the token, and no command line did.
      let argv = readFile(argvLog)
      check "curl " in argv  # positive control: the wrappers really ran
      check SyntheticToken notin argv
      let holding = filesHolding(logs & roots & @[noLog, bothLog,
        top / "etc", top / "ws", argsFile], SyntheticToken)
      checkpoint "files holding the token: " & $holding
      check holding.len == 0

# --- U4 ---------------------------------------------------------------------
# Red-then-green, recorded in the commit: with `admit`'s `linksToSymlinks`
# ignored, or restore.sh's awk accepting only regular-file targets, the first
# case is refused by that entry point ("not an earlier regular-file member":
# every restore of a half made on an optimised store, before the fix). With
# a hard link to a
# symlink not counted as a symlink, the second case writes outside the
# store.

proc optimisedStore(top: string): tuple[root: string; paths: seq[string]] =
  ## Two store paths in a store of their own, under `<top>/src-root`, run
  ## through Nix's real store optimisation: identical symlinks (relative and
  ## absolute) and identical files within a path and across the two end up
  ## as one inode each.
  result.root = top / "src-root"
  let a = top / "opt-a"
  createDir(a / "lib")
  writeFile(a / "lib" / "libm.so.6.2.2", "mpfr\n")
  createSymlink("libm.so.6.2.2", a / "lib" / "libm.so")
  createSymlink("libm.so.6.2.2", a / "lib" / "libm.so.6")
  writeFile(a / "lib" / "same-1", "same\n")
  writeFile(a / "lib" / "same-2", "same\n")
  let b = top / "opt-b"
  createDir(b / "bin")
  createSymlink("libm.so.6.2.2", b / "bin" / "also")
  createSymlink("/nix/store/absolute-target", b / "bin" / "abs-1")
  createSymlink("/nix/store/absolute-target", b / "bin" / "abs-2")
  writeFile(b / "bin" / "same-3", "same\n")
  let opts = " --option min-free 0 --option auto-optimise-store false"
  for d in [a, b]:
    result.paths.add(sh("nix-store --store " & quoteShell(result.root) & opts &
      " --add " & quoteShell(d) & " 2>/dev/null").strip())
  discard sh("nix-store --store " & quoteShell(result.root) & opts &
    " --optimise 2>&1")

proc linkCount(path: string): int =
  var st: Stat
  doAssert lstat(path.cstring, st) == 0, path
  int(st.st_nlink)

proc relink(stream: string): seq[tuple[name, target: string]] =
  ## The hard-link members of the tar listing `stream`, by name and target.
  for line in stream.splitLines():
    if line.startsWith("h"):
      let q = line.find('"')
      let infix = line.find("\" link to \"")
      if q >= 0 and infix > q:
        result.add((line[q + 1 ..< infix], line[infix + 11 .. ^2]))

suite "a Nix half made on an optimised store restores":
  test "restore_of_an_optimised_store_nix_half: hard-linked symlinks, by both entry points":
    if not haveTools(["nix-store", "nix-hash", "zstd", "flock"]):
      skip("nix-store, nix-hash, zstd and flock are needed to restore a Nix half")
    else:
      let top = createTempDir("repro-bundle-optimised-", "")
      defer:
        discard execCmdEx("chmod -R u+w " & quoteShell(top))
        removeDir(top)
      let (src, paths) = optimisedStore(top)
      # Anti-vacuity: the store really holds a symlink with several names,
      # and the half's stream carries a hard link to a symlink member.
      let libso = src & paths[0] / "lib" / "libm.so"
      check symlinkExists(libso)
      check linkCount(libso) > 1
      let bundle = top / "bundle"
      let partsDir = bundle / "x86_64-linux" / NixHalfDir / "opt"
      let packed = packNixHalf(paths, partsDir, 3, 128 * 1024, root = src)
      var h = NixHalf(id: "opt", system: "x86_64-linux",
        zstd: storePathOf(expandFilename(findExe("zstd"))), paths: paths,
        unpackedBytes: packed.unpackedBytes,
        compressedBytes: packed.compressedBytes, parts: packed.parts,
        registration: packed.registration,
        shells: @[BundleShell(name: "t:default", input: paths[0],
          env: paths[1])])
      var cat = "cat"
      for p in h.parts: cat.add(" " & quoteShell(partsDir / p.file))
      let listing = sh(cat & " | zstd -q -dc --long=27 | LC_ALL=C tar -tvf -" &
        " --quoting-style=c --numeric-owner")
      var symlinkNames: seq[string]
      for line in listing.splitLines():
        if line.startsWith("l"):
          let q = line.find('"')
          symlinkNames.add(line[q + 1 ..< line.find("\" -> \"")])
      let toSymlinks = relink(listing).filterIt(it.target in symlinkNames)
      checkpoint listing
      check toSymlinks.len >= 2
      proc matchesSource(root: string): bool =
        result = true
        for p in paths:
          let want = sh("nix-store --store " & quoteShell(src) &
            " -q --hash " & p).strip()
          let got = sh("nix-store --store " & quoteShell(root) &
            " -q --hash " & p).strip()
          if want != got or sh("nix-hash --type sha256 --base32 " &
              quoteShell(root & p)).strip() != sh("nix-hash --type sha256 " &
              "--base32 " & quoteShell(src & p)).strip():
            echo "    ", p, " differs: ", want, " / ", got
            result = false
        if expandSymlink(root & paths[0] / "lib" / "libm.so.6") !=
            "libm.so.6.2.2": result = false
        if expandSymlink(root & paths[1] / "bin" / "abs-2") !=
            "/nix/store/absolute-target": result = false
      # `repro bundle restore`'s path, into a fresh host's store.
      let root = top / "fresh-root"
      restoreNixHalf(h, partsDir, root)
      check pathValid(root, paths[0])
      check pathValid(root, paths[1])
      check storeVerifies(root).ok
      check matchesSource(root)
      # restore.sh's.
      let shRoot = top / "sh-root"
      let (_, log) = runRestoreSh(top, h, shRoot, bundle)
      check "nix half restored" in log
      check "not an earlier regular-file" notin log
      check pathValid(shRoot, paths[1])
      check storeVerifies(shRoot).ok
      check matchesSource(shRoot)

  test "a hard link to a symlink is a symlink: nothing below it is written":
    if not haveTools(["nix-store", "nix-hash", "zstd", "flock", "python3"]):
      skip("nix-store, nix-hash, zstd, flock and python3 are needed")
    else:
      let top = createTempDir("repro-bundle-optimised-hostile-", "")
      defer:
        discard execCmdEx("chmod -R u+w " & quoteShell(top))
        removeDir(top)
      # Unit level: the rule, and that it is the Nix half's alone.
      var s = initMemberSet()
      check s.admit(TarMember(kind: 'l', name: "p/l", linkTarget: "/etc"),
        linksToSymlinks = true) == ""
      check s.admit(TarMember(kind: 'h', name: "p/h", linkTarget: "p/l"),
        linksToSymlinks = true) == ""
      check s.admit(TarMember(kind: '-', name: "p/h/passwd"),
        linksToSymlinks = true) == ""
      check "lies below the symlink member \"p/h\"" in s.finish()
      var t = initMemberSet()
      check t.admit(TarMember(kind: 'l', name: "p/l", linkTarget: "x")) == ""
      check "not an earlier regular-file member" in t.admit(TarMember(
        kind: 'h', name: "p/h", linkTarget: "p/l"))
      var u = initMemberSet()
      check u.admit(TarMember(kind: 'd', name: "p/d/"),
        linksToSymlinks = true) == ""
      check "regular-file or symlink" in u.admit(TarMember(kind: 'h',
        name: "p/h", linkTarget: "p/d"), linksToSymlinks = true)
      # Both entry points, against a stream a hostile host could serve: an
      # honest half, then a symlink out of the store, a hard link to it,
      # and a file below the hard link.
      let (a, b, c, _) = addPayloadPaths(top)
      let bundle = top / "bundle"
      let honestDir = bundle / "x86_64-linux" / NixHalfDir / "honest"
      let honest = packedHalf(@[a, b, c], honestDir, "honest", a, b)
      let outside = top / "outside"
      createDir(outside)
      let id = "hostile"
      let dir = bundle / "x86_64-linux" / NixHalfDir / id
      createDir(dir)
      let tarPath = top / "hostile.tar"
      var create = "tar --format=posix -C / -cf " & quoteShell(tarPath)
      for p in honest.paths: create.add(" " & quoteShell(p[1 .. ^1]))
      discard sh(create)
      writeFile(top / "append.py", "import io, sys, tarfile\n" &
        "path, base, outside = sys.argv[1:4]\n" &
        "with tarfile.open(path, 'a', format=tarfile.PAX_FORMAT) as t:\n" &
        "    l = tarfile.TarInfo(base + '/esc'); l.type = tarfile.SYMTYPE; l.linkname = outside; t.addfile(l)\n" &
        "    h = tarfile.TarInfo(base + '/esc2'); h.type = tarfile.LNKTYPE; h.linkname = base + '/esc'; t.addfile(h)\n" &
        "    f = tarfile.TarInfo(base + '/esc2/planted'); data = b'planted\\n'; f.size = len(data); t.addfile(f, io.BytesIO(data))\n")
      discard sh("python3 -I " & quoteShell(top / "append.py") & " " &
        quoteShell(tarPath) & " " & quoteShell(a[1 .. ^1]) & " " &
        quoteShell(outside))
      let (parts, total) = writeCompressedParts("cat " & quoteShell(tarPath) &
        " | zstd -q -c -3 --long=27", dir, 128 * 1024)
      copyFile(honestDir / honest.registration.file,
        dir / honest.registration.file)
      var hostile = honest
      hostile.id = id
      hostile.parts = parts
      hostile.compressedBytes = total
      var refused = ""
      try: restoreNixHalf(hostile, dir, top / "lib-root")
      except BundleError as e: refused = e.msg
      checkpoint "restoreNixHalf: " & refused
      check "lies below the symlink member" in refused
      let (code, log) = runRestoreSh(top, hostile, top / "sh-root", bundle)
      check code != 0
      check "lies below the symlink member" in log
      check not fileExists(outside / "planted")

# --- U6 and shellHook ---------------------------------------------------------
# Red-then-green, recorded in the commit: with activation's defaults back to
# /etc for every user, the first case fails writing /etc/profile.d (this test
# never runs as root); without the precheck, the second reports the failure
# only after the half was copied; without the `shellHook` line, the login
# shell lacks T_REPRO_HOOK.

suite "a user without root restores and activates":
  test "restore_and_activate_as_a_non_root_user: restore.sh --activate, then a login shell":
    if geteuid() == 0:
      skip("run as root: this case is about a user who cannot write /etc")
    elif not haveTools(["nix-store", "nix-hash", "zstd", "flock"]):
      skip("nix-store, nix-hash, zstd and flock are needed to restore a Nix half")
    else:
      let top = createTempDir("repro-bundle-nonroot-", "")
      defer:
        discard execCmdEx("chmod -R u+w " & quoteShell(top))
        removeDir(top)
      let bundle = top / "bundle"
      # The dev shell's environment, as `nix print-dev-env` captures one: it
      # assigns `shellHook` and never runs it.
      let (_, _, envPath) = nixHalfBundle(top, bundle,
        "unset shellHook\nexport T_REPRO_ENV=from-env\n" &
        "shellHook='export T_REPRO_HOOK=from-hook; echo noisy-hook'\n" &
        "export shellHook\n")
      let home = top / "home"
      createDir(home)
      writeFile(home / ".bashrc", "# the user's own\n")
      let tools = restoreScriptPath(top)
      let argsFile = top / "handoff.args"
      recordingRepro(tools, argsFile, top / "unused.token")
      let root = top / "root"
      let script = bundle / hostSystem() / RestoreScriptName
      # No REPRO_BUNDLE_LOG: /var/log is not this user's, so the log goes
      # to the user's state directory.
      let (output, code) = execCmdEx("env -i PATH=" & quoteShell(tools) &
        " HOME=" & quoteShell(home) & " TMPDIR=" & quoteShell(top) &
        " REPRO_BUNDLE_STRICT=1 REPRO_BUNDLE_NIX_ROOT=" & quoteShell(root) &
        " bash " & quoteShell(script) & " " & quoteShell(bundle) &
        " --activate")
      let log = home / ".local" / "state" / "repro-bundle.log"
      checkpoint "restore.sh exit " & $code & "\n" & output
      check code == 0
      check fileExists(log)
      check "nix half restored" in readFile(log)
      check pathValid(root, envPath)
      let opts = handoffOptions(readFile(argsFile).strip().splitLines())
      check opts.activate
      check opts.activationFile.len == 0
      let etcBefore = fileExists("/etc/profile.d/zz-repro-bundle.sh")
      var r: RestoreReport
      withEnv([("HOME", home), ("XDG_CONFIG_HOME", "")]):
        r = restoreBundle(opts)
      let activation = home / ".config" / "repro-bundle" / "activate.sh"
      check r.activationFile == activation
      check r.bashrcFile == home / ".bashrc"
      check r.profileFile == home / ".profile"
      check fileExists(activation)
      check "eval \"$shellHook\"" in readFile(activation)
      check readFile(home / ".bashrc").startsWith("# the user's own\n")
      check readFile(home / ".bashrc").count("# repro bundle activation: " &
        activation) == 1
      check readFile(home / ".profile").count("# repro bundle activation: " &
        activation) == 1
      check fileExists("/etc/profile.d/zz-repro-bundle.sh") == etcBefore
      # Again: nothing added twice.
      withEnv([("HOME", home), ("XDG_CONFIG_HOME", "")]):
        discard restoreBundle(opts)
      check readFile(home / ".profile").count("# repro bundle activation: " &
        activation) == 1
      # A new login shell of this user has the bundle's dev shell, the
      # hook's variables included, and the hook's output is not shown.
      let (shellOut, shellCode) = execCmdEx("env -i HOME=" & quoteShell(home) &
        " PATH=" & quoteShell(tools) & " bash -l -c " &
        quoteShell("echo \"env=$T_REPRO_ENV hook=$T_REPRO_HOOK\""))
      checkpoint shellOut
      check shellCode == 0
      check "env=from-env hook=from-hook" in shellOut
      check "noisy-hook" notin shellOut
      # A login profile of bash's own is used when there is one.
      let home2 = top / "home2"
      createDir(home2)
      writeFile(home2 / ".bash_profile", "# mine\n")
      withEnv([("HOME", home2), ("XDG_CONFIG_HOME", "")]):
        let r2 = restoreBundle(opts)
        check r2.profileFile == home2 / ".bash_profile"
      check not fileExists(home2 / ".profile")

  test "a store this user cannot write is reported before anything is downloaded":
    if geteuid() == 0:
      skip("run as root: root can write any store")
    elif not haveTools(["nix-store", "nix-hash", "zstd", "flock"]):
      skip("nix-store, nix-hash, zstd and flock are needed to restore a Nix half")
    else:
      let top = createTempDir("repro-bundle-nonroot-store-", "")
      defer:
        discard execCmdEx("chmod -R u+w " & quoteShell(top))
        removeDir(top)
      let bundle = top / "bundle"
      let (h, _, envPath) = nixHalfBundle(top, bundle, "export T=1\n")
      # A store owned by someone else: here a read-only directory.
      let locked = top / "locked"
      createDir(locked)
      setFilePermissions(locked, {fpUserRead, fpUserExec})
      let root = locked / "root"
      let script = bundle / hostSystem() / RestoreScriptName
      let log = top / "restore.log"
      let (_, code) = execCmdEx(restoreShEnv(top, root, log) & " bash " &
        quoteShell(script) & " " & quoteShell(bundle))
      let text = readFile(log)
      checkpoint text
      check code != 0
      check "nothing was downloaded" in text
      check "is not writable" in text
      check "to copy from" notin text  # the half was never staged
      var refused = ""
      try: discard restoreBundle(RestoreOptions(source: bundle,
        nixRoot: root, workspaceDir: top / "ws"))
      except BundleError as e: refused = e.msg
      checkpoint refused
      check "nothing was downloaded" in refused
      check "not writable" in refused
      check h.parts.len > 0
      check not pathValid(top / "never", envPath)

# --- U5 ---------------------------------------------------------------------
# Red-then-green, recorded in the commit: with `verifySignature` returning
# early, the altered latest.json restores; with the setup script's
# `verify_sig` made `true`, the altered restore.sh runs and plants its
# marker; with restore.sh's signer-keys block removed, its altered
# latest.json is found only at the handoff, after the Nix half was fetched.

suite "a signed pointer is verified before anything is fetched or run":
  test "restore_refuses_an_unsigned_or_altered_pointer: repro bundle restore":
    if not haveTools(["git", "zstd", "ssh-keygen"]):
      skip("git, zstd and ssh-keygen are needed")
    else:
      let top = createTempDir("repro-bundle-signed-", "")
      defer: removeDir(top)
      let ws = top / "ws"
      fixtureWorkspace(ws)
      let (priv, pub) = synthKey(top, "publisher")
      let (otherPriv, otherPub) = synthKey(top, "other")
      let created = createBundle(CreateOptions(workspaceRoot: ws,
        selector: "demo", outDir: top / "out", sources: true, level: 1,
        signKey: priv))
      check created.signatures.len == 2
      for sig in created.signatures: check fileExists(sig)
      let bundle = top / "out" / "demo"
      let latestPath = created.latestPath
      let honest = readFile(latestPath)
      proc attempt(label: string; keys = pub): string =
        try:
          discard restoreBundle(RestoreOptions(source: bundle,
            workspaceDir: top / label / "ws", signerKeys: keys))
        except BundleError as e:
          result = e.msg
      # Signed, verified, restored.
      check attempt("good") == ""
      check fileExists(top / "good" / "ws" / "lib" / "src" / "lib.nim")
      # Altered after signing.
      writeFile(latestPath, honest.replace("\"demo\"", "\"demo2\""))
      let altered = attempt("altered")
      checkpoint altered
      check "does not verify" in altered
      check not dirExists(top / "altered")
      writeFile(latestPath, honest)
      # Signed by a key that is not the publisher's.
      check "does not verify" in attempt("other-key", otherPub)
      check not dirExists(top / "other-key")
      # Signed in another namespace.
      let sigPath = latestPath & SignatureSuffix
      let goodSig = readFile(sigPath)
      discard sh("cp " & quoteShell(latestPath) & " " & quoteShell(top / "l.json") &
        " && ssh-keygen -q -Y sign -f " & quoteShell(priv) & " -n git " &
        quoteShell(top / "l.json"))
      writeFile(sigPath, readFile(top / "l.json.sig"))
      check "does not verify" in attempt("namespace")
      check not dirExists(top / "namespace")
      # No signature at all.
      removeFile(sigPath)
      check "carries no signature" in attempt("unsigned")
      check not dirExists(top / "unsigned")
      writeFile(sigPath, goodSig)
      check attempt("again") == ""
      # A keys file that is not one is refused, not read as "no keys".
      writeFile(top / "bad.keys", "not a key\n")
      check "expected an OpenSSH public key" in attempt("badkeys", top / "bad.keys")
      discard otherPriv

  test "restore_refuses_an_unsigned_or_altered_pointer: the setup script and restore.sh":
    if not haveTools(["nix-store", "nix-hash", "zstd", "flock", "curl",
        "openssl", "python3", "ssh-keygen"]):
      skip("nix-store, nix-hash, zstd, flock, curl, openssl, python3 and ssh-keygen are needed")
    else:
      let top = createTempDir("repro-bundle-signed-sh-", "")
      defer:
        discard execCmdEx("chmod -R u+w " & quoteShell(top))
        removeDir(top)
      let f = startPrivateFixture(top, "-")
      defer: f.stop()
      let system = hostSystem()
      let bundle = f.root / "u" / "demo"
      let (_, latest, envPath) = nixHalfBundle(top, bundle, "export T=1\n")
      let (priv, pub) = synthKey(top, "publisher")
      let (otherPriv, otherPub) = synthKey(top, "other")
      let latestPath = bundle / system / LatestName
      let scriptPath = bundle / system / RestoreScriptName
      signFile(priv, latestPath)
      signFile(priv, scriptPath)
      let honestScript = readFile(scriptPath)
      let honestScriptSig = readFile(scriptPath & SignatureSuffix)
      let src = f.api & "/u/demo"
      let tools = restoreScriptPath(top)
      let argsFile = top / "handoff.args"
      recordingRepro(tools, argsFile, top / "unused.token")
      let setup = top / "setup.sh"
      writeFile(setup, renderSetupScript(src,
        signerKeyLines(readFile(pub)), @["--activate"]))
      check execCmdEx("bash -n " & quoteShell(setup)).exitCode == 0
      proc runSetup(label: string): tuple[code: int; output: string] =
        f.clearRequests()
        removeFile(argsFile)
        let (output, code) = execCmdEx("env -i PATH=" & quoteShell(tools) &
          " TMPDIR=" & quoteShell(top) & " REPRO_BUNDLE_STRICT=1" &
          " REPRO_BUNDLE_LOG=" & quoteShell(top / (label & ".log")) &
          " REPRO_BUNDLE_NIX_ROOT=" & quoteShell(top / ("root-" & label)) &
          " CURL_CA_BUNDLE=" & quoteShell(f.caBundle) & " bash " &
          quoteShell(setup) & " 2>&1")
        result = (code, output & (if fileExists(top / (label & ".log")):
                                    readFile(top / (label & ".log")) else: ""))
        checkpoint label & ": exit " & $code & "\n" & result.output
      proc partsAsked(): bool =
        f.requests("api-hits").anyIt("/nix/" in it.path) or
          f.requests("asset-hits").len > 0
      # Signed and untouched: verified, run, restored, and the handoff is
      # told to verify latest.json as well.
      let good = runSetup("good")
      check good.code == 0
      check "latest.json is signed by the signer keys" in good.output
      check pathValid(top / "root-good", envPath)
      check readFile(argsFile).splitLines().anyIt(it.startsWith("--signer-keys="))
      # restore.sh altered after signing: never run, nothing fetched.
      let marker = top / "ran"
      writeFile(scriptPath, honestScript.replace("set -uo pipefail\n",
        "set -uo pipefail\ntouch " & quoteShell(marker) & "\n"))
      let altered = runSetup("altered")
      check altered.code != 0
      check "refusing restore.sh" in altered.output
      check not fileExists(marker)
      check not partsAsked()
      check not fileExists(argsFile)
      # Signed by another key.
      signFile(otherPriv, scriptPath)
      let other = runSetup("other")
      check other.code != 0
      check "refusing restore.sh" in other.output
      check not fileExists(marker)
      # No signature.
      writeFile(scriptPath, honestScript)
      removeFile(scriptPath & SignatureSuffix)
      let unsigned = runSetup("unsigned")
      check unsigned.code != 0
      check "refusing restore.sh" in unsigned.output
      check not partsAsked()
      writeFile(scriptPath & SignatureSuffix, honestScriptSig)
      # restore.sh verified, latest.json altered: refused by restore.sh
      # before the Nix half is fetched.
      writeFile(latestPath, latest.replace("\"demo\"", "\"demo2\""))
      let alteredLatest = runSetup("altered-latest")
      check alteredLatest.code != 0
      check "refusing latest.json" in alteredLatest.output
      check not partsAsked()
      check not pathValid(top / "root-altered-latest", envPath)
      writeFile(latestPath, latest)
      # The renderer refuses what it cannot make safe.
      expect ValueError:
        discard renderSetupScript(src, @[])
      expect ValueError:
        discard renderSetupScript("http://example.invalid/demo",
          signerKeyLines(readFile(pub)))
      expect ValueError:
        discard renderSetupScript("github:acme/bundles@abc/demo",
          signerKeyLines(readFile(pub)))
      discard otherPub
