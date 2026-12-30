## M5 "pin the provider-compile toolchain", rules 1 and 3, on the ENGINE's
## side: what a reprobuild started inside a project does with the pins that
## project's committed ``repro.lock`` makes.
##
## Reprobuild-specs Distribution-And-Packaging.milestones.org, M5:
##
##   1. With pins. A project's lock may pin both the reprobuild version and
##      the Nim compiler used to build its provider. Both are ordinary locked
##      packages, realized into the store like any other.
##   3. The bootstrap is always required, and its job is narrow. [...] Its
##      only job is to provision the project's pinned reprobuild (and
##      toolchain), then hand over to it. The bootstrap never evaluates a
##      recipe it is not pinned to.
##
## ``applyProjectPinsAtEntry`` runs from ``runThinApp`` BEFORE any dispatch,
## so the environment it hands over is the one the caller gave and no verb
## has read the recipe yet. In order:
##
##   * a tampered pin (either package) refuses, exit 70 -- the launcher's
##     rule, for the launcher's reason;
##   * the reprobuild pin is decided by ``repro_selfhost/handover``: run here
##     (no pin, version-equal, or this image IS the pinned one), refuse (the
##     loop guard), or hand over. A hand-over to a version the store does not
##     hold refuses, exit 70, naming ``repro self install``;
##   * a pinned provider Nim is realized into the store (resident prefix, or
##     the official archive the lock pins by URL and SHA-256, built from
##     source where that archive is the source one) and held by a pin root;
##   * a hand-over execs the pinned prefix's ``bin/repro`` with the caller's
##     argv unchanged and the environment edits ``handOverEnvironment``
##     documents (the compiler among them); an unasked ``dev-env export`` is
##     the exception, see below;
##   * when this image runs the project itself and the provider Nim is
##     pinned, ``REPRO_NIM_COMPILER`` is published so the provider compile
##     uses it.
##
## WHICH PROJECT. The one enclosing the WORKING DIRECTORY, exactly as the
## launcher decides it. A ``repro build <path>`` naming a project elsewhere
## is decided by the working directory's lock too; resolving the target path
## here would mean duplicating ``parseBuildTarget`` ahead of dispatch.
##
## COMMANDS NOBODY TYPED. Shell start-up files, hooks and prompts run some
## commands wherever the user goes (``unaskedCommandProject`` lists them).
## These take pins from a project the user has allowed, and from no other:
## applying a pin provisions what the lock names. The project is the one the
## command concerns, which for ``dev-env export`` is its ``--project-root``.
##
## The project is decided HERE, once, and a hand-over does not reopen the
## question:
##
##   * a command that reads no recipe (``shell hook``, ``dev-env deactivate``,
##     ``prompt``, ``completion``) is handed over only to a release known to
##     decide the project in the same way (``releaseDecidesByProject``).
##     Otherwise it goes on in this engine;
##   * ``dev-env export`` is always handed over, with the decided project as
##     its working directory. The paths it was given keep their meaning. When
##     that directory cannot be entered it stops with an error.
##
## Commands the user types are handed over unchanged.
##
## GIT HOOKS. Git runs ``repro hooks ...`` on a checkout, a merge, a commit and
## a push, with the lock of the branch that is checked out at that moment. A
## hook therefore uses a pinned compiler only when the store already holds it,
## in an allowed project too.
## Without it, a hook that can refuse refuses, the others do nothing, and the
## contract probe, which reads no recipe, answers from this image. Before a
## hook is handed over to a release that applies pins by itself and looks for
## the compiler elsewhere (``releaseLooksAtLockAddress``), the compiler must
## be there too.

import std/[os, osproc, strutils]
when not defined(windows):
  import std/posix

import repro_core
import repro_core/ambient_execution
import repro_core/recipe_compiler_requirement
import repro_core/remedy_words
import repro_core/source_root
import repro_elevation/broker
import repro_local_store
import repro_lock
import repro_selfhost
import repro_selfhost/handover
import repro_selfhost/install as selfinstall
import repro_tool_profiles
import repro_dev_env_engine/directory_trust
import ./cli_program
import ./dev_env_fast_path
import ./prompt_text

export handover

const
  SelfHostDebugEnvVar = "REPRO_SELFHOST_DEBUG"
  ExitExecFailed = 127
  LastReleaseDecidingByDirectory* = "0.2.38"
    ## A release with a higher number decides the project of an unasked
    ## command as this engine does. The number is all a lock says about the
    ## reprobuild it pins.
  FirstReleaseApplyingPins = "0.2.7"
    ## The first release that applies a project's pins by itself.
  PathVariables = ["HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME",
    "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_RUNTIME_DIR", "TMPDIR",
    "REPRO_STORE_ROOT", "REPROBUILD_STORE_ROOT", "REPRO_WORKSPACE_CONFIG",
    "REPROBUILD_USER_CONFIG", "REPROBUILD_SYSTEM_CONFIG",
    "REPROBUILD_PACKAGES_ROOT", "REPROBUILD_SOURCE_ROOT",
    "REPROBUILD_REPO_ROOT", "REPROBUILD_LIBS_DIR", "REPROBUILD_WORK_ROOT",
    "REPROBUILD_ACTION_CACHE_ROOT", "REPRO_STATS_DIR",
    "__REPRO_ACTIVE_MANIFEST"]
    ## Variables that name one file or directory and that an activation reads.

proc releaseNumbers(version: string): tuple[known: bool;
    numbers: (int, int, int)] =
  ## The numbers of a version written exactly as ``X.Y.Z``.
  let parts = version.split('.')
  if parts.len != 3:
    return
  for part in parts:
    if part.len notin 1 .. 9 or not part.allCharsInSet(Digits):
      return
  (true, (parseInt(parts[0]), parseInt(parts[1]), parseInt(parts[2])))

proc releaseDecidesByProject*(version: string): bool =
  ## Whether the release ``version`` is known to decide the project of an
  ## unasked command as this engine does. A version that is not three plain
  ## numbers is not known to.
  let release = releaseNumbers(version)
  release.known and
    releaseNumbers(LastReleaseDecidingByDirectory).numbers < release.numbers

proc releaseLooksAtLockAddress(version: string): bool =
  ## Whether the release ``version`` applies the compiler pin by itself and
  ## looks for the compiler at the address the lock records, not at the one
  ## that covers the archive. Releases before ``FirstReleaseApplyingPins``
  ## take the compiler they are handed. A version that is not three plain
  ## numbers counts as one that looks there.
  let release = releaseNumbers(version)
  not release.known or
    (release.numbers >= releaseNumbers(FirstReleaseApplyingPins).numbers and
      not releaseDecidesByProject(version))

proc selfHostDebug(): bool =
  let v = getEnv(SelfHostDebugEnvVar)
  v.len > 0 and v != "0"

proc note(msg: string) =
  ## ``REPRO_SELFHOST_DEBUG=1`` narration, on stderr, prefixed with the
  ## running version so a transcript says WHICH reprobuild decided.
  if selfHostDebug():
    try:
      stderr.writeLine("repro(" & versionString() & "): " & msg)
      stderr.flushFile()
    except IOError:
      discard

proc bootstrapNimVersion*(): string =
  ## The Nim version the running reprobuild can fetch by itself: the version
  ## component of ``bootstrapNimToolUse``'s package selector (``nim@2.2.10``),
  ## or "" when that route names no version (the Nix route on Linux, whose
  ## version is whatever the pinned nixpkgs carries).
  let selector = bootstrapNimToolUse().packageSelector
  let at = selector.rfind('@')
  if at > 0 and at + 1 < selector.len: selector[at + 1 .. ^1] else: ""

type ProviderNimPinError* = object of CatchableError

proc realizePinnedProviderNim*(storeRoot: string; pin: SelfPin): string =
  ## Put the Nim ``pin`` names into the store and return its executable.
  ##
  ## Resident: arithmetic and one ``fileExists``, like the reprobuild pin.
  ## Not resident, in order:
  ##
  ##   1. The archive the LOCK pins (``pin.archive``: URL + SHA-256, written
  ##      by ``repro lock refresh`` for the lock's platform). Realized through
  ##      the tool store's provisioning edges (``provisionPinnedNim``): a
  ##      binary archive is downloaded and verified against the pinned digest;
  ##      a source archive is verified the same way and then built with the
  ##      bootstrap C compiler. Any released Nim version, on every host.
  ##   2. A lock written before archive pins existed carries none. Its pin is
  ##      still realizable when it names the bootstrap's own Nim
  ##      (``bootstrapNimToolUse``), whose digest this reprobuild carries.
  ##
  ## The realized distribution is then installed at the pin's own prefix,
  ## whose address covers the archive's digest
  ## (hardlinked, so no second copy of the bytes), which is what makes the
  ## next resolution arithmetic again and lets ``repro store gc`` see it.
  ##
  ## Every other case, and every failure, RAISES ``ProviderNimPinError``
  ## naming what was being provisioned, from where, the failure and the
  ## remedy. Falling back to the bootstrap's default Nim would compile the
  ## provider with a compiler the lock does not name, which is the failure
  ## the pin exists to rule out.
  let pkg = providerNimPin()
  # Recipe compilation requires Nim 2.2.10 or newer (operator decision of
  # 2026-11-24), so a lock that pins an older release is refused before
  # anything is downloaded or built for it. Only a pin that reads as a
  # version below the floor is refused.
  let refusal = recipeCompilerRefusal(pin.version,
    pin.lockPath & " pins the provider compiler " & pkg.name)
  if refusal.len > 0:
    raise newException(ProviderNimPinError, refusal &
      " Re-pin it: `repro lock update " & pkg.name & "` (or the lock's " &
      "`" & pkg.name & "` pin) to " & RecipeCompilerMinimumVersion &
      " or newer.")
  let prefix = selfPrefixAbsolutePath(storeRoot, pin)
  let exe = pinnedExecutableIn(pkg, prefix)
  if fileExists(exe):
    return exe
  let installCmd = "repro self install --package=" & pkg.name &
    " --from=<nim-distribution-dir> --version=" & pin.version &
    " --platform=" & pin.platform & " --store-root=" & storeRoot &
    (if pin.archive.isPinned and pin.projectRoot.len > 0:
      " (run in " & pin.projectRoot & ")" else: "")
  let host = currentPlatformId()
  if pin.platform != host:
    raise newException(ProviderNimPinError,
      pin.lockPath & " pins the provider compiler " & pkg.name & " " &
      pin.version & " for platform \"" & pin.platform & "\", which is not " &
      "in the store at " & prefix & ", and this host is \"" & host &
      "\", so the archive the lock pins is not one this host can run. " &
      "Re-lock on this platform (`repro lock refresh`), or install that " &
      "distribution: " & installCmd)
  let toolStore = storeRoot / "tool-store"
  var tree = ""
  if pin.archive.isPinned:
    note("realizing the pinned provider compiler " & pkg.name & " " &
      pin.version & " from " & pin.archive.url & " (" & pin.archive.build &
      ", sha256 " & pin.archive.sha256 & ")")
    try:
      tree = provisionPinnedNim(toolStore, pin.version, pin.archive.url,
        pin.archive.sha256, pin.archive.archiveType, pin.archive.build).tree
    except CatchableError as err:
      raise newException(ProviderNimPinError,
        "could not provision the provider compiler " & pkg.name & " " &
        pin.version & " that " & pin.lockPath & " pins" &
        "\n  archive: " & pin.archive.url & " (" & pin.archive.build &
        ", sha256 " & pin.archive.sha256 & ", as the lock records it)" &
        "\n  tool store: " & toolStore &
        "\n  failure: " & err.msg.strip().replace("\n", "\n    ") &
        "\n  remedy: if the archive's digest no longer matches, the lock " &
        "and upstream disagree; re-run `repro lock refresh` and review the " &
        "new digest before committing it. To provide the compiler by hand " &
        "instead: " & installCmd)
  else:
    let routeVersion = bootstrapNimVersion()
    let useDef = bootstrapNimToolUse()
    if routeVersion != pin.version or useDef.tarballProvisioning.len == 0:
      raise newException(ProviderNimPinError,
        pin.lockPath & " pins the provider compiler " & pkg.name & " " &
        pin.version & ", which is not in the store at " & prefix & ", and " &
        "the lock records no archive for it (it was written before " &
        "`repro lock refresh` recorded one). Re-run `repro lock refresh` " &
        "to pin the official " & pkg.name & " " & pin.version & " archive " &
        "for " & pin.platform & ", or install it from a Nim distribution " &
        "directory: " & installCmd)
    note("realizing the pinned provider compiler " & pkg.name & " " &
      pin.version & " from this reprobuild's own pin, " &
      useDef.tarballProvisioning[0].url)
    try:
      let profile = resolveTarballTool(useDef, toolStore)
      bumpWindowsNimStack(profile.resolvedExecutablePath)
      tree = profile.selectedStorePath
    except CatchableError as err:
      raise newException(ProviderNimPinError,
        "could not realize the pinned provider compiler " & pkg.name & " " &
        pin.version & " (" & useDef.tarballProvisioning[0].url & ", sha256 " &
        useDef.tarballProvisioning[0].sha256 & ") into the tool store at " &
        toolStore & ": " & err.msg & ". Or install it from a Nim " &
        "distribution directory: " & installCmd)
  let installed =
    try:
      selfinstall.installPinnedImage(pkg, storeRoot, pin.version,
        pin.platform, tree, pin.archive)
    except CatchableError as err:
      raise newException(ProviderNimPinError,
        "the provider compiler " & pkg.name & " " & pin.version &
        " was realized at " & tree & " but could not be installed at " &
        prefix & ": " & err.msg)
  if not fileExists(installed.executablePath):
    raise newException(ProviderNimPinError,
      "installing the pinned provider compiler " & pkg.name & " " &
      pin.version & " reported success but left no " &
      installed.executablePath)
  installed.executablePath

proc holdPin(pkg: PinnedPackage; storeRoot: string; pin: SelfPin) =
  ## Best effort: a failure costs a gc root, not the invocation.
  try:
    if selfinstall.attachPinRoot(pkg, storeRoot, pin.projectRoot,
        selfPrefixId(pin)):
      note("held " & pinRootIdFor(pkg, pin.projectRoot) & " -> " &
        prefixIdHex(selfPrefixId(pin)))
  except CatchableError as err:
    note("could not attach the " & pkg.name & " pin root for " &
      pin.projectRoot & ": " & err.msg)

proc publishPinnedProviderNim*(nimExe: string) =
  ## Make ``nimExe`` the provider compiler for this process and its
  ## children. The pin WINS over an inherited ``REPRO_NIM_COMPILER``: the
  ## lock is the project's committed statement of which compiler reads its
  ## recipe, and an ambient variable that silently outranked it would be the
  ## "whatever compiler the invocation finds" the pin replaces. Overriding a
  ## DIFFERENT explicit value is said out loud, once.
  ##
  ## An inherited ``REPRO_INSTALLED_PREFIX_NIM`` is cleared: it says the
  ## provider compiler is the installed prefix's Nim, and with the pin
  ## published it is not, so a later ``uses: nim`` check would judge the
  ## recipe against the wrong release (N3: "A project pin still wins").
  let existing = getEnv(NimCompilerEnvVar)
  if existing.len > 0 and existing != nimExe:
    try:
      if not sameFile(existing, nimExe):
        stderr.writeLine("repro: warning: " & NimCompilerEnvVar & "=" &
          existing & " is overridden by the project's pinned provider " &
          "compiler " & nimExe)
    except OSError:
      stderr.writeLine("repro: warning: " & NimCompilerEnvVar & "=" &
        existing & " is overridden by the project's pinned provider " &
        "compiler " & nimExe)
  putEnv(NimCompilerEnvVar, nimExe)
  delEnv(InstalledPrefixNimEnvVar)

proc exemptFromPins(args: openArray[string]): bool =
  ## Verbs the bootstrap answers for ITSELF, in any project:
  ##
  ##   * ``self ...`` is the provisioning surface. The launcher calls
  ##     ``<bootstrap> self provision`` / ``self hold`` from inside the pinned
  ##     project; handing those over would ask the unprovisioned version to
  ##     provision itself.
  ##   * ``internal ...`` / ``__repro-*`` are self-spawns of an image that
  ##     has already decided; they inherit its decision (and its
  ##     ``REPRO_NIM_COMPILER``) and may run in any directory.
  ##   * the privileged broker is spawned by an elevation request, not by a
  ##     user in a project.
  ##   * ``allow`` and ``deny`` record whether the project may choose tools
  ##     at all, so none of its tools takes part.
  if args.len == 0:
    return false
  let verb = args[0]
  verb == "self" or verb == "internal" or verb.startsWith("__") or
    verb == BrokerModeFlag or verb in ["allow", "deny"]

proc isVerifyOnlyInvocation*(args: openArray[string]): bool =
  ## A verify-only pre-push. Such a run never
  ## switches to another build: no project pin, no ``REPROBUILD_REPRO``,
  ## ``REPRO_PUBLIC_CLI_PATH`` or ``REPRO_FULL_CLI`` choosing one
  ## (Unified-Locking-And-Hooks.md §18.2).
  ##
  ## For a ``hooks`` or ``check`` command line the words after the first
  ## ``--`` count too. The parser takes the word after an option that wants
  ## a value even when it is ``--`` (``--phase -- --verify-only=<path> ...
  ## -- <remote> <url>``), so stopping there could miss the word that
  ## selected verify-only; the run itself then refuses that command line.
  ## Any other command stops at the first ``--``: what follows is another
  ## program's argv (``repro run -- <tool> ...``), whose environment this
  ## must not change.
  var gate = false
  var pastSeparator = false
  for arg in args:
    if arg == "--" and not pastSeparator:
      if not gate: return false
      pastSeparator = true
    elif not pastSeparator and (arg == "hooks" or arg == "check"):
      gate = true
    elif arg == "--verify-only" or arg.startsWith("--verify-only="):
      return true
  false

proc pinOwnImageForVerifyOnly() =
  ## Every relaunch of a verify-only run is of this image: the selectors of
  ## another build are removed, and the public CLI is this image.
  for name in ["REPROBUILD_REPRO", "REPRO_FULL_CLI"]:
    delEnv(name)
  putEnv("REPRO_PUBLIC_CLI_PATH", getAppFilename())

proc needsProviderToolchain(args: openArray[string]): bool =
  ## Whether the invocation may compile a provider, so a non-resident pinned
  ## compiler is worth realizing now. ``--version``, the ``version`` and
  ## ``help`` commands, a help request and a completion request never do.
  ## Asked of the generated parser (without the environment, which none of
  ## those depends on); a command line it refuses is left to the dispatch
  ## to report, and counts as one that may.
  if args.len == 0:
    return false
  try:
    let conf = ReproCommandLine.load(args)
    # ``--version`` / ``-V`` are not the ``version`` command: the parser
    # reads them as the root's own flag and reports the root command
    # (``call``), which the dispatch answers by printing the version, or,
    # with no flag, by printing usage. Neither compiles a provider.
    conf.command notin {ReproCommandLineCommand.call,
      ReproCommandLineCommand.help, ReproCommandLineCommand.version}
  except CliHelpRequest:
    false
  except CatchableError:
    true

proc execHandOver(entryPoint: string; args: seq[string]): int =
  ## Replace this process with the pinned entry point (POSIX ``execv``), or
  ## spawn it attached to this process's streams and wait (Windows, which has
  ## no ``execv``: the C runtime's ``_execv`` returns immediately and orphans
  ## the child, so every waiting caller would see a premature exit 0).
  stdout.flushFile()
  stderr.flushFile()
  when defined(windows):
    try:
      var p = uncontrolledStartProcess(entryPoint, args = args,
        options = {poParentStreams})
      try:
        result = p.waitForExit()
      finally:
        p.close()
    except CatchableError as err:
      stderr.writeLine("repro: cannot start the pinned reprobuild " &
        entryPoint & ": " & err.msg)
      result = ExitExecFailed
  else:
    var argv = @[entryPoint]
    argv.add(args)
    var cargs = allocCStringArray(argv)
    discard execv(cstring(entryPoint), cargs)
    deallocCStringArray(cargs)
    stderr.writeLine("repro: cannot exec the pinned reprobuild " &
      entryPoint & ": " & $strerror(errno))
    result = ExitExecFailed

type PinEntryOutcome* = object
  handled*: bool
    ## True when the invocation is finished (handed over or refused) and
    ## ``exitCode`` is its result; false when this image runs it.
  exitCode*: int

proc refuse(code: int; msg: string): PinEntryOutcome =
  stderr.writeLine("repro: " & msg)
  PinEntryOutcome(handled: true, exitCode: code)

proc compilerResident(storeRoot: string; nim: SelfPin;
                      handOverTo: string): bool =
  ## Whether the store holds the compiler ``nim`` names, for this engine and,
  ## when ``handOverTo`` is a version, for the reprobuild that is handed the
  ## command.
  let pkg = providerNimPin()
  if not fileExists(pinnedExecutableIn(pkg,
      selfPrefixAbsolutePath(storeRoot, nim))):
    return false
  handOverTo.len == 0 or not releaseLooksAtLockAddress(handOverTo) or
    fileExists(pinnedExecutableIn(pkg, storeRoot / prefixRelativePathFor(
      storeRoot, pkg, nim.version, nim.storeHash)))

type GitHookCommand = enum
  ghcNone
    ## Not a command that git hooks run.
  ghcProbe
    ## The contract probe. It reads no recipe.
  ghcRefusing
    ## A hook whose failure stops git: ``pre-commit``, ``pre-push``.
  ghcBestEffort
    ## A hook that never stops git, or the push it starts in the background.

proc gitHookCommand(args: openArray[string]): GitHookCommand =
  ## What the managed git hooks run, in the forms their bodies have.
  if args.len < 2 or args[0] != "hooks":
    return ghcNone
  case args[1]
  of "protocol": ghcProbe
  of "cache-push": ghcBestEffort
  of "dispatch":
    # Any other name counts as refusing; the dispatch refuses unknown ones.
    if args.len > 2 and args[2] in ["post-commit", "post-merge",
        "post-checkout"]: ghcBestEffort
    else: ghcRefusing
  else: ghcNone

proc hookWithoutCompiler(hook: GitHookCommand; pin: SelfPin): PinEntryOutcome =
  ## The outcome of a git hook whose pinned compiler is not in the store.
  if hook == ghcProbe:
    return
  # The branch chose the version, the archive and, below the checkout, the
  # paths. The command holds none of them. It is one that only reads, and as
  # a typed command it applies the project's pins as every other one does: it
  # installs the compiler, also for an older pinned reprobuild, or says why it
  # cannot. It names this engine, because `repro` on PATH may be another one.
  proc shown(path: string): string = promptText(remedyProsePath(path))
  let source =
    if not pin.archive.isPinned: ""
    elif pin.archive.build == LockedArchiveSource:
      ", to be built from " & promptText(pin.archive.url)
    else: ", from " & promptText(pin.archive.url)
  let message = shown(pin.lockPath) & " pins the compiler " &
    providerNimPin().name & " " & promptText(pin.version) & source &
    ". It is not installed, and a git hook does not install it. If you " &
    "trust this lock, run `" & remedyPathWord(publicCliImagePath()) &
    " store list` in " & shown(pin.projectRoot) & "; that installs it first."
  if hook == ghcRefusing:
    return refuse(HandOverExitResolutionFailed, message)
  stderr.writeLine("repro hooks: nothing was done: " & message)
  PinEntryOutcome(handled: true, exitCode: 0)

proc applyProjectPinsAtEntry*(args: seq[string]): PinEntryOutcome =
  ## Rules 1 and 3 at the engine's entry. See the module header.
  let verifyOnly = isVerifyOnlyInvocation(args)
  if verifyOnly:
    pinOwnImageForVerifyOnly()
  if exemptFromPins(args):
    return
  let cwd =
    try: getCurrentDir()
    except OSError: ""
  let unasked = unaskedCommandProject(args, cwd)
  template allowed(root: string): bool =
    try: implicitActivationAllowed(root)
    except CatchableError as err:
      return refuse(HandOverExitResolutionFailed, "cannot check whether " &
        root & " is allowed: " & err.msg)
  if unasked.unasked and (unasked.projectRoot.len == 0 or
      not allowed(unasked.projectRoot)):
    note("no pins for this command: it concerns no allowed project")
    return
  # The directory the lock is looked up from. Of a project that was named
  # through a symlink, the directory itself: that is what a process working
  # in it sees.
  let startDir =
    if not unasked.unasked: cwd
    else:
      try: expandFilename(unasked.projectRoot)
      except OSError: unasked.projectRoot
  let projectRoot = findProjectRoot(startDir)
  if projectRoot.len == 0:
    return
  let pins = projectPinsFor(projectRoot)
  if pins.reprobuild.state notin {spsPinned, spsTampered} and
      pins.providerNim.state notin {spsPinned, spsTampered}:
    return
  if unasked.unasked and projectRoot != startDir and
      not allowed(projectRoot):
    # The lock lies above the allowed project, in a directory the user was
    # never asked about. Said aloud: the project runs without its pins.
    stderr.writeLine("repro: the versions pinned in " & pins.lockPath &
      " are not used, because " & projectRoot & " is not allowed. Run " &
      "`repro allow` there to use them.")
    return
  note("project=" & projectRoot & " reprobuild=" & $pins.reprobuild.state &
    " " & pins.reprobuild.version & " nim=" & $pins.providerNim.state & " " &
    pins.providerNim.version)
  if pins.providerNim.state == spsTampered:
    return refuse(HandOverExitResolutionFailed, pins.providerNim.detail)
  let storeRoot =
    try:
      let root = resolveStoreRoot()
      if root.isAbsolute: root else: absolutePath(root)
    except CatchableError as err:
      return refuse(HandOverExitResolutionFailed,
        "cannot resolve the store the project's pins live in: " & err.msg)

  var decision = decideHandOver(pins.reprobuild, storeRoot,
    getAppFilename(), versionString(), getEnv(ResolvedEnvVar))
  if verifyOnly:
    # §18.2: verify-only runs only the build it was started as. The project's
    # pin never selects another; the provider toolchain pin below still holds.
    decision = HandOverDecision(action: hoaRunHere,
      reason: "verify-only runs only its own build")
  note(decision.reason)
  if decision.action == hoaRefuse:
    return refuse(decision.exitCode, decision.reason)

  let pin = pins.reprobuild
  let hook = gitHookCommand(args)
  if hook != ghcNone and pins.providerNim.state == spsPinned and
      not compilerResident(storeRoot, pins.providerNim,
        if decision.action == hoaHandOver: pin.version else: ""):
    # Before the hand-over: an older pinned reprobuild would install it.
    note("a git hook does not install the pinned compiler")
    return hookWithoutCompiler(hook, pins.providerNim)
  if decision.action == hoaHandOver and unasked.unasked and
      not unasked.readsRecipe and not releaseDecidesByProject(pin.version):
    decision.action = hoaRunHere
    note("this command reads no recipe; it stays with this engine")
  if decision.action == hoaHandOver and not decision.resident:
    # The bootstrap's provisioning surface, run in-process. Its only local
    # route is an image tree someone offers; there is no remote substituter
    # into the prefix store yet (see `repro self provision`), so a pinned
    # version that is not resident is a refusal naming the install command.
    # Never a fallback to running the recipe here.
    return refuse(HandOverExitResolutionFailed,
      pin.lockPath & " pins " & SelfPackageName & " " & pin.version &
      " (store address " & pin.storeHash & "), which is not in the store " &
      "at " & decision.prefix & ". This reprobuild (" & versionString() &
      ") does not evaluate a recipe it is not pinned to. Install the pinned " &
      "version from a built tree holding bin/repro and bin/reprobuild: " &
      "repro self install --from=<dir> --version=" & pin.version &
      " --platform=" & pin.platform & " --store-root=" & storeRoot &
      ". To move the pin instead, change the recipe's uses: constraint, " &
      "delete the reprobuild entries from repro.lock and run `repro lock " &
      "refresh`.")
  # Then the toolchain: rule 3 has the bootstrap provision the pinned
  # reprobuild AND its toolchain before handing over, and the compiler is
  # the half every reprobuild honours through the environment. After the
  # residency refusal above, so a hand-over that cannot happen does not
  # first download a compiler.
  var nimExe = ""
  if pins.providerNim.state == spsPinned and needsProviderToolchain(args):
    try:
      nimExe = realizePinnedProviderNim(storeRoot, pins.providerNim)
    except CatchableError as err:
      return refuse(HandOverExitResolutionFailed, err.msg)
    holdPin(providerNimPin(), storeRoot, pins.providerNim)
    note("provider compiler " & nimExe)

  if decision.action == hoaRunHere:
    if nimExe.len > 0:
      publishPinnedProviderNim(nimExe)
    return

  # hoaHandOver.
  var handedArgs = args
  if unasked.readsRecipe:
    # From inside the decided project, so that the pinned engine cannot
    # decide on another one. ``PWD`` keeps naming the shell's directory: an
    # activation does not read it, and a rollback may restore it.
    try:
      handedArgs = exportArgsFrom(args, cwd)
      for name in PathVariables:
        let value = getEnv(name)
        if value.len > 0 and not value.isAbsolute:
          putEnv(name, absolutePath(value, cwd))
      setCurrentDir(unasked.projectRoot)
    except CatchableError as err:
      return refuse(HandOverExitResolutionFailed, "cannot enter " &
        unasked.projectRoot & " to activate it: " & err.msg)
  holdPin(reprobuildPin(), storeRoot, pin)
  applyEnvEdits(handOverEnvironment(decision, nimExe))
  note("exec " & decision.entryPoint & " (engine " & decision.engine & ")")
  PinEntryOutcome(handled: true,
    exitCode: execHandOver(decision.entryPoint, handedArgs))

type DaemonPinVerdict* = object
  decline*: bool
    ## The daemon must not host this build: the project pins a reprobuild
    ## this daemon is not. The client falls back to its engine, which hands
    ## over.
  message*: string
  providerNim*: string
    ## The pinned provider compiler to publish for the request, or "".

proc daemonPinVerdict*(workingDir: string): DaemonPinVerdict =
  ## Rule 3 for a DAEMON-HOSTED build. The thin client routes a quiet
  ## non-terminal ``repro build`` to whatever daemon is running without
  ## reading any lock (it links no lock reader, by design), so the daemon is
  ## the first reprobuild that can see the pin -- and it is a bootstrap like
  ## any other. It declines rather than evaluating a recipe it is not pinned
  ## to; the decline is ``unsupported`` with fallback allowed, so the client
  ## execs its engine and the engine's entry hands over.
  let projectRoot = findProjectRoot(workingDir)
  if projectRoot.len == 0:
    return
  let pins = projectPinsFor(projectRoot)
  if pins.reprobuild.state notin {spsPinned, spsTampered} and
      pins.providerNim.state notin {spsPinned, spsTampered}:
    return
  if pins.reprobuild.state == spsTampered or
      pins.providerNim.state == spsTampered:
    return DaemonPinVerdict(decline: true, message:
      "the project's committed lock has a tampered pin; the engine reports it")
  let storeRoot =
    try: resolveStoreRoot()
    except CatchableError as err:
      return DaemonPinVerdict(decline: true, message:
        "cannot resolve the store the project's pins live in: " & err.msg)
  let decision = decideHandOver(pins.reprobuild, storeRoot, getAppFilename(),
    versionString(), "")
  if decision.action != hoaRunHere:
    return DaemonPinVerdict(decline: true, message:
      "the project pins " & SelfPackageName & " " & pins.reprobuild.version &
      " and this daemon is " & versionString() &
      "; the build is handed to the pinned reprobuild")
  if pins.providerNim.state == spsPinned:
    try:
      result.providerNim = realizePinnedProviderNim(storeRoot,
        pins.providerNim)
    except CatchableError as err:
      return DaemonPinVerdict(decline: true, message: err.msg)
