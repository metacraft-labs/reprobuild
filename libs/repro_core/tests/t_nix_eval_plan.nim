## The `nix-eval` edge's plan: which of the two evaluation modes an
## expression file gets, the exact Nix command and environment of each, the
## `nix-pure-flake` evidence read back from the flake tree, and the
## fail-closed check over what a monitored run read.
##
## Edge-Derived-Identities.md §5.3: a pure locked flake is evaluated in pure
## mode with its lock and is cacheable on declared-complete evidence (mode
## 1); anything else is re-evaluated on every build (mode 2). The amendment
## "the `nix-eval` edge as built" fixes the detection rule, the command, the
## environment isolation, the tree evidence and the list of Nix's own reads
## that this test pins.
##
## MOCK POLICY -- NO MOCKS. Every case works on a real temporary directory.
## None needs Nix: the plan is computed from the filesystem, and the edge
## that runs Nix is covered by
## `tests/integration/t_stdlib_nix_flakes_evaluate_pure.nim`.

import std/[algorithm, os, sequtils, strutils, tempfiles, times, unittest]

import repro_core/nix_eval

proc writeTree(root: string; files: openArray[(string, string)]) =
  for (rel, text) in files:
    createDir(parentDir(root / rel))
    writeFile(root / rel, text)

suite "nix-eval plan":
  var root: string
  setup:
    root = createTempDir("repro-nix-eval-plan-", "")
  teardown:
    removeDir(root)

  test "a flake with a lock beside the expression file is mode 1":
    let dir = root / "pkg"
    writeTree(dir, [("default.nix", "{}"), ("flake.nix", "{}"),
      ("flake.lock", "{}")])
    let plan = nixEvalPlan(dir / "default.nix", system = "x86_64-linux")
    check plan.mode == nemPureFlake
    check plan.flakeDir == dir
    check plan.expressionFile == dir / "default.nix"
    check plan.installable ==
      "path:" & dir & "#packages.x86_64-linux.default.drvPath"
    check plan.reason == ""

  test "a relative expression file is made absolute":
    let dir = root / "pkg"
    writeTree(dir, [("default.nix", "{}"), ("flake.nix", "{}"),
      ("flake.lock", "{}")])
    let previous = getCurrentDir()
    setCurrentDir(root)
    defer: setCurrentDir(previous)
    let plan = nixEvalPlan("pkg/default.nix", system = "aarch64-darwin")
    check plan.mode == nemPureFlake
    check plan.flakeDir.isAbsolute
    check plan.expressionFile.isAbsolute
    check plan.installable.endsWith(
      "#packages.aarch64-darwin.default.drvPath")

  test "a flake with no lock is mode 2, and says why":
    let dir = root / "pkg"
    writeTree(dir, [("default.nix", "{}"), ("flake.nix", "{}")])
    let plan = nixEvalPlan(dir / "default.nix", system = "x86_64-linux")
    check plan.mode == nemReEvaluated
    check plan.installable == ""
    check "flake.lock" in plan.reason

  test "an expression file with no flake beside it is mode 2":
    let dir = root / "pkg"
    writeTree(dir, [("default.nix", "{}"), ("flake.lock", "{}")])
    let plan = nixEvalPlan(dir / "default.nix", system = "x86_64-linux")
    check plan.mode == nemReEvaluated
    check "flake.nix" in plan.reason

  test "a directory named flake.nix does not count as a flake":
    let dir = root / "pkg"
    writeTree(dir, [("default.nix", "{}"), ("flake.lock", "{}")])
    createDir(dir / "flake.nix")
    check nixEvalPlan(dir / "default.nix",
      system = "x86_64-linux").mode == nemReEvaluated

  test "the host system names a Nix system":
    check nixHostSystem() in ["x86_64-linux", "aarch64-linux",
      "x86_64-darwin", "aarch64-darwin"]

  test "mode 1 evaluates in pure mode, refuses IFD and never updates the lock":
    let dir = root / "pkg"
    writeTree(dir, [("default.nix", "{}"), ("flake.nix", "{}"),
      ("flake.lock", "{}")])
    let plan = nixEvalPlan(dir / "default.nix", system = "x86_64-linux")
    let args = nixEvalArgs(plan, root / "out.drv")
    check args == @["--extra-experimental-features", "nix-command flakes",
      "eval", "--write-to", root / "out.drv",
      "--option", "pure-eval", "true",
      "--option", "allow-import-from-derivation", "false",
      "--option", "accept-flake-config", "false",
      "--option", "allow-unsafe-native-code-during-evaluation", "false",
      "--option", "plugin-files", "",
      "--option", "eval-cache", "false",
      "--no-update-lock-file", "--",
      plan.installable]
    check "--impure" notin args
    check nixPureFlakeEvalArgv("/nix/store/x-nix/bin/nix", dir,
      root / "out.drv", system = "x86_64-linux") ==
      @["/nix/store/x-nix/bin/nix"] & args

  test "a flake at a checkout's root is mode 2":
    let dir = root / "repo"
    writeTree(dir, [("default.nix", "{}"), ("flake.nix", "{}"),
      ("flake.lock", "{}")])
    createDir(dir / ".git")
    let plan = nixEvalPlan(dir / "default.nix", system = "x86_64-linux")
    check plan.mode == nemReEvaluated
    check ".git" in plan.reason
    # A worktree's `.git` is a file.
    removeDir(dir / ".git")
    writeFile(dir / ".git", "gitdir: elsewhere\n")
    check nixEvalPlan(dir / "default.nix",
      system = "x86_64-linux").mode == nemReEvaluated

  test "a dot-dot spelling of the expression file is normalized":
    let dir = root / "pkg"
    writeTree(dir, [("default.nix", "{}"), ("flake.nix", "{}"),
      ("flake.lock", "{}")])
    let plan = nixEvalPlan(dir / "sub/../default.nix",
      system = "x86_64-linux")
    check plan.flakeDir == dir

  test "a flake beside an expression that is not default.nix is mode 2":
    let dir = root / "pkg"
    writeTree(dir, [("tool.nix", "{}"), ("flake.nix", "{}"),
      ("flake.lock", "{}")])
    let plan = nixEvalPlan(dir / "tool.nix", system = "x86_64-linux")
    check plan.mode == nemReEvaluated
    check "default.nix" in plan.reason

  test "mode 2 evaluates the file's drvPath":
    let dir = root / "pkg"
    writeTree(dir, [("default.nix", "{}")])
    let plan = nixEvalPlan(dir / "default.nix", system = "x86_64-linux")
    check nixEvalArgs(plan, root / "out.drv") == @[
      "--extra-experimental-features", "nix-command",
      "eval", "--write-to", root / "out.drv",
      "--option", "allow-import-from-derivation", "false",
      "--option", "accept-flake-config", "false",
      "--option", "allow-unsafe-native-code-during-evaluation", "false",
      "--option", "plugin-files", "",
      "--option", "eval-cache", "false",
      "--file", dir / "default.nix", "drvPath"]

  test "the system configuration and every file it includes are listed":
    let conf = root / "etc-nix"
    writeTree(conf, [
      ("nix.conf", "max-jobs = 2\ninclude extra.conf  # local\n" &
        "!include " & root / "abs.conf" & "\n!include missing.conf\n"),
      ("extra.conf", "include nested/deeper.conf\n"),
      ("nested/deeper.conf", "cores = 1\ninclude ../nix.conf\n")])
    writeFile(root / "abs.conf", "")
    let files = nixConfigFiles(conf)
    check files.present == @[root / "abs.conf", conf / "extra.conf",
      conf / "nested/deeper.conf", conf / "nix.conf"]
    check files.absent == @[conf / "missing.conf"]

  test "an absent nix.conf is listed as absent":
    let files = nixConfigFiles(root / "nowhere")
    check files.present.len == 0
    check files.absent == @[root / "nowhere/nix.conf"]

  test "both modes isolate the user's Nix configuration":
    check NixEvalEnvironment == ["NIX_USER_CONF_FILES=", "NIX_CONFIG="]

suite "nix flake archive":
  test "the archive edge never updates the lock":
    check nixFlakeArchiveArgs("/w/pkg") == @[
      "--extra-experimental-features", "nix-command flakes",
      "flake", "archive", "--json", "--no-update-lock-file", "path:/w/pkg"]

  test "every locked input's store path, nested ones too, sorted":
    # The shape `nix flake archive --json` printed with Nix 2.34.8.
    let json = """{"inputs":{"nixpkgs":{"inputs":{},"path":"/nix/store/98mad1s6hrryyflb6qf6hd4xyb8r7cy4-source"},"utils":{"inputs":{"systems":{"inputs":{},"path":"/nix/store/0aaa-source"}},"path":"/nix/store/1bbb-source"}},"path":"/nix/store/qxyha9vdrj36mkvf5j1bpr3pzbmp5s45-source"}"""
    check nixFlakeArchiveInputs(json) == @["/nix/store/0aaa-source",
      "/nix/store/1bbb-source",
      "/nix/store/98mad1s6hrryyflb6qf6hd4xyb8r7cy4-source"]

  test "the flake's own source is not an input":
    let json = """{"inputs":{},"path":"/nix/store/qxyh-source"}"""
    check nixFlakeArchiveInputs(json).len == 0

  test "an input shared by two paths is listed once":
    let json = """{"inputs":{"a":{"inputs":{"s":{"inputs":{},"path":"/nix/store/s-source"}},"path":"/nix/store/a-source"},"b":{"inputs":{"s":{"inputs":{},"path":"/nix/store/s-source"}},"path":"/nix/store/b-source"}},"path":"/nix/store/x-source"}"""
    check nixFlakeArchiveInputs(json) == @["/nix/store/a-source",
      "/nix/store/b-source", "/nix/store/s-source"]

  test "malformed output is refused":
    for bad in ["", "not json", "[]", """{"inputs":[]}""",
        """{"inputs":{"a":{"inputs":{}}}}""",
        """{"inputs":{"a":{"inputs":{},"path":"relative-source"}}}""",
        """{"inputs":{"a":{"inputs":{},"path":"/tmp/x-source"}}}""",
        """{"inputs":{"a":{"inputs":{},"path":7}}}"""]:
      expect NixEvalError:
        discard nixFlakeArchiveInputs(bad)

suite "nix-pure-flake tree evidence":
  var root: string
  setup:
    root = createTempDir("repro-nix-pure-flake-", "")
  teardown:
    removeDir(root)

  test "every file and every directory of the tree, sorted":
    let dir = root / "pkg"
    writeTree(dir, [("flake.nix", "a"), ("flake.lock", "b"),
      ("package.nix", "c"), ("sub/deep/x.json", "d"), (".hidden", "e")])
    createDir(dir / "empty")
    let tree = nixPureFlakeTree(dir)
    check tree.files == @[dir / ".hidden", dir / "flake.lock",
      dir / "flake.nix", dir / "package.nix", dir / "sub/deep/x.json"]
    check tree.directories == @[dir, dir / "empty", dir / "sub",
      dir / "sub/deep"]

  test "a symbolic link is a file of the tree and is not followed":
    let dir = root / "pkg"
    writeTree(dir, [("flake.nix", "a")])
    createDir(root / "outside")
    writeFile(root / "outside/secret", "s")
    createSymlink(root / "outside", dir / "link-to-dir")
    createSymlink(root / "outside/secret", dir / "link-to-file")
    let tree = nixPureFlakeTree(dir)
    check tree.files == @[dir / "flake.nix", dir / "link-to-dir",
      dir / "link-to-file"]
    check tree.directories == @[dir]
    check tree.files.allIt(not it.startsWith(root / "outside"))

  test "a missing flake directory is refused":
    expect NixEvalError:
      discard nixPureFlakeTree(root / "absent")

  test "the stamp is Nix's lastModified and the executable files":
    # Nix gives a `path:` flake `lastModified` = the latest mtime of any node
    # in its tree, directories included (measured with `nix flake metadata`,
    # Nix 2.34.8), and an expression reads it as `self.lastModified`. The
    # NAR hash Nix gives the tree also covers each file's executable bit.
    let dir = root / "pkg"
    writeTree(dir, [("flake.nix", "a"), ("sub/tool.sh", "b")])
    setLastModificationTime(dir / "flake.nix", fromUnix(1_700_000_000))
    setLastModificationTime(dir / "sub/tool.sh", fromUnix(1_700_000_100))
    setLastModificationTime(dir / "sub", fromUnix(1_700_000_050))
    setLastModificationTime(dir, fromUnix(1_700_000_010))
    check nixPureFlakeTreeStamp(dir) == "lastModified=1700000100\n"
    # A directory's mtime counts.
    setLastModificationTime(dir / "sub", fromUnix(1_700_000_200))
    check nixPureFlakeTreeStamp(dir) == "lastModified=1700000200\n"
    # An executable bit counts, by file.
    setFilePermissions(dir / "sub/tool.sh",
      getFilePermissions(dir / "sub/tool.sh") + {fpUserExec})
    setLastModificationTime(dir / "sub", fromUnix(1_700_000_200))
    check nixPureFlakeTreeStamp(dir) ==
      "lastModified=1700000200\nexecutable sub/tool.sh\n"

suite "nix-pure-flake read check":
  let flake = "/w/pkg"
  let own = nixOwnReadRoots(cacheHome = "/home/u/.cache")

  test "Nix's own reads are named, the caches under the cache home":
    for want in ["/nix/store", "/nix/var/nix", "/home/u/.cache/nix",
        "/etc/nix/nix.conf", "/etc/ssl/certs", "/etc/nsswitch.conf",
        "/etc/localtime", "/proc", "/sys", "/dev/null", "/dev/urandom",
        "/dev/random", "/dev/kvm"]:
      check want in own
    check "/dev" notin own
    check own == own.sorted
    check own.deduplicate.len == own.len

  test "the cache home defaults to ~/.cache":
    let defaulted = nixOwnReadRoots(cacheHome = "", home = "/home/v")
    check "/home/v/.cache/nix" in defaulted

  test "reads in the tree, the store and Nix's own list are accepted":
    check nixPureFlakeReadRefusal([
      "/w/pkg/flake.nix", "/w/pkg/sub/x.json",
      "/nix/store/abc-source/lib/default.nix",
      "/home/u/.cache/nix/eval-cache-v6/x.sqlite",
      "/home/u/.cache/nix/fetcher-cache-v4.sqlite-wal",
      "/nix/var/nix/db/db.sqlite", "/etc/nix/nix.conf",
      "/etc/ssl/certs/ca-certificates.crt", "/proc/self/maps",
      "/dev/urandom"], flake, own) == ""

  test "a read outside fails closed and names the path":
    let refusal = nixPureFlakeReadRefusal(["/w/pkg/flake.nix",
      "/w/other/secret.nix"], flake, own)
    check "/w/other/secret.nix" in refusal
    check "nix-pure-flake" in refusal

  test "a sibling sharing the tree's name prefix is outside":
    check nixPureFlakeReadRefusal(["/w/pkg-evil/x.nix"], flake, own) != ""
    check nixPureFlakeReadRefusal(["/nix/store-evil/x"], flake, own) != ""
    check nixPureFlakeReadRefusal(["/etc/nix/nix.conf.d/x"], flake,
      own) != ""

  test "a dot-dot spelling that leaves the tree is outside":
    check nixPureFlakeReadRefusal(["/w/pkg/../other/x.nix"], flake,
      own) != ""

  test "another process's shared memory is outside":
    check nixPureFlakeReadRefusal(["/dev/shm/other"], flake, own) != ""

  test "a user configuration file is outside":
    check nixPureFlakeReadRefusal(["/home/u/.config/nix/nix.conf"], flake,
      own) != ""
    check nixPureFlakeReadRefusal(["/home/u/.config/nixpkgs/config.nix"],
      flake, own) != ""

  test "a relative read cannot be judged and fails closed":
    check nixPureFlakeReadRefusal(["flake.nix"], flake, own) != ""
