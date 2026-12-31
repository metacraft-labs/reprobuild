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
## Keyed by what Nix names. A pure locked flake's evaluation depends on its
## tree (contents, membership, `lastModified`, executable bits,
## `nixPureFlakeTreeStamp`), its lock, Nix and Nix's configuration, and on
## nothing else, because pure mode refuses every other read except a fetch
## whose hash is written in the tree. It runs with no network
## (`nixEvalIsolationPrefix`), so such a fetch either arrives through the
## daemon by that hash or fails. Measured: it runs as one process. Where a
## monitor is wired, only its process tree decides; a child process keeps no
## record. Whatever the expression, Nix also reads its configuration, its
## store database and daemon socket, its caches, TLS roots and some kernel
## interfaces (`nixOwnReadRoots`); those are kept out of a monitored record.
##
## References: Nix's flake reference syntax, including `path:`
## (https://nix.dev/manual/nix/2.34/command-ref/new-cli/nix3-flake.html);
## `nix eval --write-to`
## (https://nix.dev/manual/nix/2.34/command-ref/new-cli/nix3-eval.html);
## the `pure-eval`, `allow-import-from-derivation`, `NIX_CONFIG` and
## `NIX_USER_CONF_FILES` settings
## (https://nix.dev/manual/nix/2.34/command-ref/conf-file.html).

import std/[algorithm, json, options, os, osproc, strtabs, strutils, tables, times]

when defined(posix):
  import std/posix

import ./ambient_execution
import ./nix_store_identity
import ./process_streams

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

const NixSelectorEvalPinnedOptions* = [
  "--option", "pure-eval", "true",
  "--option", "accept-flake-config", "false",
  "--option", "allow-unsafe-native-code-during-evaluation", "false",
  "--option", "plugin-files", ""]
  ## The settings a selector's evaluation pins: exactly the Nix helper's own
  ## (`tools/reprobuild-nix-daemon`, `resolve_selector`), so a selector the
  ## helper evaluated evaluates the same way here. Unlike
  ## `NixEvalPinnedOptions` it neither forbids import-from-derivation (the
  ## helper never did, and a flake that needs it would stop resolving) nor
  ## turns off Nix's evaluation cache. That cache is keyed by the flake's
  ## locked fingerprint, which Nix computes after resolving the registry and
  ## fetching the flake, so a repointed registry or an edited flake is a
  ## different entry; it is what keeps an evaluation that runs on every build
  ## cheap.

const NixSelectorEvalExpr* =
  "d: { drvPath = d.drvPath; outputs = " &
    "if d.outputSpecified or false then [ d.outputName ] " &
    "else d.meta.outputsToInstall or [ \"out\" ]; }"
  ## Applied to the selector's value: its derivation path, and the outputs
  ## `nix build` would realise for it with no output specification. That is
  ## the one output an attribute such as `pkg.bin` names, else the package's
  ## `meta.outputsToInstall`, else `out`, as Nix's own "default outputs"
  ## (https://nix.dev/manual/nix/2.34/command-ref/new-cli/nix3-build.html,
  ## "Derivation output selection").

proc nixSelectorInstallable*(selector: string): string =
  ## `selector` without an output specification (`^out`, `^*`): the
  ## evaluation names the derivation, and the realisation chooses outputs.
  let hashAt = selector.find('#')
  let caretAt = selector.rfind('^')
  if caretAt > max(hashAt, 0): selector[0 ..< caretAt] else: selector

proc nixSelectorOutputsSpec*(selector: string): string =
  ## The output specification `selector` itself carries after its `^`
  ## (`*`, or a comma-separated list of output names), or "" for none.
  let hashAt = selector.find('#')
  let caretAt = selector.rfind('^')
  if caretAt > max(hashAt, 0): selector[caretAt + 1 .. ^1] else: ""

proc isNixOutputsSpec*(spec: string): bool =
  ## Whether `spec` is an output specification a realisation may append
  ## after `^`: `*`, or output names (letters, digits, `-`, `_`) separated
  ## by commas. Nothing else reaches a request.
  if spec == "*":
    return true
  if spec.len == 0:
    return false
  for name in spec.split(','):
    if name.len == 0:
      return false
    for ch in name:
      if ch notin {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '-', '_'}:
        return false
  true

proc nixSelectorEvalArgs*(selector: string): seq[string] =
  ## The arguments after `argv[0]` (the host's Nix) that print, as JSON,
  ## `selector`'s derivation path and the outputs a realisation of it takes
  ## (`NixSelectorEvalExpr`), without building anything (`nix eval --apply`,
  ## https://nix.dev/manual/nix/2.34/command-ref/new-cli/nix3-eval.html).
  ## `--` ends the options, so the selector is never read as one.
  @["--extra-experimental-features", "nix-command flakes"] &
    @NixSelectorEvalPinnedOptions &
    @["eval", "--json", "--apply", NixSelectorEvalExpr, "--",
      nixSelectorInstallable(selector)]

proc nixSelectorEvalResult*(output: string):
    tuple[drvPath: string; outputs: seq[string]] =
  ## The result of `nixSelectorEvalArgs`'s command: the last line of
  ## `output` that parses as its JSON object: Nix's stdout, which the
  ## executor reads apart from its log. Raises `NixEvalError` when no line is a
  ## derivation path with a non-empty list of well-formed output names.
  for line in output.splitLines():
    let candidate = line.strip()
    if not candidate.startsWith("{"):
      continue
    try:
      let node = parseJson(candidate)
      let drv = node{"drvPath"}.getStr()
      var outputs: seq[string]
      for item in node{"outputs"}.getElems():
        outputs.add(item.getStr())
      if drv.startsWith("/nix/store/") and drv.endsWith(".drv") and
          outputs.len > 0 and isNixOutputsSpec(outputs.join(",")):
        result = (drvPath: drv, outputs: outputs)
    except CatchableError:
      discard
  if result.drvPath.len == 0:
    raise newException(NixEvalError,
      "the evaluation printed no derivation path and outputs: " &
      output.strip())

proc nixUserConfigFileList*(
    userConfFiles = (if existsEnv("NIX_USER_CONF_FILES"):
                       some(getEnv("NIX_USER_CONF_FILES")) else: none(string));
    configHome = getEnv("NIX_CONFIG_HOME");
    xdgConfigHome = getEnv("XDG_CONFIG_HOME");
    xdgConfigDirs = (if existsEnv("XDG_CONFIG_DIRS"):
                       some(getEnv("XDG_CONFIG_DIRS")) else: none(string));
    home = getHomeDir()): seq[string] =
  ## The user configuration files Nix reads, in its order, whether or not
  ## they exist: `$NIX_USER_CONF_FILES` split at `:` when it is set (empty:
  ## none); otherwise `nix.conf` in Nix's configuration home
  ## (`$NIX_CONFIG_HOME`, else `$XDG_CONFIG_HOME/nix`, else
  ## `<home>/.config/nix`), then `<dir>/nix/nix.conf` for each entry of
  ## `$XDG_CONFIG_DIRS` (`/etc/xdg` when unset). Nix 2.34's
  ## `nixUserConfFiles` (src/libstore/globals.cc) and `getConfigDirs`
  ## (src/libutil/users.cc, src/libutil/unix/xdg-dirs.cc). An empty
  ## variable other than `NIX_USER_CONF_FILES` counts as unset here; Nix
  ## would read a path relative to its working directory, which no edge
  ## runs Nix with.
  if userConfFiles.isSome:
    for item in userConfFiles.get.split(':'):
      if item.len > 0:
        result.add(item)
    return
  let base =
    if configHome.len > 0: configHome
    elif xdgConfigHome.len > 0: xdgConfigHome / "nix"
    else: home / ".config" / "nix"
  result.add(base / "nix.conf")
  let dirs =
    if xdgConfigDirs.isSome: xdgConfigDirs.get
    else: "/etc/xdg"
  for dir in dirs.split(':'):
    if dir.len > 0:
      result.add(dir / "nix" / "nix.conf")

proc nixUserConfigFiles*(list = nixUserConfigFileList()): seq[string] =
  ## The files of Nix's user configuration list (`nixUserConfigFileList`)
  ## that exist on this host, absolute and normalized, in Nix's order, each
  ## once. A realisation hands Nix exactly these as `NIX_USER_CONF_FILES`,
  ## so Nix reads no user file the key does not name
  ## (Edge-Derived-Identities.md §3.2, the amendment "configuration roots",
  ## items 4 and 10).
  for item in list:
    let path = normalizedPath(absolutePath(item))
    if path notin result and fileExists(path):
      result.add(path)

proc nixConfigFileClosure*(starts: openArray[string]):
    tuple[present, absent: seq[string]] =
  ## The configuration files Nix reads when it reads `starts`: each of
  ## them, and every file one names with `include` or `!include`,
  ## recursively, each resolved against the directory of the file that
  ## names it. `present` lists the files that exist and can be read,
  ## `absent` the ones that do not exist, so that both can be bound. A file
  ## is listed once. As Nix 2.34 parses it (`parseConfigFiles`,
  ## src/libutil/configuration.cc): a line is split at whitespace, an
  ## include line is its keyword and one path, and an included file that
  ## exists but cannot be read is skipped, as Nix skips it (it is in
  ## neither list: Nix read none of it).
  ## (https://nix.dev/manual/nix/2.34/command-ref/conf-file.html, "include"
  ## and "!include".)
  var pending: seq[string]
  for start in starts:
    pending.add(normalizedPath(absolutePath(start)))
  var seen: seq[string]
  while pending.len > 0:
    let file = pending.pop()
    if file in seen:
      continue
    seen.add(file)
    if not fileExists(file):
      result.absent.add(file)
      continue
    let text =
      try: readFile(file)
      except IOError, OSError: continue
    result.present.add(file)
    for raw in text.splitLines():
      let tokens = raw.split('#', 1)[0].splitWhitespace()
      var rest = ""
      if tokens.len == 2 and tokens[0] in ["include", "!include"]:
        rest = tokens[1]
      if rest.len > 0:
        let target =
          if rest.isAbsolute: rest
          else: parentDir(file) / rest
        pending.add(normalizedPath(target))
  result.present.sort()
  result.absent.sort()

proc nixConfigFiles*(confDir: string): tuple[present, absent: seq[string]] =
  ## The system configuration files Nix reads from `confDir` (its
  ## `NIX_CONF_DIR`): `nix.conf` and the files it includes
  ## (`nixConfigFileClosure`).
  nixConfigFileClosure([confDir / "nix.conf"])

const
  NixDenyNetworkProfile* =
    "(version 1)(allow default)(deny network-outbound (remote ip))" &
    "(deny network-inbound (local ip))"
    ## The macOS `sandbox-exec` profile a mode-1 evaluation runs under: every
    ## IP connection refused, unix sockets (the Nix daemon's) allowed.

proc nixEvalIsolationPrefix*(isolator: string): seq[string] =
  ## The argv a mode-1 evaluation is run behind, so that it has no network
  ## (Edge-Derived-Identities.md §5.3, the amendment "the `nix-eval` edge as
  ## built", item 7). On Linux, an empty network namespace: `unshare --net`,
  ## in a user namespace that maps the caller's own uid (`--map-current-user`)
  ## so no privilege is needed; the daemon's unix socket is still reachable,
  ## because it is a path, not a network address. On macOS, `sandbox-exec`
  ## with `NixDenyNetworkProfile`. Either way Nix is exec'd in the same
  ## process, so the evaluation is still that one process.
  ##
  ## Measured (Nix 2.34.8 on Linux; Nix 2.34.7 on macOS 26.5.2): a pure
  ## evaluation succeeds behind it, and a hash-locked remote fetch that no
  ## binary cache holds fails ("Could not connect"). A path the daemon can
  ## substitute by hash still arrives, through the daemon, which is outside
  ## the isolation; it is fixed by the hash written in the tree.
  when defined(macosx):
    @[isolator, "-p", NixDenyNetworkProfile]
  else:
    @[isolator, "--net", "--map-current-user", "--"]

proc nixBuiltinExecPrefix*(isolator: string): seq[string] =
  ## The argv a monitored built-in Nix edge (a mode-2 expression, a
  ## selector, the flake archive) runs Nix behind (Edge-Derived-Identities.md
  ## §5.3, the amendment "the built-in Nix edges, monitored", item 2). On
  ## Linux `unshare --map-current-user --`: a user namespace and NO network
  ## namespace, so these edges keep the network they fetch over, and Nix is
  ## EXEC'd in the isolator's process, so the monitor's capture names the
  ## `nix` image for the pid that draws entropy. Measured: two execs,
  ## `unshare` then `nix`, the daemon socket reached. Elsewhere nothing:
  ## Nix is the monitor's root process, the capture records no exec of it,
  ## and the process-tree rule keeps no record.
  when defined(linux):
    if isolator.len > 0: @[isolator, "--map-current-user", "--"]
    else: @[]
  else:
    @[]

const NixBuiltinLogFormatArgs* = ["--log-format", "internal-json"]
  ## What a monitored built-in Nix edge's Nix is told to log in: one JSON
  ## object per line of stderr, every activity included, so the executor
  ## reads the URL of each transfer Nix made (`actFileTransfer`) rather than
  ## guessing it from progress text. Edge-Derived-Identities.md §5.3, the
  ## amendment "the built-in Nix edges, monitored", item 4, the decision of
  ## 2026-12-08.

proc nixExpressionEvalArgv*(nix, expressionFile, outputPath,
                            isolator: string): seq[string] =
  ## The exact process argv of a mode-2 `nix-eval` edge
  ## (`nixBuiltinExecPrefix`, then the host's Nix evaluating the file).
  nixBuiltinExecPrefix(isolator) & @[nix] & @NixBuiltinLogFormatArgs &
    nixEvalArgs(NixEvalPlan(mode: nemReEvaluated,
      expressionFile: expressionFile), outputPath)

proc nixSelectorEvalArgv*(nix, selector, isolator: string): seq[string] =
  ## The exact process argv of a selector's `nix-eval` edge.
  nixBuiltinExecPrefix(isolator) & @[nix] & @NixBuiltinLogFormatArgs &
    nixSelectorEvalArgs(selector)

proc nixPureFlakeEvalArgv*(nix, flakeDir, outputPath, isolator: string;
                           system = nixHostSystem()): seq[string] =
  ## The exact argv of a mode-1 `nix-eval` edge: the isolation, then the host's
  ## Nix in pure mode on the flake. The engine compares an action's argv
  ## against this before it accepts the action's `nix-pure-flake` evidence or
  ## lets it run unmonitored: the tree is complete evidence only because the
  ## process is Nix in pure mode on that tree, with no network.
  let plan = NixEvalPlan(mode: nemPureFlake, flakeDir: flakeDir,
    installable: nixFlakeInstallable(flakeDir, system))
  nixEvalIsolationPrefix(isolator) & @[nix] & nixEvalArgs(plan, outputPath)

proc nixPureFlakeEvalNixRefusal*(nix, expressionFile: string): string =
  ## Why `nix` cannot run a mode-1 `nix-eval` edge, or "" when it can.
  ##
  ## The engine accepts that edge's tree as evidence only when the Nix it runs
  ## is an absolute path below the Nix store (`isNixPureFlakeEvalEdge`,
  ## Edge-Derived-Identities.md §5.3, the amendment "the `nix-eval` edge as
  ## built"). It judges that when it grades the run, after everything the
  ## edge depends on has been built, and an edge it refuses fails. The edge
  ## is therefore refused when it is planned, with the same rule: a Nix
  ## outside the store (a wrapper script such as a container image's
  ## `/usr/local/bin/nix`, or an installation that is not in the store) is
  ## not the program the edge's key and argv name, whatever it runs.
  ##
  ## Only the path is judged. The content of a script is not read to find the
  ## Nix it starts: what it runs is up to the script, at every run. Its first
  ## two bytes are read only to name it a script in the message.
  if nix.isAbsolute and nix.startsWith(PortableNixStoreDir & "/") and
      fileExists(nix):
    return ""
  let found =
    if getEnv("REPRO_FOREIGN_ENV_NIX") == nix: "REPRO_FOREIGN_ENV_NIX names"
    else: "The nix found on PATH, resolved through its links, is"
  var why =
    if not nix.isAbsolute: "it is not an absolute path"
    elif not nix.startsWith(PortableNixStoreDir & "/"):
      "it is not below " & PortableNixStoreDir
    else: "no such file exists"
  if nix.isAbsolute and not nix.startsWith(PortableNixStoreDir & "/"):
    try:
      var f: File
      if open(f, nix):
        defer: close(f)
        var head: array[2, char]
        if readChars(f, head) == 2 and head == ['#', '!']:
          why = "it is a script, not Nix itself, and is not below " &
            PortableNixStoreDir
    except IOError, OSError:
      discard
  "tool-resolution failed: " & expressionFile & " is a pure locked flake, " &
    "and its nix-eval edge must run the host's Nix by its " &
    PortableNixStoreDir & " path, which the edge declares as an input and " &
    "names in its argv. " & found & " " & nix & ", and " & why & ", so the " &
    "engine would refuse the edge it built, after the build had run " &
    "(Edge-Derived-Identities.md §5.3). Remedy: set REPRO_FOREIGN_ENV_NIX " &
    "to the resolved path below " & PortableNixStoreDir & " of the real Nix " &
    "client, the program a wrapper script starts (`readlink -f` of it; the " &
    "variable is used as given, not resolved through links, so a profile " &
    "link such as ~/.nix-profile/bin/nix is refused too), and keep any " &
    "setting the wrapper makes, such as NIX_REMOTE=daemon, in the " &
    "environment. A Nix installed outside the store, such as a " &
    "distribution's /usr/bin/nix, has no such path: install a Nix into the " &
    "store (`nix profile install nixpkgs#nix`, or the multi-user installer) " &
    "and name the resolved path of its bin/nix."

proc nixPureFlakeEvalArgvParts*(argv: openArray[string]):
    tuple[ok: bool; isolator, nix: string] =
  ## The isolator and the Nix an argv shaped like `nixPureFlakeEvalArgv`
  ## names, or `ok = false`. It only locates them; whether the whole argv is
  ## the edge's is answered by comparing it with `nixPureFlakeEvalArgv`.
  let prefix = nixEvalIsolationPrefix("")
  if argv.len <= prefix.len:
    return
  (ok: true, isolator: argv[0], nix: argv[prefix.len])

const NixNetInterfacesExpr* =
  "builtins.concatStringsSep \"\\n\" (builtins.attrNames " &
  "(builtins.readDir \"/proc/self/net/dev_snmp6\"))"
  ## A Nix expression whose value is the network interfaces of the evaluating
  ## process's own network namespace, one per line: `/proc/self/net` is per
  ## namespace, and `dev_snmp6` holds one entry per interface. A directory
  ## listing, because `builtins.readFile` reads a `/proc` file as empty (it
  ## trusts the file's size, which is 0). Measured: `lo` alone behind
  ## `unshare --net`, the host's interfaces without it.

proc nixNetDevInterfaces*(listing: string): seq[string] =
  ## The interface names `NixNetInterfacesExpr` printed, sorted.
  for line in listing.splitLines():
    let name = line.strip()
    if name.len > 0:
      result.add(name)
  result.sort()

proc hostNixEvalIsolatorPath*(): string =
  ## Where the host's isolator is, without running it: `unshare` on PATH on
  ## Linux, resolved through links; `/usr/bin/sandbox-exec` on macOS; "" when
  ## there is none. `hostNixEvalIsolator` proves it works; the engine compares
  ## an edge's argv with this, so the two cannot name different tools.
  when defined(macosx):
    if fileExists("/usr/bin/sandbox-exec"): "/usr/bin/sandbox-exec" else: ""
  elif defined(linux):
    uncontrolledFindExe("unshare")
  else:
    ""

var builtinIsolatorProbes {.threadvar.}: Table[string, string]

proc hostNixBuiltinIsolator*(): string =
  ## The isolator a monitored built-in Nix edge runs Nix behind
  ## (`nixBuiltinExecPrefix`), proved by running it, or "" where it cannot
  ## run: unprivileged user namespaces disabled (a container's default
  ## seccomp profile, `kernel.unprivileged_userns_clone=0`, an AppArmor
  ## restriction), or an `unshare` without `--map-current-user`. There the
  ## edges run Nix directly: it still evaluates, and since no exec of it is
  ## recorded, the process-tree rule keeps no record. Asked once per isolator
  ## in a process. Linux only; "" elsewhere.
  when defined(linux):
    let isolator = hostNixEvalIsolatorPath()
    if isolator.len == 0:
      return ""
    if isolator notin builtinIsolatorProbes:
      var works = false
      try:
        var p = uncontrolledStartProcess(isolator,
          args = ["--map-current-user", "--", isolator, "--version"],
          options = {poStdErrToStdOut})
        discard drainStream(p.outputStream)
        works = p.waitForExit() == 0
        p.close()
      except CatchableError:
        works = false
      builtinIsolatorProbes[isolator] = if works: isolator else: ""
    builtinIsolatorProbes[isolator]
  else:
    ""

proc probeNixEvalIsolator(nix: string): tuple[executable, reason: string] =
  ## The probe `hostNixEvalIsolator` memoises; see there.
  let isolator = hostNixEvalIsolatorPath()
  if isolator.len == 0:
    return ("", "this host has no way to run the evaluation without a " &
      "network (unshare on Linux, sandbox-exec on macOS)")
  if nix.len == 0:
    return ("", "this host has no nix")
  # On Linux the probe also shows that the namespace really has no network:
  # Nix itself, behind the isolator, reads the interfaces the kernel gives
  # its process, and only the loopback may be there. An `unshare` that just
  # ran its command would show the host's. On macOS the profile is the
  # isolation; the probe shows Nix runs under it.
  let probe =
    when defined(linux):
      nixEvalIsolationPrefix(isolator) & @[nix,
        "--extra-experimental-features", "nix-command", "eval", "--raw",
        "--impure", "--option", "eval-cache", "false", "--expr",
        NixNetInterfacesExpr]
    else:
      nixEvalIsolationPrefix(isolator) & @[nix, "--version"]
  # With the edge's own isolation from the user's Nix configuration: a user
  # setting Nix cannot honour (a plugin that does not exist) must not make
  # the host look unable to isolate.
  let env = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    env[key] = value
  for entry in NixEvalEnvironment:
    let eq = entry.find('=')
    env[entry[0 ..< eq]] = entry[eq + 1 .. ^1]
  try:
    # Stdout alone is the listing. Nix's own warnings go to stderr, and an
    # isolated Nix warns exactly because it is isolated (measured with Nix
    # 2.34.7: "you don't have Internet access; disabling some
    # network-dependent features"), which, merged in, read as a second
    # interface and failed every probe that should have passed.
    var p = uncontrolledStartProcess(probe[0], args = probe[1 .. ^1],
      env = env, options = {})
    # Both at once, so that neither pipe can fill while the other is read.
    let (output, diagnostics) = drainStdoutAndStderr(p)
    let code = p.waitForExit()
    p.close()
    if code != 0:
      return ("", "running nix behind " & isolator & " failed (exit " &
        $code & "): " & (output & diagnostics).strip())
    when defined(linux):
      let interfaces = nixNetDevInterfaces(output)
      if interfaces != @["lo"]:
        return ("", "nix behind " & isolator & " still sees network " &
          "interfaces " & $interfaces & ", so the evaluation would not be " &
          "isolated" & (if diagnostics.strip().len > 0:
            " (nix said: " & diagnostics.strip() & ")" else: ""))
  except CatchableError as err:
    return ("", "running nix behind " & isolator & " failed: " & err.msg)
  (isolator, "")

var isolatorProbes {.threadvar.}: Table[string, tuple[executable,
  reason: string]]

proc hostNixEvalIsolator*(nix: string): tuple[executable, reason: string] =
  ## The host's isolator for a mode-1 evaluation, proved by running Nix
  ## behind it, or "" and why not. A host that cannot isolate the evaluation
  ## re-evaluates it on every build (mode 2), because its network could not
  ## be closed.
  ##
  ## On Linux the proof is that Nix, behind the isolator, sees only the
  ## loopback (`NixNetInterfacesExpr`). That reads `dev_snmp6`, which exists
  ## only where IPv6 is enabled; a host booted with IPv6 disabled fails the
  ## probe and re-evaluates every build, the safe direction.
  ##
  ## Asked once per isolator and Nix in a process: the probe is a whole
  ## `nix eval`, and graph construction asks it for every pure flake.
  ## Uncontrolled deliberately, like the Nix it isolates: the host's own
  ## tool.
  let key = hostNixEvalIsolatorPath() & "\0" & nix
  if key notin isolatorProbes:
    isolatorProbes[key] = probeNixEvalIsolator(nix)
  isolatorProbes[key]

proc nixFlakeArchiveArgs*(flakeDir: string): seq[string] =
  ## The arguments after `argv[0]` of a mode-1 plan's fetch edge: copy the
  ## flake and every locked input into the store, and print where they are.
  ## The lock is never updated, so an input it does not lock is an error,
  ## not a fetch.
  @["--extra-experimental-features", "nix-command flakes",
    "flake", "archive", "--json", "--no-update-lock-file", "path:" & flakeDir]

proc nixFlakeArchiveArgv*(nix, flakeDir, isolator: string): seq[string] =
  ## The exact process argv of a mode-1 plan's `nix-flake-archive` edge.
  nixBuiltinExecPrefix(isolator) & @[nix] & @NixBuiltinLogFormatArgs &
    nixFlakeArchiveArgs(flakeDir)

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


proc nixExpressionOwnReadRoots*(cacheHome: string): seq[string] =
  ## What a mode-2 expression's evaluation reads for itself and is not part
  ## of its record (Edge-Derived-Identities.md §5.3, the amendment "the
  ## built-in Nix edges, monitored", item 7): `nixOwnReadRoots`, except two.
  ##
  ## * The cache home is the edge's own scratch one (`cacheHome`), emptied
  ##   before every run, not the user's.
  ## * Of `/nix/var/nix` only the store's own state: its database, its daemon
  ##   socket, its temporary and garbage-collector roots. NOT its profiles:
  ##   `<nixpkgs>` through `NIX_PATH` resolves through the channels there
  ##   (measured: `/nix/var/nix/profiles/per-user/root/channels/nixpkgs`
  ##   read by an evaluation of the stdlib's `nixpkgs.nix`), so a channel
  ##   update must miss.
  ##
  ## Everything else an impure evaluation reads -- the expression, what it
  ## imports and reads, nixpkgs' user configuration and overlays
  ## (`~/.config/nixpkgs/`, `~/.nixpkgs/config.nix`), the variables it
  ## reads -- is evidence.
  result = @[cacheHome]
  for root in nixOwnReadRoots(cacheHome = cacheHome):
    if root == "/nix/var/nix":
      result.add(@["/nix/var/nix/db", "/nix/var/nix/daemon-socket",
        "/nix/var/nix/temproots", "/nix/var/nix/gcroots"])
    elif root != cacheHome / "nix":
      result.add(root)
  result.sort()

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

