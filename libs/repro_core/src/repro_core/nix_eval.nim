## The plan of a `nix-eval` edge: an expression file to the command that
## evaluates its derivation path, and the evidence that decides whether the
## result may be kept.
##
## Nix provisioning has two phases, so it is two edges. `nix-eval` takes a
## selector to a derivation path (`drvPath`); `nix-realise` takes that path to
## an output. This module is the first one's plan. It has exactly two modes.
##
## * **Mode 1, a pure locked flake** (`nemPureFlake`). A `flake.nix` and a
##   `flake.lock` beside the expression file make its directory a flake, and
##   the declarer thereby states that the flake's `packages.<system>.default`
##   is the package the file builds. Nix evaluates it in pure mode: it can
##   read only the flake's own tree (copied into the store and addressed by
##   NAR hash) and its locked inputs, and refuses `getEnv`, `currentSystem`
##   and paths outside the store itself. So the tree, the lock and the
##   evaluator are complete evidence, and the edge is cacheable. That
##   evidence is the recognized format `nix-pure-flake`
##   (`NixPureFlakeFormatName`), read back from the tree by
##   `nixPureFlakeTree` after every run.
## * **Mode 2, re-evaluate** (`nemReEvaluated`, the zero value). Anything
##   else: no flake, or a flake with no lock. Such an evaluation can read
##   anything, and no read set makes it cacheable, so the edge runs on every
##   build. Caching happens one edge later, keyed by the `drvPath`.
##
## Both modes run the host's Nix with the user's Nix configuration isolated
## (`NixEvalEnvironment`), and write the `drvPath` to the edge's one output
## with `nix eval --write-to`.
##
## Nix's own reads. Whatever the expression, Nix reads its configuration,
## its store database and daemon socket, its fetcher and evaluation caches,
## TLS roots and some kernel interfaces (`nixOwnReadRoots`). A monitored run
## of a mode-1 edge may read those and the store, and its tree. Any other read
## means the evaluation was not really pure, and `nixPureFlakeReadRefusal`
## refuses to keep the result.
##
## References: Nix's flake reference syntax, including `path:`
## (https://nix.dev/manual/nix/2.34/command-ref/new-cli/nix3-flake.html);
## `nix eval --write-to`
## (https://nix.dev/manual/nix/2.34/command-ref/new-cli/nix3-eval.html);
## the `pure-eval`, `allow-import-from-derivation`, `NIX_CONFIG` and
## `NIX_USER_CONF_FILES` settings
## (https://nix.dev/manual/nix/2.34/command-ref/conf-file.html).

import std/[algorithm, json, os, strutils, times]

when defined(posix):
  import std/posix

import ./nix_store_identity

const
  NixPureFlakeFormatName* = "nix-pure-flake"
    ## The recognized dependency format of a mode-1 `nix-eval` edge. It is
    ## declared complete: its reader derives the evidence from the flake tree
    ## on disk (`nixPureFlakeTree`), it is not a list a declarer writes.

  NixEvalEnvironment* = ["NIX_USER_CONF_FILES=", "NIX_CONFIG="]
    ## The environment entries both modes run with. A process edge's
    ## environment is layered over the inherited one, so a variable can only
    ## be overridden, not removed. An empty `NIX_USER_CONF_FILES` makes Nix
    ## read no user configuration file (it ignores
    ## `$XDG_CONFIG_HOME/nix/nix.conf`), and an empty `NIX_CONFIG` applies no
    ## settings, even when the parent process had set one. Measured with Nix
    ## 2.34.8: `nix config show max-jobs` read 9 from an
    ## `$XDG_CONFIG_HOME/nix/nix.conf`, and the host's own 32 under these
    ## two entries; it read 5 from `NIX_CONFIG='max-jobs = 5'`, and 32 when
    ## a child cleared it.

type
  NixEvalError* = object of CatchableError

  NixEvalMode* = enum
    nemReEvaluated
      ## Mode 2, the zero value: re-evaluated on every build.
    nemPureFlake
      ## Mode 1: a pure locked flake, cacheable on `nix-pure-flake`.

  NixEvalPlan* = object
    mode*: NixEvalMode
    expressionFile*: string
      ## Absolute.
    flakeDir*: string
      ## The flake directory, absolute; mode 1 only.
    installable*: string
      ## What mode 1 hands `nix eval`:
      ## `path:<flakeDir>#packages.<system>.default.drvPath`. Empty in mode 2.
    reason*: string
      ## Why the plan is mode 2, for diagnostics. Empty in mode 1.

  NixPureFlakeTree* = object
    files*: seq[string]
      ## Every non-directory entry under the flake directory, absolute and
      ## sorted. A symbolic link is listed as itself and never followed:
      ## Nix copies a `path:` flake's links as links.
    directories*: seq[string]
      ## The flake directory and every directory under it, absolute and
      ## sorted. Their membership is evidence, because a `path:` flake copies
      ## the whole directory, so a file added anywhere in it changes the
      ## flake.

proc nixHostSystem*(): string =
  ## The Nix system string of the host this process runs on.
  let cpu =
    when hostCPU == "amd64": "x86_64"
    elif hostCPU == "arm64": "aarch64"
    else: hostCPU
  let os =
    when defined(macosx): "darwin"
    else: hostOS
  cpu & "-" & os

proc nixFlakeInstallable*(flakeDir: string; system = nixHostSystem()): string =
  ## What a mode-1 edge hands `nix eval`: the flake's default package's
  ## derivation path, for `system`.
  "path:" & flakeDir & "#packages." & system & ".default.drvPath"

proc nixEvalPlan*(expressionFile: string;
                  system = nixHostSystem()): NixEvalPlan =
  ## The plan for evaluating `expressionFile`'s derivation path. A relative
  ## path is resolved against this process's working directory.
  ##
  ## Mode 1 needs the expression to be its directory's `default.nix`. That is
  ## the file a flake's default package is the counterpart of, as in the
  ## stdlib's layout. A `tool.nix` beside a project's root `flake.nix` names
  ## some other package than the flake's default, so it stays in mode 2.
  ##
  ## Nor is a flake that is a checkout's root (it holds `.git`) mode 1. A
  ## `path:` flake is its whole directory, so the tree would be the whole
  ## checkout, build products and caches included: its membership would
  ## change on every run, and every miss would copy the checkout into the
  ## store.
  result.expressionFile = normalizedPath(absolutePath(expressionFile))
  let dir = parentDir(result.expressionFile)
  let flake = dir / "flake.nix"
  let lock = dir / "flake.lock"
  if lastPathPart(result.expressionFile) != "default.nix":
    result.reason = result.expressionFile & " is not its directory's " &
      "default.nix, so a flake beside it does not stand for it, and it is " &
      "re-evaluated on every build"
    return
  if not fileExists(flake):
    result.reason = "no flake.nix beside " & result.expressionFile &
      ", so it is re-evaluated on every build"
    return
  if not fileExists(lock):
    result.reason = "the flake beside " & result.expressionFile &
      " has no flake.lock, so it is re-evaluated on every build"
    return
  if dirExists(dir / ".git") or fileExists(dir / ".git"):
    result.reason = "the flake beside " & result.expressionFile & " is a " &
      "checkout's root (it holds .git), so it is re-evaluated on every build"
    return
  result.mode = nemPureFlake
  result.flakeDir = dir
  result.installable = nixFlakeInstallable(dir, system)

const NixEvalPinnedOptions* = [
  "--option", "pure-eval", "true",
  "--option", "allow-import-from-derivation", "false",
  "--option", "accept-flake-config", "false",
  "--option", "allow-unsafe-native-code-during-evaluation", "false",
  "--option", "plugin-files", "",
  "--option", "eval-cache", "false"]
  ## Settings pinned on the command line, where they override the same
  ## settings in any configuration file. The last three are the helper's own
  ## pins (`tools/reprobuild-nix-daemon`): `accept-flake-config` would let a
  ## flake's `nixConfig` set `pure-eval = false`;
  ## `allow-unsafe-native-code-during-evaluation` gives `builtins.exec`; and
  ## `plugin-files` loads native code into the evaluator, so a plugin rebuilt
  ## behind an unchanged `nix.conf` could change the result. A flake's saved
  ## `nixConfig` answers (`trusted-settings.json` in Nix's data directory)
  ## apply even with `accept-flake-config` false, so the edge also points
  ## `NIX_DATA_HOME` at an empty directory. `eval-cache` is off because Nix's
  ## evaluation cache (`~/.cache/nix/eval-cache-*`) serves a flake's
  ## attributes by the flake's fingerprint, so whoever writes that cache could
  ## change the result without changing anything this edge binds.

proc nixEvalArgs*(plan: NixEvalPlan; outputPath: string): seq[string] =
  ## The arguments after `argv[0]` (the host's Nix) of the plan's edge. The
  ## edge's output must not exist when it runs: `--write-to` refuses an
  ## existing path. `--` ends the options, so the installable or the file is
  ## never read as one.
  case plan.mode
  of nemPureFlake:
    @["--extra-experimental-features", "nix-command flakes",
      "eval", "--write-to", outputPath] & @NixEvalPinnedOptions &
      @["--no-update-lock-file", "--", plan.installable]
  of nemReEvaluated:
    @["--extra-experimental-features", "nix-command",
      # Every pin but `pure-eval`, which a `--file` evaluation cannot take:
      # it reads its file from outside the store.
      "eval", "--write-to", outputPath] & @NixEvalPinnedOptions[3 .. ^1] &
      @["--file", plan.expressionFile, "drvPath"]

proc nixConfigFiles*(confDir: string): tuple[present, absent: seq[string]] =
  ## The system configuration files Nix reads from `confDir` (its
  ## `NIX_CONF_DIR`): `nix.conf`, and every file it names with `include` or
  ## `!include`, recursively, each resolved against the directory of the file
  ## that names it. `present` lists the files that exist, `absent` the ones
  ## that do not, so that both can be bound. A file is listed once.
  ## (https://nix.dev/manual/nix/2.34/command-ref/conf-file.html, "include"
  ## and "!include".)
  var pending = @[normalizedPath(absolutePath(confDir / "nix.conf"))]
  var seen: seq[string]
  while pending.len > 0:
    let file = pending.pop()
    if file in seen:
      continue
    seen.add(file)
    if not fileExists(file):
      result.absent.add(file)
      continue
    result.present.add(file)
    for raw in readFile(file).splitLines():
      let line = raw.split('#', 1)[0].strip()
      var rest = ""
      if line.startsWith("!include "):
        rest = line["!include ".len .. ^1].strip()
      elif line.startsWith("include "):
        rest = line["include ".len .. ^1].strip()
      if rest.len > 0:
        let target =
          if rest.isAbsolute: rest
          else: parentDir(file) / rest
        pending.add(normalizedPath(target))
  result.present.sort()
  result.absent.sort()

proc nixPureFlakeEvalArgv*(nix, flakeDir, outputPath: string;
                           system = nixHostSystem()): seq[string] =
  ## The exact argv of a mode-1 `nix-eval` edge. The engine compares an
  ## action's argv against this before it lets the action run unmonitored or
  ## accepts its `nix-pure-flake` evidence: the tree is complete evidence
  ## only because the process is Nix in pure mode on that tree.
  let plan = NixEvalPlan(mode: nemPureFlake, flakeDir: flakeDir,
    installable: nixFlakeInstallable(flakeDir, system))
  @[nix] & nixEvalArgs(plan, outputPath)

proc nixFlakeArchiveArgs*(flakeDir: string): seq[string] =
  ## The arguments after `argv[0]` of a mode-1 plan's fetch edge: copy the
  ## flake and every locked input into the store, and print where they are.
  ## The lock is never updated, so an input it does not lock is an error,
  ## not a fetch.
  @["--extra-experimental-features", "nix-command flakes",
    "flake", "archive", "--json", "--no-update-lock-file", "path:" & flakeDir]

proc nixFlakeArchiveInputs*(output: string): seq[string] =
  ## The store path of every locked input in `nix flake archive --json`'s
  ## `output`, nested inputs included, sorted and each listed once. The
  ## flake's own source (the top-level `path`) is not an input. Raises
  ## `NixEvalError` on output of any other shape.
  ##
  ## The shape is `{"path": P, "inputs": {NAME: {"path": P, "inputs":
  ## {...}}}}`.
  var root: JsonNode
  try:
    root = parseJson(output)
  except CatchableError as err:
    raise newException(NixEvalError,
      "nix flake archive printed no JSON (" & err.msg & ")")
  var found: seq[string]
  proc walk(node: JsonNode; where: string) =
    if node.kind != JObject:
      raise newException(NixEvalError,
        "nix flake archive: " & where & " is not an object")
    let inputs = node.getOrDefault("inputs")
    if inputs.isNil:
      return
    if inputs.kind != JObject:
      raise newException(NixEvalError,
        "nix flake archive: " & where & ".inputs is not an object")
    for name, input in inputs:
      let at = where & ".inputs." & name
      if input.kind != JObject:
        raise newException(NixEvalError,
          "nix flake archive: " & at & " is not an object")
      let path = input.getOrDefault("path")
      if path.isNil or path.kind != JString:
        raise newException(NixEvalError,
          "nix flake archive: " & at & " has no store path")
      if not path.getStr().startsWith(PortableNixStoreDir & "/"):
        raise newException(NixEvalError,
          "nix flake archive: " & at & "'s path is not in " &
          PortableNixStoreDir & ": " & path.getStr())
      found.add(path.getStr())
      walk(input, at)
  walk(root, "the result")
  found.sort()
  for path in found:
    if result.len == 0 or result[^1] != path:
      result.add(path)

proc nixOwnReadRoots*(cacheHome = getEnv("XDG_CACHE_HOME");
                      home = getHomeDir()): seq[string] =
  ## The paths Nix reads for itself on every evaluation, whatever the
  ## expression, sorted. Measured with `strace` on a pure evaluation of a
  ## stdlib flake (Nix 2.34.8):
  ##
  ## * the store (`/nix/store`), immutable;
  ## * its store database and daemon socket (`/nix/var/nix`);
  ## * its fetcher and evaluation caches (`<cache home>/nix`:
  ##   `fetcher-cache-v4.sqlite`, `eval-cache-v6/*.sqlite` and their `-wal`,
  ##   `-shm` and `-journal` siblings). Both are keyed by the locked flake's
  ##   NAR hash, so the result does not depend on them;
  ## * its system configuration (`/etc/nix/nix.conf`), which the edge
  ##   declares as an input by content;
  ## * TLS roots, the name-service switch and the time zone;
  ## * kernel interfaces (`/proc`, `/sys`) and the device files it opens
  ##   (`/dev/null`, `/dev/urandom`, `/dev/random`, and `/dev/kvm` for its
  ##   system-features probe). Not the rest of `/dev`: `/dev/shm` holds
  ##   other processes' files.
  ##
  ## `cacheHome` is `$XDG_CACHE_HOME`, and defaults to `<home>/.cache`, as
  ## Nix's own default does.
  let base =
    if cacheHome.len > 0: cacheHome
    else: home / ".cache"
  result = @["/nix/store", "/nix/var/nix", base / "nix",
    "/etc/nix/nix.conf", "/etc/ssl/certs", "/etc/nsswitch.conf",
    "/etc/localtime", "/proc", "/sys", "/dev/null", "/dev/urandom",
    "/dev/random", "/dev/kvm"]
  for item in result.mitems:
    item = normalizedPath(item)
  result.sort()
  var unique: seq[string]
  for item in result:
    if unique.len == 0 or unique[^1] != item:
      unique.add(item)
  result = unique

proc isAtOrUnder(path, root: string): bool =
  ## Whether `path` is `root` or below it, by whole components. Both are
  ## absolute and normalized.
  if path == root:
    return true
  let prefix = if root.endsWith('/'): root else: root & '/'
  path.startsWith(prefix)

proc nixPureFlakeTree*(flakeDir: string): NixPureFlakeTree =
  ## Read the evidence of a mode-1 edge from the flake tree on disk: every
  ## entry, without following links. Raises `NixEvalError` when the
  ## directory does not exist.
  let root = normalizedPath(absolutePath(flakeDir))
  if not dirExists(root):
    raise newException(NixEvalError,
      "nix-pure-flake: the flake directory does not exist: " & root)
  result.directories.add(root)
  var pending = @[root]
  while pending.len > 0:
    let dir = pending.pop()
    for kind, path in walkDir(dir, relative = false, checkDir = true):
      case kind
      of pcDir:
        result.directories.add(path)
        pending.add(path)
      of pcFile, pcLinkToFile, pcLinkToDir:
        result.files.add(path)
  result.files.sort()
  result.directories.sort()

proc nixPureFlakeTreeStamp*(flakeDir: string): string =
  ## What a pure evaluation can see of the flake tree besides its files'
  ## contents and names, as text for the edge's key:
  ##
  ## * `lastModified=<seconds>`: Nix gives a `path:` flake the latest mtime
  ##   of any node in its tree, the directories and the root included, as
  ##   `lastModified`, and an expression reads it as `self.lastModified`.
  ##   Measured with `nix flake metadata --json`, Nix 2.34.8: a directory
  ##   whose mtime was set later than every file's moved `lastModified` to it.
  ## * `executable <relative path>` for each regular file with an execute
  ##   bit, sorted: the NAR hash Nix gives the tree, and so the store path of
  ##   `self`, covers that bit.
  ##
  ## Links are not followed. Raises `NixEvalError` when the directory does
  ## not exist.
  let root = normalizedPath(absolutePath(flakeDir))
  if not dirExists(root):
    raise newException(NixEvalError,
      "nix-pure-flake: the flake directory does not exist: " & root)
  var latest = getLastModificationTime(root).toUnix()
  var executables: seq[string]
  var pending = @[root]
  while pending.len > 0:
    let dir = pending.pop()
    for kind, path in walkDir(dir, relative = false, checkDir = true):
      var mtime: int64
      if kind in {pcLinkToFile, pcLinkToDir}:
        # The link's own mtime, never its target's.
        when defined(posix):
          var st: Stat
          if lstat(path.cstring, st) != 0:
            raise newException(NixEvalError,
              "nix-pure-flake: cannot stat " & path)
          mtime = st.st_mtim.tv_sec.int64
        else:
          # Nix does not run on Windows natively; no mode 1 edge runs here.
          mtime = 0
      else:
        mtime = getLastModificationTime(path).toUnix()
      latest = max(latest, mtime)
      case kind
      of pcDir:
        pending.add(path)
      of pcFile:
        let perms = getFilePermissions(path)
        if perms * {fpUserExec, fpGroupExec, fpOthersExec} != {}:
          executables.add(relativePath(path, root))
      of pcLinkToFile, pcLinkToDir:
        discard
  executables.sort()
  result = "lastModified=" & $latest & "\n"
  for path in executables:
    result.add("executable " & path & "\n")

proc nixPureFlakeReadRefusal*(reads: openArray[string]; flakeDir: string;
                              ownReadRoots: openArray[string]): string =
  ## Why a monitored run of a mode-1 edge must not be kept, or "" when it
  ## may. Every read must be in the flake tree, or under one of Nix's own
  ## read roots (`nixOwnReadRoots`). A read anywhere else means the
  ## evaluation was not really pure. A relative read cannot be placed and
  ## is refused too.
  let tree = normalizedPath(absolutePath(flakeDir))
  for read in reads:
    if not read.isAbsolute:
      return "nix-pure-flake: the monitored evaluation read a path that " &
        "cannot be placed (it is relative): " & read & "; the result is " &
        "used for this build and no record is kept"
    let path = normalizedPath(read)
    if path.isAtOrUnder(tree):
      continue
    var own = false
    for root in ownReadRoots:
      if path.isAtOrUnder(root):
        own = true
        break
    if own:
      continue
    return "nix-pure-flake: the monitored evaluation read " & path &
      ", which is outside the flake tree " & tree & ", the Nix store and " &
      "Nix's own reads, so it was not a pure evaluation; the result is " &
      "used for this build and no record is kept"
  ""
