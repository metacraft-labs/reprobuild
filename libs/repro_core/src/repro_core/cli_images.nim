## The names of reprobuild's two user-facing CLI images, and of the graph
## helper image the engine runs its own build-graph helpers with, in ONE
## place.
##
## There are two, and which one a user reaches matters:
##
##   * ``repro`` — the THIN daemon client (`apps/repro-client/repro_client.nim`).
##     What ends up on ``PATH``. It links only ``repro_daemon_core``, hands a
##     routable ``repro build`` to the already-running per-user daemon, and
##     ``execv``s the engine image for everything else.
##   * ``reprobuild`` — the FULL CLI (`apps/repro/repro.nim`): the build
##     engine, the DSL runtime, every verb, and the image the daemon itself is
##     spawned from.
##
## WHY THE FULL CLI IS CALLED ``reprobuild``. It is the name of the product.
## The owner's decision, and the reason is that this image IS reprobuild — the
## engine, the DSL runtime and every verb — so naming it anything else would
## coin a second term for a thing that already has one. ``repro`` is the short
## command you type; ``reprobuild`` is the thing you are running.
##
## THREE ALTERNATIVES WERE CONSIDERED AND REJECTED, and the reasons are kept
## because each is a live constraint rather than a matter of taste:
##
##   * ``repro-daemon`` — already a live name for a DIFFERENT thing: the
##     resident server process, in log lines (`"restarting outdated daemon"`,
##     `"repro-daemon endpoint accepts connections"`), in
##     `UserDaemonConfig.daemonExe`, and in ``companionFullCliPath``'s standing
##     refusal to adopt a companion image. One name covering both "the resident
##     server" and "the full CLI" is the exact shape that produced the
##     ``wrapProgram`` digest defect recorded in
##     `nix/pkgs/by-name/re/reprobuild/package.nix` — two things named alike
##     and one digest comparison between them.
##   * ``repro-full`` — a RETIRED name with live refusals still attached.
##     ``companionFullCliPath`` returns "" expressly so that "a stale
##     `repro-full` lingering on PATH is never adopted as a companion", and
##     `t_local_daemons_control_plane_m1.nim` asserts that refusal. Reusing it
##     would make an invariant and its own subject the same string.
##   * ``repro-cli`` — shares the ``repro-cl`` prefix with the thin client's
##     former name ``repro-client``, so the two are ambiguous under tab
##     completion and near-identical in a diff: again, two confusable names for
##     two different images.
##
## ``reprobuild`` has none of those problems. It collides with no binary
## (`reprobuild-nix-daemon` and `reprobuild-sandbox-launcher` are distinct
## names), it is not a lifecycle word that could be read as a server, and it
## shares no prefix with ``repro-client``.
##
## THE FILENAME IS NOT WHAT MAKES AN IMAGE THE ENGINE. ``runningImageIsReproCli``
## answers that from the image's own declaration (`runThinApp("repro")` as a
## literal in `apps/repro/repro.nim`), not from ``getAppFilename()`` — see the
## three defects catalogued there. These constants are for LOCATING an image on
## disk (a sibling probe, a packaging assertion, a bootstrap lookup), never for
## deciding what a running image is allowed to do.

import std/[os, strutils]
from ./paths import extendedPath
from ./source_root import declaredRunningImageSource, PublicCliPathEnvVar

const
  ReproThinClientName* = "repro"
    ## Basename of the thin daemon client — the command a user types.

  ReprobuildEngineName* = "reprobuild"
    ## Basename of the full CLI / build-engine image.

  ReproLegacyEngineName* = "repro"
    ## The engine's PRE-RENAME basename, kept as a name this repository still
    ## has to recognise rather than as an alias it produces.
    ##
    ## Two live layouts still put a full engine image at this name and must
    ## keep working:
    ##
    ##   * the bootstrap compiles (`tools/multi-distro-harness/bootstrap-*.sh`,
    ##     `tools/bootstrap-linux-smoke.sh`) run `nim c --out:<dir>/bin/repro
    ##     apps/repro/repro.nim` directly. There is no thin client in a
    ##     bootstrap tree, and there does not need to be: the engine alone is a
    ##     complete CLI.
    ##   * any install made before this rename.

const
  ReprobuildHelperName* = "reprobuild-helper"
    ## Basename of the GRAPH HELPER image (`apps/reprobuild-helper`): the
    ## image the build graph runs its own helper commands with
    ## (``internal compile-provider``, ``internal extract-interface``,
    ## ``internal compile-profile``, ``internal probe-profile-platforms``,
    ## ``internal dev-env-introspect``, ``internal render-dev-env-shell``,
    ## ``internal cmake-regenerate`` and their ``__repro-<role>`` spellings).
    ##
    ## WHY A THIRD IMAGE. Those helpers run INSIDE a monitored action, so
    ## everything their process does is evidence for the action. The engine
    ## links OpenSSL (``-d:ssl``, for its https cache paths), and on Windows
    ## the OpenSSL DLLs seed their stack-protector canary at load time
    ## through ``rand_s`` -> ``RtlGenRandom`` -> ``ProcessPrng``. Every
    ## engine process therefore reads entropy before ``main``, whatever verb
    ## it runs, and an action whose tree reads entropy is not published on
    ## its first run. The helper image is built from the same sources
    ## WITHOUT ``-d:ssl``, so it maps no OpenSSL and draws nothing at start,
    ## while the engine keeps TLS. The draw is removed, not waived.
    ##
    ## WHY THIS NAME. It is the engine's helper, so it carries the engine's
    ## name, and ``-helper`` says what it is for. It is not a lifecycle word
    ## (it serves no requests and stays up for nothing), and it shares the
    ## ``reprobuild-`` prefix only with images that are equally the engine's
    ## companions (``reprobuild-nix-daemon``, ``reprobuild-sandbox-launcher``).
    ##
    ## It always sits BESIDE the engine image, in every layout that ships
    ## one: ``build/bin``, a Nix package's ``bin``, a release archive's
    ## ``bin``, a self-installed prefix. See ``graphHelperImagePath``.

proc reprobuildEngineExeName*(): string =
  addFileExt(ReprobuildEngineName, ExeExt)

proc reproThinClientExeName*(): string =
  addFileExt(ReproThinClientName, ExeExt)

proc reproLegacyEngineExeName*(): string =
  addFileExt(ReproLegacyEngineName, ExeExt)

proc reprobuildHelperExeName*(): string =
  addFileExt(ReprobuildHelperName, ExeExt)

type
  GraphHelperImageMissingError* = object of IOError
    ## The graph helper image is not where it must be. Raised instead of
    ## running the helper commands in the engine: an engine process in the
    ## action's tree is exactly the start-up entropy draw the helper image
    ## exists to remove, so a silent fallback would bring the defect back
    ## without anyone seeing it.

proc engineCompanionDir*(engineImage: string): string =
  ## The directory that holds the images shipped beside ``engineImage``: the
  ## graph helper, the pre-built providers. That is ``parentDir(engineImage)``
  ## except for THIS process's own image when it runs a staged copy of
  ## another one, and "" when ``engineImage`` is "".
  ##
  ## The dev-mode user daemon is that case. It runs a copy of the engine
  ## staged as ``<daemon state>/dev-bin/<generation>/repro-daemon`` and
  ## declares the image it was staged from
  ## (``source_root.declareRunningImageSource``). Only the engine is copied,
  ## so the directory of the copy holds nothing else, and every lookup
  ## "beside the engine" from the daemon found nothing: a daemon-hosted build
  ## failed on ``<generation>/reprobuild-helper``
  ## (``tests/integration/t_daemon_parent_prewarm_e2e.nim`` measured it). The
  ## companions are resolved beside the DECLARED image instead, the same
  ## anchor its source root
  ## (``source_root.runningImagePrefixCandidates``) and its monitor shim
  ## (``repro_build_engine.monitorShimLibBesideImage``) use, so a
  ## daemon-hosted build runs the helper at the same path as a direct build
  ## of that image.
  ##
  ## "This process's own image" is any ``engineImage`` in the running
  ## image's directory, matched by spelling after normalisation (case-folded
  ## where the file system is case-insensitive): the generation directory is
  ## the daemon's private staging area, and every file in it stands for the
  ## staged copy.
  if engineImage.len == 0:
    return ""
  result = parentDir(engineImage)
  let declared = declaredRunningImageSource()
  if declared.len == 0:
    return
  let running =
    try: os.normalizedPath(parentDir(getAppFilename()))
    except CatchableError: ""
  # `cmpPaths`: case-insensitive where the host's file system is (Windows,
  # macOS), so a differently-cased spelling of the generation directory
  # still counts.
  if running.len > 0 and cmpPaths(os.normalizedPath(result), running) == 0:
    result = parentDir(declared)

proc graphHelperImagePath*(engineImage: string): string =
  ## Where the graph helper image of the engine at ``engineImage`` is: the
  ## file named ``reprobuildHelperExeName()`` in the same directory, or ""
  ## when ``engineImage`` is "". A name mapping only; whether the file
  ## exists is ``requireGraphHelperImage``'s question.
  ##
  ## ``engineImage`` is the path that re-enters the engine
  ## (``publicCliImagePath()``), which in every shipped layout is a file in
  ## the directory that holds the helper too: ``build/bin/reprobuild``, a Nix
  ## package's ``bin/.reprobuild-wrapped`` (makeWrapper's hidden image, in
  ## the same ``bin``), a portable Linux archive's ``bin/reprobuild``
  ## launcher, ``bin\reprobuild.exe`` in a Windows archive, or a test
  ## harness's renamed copy of the engine.
  ##
  ## A staged copy's helper is the one beside the image it stands in for
  ## (``engineCompanionDir``).
  if engineImage.len == 0:
    return ""
  engineCompanionDir(engineImage) / reprobuildHelperExeName()

proc requireGraphHelperImage*(engineImage: string; edge = ""): string =
  ## ``graphHelperImagePath(engineImage)``, or ``GraphHelperImageMissingError``
  ## naming the path it expected when the engine is there and its helper is
  ## not. ``edge`` names the action that needed it, for the message.
  ##
  ## Two states are left to the caller, as they were before the helper
  ## image existed: an ``engineImage`` of "" (the caller's "no engine
  ## image" state, which it reports itself) gives "", and an
  ## ``engineImage`` that names no file (a test's stand-in path, or an
  ## install with neither image) gives the mapped path, whose launch then
  ## fails naming it. Neither ever runs a helper command in the engine.
  result = graphHelperImagePath(engineImage)
  if result.len == 0:
    return
  if not fileExists(extendedPath(result)) and
      fileExists(extendedPath(engineImage)):
    raise newException(GraphHelperImageMissingError,
      (if edge.len > 0: "cannot schedule the " & edge & " edge: " else: "") &
      "the graph helper image " & result & " does not exist. The engine " &
      engineImage & " runs the build graph's helper commands with " &
      ReprobuildHelperName & ", which must be installed beside it (" &
      "`just build` / `scripts/build_apps.sh` build both, and every " &
      "package ships both). The helpers are not run in the engine instead: " &
      "the engine links OpenSSL, which reads entropy at start-up on " &
      "Windows and keeps the action from being cached.")

const
  MakeWrapperHiddenPrefix* = "."
  MakeWrapperHiddenSuffix* = "-wrapped"
    ## nixpkgs makeWrapper's name for the image a wrapper hides:
    ## ``wrapProgram <dir>/<name>`` moves the real image to
    ## ``<dir>/.<name>-wrapped`` and writes a shell script at ``<dir>/<name>``
    ## that exports the package's ``--set-default`` variables and then
    ## ``exec``s the hidden image (nixpkgs `setup-hooks/make-wrapper.sh`:
    ## ``hidden="$(dirname "$prog")/.$(basename "$prog")"-wrapped``).
    ## `nix/pkgs/by-name/re/reprobuild/package.nix` asserts the convention at
    ## build time, so a change in nixpkgs fails the package build.

proc makeWrapperPublicPath*(image: string): string =
  ## The wrapper script that makeWrapper put in front of ``image``:
  ## ``<dir>/<name>`` for ``<dir>/.<name>-wrapped``, or "" when ``image`` is
  ## not named as a hidden image. A name mapping only: whether that file
  ## exists, and whether it really wraps ``image``, is the caller's question.
  ##
  ## Use it where a path to this build is HANDED TO SOMETHING THAT WILL RUN IT
  ## LATER, outside this process's environment (a git hook body). Running the
  ## hidden image directly skips the wrapper's variables, among them
  ## ``REPROBUILD_SOURCE_ROOT``, and a recipe compile then has no reprobuild
  ## source tree of its own. Do NOT use it for a self-spawn: a child inherits
  ## the variables already, and the daemon digests the hidden image's own path
  ## (see package.nix, "Dependency-Attribution MAC-1").
  let name = extractFilename(image)
  if name.len <= MakeWrapperHiddenPrefix.len + MakeWrapperHiddenSuffix.len or
      not name.startsWith(MakeWrapperHiddenPrefix) or
      not name.endsWith(MakeWrapperHiddenSuffix):
    return ""
  image.parentDir / name[MakeWrapperHiddenPrefix.len ..
    ^(MakeWrapperHiddenSuffix.len + 1)]

const ShippedImageNames* = ["reprobuild", "reprobuild-helper",
  "repro-binary-cache", "repro-binary-cache-crosshost",
  "repro-agent-conformance", "repro-install-mirror-publish",
  "repro-peer-cache-tier2", "repro-peer-cache-admin",
  "repro-peer-cache-mint-cert", "repro-cmake-dyndep-fragment",
  "repro-tests-fragment", "repro-completion-files",
  "repro-cmake-trycompile-provider", "repro-standard-provider",
  "repro-harvest-apt", "attestation-agent", "repro-rustc-wrapper",
  "repro-rustc-launcher", "repro-cargo-shim", "repro-evidence-sink", "repro"]
  ## Every image a reprobuild build ships: the rows of
  ## `apps/entrypoints.txt`, which `scripts/build_apps.sh` builds and every
  ## package installs, by basename without an extension. A literal rather
  ## than a compile-time read of that file, because this module is also
  ## compiled where only the libraries are; the test of the images root
  ## (`t_installed_images_are_named_by_their_content`) keeps the two equal.

const StagedSupportImageNames* = ["reprobuild-nix-daemon",
                                  "reprobuild-sandbox-launcher",
                                  "repro-launcher"]
  ## The images `scripts/build_apps.sh` stages beside those, which are not
  ## rows of `apps/entrypoints.txt`: the first two are not Nim entry points,
  ## and `repro-launcher`, the Windows launcher `repro home apply` copies
  ## from beside the engine's image, is built on Windows only.

const StagedSupportFileNames* = ["cacert.pem"]
  ## Files `scripts/build_apps.sh` stages beside the images that are not
  ## images: the CA bundle a Windows `repro.exe` reads for https.

proc isShippedImageEntry*(name: string): bool =
  ## Whether `name`, an entry of an installed `bin` directory, belongs to a
  ## reprobuild install: an image of `ShippedImageNames`, as built, with
  ## Windows' `.exe`, or as makeWrapper's hidden `.<image>-wrapped`; on
  ## Windows also a DLL `scripts/build_apps.sh` stages beside them
  ## (`clingo.dll`, `sqlite3.dll`, `libzstd.dll`, ...). Used to tell a
  ## directory of reprobuild's own images from a shared one such as
  ## `/usr/bin`.
  if name in StagedSupportFileNames:
    return true
  var base = name
  when defined(windows):
    let lower = name.toLowerAscii()
    if lower.endsWith(".dll"):
      return true
    if lower.endsWith(".exe"):
      base = name[0 ..< ^4]
  if base.startsWith(".") and base.endsWith("-wrapped"):
    base = base[1 ..< ^"-wrapped".len]
  base in ShippedImageNames or base in StagedSupportImageNames

proc holdsOnlyShippedImages*(dir: string): bool =
  ## Whether `dir` exists and every entry in it is `isShippedImageEntry`.
  ## False when it cannot be listed.
  if not dirExists(extendedPath(dir)):
    return false
  try:
    for kind, path in walkDir(extendedPath(dir), relative = true):
      if not isShippedImageEntry(path):
        return false
    true
  except OSError:
    false

# ---------------------------------------------------------------------------
# Which install an image belongs to.
# ---------------------------------------------------------------------------

proc sameDirectory(a, b: string): bool =
  ## Do ``a`` and ``b`` name the same directory? By identity when both exist
  ## (a symlinked prefix, a ``subst`` drive or a junction is still the same
  ## directory), else by normalized spelling.
  if a.len == 0 or b.len == 0:
    return false
  try:
    if dirExists(extendedPath(a)) and dirExists(extendedPath(b)):
      return sameFile(extendedPath(a), extendedPath(b))
  except OSError:
    discard
  normalizedPath(a) == normalizedPath(b)

proc installImageDirs(image: string): array[3, string] =
  ## The directories that hold the images of the install ``image`` is part
  ## of: its own directory, and the two image directories of the prefix that
  ## directory sits in, ``<prefix>/bin`` and ``<prefix>/libexec/reprobuild``
  ## (where `apps/repro-trampoline` keeps a bootstrap engine off ``PATH``).
  ##
  ## The prefix is the directory ABOVE the image's own because that is where
  ## every shipped layout puts it: ``build/bin``, a Nix package's ``bin``, a
  ## release archive's or a Windows zip's ``bin``. It also covers the one
  ## image that is not in ``bin``: under the portable Linux launcher the
  ## running image is the bundled loader, ``<prefix>/lib/ld-linux-*.so.*``,
  ## whose prefix is the same one.
  let dir = parentDir(image)
  let prefix = parentDir(dir)
  [dir, prefix / "bin", prefix / "libexec" / ReprobuildEngineName]

proc installSpellings(path: string): seq[string] =
  ## ``path`` made absolute and normalized, then, when it exists, the same
  ## file with every symlink resolved (``expandFilename``: ``realpath`` on
  ## POSIX). A path that cannot be resolved keeps only its own spelling.
  let own = if path.isAbsolute: normalizedPath(path)
            else: normalizedPath(getCurrentDir() / path)
  result = @[own]
  try:
    if fileExists(extendedPath(own)):
      let resolved = normalizedPath(expandFilename(own))
      if resolved.len > 0 and resolved != own:
        result.add(resolved)
  except OSError:
    discard

proc namesImageOfSameInstall*(candidate, image: string): bool =
  ## Does ``candidate`` name an image of the SAME install as ``image``?
  ## True when either one sits in an image directory of the other's install
  ## (``installImageDirs``). Both are made absolute against the current
  ## directory first.
  ##
  ## This is how a reprobuild CLI image decides whether an inherited
  ## ``REPRO_PUBLIC_CLI_PATH`` is addressed to it. The variable is exported,
  ## so it reaches every descendant of the process that set it, including a
  ## DIFFERENT reprobuild install that a dev-shell hook or a user command
  ## runs. That install must not adopt another install's engine as its own:
  ## a Nix-installed ``repro hooks ensure`` run from a dev shell that a
  ## release archive's ``repro exec`` had started baked the ARCHIVE's engine
  ## into the hook bodies it wrote, and the checkout's real hooks (written
  ## by the Nix build) were then refused as modified. Every legitimate setter names an image of the install it
  ## starts: the portable launcher names ``<prefix>/bin/reprobuild`` for
  ## images run from ``<prefix>/lib``, the trampoline and a pin hand-over
  ## name the selected prefix's engine for that prefix's ``bin/repro``, and
  ## the graph helper names the engine beside it.
  ##
  ## Deliberately NOT "at or below the prefix": ``/usr/local/bin/reprobuild``
  ## is below ``/usr`` and is a different install than ``/usr/bin/repro``.
  ##
  ## A path that is a SYMLINK is compared under both spellings, its own and
  ## its target's: ``~/.local/bin/reprobuild -> /opt/reprobuild/bin/reprobuild``
  ## names an image of the ``/opt/reprobuild`` install, and on Linux
  ## ``getAppFilename()`` (``/proc/self/exe``) already answers the target for
  ## the running image, so without this a link to this install's own engine
  ## would read as another install's.
  if candidate.len == 0 or image.len == 0:
    return false
  for c in installSpellings(candidate):
    for i in installSpellings(image):
      let cDir = parentDir(c)
      let iDir = parentDir(i)
      for dir in installImageDirs(i):
        if sameDirectory(cDir, dir):
          return true
      for dir in installImageDirs(c):
        if sameDirectory(iDir, dir):
          return true
  false

proc scopePublicCliPathToInstallOf*(anchors: openArray[string]): string =
  ## Keep ``$REPRO_PUBLIC_CLI_PATH`` only when it names an image of the
  ## install one of ``anchors`` belongs to (``namesImageOfSameInstall``);
  ## otherwise REMOVE it from this process's environment and return the
  ## removed value ("" when nothing was removed).
  ##
  ## Called once, at the entry of every reprobuild CLI image (the engine's
  ## ``runThinApp`` and the graph helper's ``runGraphHelperApp``) before
  ## anything reads the variable or starts a child; the thin client applies
  ## the same predicate itself. Library callers that are not a reprobuild
  ## install (a project provider, a test binary linking the engine) never
  ## call it, and keep honouring the variable as the name of the engine
  ## that started them.
  ##
  ## WHY REMOVE, NOT ONLY IGNORE. The variable is exported, so a value set
  ## by one install (the portable Linux launcher's ``:=``, the graph helper)
  ## reaches every descendant, including ANOTHER install that a dev-shell
  ## hook or a user's command runs. Read as-is, that install took the other
  ## install's engine as its own image: its thin client exec'd it, its
  ## engine self-spawned it, and ``repro hooks ensure`` baked it into the
  ## bodies as ``REPRO_INSTALLING_BUILD``.
  ## Ignoring it in this process is not enough, because this process's own
  ## children (a provider, which honours it) would inherit the foreign value
  ## and be redirected in turn. Removed here, this install's children see
  ## either nothing (and use what this install bakes into them) or what this
  ## install sets.
  ##
  ## A value that names nothing at all is left alone when it is in an image
  ## directory of this install: ``configuredPublicCliPath`` already ignores
  ## it, as a stale value of this install's own launcher.
  let configured = getEnv(PublicCliPathEnvVar)
  if configured.len == 0:
    return ""
  for anchor in anchors:
    if namesImageOfSameInstall(configured, anchor):
      return ""
  delEnv(PublicCliPathEnvVar)
  configured

proc scopePublicCliPathToRunningInstall*(
    extraAnchors: openArray[string] = []): string =
  ## ``scopePublicCliPathToInstallOf`` for THIS process: anchored on its own
  ## image (``getAppFilename()``, and the declared image source of a staged
  ## copy) plus ``extraAnchors`` (the source image a development-mode daemon
  ## was staged from, which it declares only after start-up).
  var anchors = @[declaredRunningImageSource()]
  try:
    anchors.add(getAppFilename())
  except CatchableError:
    discard
  for anchor in extraAnchors:
    anchors.add(anchor)
  scopePublicCliPathToInstallOf(anchors)
