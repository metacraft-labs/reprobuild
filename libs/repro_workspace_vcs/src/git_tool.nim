## Workspace VCS — typed identity for ``git`` (Phase 1 / M1).
##
## This module establishes a stable, per-host ``GitToolIdentity`` that
## participates in action fingerprints whenever a VCS action is in play.
## A workspace built against git 2.40 and the same workspace built against
## git 2.45 must not be confused by the action cache when their behaviour
## actually depends on the git version, so the identity captures the
## binary path, the version string reported by ``git --version``, and the
## declared host platform (OS + CPU). All three feed a single content
## digest comparable across processes.
##
## The module reuses ``repro_tool_profiles`` for tool surfacing so we do
## NOT introduce a parallel mechanism. For now only the
## ``tpmPathOnly`` provisioning mode is wired end-to-end: future
## milestones will extend the same identity helper to ``tpmNix``,
## ``tpmTarball`` and ``tpmScoop`` once a first-class git acquisition
## plan is declared. Until then those modes raise ``EGitToolUnresolved``
## with a clear message naming the active ``--tool-provisioning=`` mode.

import std/[os, osproc, streams, strtabs, strutils]

import repro_core/codec
import repro_core/process_env
import repro_hash
import repro_hash/text as hashText
import repro_interface_artifacts
import repro_platform
import repro_tool_profiles

export ToolProvisioningMode

# ``gitRunSeparated`` lives in ``repro_core`` so the std-only tools and the
# DSL stdlib, which cannot depend on this library, read git through it too.
import repro_core/git_separated
export git_separated

type
  GitToolIdentity* = object
    ## Per-host identity of the ``git`` binary the engine resolved to.
    ##
    ## All fields participate in ``digest`` so two workspaces are not
    ## confused by the action cache when their git binary actually
    ## differs. The ``installMethod`` field mirrors the same string
    ## ``repro_tool_profiles`` writes onto a ``PathOnlyToolProfile`` so
    ## downstream consumers can correlate the identity with the active
    ## provisioning mode.
    binaryPath*: string
    version*: string
    platformOs*: string
    platformCpu*: string
    installMethod*: string
    digest*: ContentDigest

  EGitToolUnresolved* = object of CatchableError
    ## Raised when no ``git`` is reachable on the resolved tool surface
    ## (e.g. ``--tool-provisioning=path`` with no ``git`` on PATH, or a
    ## provisioning mode the engine cannot yet realize for git). The
    ## message names the active mode and the contextual reason so call
    ## sites surface actionable failures rather than silently degrading.

const
  GitExecutableName* = "git"
    ## Canonical executable name we resolve. Windows finds ``git.exe``
    ## through the standard PATHEXT-aware search in
    ## ``repro_tool_profiles``.
  GitPackageSelector* = "vcs.git"
    ## Stable selector used when constructing the synthetic
    ## ``InterfaceToolUse`` we hand to ``repro_tool_profiles``. The
    ## selector also forms part of the identity digest so collisions
    ## with other typed tools cannot occur.

  GitRepositoryLocalEnv* = [
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_CONFIG",
    "GIT_CONFIG_PARAMETERS",
    "GIT_CONFIG_COUNT",
    "GIT_OBJECT_DIRECTORY",
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_IMPLICIT_WORK_TREE",
    "GIT_GRAFT_FILE",
    "GIT_INDEX_FILE",
    "GIT_NO_REPLACE_OBJECTS",
    "GIT_REPLACE_REF_BASE",
    "GIT_PREFIX",
    "GIT_SHALLOW_FILE",
    "GIT_COMMON_DIR",
    # These additional repository/invocation bindings are exported by some
    # Git hook and receive-pack paths even though not every Git version lists
    # them in `git rev-parse --local-env-vars`.
    "GIT_NAMESPACE",
    "GIT_QUARANTINE_PATH",
    "GIT_INTERNAL_SUPER_PREFIX"]
    ## Git variables whose values bind a child process to the invoking
    ## repository. Git exports them to hooks; they must not override an
    ## explicit `git -C <other-repository>` in cross-repository operations.

  GitRepositoryLocalEnvPrefixes* = [
    "GIT_CONFIG_KEY_", "GIT_CONFIG_VALUE_"]
    ## `GIT_CONFIG_COUNT` expands to an arbitrary number of indexed key/value
    ## variables, so the complete local environment cannot be a fixed list.

  GitObjectStoreEnv* = [
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_OBJECT_DIRECTORY",
    "GIT_QUARANTINE_PATH"]
    ## The subset of the repository-local bindings that names an OBJECT STORE
    ## rather than a repository. Scrubbing them is right for a cross-repository
    ## call (`git -C <sibling>` must not read the invoking repository's
    ## objects) and wrong for a call that operates on the invoking repository
    ## itself while its objects are still QUARANTINED.
    ##
    ## Git delivers a push's objects into a temporary quarantine directory and
    ## names it to the `pre-receive` hook through these variables; the objects
    ## are moved into the repository's own store only once the hook accepts. A
    ## `pre-receive`-time reader that drops them therefore sees a repository
    ## that does not contain the commit being pushed — every read of the pushed
    ## content comes back empty, which is indistinguishable from "the push
    ## carries nothing to check". A server-side gate built on such a reader
    ## silently accepts everything it exists to reject, so a reader that runs
    ## inside `pre-receive` must keep these three.

proc hasGitEntry*(checkout: string): bool =
  ## Whether `checkout` holds a `.git` entry of EITHER kind: the directory of
  ## an ordinary clone, or the FILE (`gitdir: <elsewhere>`) of a linked
  ## worktree (`git worktree add`) or an absorbed submodule. Symlinks count
  ## too, dangling or not.
  ##
  ## This is the presence test for "an on-disk checkout lives here"
  ## (`CLI/sync.md` § "Automatic cloning of missing repositories"). The
  ## narrower `dirExists(checkout / ".git")` read a linked worktree as absent:
  ## sync planned a clone, and the clone deleted the populated directory as a
  ## half-cloned leftover, uncommitted work included. It deliberately asks
  ## nothing of git: a `.git` file whose `gitdir` names nothing is still
  ## something the operator put there, so it must stop a clone, not invite
  ## one. Whether git can READ the checkout is the caller's next question.
  ## https://git-scm.com/docs/gitrepository-layout ("a `.git` file ...
  ## `gitdir: <path>`").
  let entry = checkout / ".git"
  dirExists(entry) or fileExists(entry) or symlinkExists(entry)

proc isRepositoryLocalGitEnvKey(key: string): bool =
  for candidate in GitRepositoryLocalEnv:
    if key == candidate:
      return true
  for prefix in GitRepositoryLocalEnvPrefixes:
    if key.startsWith(prefix):
      return true

proc isGitObjectStoreEnvKey*(key: string): bool =
  ## True for the object-store bindings above — the ones a `pre-receive`-time
  ## reader of the pushed content must preserve.
  for candidate in GitObjectStoreEnv:
    if key == candidate:
      return true

proc scrubbedGitRepositoryEnvFrom*(pairs: openArray[(string, string)];
    preserveObjectStore = false;
    caseInsensitive = HostEnvNamesAreCaseInsensitive): StringTableRef =
  ## ``scrubbedGitRepositoryEnv`` over an explicit environment, so the
  ## Windows name semantics can be exercised on any host.
  var kept: seq[(string, string)]
  for (key, value) in pairs:
    if not isRepositoryLocalGitEnvKey(key) or
        (preserveObjectStore and isGitObjectStoreEnvKey(key)):
      kept.add((key, value))
  envTableFrom(kept, caseInsensitive)

proc scrubbedGitRepositoryEnv*(preserveObjectStore = false): StringTableRef =
  ## Return the ambient process environment without Git's repository-local
  ## bindings. All unrelated environment entries are preserved byte-for-byte.
  ##
  ## `preserveObjectStore` keeps `GitObjectStoreEnv` — set it only for a call
  ## that reads the INVOKING repository (never a sibling) at a moment when the
  ## objects it must see live in the push quarantine rather than in the
  ## repository's own store.
  ##
  ## The table follows the host's name semantics (``repro_core/process_env``):
  ## callers set ``PATH`` and other variables on it by name, and on Windows a
  ## case-sensitive copy would keep the inherited ``Path`` beside the new
  ## ``PATH`` and hand the child both.
  var pairs: seq[(string, string)]
  for key, value in envPairs():
    pairs.add((key, value))
  scrubbedGitRepositoryEnvFrom(pairs, preserveObjectStore)

const GitRepositoryLocalEnvUnsetByName* = GitRepositoryLocalEnv
  ## The names ``withGitRepositoryEnvUnset`` removes. It is the fixed list
  ## alone, with no pass over ``GitRepositoryLocalEnvPrefixes``: finding
  ## every ``GIT_CONFIG_KEY_<n>`` / ``GIT_CONFIG_VALUE_<n>`` would mean
  ## enumerating the environment, and git reads those pairs only up to
  ## ``GIT_CONFIG_COUNT``, which is on the list. With the count removed the
  ## pairs are inert.
  ## https://git-scm.com/docs/git-config#ENVIRONMENT (``GIT_CONFIG_COUNT``).

template withGitRepositoryEnvUnset*(body: untyped) =
  ## Run ``body`` with Git's repository-local bindings removed from THIS
  ## process's environment, looked up and removed BY NAME, and put back as
  ## they were when ``body`` ends (normally or by an exception). A ``git``
  ## that ``body`` starts with no environment table (``env = nil``) inherits
  ## the result: the same repository isolation ``scrubbedGitRepositoryEnv``
  ## gives, without copying the environment.
  ##
  ## This is the form for code that runs INSIDE A MONITORED EDGE.
  ## ``scrubbedGitRepositoryEnv`` copies the environment with ``envPairs()``,
  ## and on Windows io-mon records that enumeration as a read of every
  ## variable, which keys the edge on the caller's whole environment
  ## (reprobuild-pm ``spec/Filesystem-Policy-And-Observed-Inputs.md``,
  ## "Environment Reads Inside A Monitored Edge"). Here this process reads
  ## only the names in ``GitRepositoryLocalEnvUnsetByName``, each of which
  ## the monitor records as a read by name (present or absent), so the edge
  ## is keyed on those and on whatever ``git`` itself reads. What ``git``
  ## reads is ``git``'s own: this does not stop a ``git`` that enumerates
  ## from being recorded as reading every variable.
  ##
  ## Not thread-safe with respect to other readers and writers of this
  ## process's environment: use it only where one thread spawns, as the
  ## internal helper commands do. The engine's own process keeps
  ## ``scrubbedGitRepositoryEnv``.
  var restoreGitEnv: seq[tuple[name: string; value: string]]
  for name in GitRepositoryLocalEnvUnsetByName:
    if existsEnv(name):
      restoreGitEnv.add((name: name, value: getEnv(name)))
      delEnv(name)
  try:
    body
  finally:
    for saved in restoreGitEnv:
      putEnv(saved.name, saved.value)

const GitReceivedObjectStoreEnv* = [
  "GIT_QUARANTINE_PATH",
  "GIT_OBJECT_DIRECTORY",
  "GIT_ALTERNATE_OBJECT_DIRECTORIES"]
  ## The subset of ``GitRepositoryLocalEnv`` that names WHERE THE OBJECTS ARE
  ## during a ``receive-pack`` hook.
  ##
  ## ``receive-pack`` stages an incoming push in a QUARANTINE object directory
  ## and only migrates it into the repository once every ``pre-receive`` hook
  ## has accepted. Until then the pushed objects are reachable ONLY through
  ## these three bindings: ``GIT_OBJECT_DIRECTORY`` points at the quarantine,
  ## ``GIT_ALTERNATE_OBJECT_DIRECTORIES`` back at the repository's real store,
  ## and ``GIT_QUARANTINE_PATH`` records the staging directory. A child git run
  ## with them scrubbed cannot see the very objects the hook is being asked to
  ## judge: ``cat-file -t`` exits 128, ``ls-tree -r`` exits 128 and
  ## ``rev-parse --verify`` exits 1, for a commit that is unquestionably
  ## present.
  ##
  ## They stay in ``GitRepositoryLocalEnv`` — scrubbing them is CORRECT for the
  ## case that list exists for, a ``git -C <other-repository>`` that must not
  ## inherit the invoking repository's object store. ``receiveHookObjectStore``
  ## below names the ONE case that is not that: a hook reading ITS OWN
  ## repository, where the bindings are not an inherited accident but the only
  ## address the objects have.

type
  ReceivedObjectStore* = object
    ## A snapshot of ``GitReceivedObjectStoreEnv`` taken from the AMBIENT
    ## environment, before any scrub, so it can be put back on a child that
    ## reads the receiving repository's own received objects.
    ##
    ## ``captured`` distinguishes "there was nothing to capture" (an ordinary
    ## non-hook invocation, or a git old enough not to quarantine) from "the
    ## bindings were captured and are empty", so a caller can report the two
    ## apart instead of guessing.
    captured*: bool
    bindings*: seq[tuple[name, value: string]]

proc receiveHookObjectStore*(): ReceivedObjectStore =
  ## Capture the receive-pack object-store bindings from the ambient
  ## environment. Call this at HOOK ENTRY, before anything scrubs them.
  result.captured = false
  for name in GitReceivedObjectStoreEnv:
    if existsEnv(name):
      result.captured = true
      result.bindings.add((name: name, value: getEnv(name)))

proc withReceivedObjectStore*(env: StringTableRef;
                              store: ReceivedObjectStore): StringTableRef =
  ## Put a captured ``ReceivedObjectStore`` BACK onto an otherwise scrubbed
  ## environment. Use this ONLY for a child git that reads the receiving
  ## repository's own objects (``git -C <that same bare> …``).
  ##
  ## Never use it for a child that touches a DIFFERENT repository — a forward
  ## push to the upstream, say. There the bindings would do exactly the damage
  ## the scrubber exists to prevent, by pointing the other repository's
  ## receive side at this one's object store.
  result = env
  if result.isNil:
    result = newEnvTable()
  if not store.captured:
    return
  for binding in store.bindings:
    result[binding.name] = binding.value

proc receivedObjectStoreEnv*(store: ReceivedObjectStore): StringTableRef =
  ## ``scrubbedGitRepositoryEnv`` plus the captured received-object bindings:
  ## the environment for a read the receiving repository makes of its own
  ## incoming objects. With nothing captured this is exactly
  ## ``scrubbedGitRepositoryEnv()``, so a non-hook caller is unaffected.
  withReceivedObjectStore(scrubbedGitRepositoryEnv(), store)

proc forwardingObjectStoreEnv*(store: ReceivedObjectStore): StringTableRef =
  ## The environment for a ``pre-receive``-time push of the RECEIVED objects to
  ## a DIFFERENT repository: the gateway forwarding a push upstream before it
  ## lets its own refs move.
  ##
  ## This is the narrow exception to the rule on ``withReceivedObjectStore``
  ## ("never for a child that touches a different repository"), and it needs
  ## its own shape rather than either of the two above:
  ##
  ##   - ``scrubbedGitRepositoryEnv`` alone cannot see the objects being
  ##     forwarded: until the hook accepts they exist only in the quarantine.
  ##   - ``receivedObjectStoreEnv`` passes ``GIT_OBJECT_DIRECTORY`` through, so
  ##     the forwarding git would treat this repository's quarantine as its
  ##     primary object store; and it passes ``GIT_QUARANTINE_PATH``, under
  ##     which git refuses every ref update ("ref updates forbidden inside
  ##     quarantine environment").
  ##
  ## So both of those are DROPPED, and the quarantine is offered back only as a
  ## read-only alternate (``GIT_ALTERNATE_OBJECT_DIRECTORIES``), which is all
  ## the sending side needs to read the objects it is forwarding. With nothing
  ## captured this is exactly ``scrubbedGitRepositoryEnv()``.
  ##
  ## The alternate is the SENDER's only. On a local-path upstream the
  ## receiving ``receive-pack`` is a child of the forward, and git clears the
  ## repository variables (``GIT_ALTERNATE_OBJECT_DIRECTORIES`` included) for
  ## a local transport's child, so the upstream neither advertises the
  ## gateway's refs nor satisfies its connectivity check from objects that
  ## exist only here. ``t_gateway_push_fails_when_the_upstream_rejects_the_
  ## forward`` (``upstream_receive_side_never_borrows_the_gateways_objects``)
  ## pins that: the upstream must end up self-contained.
  result = scrubbedGitRepositoryEnv()
  if not store.captured:
    return
  var alternates: seq[string]
  for binding in store.bindings:
    if binding.name == "GIT_OBJECT_DIRECTORY" and binding.value.len > 0:
      alternates.insert(binding.value, 0)
    elif binding.name == "GIT_ALTERNATE_OBJECT_DIRECTORIES" and
        binding.value.len > 0:
      alternates.add(binding.value)
  if alternates.len > 0:
    result["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = alternates.join($PathSep)

proc modeName(mode: ToolProvisioningMode): string =
  case mode
  of tpmUnspecified: "unspecified"
  of tpmPathOnly: "path"
  of tpmNix: "nix"
  of tpmTarball: "tarball"
  of tpmScoop: "scoop"
  of tpmFromSource: "from-source"

proc raiseUnresolved(mode: ToolProvisioningMode; reason: string) {.noreturn.} =
  var err = newException(EGitToolUnresolved,
    "git tool resolution failed under --tool-provisioning=" &
      modeName(mode) & ": " & reason)
  raise err

proc syntheticGitUseDef(): InterfaceToolUse =
  ## A minimal ``InterfaceToolUse`` describing git well enough for the
  ## existing ``resolvePathOnlyTool`` to drive its PATH search and
  ## sidecar lookup. No provisioning lists are populated: this M1
  ## identity helper only supports ``tpmPathOnly`` end-to-end (see the
  ## module doc comment).
  InterfaceToolUse(
    rawConstraint: GitPackageSelector,
    packageSelector: GitPackageSelector,
    executableName: GitExecutableName)

proc extractGitVersion(output: string): string =
  ## Normalize the ``git --version`` banner into the canonical
  ## ``git version X.Y.Z[.suffix]`` form. We keep the full first
  ## non-empty line so vendor builds that append ``windows.1`` or
  ## ``apple`` still produce distinct identities — the action cache
  ## must NOT confuse two such builds.
  for raw in output.splitLines():
    let line = raw.strip()
    if line.len == 0:
      continue
    return line
  ""

proc probeGitVersion(binaryPath: string): string =
  ## Invoke ``<binary> --version`` and return the canonical first line
  ## of the banner. Raises ``EGitToolUnresolved`` if the probe exits
  ## non-zero or yields an empty output.
  ##
  ## The banner is read from stdout ALONE. It becomes part of the identity
  ## digest, and a line the binary writes to stderr first (a wrapper's notice,
  ## ``GIT_TRACE`` output) was otherwise taken for the version.
  let res = gitRunSeparated(binaryPath, ["--version"], nil)
  if res.code != 0:
    raise newException(EGitToolUnresolved,
      "git --version exited " & $res.code & " for binary " &
        binaryPath & ": " & res.diagnostic)
  let normalized = extractGitVersion(res.output)
  if normalized.len == 0:
    raise newException(EGitToolUnresolved,
      "git --version emitted no recognizable banner for binary " &
        binaryPath)
  normalized

proc identityDigest(identity: GitToolIdentity): ContentDigest =
  ## Pack every identity-bearing field into a length-prefixed payload
  ## and hash it under ``hdActionFingerprint`` so the digest can be
  ## folded directly into a VCS action's fingerprint by callers in
  ## M2+. The ``reprobuild.gitToolIdentity.v1`` magic protects against
  ## future re-shapings of the identity record.
  var payload: seq[byte] = @[]
  payload.writeString("reprobuild.gitToolIdentity.v1")
  payload.writeString(GitPackageSelector)
  payload.writeString(identity.installMethod)
  payload.writeString(identity.binaryPath)
  payload.writeString(identity.version)
  payload.writeString(identity.platformOs)
  payload.writeString(identity.platformCpu)
  blake3DomainDigest(payload, hdActionFingerprint)

proc resolveGitTool*(mode: ToolProvisioningMode;
                     pathEnv: string): GitToolIdentity =
  ## Resolve git under the requested provisioning mode and return a
  ## fully-populated ``GitToolIdentity``.
  ##
  ## ``pathEnv`` carries the PATH the caller wants searched. The proc
  ## never consults the process-wide PATH for the search itself
  ## (callers that wish that behaviour can pass ``getEnv("PATH")``),
  ## but it MAY consult the process environment for the ``git
  ## --version`` subprocess — we cannot launch git without exposing
  ## some PATH-equivalent to the OS loader, and the version banner is
  ## what governs the identity.
  ##
  ## Raises ``EGitToolUnresolved`` for every failure mode the caller
  ## can plausibly act on (no git on PATH, version probe non-zero,
  ## unsupported provisioning mode). Other exceptions propagate
  ## as-is.
  case mode
  of tpmPathOnly:
    let useDef = syntheticGitUseDef()
    var profile: PathOnlyToolProfile
    try:
      profile = resolvePathOnlyTool(useDef, pathEnv)
    except OSError as exc:
      raiseUnresolved(mode, exc.msg)
    if profile.resolvedExecutablePath.len == 0:
      raiseUnresolved(mode,
        "resolvePathOnlyTool returned an empty resolved executable path")
    let version = probeGitVersion(profile.resolvedExecutablePath)
    let host = currentHost()
    result = GitToolIdentity(
      binaryPath: profile.resolvedExecutablePath,
      version: version,
      platformOs: host.os,
      platformCpu: host.cpu,
      installMethod: profile.installMethod)
    result.digest = identityDigest(result)
  of tpmNix, tpmTarball, tpmScoop, tpmFromSource:
    raiseUnresolved(mode,
      "M1 supports only --tool-provisioning=path for git; the " &
        modeName(mode) & " backend will be wired through " &
        "repro_tool_profiles in a later milestone")
  of tpmUnspecified:
    raiseUnresolved(mode,
      "no provisioning mode was selected before resolving git; " &
        "callers must parse --tool-provisioning before invoking " &
        "resolveGitTool")

proc digestHex*(identity: GitToolIdentity): string =
  ## Hex encoding of the identity digest, suitable for embedding in an
  ## action fingerprint payload or for cross-process equality checks.
  hashText.toHex(identity.digest.bytes)

proc ensureGitToolResolvable*(mode: ToolProvisioningMode;
                              pathEnv: string): GitToolIdentity =
  ## Single helper M2+ call sites consume before issuing any VCS
  ## action: it returns the resolved identity on success and raises
  ## ``EGitToolUnresolved`` with a message naming the active mode on
  ## failure. The CLI surface in ``repro_cli_support`` does NOT yet
  ## invoke this helper — that wiring is M9's responsibility. M1's
  ## scope is the library and this helper.
  resolveGitTool(mode, pathEnv)

proc queryGit*(identity: GitToolIdentity; args: openArray[string]):
    tuple[code: int; output: string; diagnostic: string] =
  ## Run a control-plane query through an already resolved Git profile.
  ## Keep argv separate from the executable; neither PATH nor a shell may
  ## select a different program (``gitRunSeparated`` starts the absolute path
  ## checked here directly, with a structured argv). Build/cache actions
  ## still use git_actions, which incorporates this identity's digest in their
  ## fingerprints. Repository-local hook variables must not redirect a query
  ## to a different checkout. Preserve the remaining environment for Git's
  ## runtime libraries.
  ##
  ## ``output`` is git's stdout ALONE, byte for byte (callers read
  ## NUL-delimited listings); ``diagnostic`` is the merged, trimmed text for
  ## a failure message. Every caller parses the answer, and git prints
  ## warnings on stderr while still exiting 0 with the right answer, so a
  ## merged stream put the warning inside it.
  if identity.binaryPath.len == 0 or not identity.binaryPath.isAbsolute:
    raise newException(EGitToolUnresolved,
      "a Git query requires an absolute resolved executable path")
  gitRunSeparated(identity.binaryPath, args, scrubbedGitRepositoryEnv(),
    exactStdout = true)

proc quoteGitShellWord*(value: string): string =
  ## ``value`` as one word of the POSIX shell git runs (``gitPosixShell``).
  ## Git's bundled Windows shell takes POSIX paths and quoting, rather than
  ## cmd.exe's command syntax or the native process argument quoting.
  when defined(windows): quoteShellPosix(value.replace('\\', '/'))
  else: quoteShellPosix(value)

proc gitPosixShell*(gitBin: string): string =
  ## The POSIX shell ``gitBin`` runs hooks and ``!`` commands with. Used
  ## for file redirection: poEvalCommand does not invoke a shell on
  ## Windows, and cmd.exe cannot safely quote arbitrary paths containing
  ## percent signs. Git itself already requires this shell. Raises
  ## ``IOError`` on Windows when it cannot be found.
  when defined(windows):
    let declared = gitRunSeparated(gitBin, ["var", "GIT_SHELL_PATH"],
      scrubbedGitRepositoryEnv(), exactStdout = true)
    if declared.code == 0 and fileExists(declared.output.strip()):
      return declared.output.strip()
    # Older Git versions do not expose GIT_SHELL_PATH. Cover the cmd/, bin/
    # and mingw64/libexec/git-core/ executable locations in Git for Windows.
    var directory = absolutePath(gitBin).parentDir
    for depth in 0 .. 3:
      for candidate in [directory / "sh.exe", directory / "bin/sh.exe",
          directory / "usr/bin/sh.exe"]:
        if fileExists(candidate): return candidate
      directory = directory.parentDir
    raise newException(IOError, "could not locate Git's POSIX shell")
  else:
    "/bin/sh"

proc gitInputFileCommand*(gitBin: string; args: openArray[string];
                          inputFile: string):
    tuple[program: string; argv: seq[string]] =
  ## The program and argv that run ``gitBin args`` with its stdin read from
  ## ``inputFile``, by git's own POSIX shell, so this process never holds a
  ## pipe to the child's stdin. Nim creates a child's pipes without
  ## close-on-exec, so a child another thread starts while such a pipe is
  ## open keeps its write end, and git then never sees end of input (the
  ## ``repro branch`` hang on ``cat-file --batch-check`` in another
  ## workspace: that ``cat-file`` waited for end of input forever because a
  ## sibling child held the pipe's write end).
  ## Raises ``IOError`` when the shell cannot be found (``gitPosixShell``).
  var script = quoteGitShellWord(gitBin)
  for arg in args: script.add(" " & quoteGitShellWord(arg))
  script.add(" < " & quoteGitShellWord(inputFile))
  (program: gitPosixShell(gitBin), argv: @["-c", script])
