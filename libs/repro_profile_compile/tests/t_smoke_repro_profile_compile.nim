## M83 Phase C smoke tests for `libs/repro_profile_compile/`.
##
## Covers the pure, fast-to-test surface of the new library:
##
##   - Profile-root resolution.
##   - JSON->RBPI round-trip from a known `ProfileIntent`.
##   - Cache-layout helpers (paths nest under
##     `<state-dir>/profile-cache/`, named by profile path, not content).
##   - `compileProfileToRbpi` does NOT serve a valid `.rbpi` that is
##     already present without scheduling the edge (the retired
##     structural fast path).
##   - `profileCompileBuildAction` / `profileRunBuildAction` shape: argv,
##     declared inputs/outputs, dependency policy, fingerprint binding, and
##     the entropy policy of each -- the compile edge carries the provider
##     compile's blessing, the run edge none (reprobuild-pm
##     `spec/Profile-Compilation-Model.md` §2.1).
##   - The profile C compiler capability check (`requireProfileCCompiler`).
##
## Stand-ins, justified per the mocks policy: the capability-check cases use
## no fake compiler result. On Linux the unusable compiler is a two-line
## `gcc` script that execs the real gcc with `-nostdinc`, because no host
## here has a gcc that genuinely cannot find its headers (the failure FPC's
## bundled gcc 2.95 shows on Windows); the probe still runs a real compile
## that really fails. On Windows the unusable compiler is a non-executable
## `gcc.exe`, a real process-creation failure. The working-compiler cases
## use the real gcc. Details at each suite.
##
## The source-discovery and source-digest cases that used to open this file
## were removed with the procs they tested (`parseSiblingImports`,
## `discoverProfileSources`, `computeProfileDigest`). Those were the profile
## compile's freshness key, and an `import` text scan cannot see `staticRead`,
## `include`, macros or run-time reads. The property they stood for — editing
## any file the profile depends on recompiles it — is now asserted against
## the monitored edge itself, in `tests/e2e/m83/t_e2e_profile_modules.nim`
## (sibling modules), `t_e2e_profile_compile_staticread_payload_change.nim`
## and `t_e2e_profile_compile_runtime_read_tracked.nim`.
##
## The fingerprint-binding case asserted `act.weakFingerprint == weak` until
## reprobuild `dev` `6e1173440` (NLF-M7, #91) made Named-Lock-Files §7's keying
## effective in `action()` itself. That is the milestone at which pass-through
## stopped being the contract: §7.2 requires the governing lock identity to be
## mixed in "by construction rather than by convention", precisely so a caller
## that supplies its own fingerprint cannot opt out. The case now asserts the
## composition rather than the pass-through — see the comment at the check.
##
## The unit-level coverage uses an in-process flow; the real
## library-API end-to-end test (driving `repro.exe` from a tempdir as
## the helper subprocess) lives at
## `tests/e2e/m83/t_e2e_repro_profile_compile_via_action.nim`.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
from repro_core/process_streams import drainStream
import std/[os, osproc, streams, strtabs, strutils, tempfiles, unittest]
import repro_test_support/reasoned_skip
from repro_core/paths import extendedPath
from repro_core/source_root import InstalledSourceRootSubdir,
  InstalledSourceTreesSubdir
from repro_core/c_compiler import BuiltCCompilerPath, cCompilerFamily,
  cCompilerAcceptsFlag, clangNoTempFileCFlags, clangNoTempFileFlag

import repro_core
import repro_build_engine
from repro_local_store import ffpHybrid
import repro_profile
import repro_profile_intent
import repro_profile_compile
from repro_profile_compile/edge import profilePlatformProbeBuildAction
  # The package facade exports the probe's entry point
  # (`probeProfilePlatforms`), not its action constructor.

# ---------------------------------------------------------------------------
# Test helpers.
# ---------------------------------------------------------------------------

proc writeProfileFile(dir, name, body: string): string =
  result = dir / name
  let parent = result.parentDir
  if not dirExists(extendedPath(parent)):
    createDir(extendedPath(parent))
  writeFile(extendedPath(result), body)

const RootProfileBody = """
import repro_profile
import ./sibling_helpers

profile "smokeBasic":
  activity default:
    neovim
    tmux
"""

const SiblingBody = """
import std/tables

import repro_profile

template extraResources*(targetResources: var seq[ResourceIntent]) =
  envUserVariable(targetResources, name = "FOO", value = "bar")
"""

# ---------------------------------------------------------------------------
# Profile-root resolution.
# ---------------------------------------------------------------------------

const nullDevice = when defined(windows): "NUL" else: "/dev/null"

suite "M83 Phase C: profile-root resolution":

  test "resolveProfileRoot prefers explicit path over directory probes":
    let dir = createTempDir("repro-profile-resolve-", "")
    defer: removeDir(dir)
    let explicit = writeProfileFile(dir, "custom.nim", RootProfileBody)
    let resolved = resolveProfileRoot(dir, explicit)
    check resolved.endsWith("custom.nim")
    check fileExists(extendedPath(resolved))

  test "resolveProfileRoot probes home.nim then system.nim":
    let dir = createTempDir("repro-profile-resolve-probe-", "")
    defer: removeDir(dir)
    # Empty directory: nothing to find.
    check resolveProfileRoot(dir).len == 0
    discard writeProfileFile(dir, "system.nim", RootProfileBody)
    check resolveProfileRoot(dir).endsWith("system.nim")
    discard writeProfileFile(dir, "home.nim", RootProfileBody)
    check resolveProfileRoot(dir).endsWith("home.nim")

# ---------------------------------------------------------------------------
# RBPI bytes-from-JSON round-trip (the JSON->RBPI bridge used by the
# helper subcommand).
# ---------------------------------------------------------------------------

suite "M83 Phase C: RBPI emission":

  test "rbpiBytesFromJson round-trips a known ProfileIntent":
    var p: ProfileIntent
    p.name = "smokeRoundTrip"
    p.activities.add ActivityIntent(name: "default", body: @[
      ActivityElement(kind: aekPackageRef, pkgName: "neovim")])
    let js = emitProfileIntentJson(p)
    let rbpi = rbpiBytesFromJson(js)
    let recovered = decodeRbpi(rbpi)
    check recovered.name == "smokeRoundTrip"
    check recovered.activities.len == 1
    check recovered.activities[0].body[0].pkgName == "neovim"

  test "rbpiBytesFromJson is deterministic":
    var p: ProfileIntent
    p.name = "det"
    p.activities.add ActivityIntent(name: "default", body: @[
      ActivityElement(kind: aekPackageRef, pkgName: "tmux")])
    let js = emitProfileIntentJson(p)
    let a = rbpiBytesFromJson(js)
    let b = rbpiBytesFromJson(js)
    check a == b

# ---------------------------------------------------------------------------
# Cache-layout helpers.
# ---------------------------------------------------------------------------

suite "M83 Phase C: cache layout":

  test "cache paths nest under <state-dir>/profile-cache":
    let stateDir = "/tmp/repro-fake-state".replace('/', DirSep)
    let key = "abcdef1234"
    let rbpi = cachedRbpiPath(stateDir, key)
    let nimcache = cachedNimcacheDir(stateDir, key)
    let binary = cachedProfileBinaryPath(stateDir, key)
    let intent = cachedIntentDocumentPath(stateDir, key)
    check rbpi.endsWith(key & ".rbpi")
    check nimcache.endsWith(key)
    check binary.endsWith(key / addFileExt("profile-build", ExeExt))
    check intent.endsWith(key & ".intent.json")
    for path in [rbpi, nimcache, binary, intent]:
      check "profile-cache" in path
    # The binary is a product the run edge consumes, so it must NOT lie under
    # the nimcache, which is the compile edge's ignored input prefix.
    check not binary.startsWith(nimcache)

  test "the nimcache leaves room under MAX_PATH for every module of this tree":
    # Nim writes `<nimcache>/<mangled module>.c` (and `.o`) through Win32
    # calls bound by MAX_PATH: 259 characters plus the terminator. A profile
    # compile under a 121-character state directory on eli-pc failed with
    # `cannot open '<state>\profile-cache\nimcache\<64 hex>\
    # @prepro_project_dsl@sinstall_mirror_resolver.nim.c'`, a 260-character
    # path (reprobuild-pm issue
    # 2026-11-15-three-windows-test-cases-fail-on-eli-pc-at-a7e1b2b79d).
    # Pure arithmetic over the real layout and the real module names, so it
    # holds on every host: a layout that gives the room back up fails here
    # on Linux too, not only when a Windows compile reaches the limit. The
    # limit, the reserve and the state-directory budget are the ones the
    # compile's up-front refusal reads (`sources.maxProfileStateDirChars`).
    # Nim names a module outside the main project `@p` + its path below the
    # search path, `/` spelled `@s`, then `.c` and the object's `.o`. Every
    # `libs/<lib>/src` is on the profile compile's search path, so its
    # longest such name is the longest a profile of this tree can produce.
    var longest = ""
    for lib in walkDirs(CompiledRepoRoot / "libs" / "*"):
      let src = lib / "src"
      if not dirExists(src):
        continue
      for path in walkDirRec(src):
        if not path.endsWith(".nim"):
          continue
        let name = "@p" & relativePath(path, src).replace(DirSep, '/').
          replace("/", "@s") & ".c.o"
        if name.len > longest.len:
          longest = name
    checkpoint("longest mangled module name: " & $longest.len & " " & longest)
    # The walk found the tree: the module the observed failure named, and
    # the longer catalog module the issue measured beside it, both fit
    # inside what it found.
    check longest.len >=
      "@prepro_project_dsl@sinstall_mirror_resolver.nim.c.o".len
    check longest.len >=
      "@prepro_project_dsl@sreprobuild_packages_catalog.nim.c.o".len
    # The reserve the budget is computed from covers every module of this
    # tree; a longer module must raise it, which lowers the budget.
    check longest.len <= ProfileNimcacheModuleNameReserveChars
    let key = profileCompileKey("/home/someone/.config/repro/home.nim")
    check key.len == 64
    # The state directory that failed (121 characters) must stay inside
    # the budget, and the deepest the budget promises must fit.
    check maxProfileStateDirChars() >= 121
    for stateLen in [121, maxProfileStateDirChars()]:
      let stateDir = "C:" & DirSep & repeat('s', stateLen - 3)
      check stateDir.len == stateLen
      let nimcache = cachedNimcacheDir(stateDir, key)
      let deepest = nimcache / longest
      checkpoint("state " & $stateLen & " -> " & $deepest.len &
        " characters: " & nimcache)
      check deepest.len <= WindowsMaxPathChars
      # Still the profile's own directory under the state directory.
      check nimcache.startsWith(profileCacheDir(stateDir) / "nimcache")
      check nimcache.endsWith(key[0 ..< ProfileNimcacheKeyChars])
      check profileStateDirBudgetProblem(stateDir) == ""
      # The other profile-cache paths the budget must cover: the lock and
      # the binary (full key, whole path under MAX_PATH), and the platform
      # probe's per-platform working directory, which `CreateProcessW`
      # takes only up to MAX_PATH less its trailing `\` and NUL.
      check cachedProfileLockPath(stateDir, key).len <= WindowsMaxPathChars
      check cachedProfileBinaryPath(stateDir, key).len <= WindowsMaxPathChars
      for t in ProfileTargetPlatforms:
        check (cachedPlatformProbeScratch(stateDir, key) / t.system).len <=
          WindowsMaxPathChars - 1
    # One character past the budget no longer fits, and is refused.
    let over = "C:" & DirSep & repeat('s', maxProfileStateDirChars() - 2)
    check over.len == maxProfileStateDirChars() + 1
    check (cachedNimcacheDir(over, key) /
      repeat('m', ProfileNimcacheModuleNameReserveChars)).len >
      WindowsMaxPathChars
    check profileStateDirBudgetProblem(over) != ""

  test "the diagnostic names the length, the limit and the remedy":
    let limit = maxProfileStateDirChars()
    # The state directory reprobuild-pm issue
    # 2026-10-27-windows-profile-compile-fails-when-the-state-dir-is-long
    # observed failing lies past the budget; otherwise
    # `t_profile_compile_refuses_a_state_dir_past_the_windows_path_budget`
    # would not exercise the refusal on Windows.
    check limit < 171
    let base = "C:" & DirSep
    let fits = base & repeat('s', limit - base.len)
    check windowsPathChars(fits) == limit
    check profileStateDirBudgetProblem(fits) == ""
    let long = base & repeat('s', 171 - base.len)
    let problem = profileStateDirBudgetProblem(long)
    checkpoint(problem)
    check long in problem
    check ($171 & " characters long") in problem
    check ("at most " & $limit & " characters") in problem
    check $WindowsMaxPathChars in problem
    check "REPRO_HOME_STATE_DIR" in problem
    check "--state-dir" in problem
    check "TEMP" in problem

  test "the length is counted as Windows counts it, in UTF-16 units":
    let limit = maxProfileStateDirChars()
    let base = "C:" & DirSep
    # `é` is two UTF-8 bytes and one UTF-16 unit: a state directory under
    # a non-ASCII user name that fits must not be refused for its bytes.
    let accented = base & repeat("é", limit - base.len)
    check accented.len > limit
    check windowsPathChars(accented) == limit
    check profileStateDirBudgetProblem(accented) == ""
    # U+1F600 is four UTF-8 bytes and two UTF-16 units (a surrogate pair).
    check windowsPathChars("\u{1F600}") == 2
    check profileStateDirBudgetProblem(accented & "\u{1F600}") != ""

  test "the output name follows the profile path, never its content":
    # The declared output must not move when the profile's content does: an
    # output name keyed on content is a hand-written cache key in front of
    # the action cache, which is the defect the edge was rebuilt to remove.
    let dir = createTempDir("repro-profile-key-", "")
    defer: removeDir(dir)
    let root = writeProfileFile(dir, "home.nim", RootProfileBody)
    let before = profileCompileKey(root)
    writeFile(extendedPath(root), RootProfileBody & "\n# edited\n")
    check profileCompileKey(root) == before
    check before.len == 64
    # Two different profiles never share an output.
    let other = writeProfileFile(dir / "other", "home.nim", RootProfileBody)
    check profileCompileKey(other) != before

# ---------------------------------------------------------------------------
# BuildAction shape.
# ---------------------------------------------------------------------------

suite "M83 Phase C: profileCompileBuildAction":

  test "argv includes the internal helper subcommand + flag pairs":
    let weak = weakFingerprintFromText("smoke.weak")
    let act = profileCompileBuildAction(
      profileRoot = "/profile/home.nim",
      binaryPath = "/cache/abc.profile-build",
      nimcacheDir = "/cache/nimcache/abc",
      helperImage = "/bin/repro",
      workDir = "/profile",
      repoRoot = "/repo",
      weak = weak,
      verbose = false)
    check act.id == "__repro_profile_compile"
    check act.id == ProfileCompileActionId
    check act.kind == bakProcess
    check act.cacheable
    # The caller's `weak` is the SEED of the edge's fingerprint, not the
    # fingerprint. `action()` keys whatever it is handed on the governing lock
    # identity, and Named-Lock-Files §7.2 is explicit that a caller must not be
    # able to opt out of that by supplying its own value: "Every action
    # fingerprint MUST include the identity of its governing lock file, and
    # this MUST be enforced by construction rather than by convention", because
    # under design A "a single edge whose fingerprint forgets the governing
    # lock identity is a silent poisoning vector — it serves one lock file's
    # artifacts to another and reports success."
    #
    # So `act.weakFingerprint == weak` would be the assertion that this edge
    # HAS that hole. It is asserted the other way round, against the same
    # composition `action()` performs, with the identity this edge names in its
    # own source: `lockIdentityOutsideSolvedGraph`, "the governing lock identity
    # of an edge that no solved graph reaches". §7.2 itself names three
    # mechanisms — a non-optional field, a whole-graph fingerprint audit, and a
    # release gate — and not that helper; the greppability argument for naming
    # it at the call site rather than defaulting it is made in the helper's own
    # doc comment in `repro_lock/identity.nim`, which is where to read it.
    #
    # The inequality below keeps this from passing vacuously against a
    # constructor that went back to passing the seed through.
    #
    # The edge also names `REPRO_NIM_COMPILER` (the helper compiles with it
    # when set, GM1) and the temp-directory variables (scratch placement
    # only; keyed by value they missed in every new `nix develop` shell) as
    # environment passthrough, and `action()` mixes the declared environment
    # in INSIDE the lock mix -- so the expectation composes the two in that
    # order. Innermost, the edge keys its own command line on the seed
    # (`keyedOnArgv`): `weak` names the compilers, the helper and the binary,
    # and the profile, nimcache and `--repo-root` are only in argv. `action()`
    # then keys the same argv and cwd again itself, as it does for every
    # process edge (reprobuild-pm Caching-Architecture.md §"BuildXL-Inspired
    # Fingerprinting", rider of 2026-11-16), hence the second `keyedOnArgv`.
    check act.weakFingerprint ==
      keyedOnGoverningLock(
        keyedOnActionEnvironment(keyedOnArgv(
          keyedOnArgv(weak, act.argv, act.cwd), act.argv, act.cwd), [],
          ProfileCompileEnvPassthrough),
        lockIdentityOutsideSolvedGraph())
    check act.envPassthrough == @[ProfileNimCompilerEnvVar, "TMPDIR", "TMP",
      "TEMP", "TEMPDIR"]
    check act.weakFingerprint != weak
    check act.argv[0] == "/bin/repro"
    check act.argv[1 .. 2] == @["internal", "compile-profile"]
    # Each value attached to its declared flag, the words repro's generated
    # parser reads back (`repro internal compile-profile`).
    check "--profile=/profile/home.nim" in act.argv
    check "--binary=/cache/abc.profile-build" in act.argv
    check "--rbpi" notin act.argv
    check "--nimcache=/cache/nimcache/abc" in act.argv
    check "--repo-root=/repo" in act.argv
    # The dependency record is the monitor's, and only the monitor's: no
    # hand-written depfile, no source manifest, no declared source list.
    check "--depfile" notin act.argv
    check "--manifest" notin act.argv
    check act.depfile.len == 0
    check act.inputs.len == 0
    check act.outputs == @["/cache/abc.profile-build"]
    check act.dependencyPolicy.kind == dgAutomaticMonitor
    check act.dependencyPolicy.recognizedReports.len == 0
    # The nimcache is derived state the compile reads back; it must not key
    # the edge.
    check act.dependencyPolicy.ignoredInputPrefixes ==
      @[absolutePath("/cache/nimcache/abc")]

  test "the compile edge carries the provider compile's blessing, exactly":
    # Same mechanism (action-scoped `ndpEntropyBlessed`), same scope (no
    # per-image entries), same declaration (`ProviderCompilerEntropyJustification`
    # from `repro_core/entropy_blessings`, which the provider-compile edges
    # use) -- not a copy of its text.
    let act = profileCompileBuildAction(
      profileRoot = "/profile/home.nim",
      binaryPath = "/cache/abc.profile-build",
      nimcacheDir = "/cache/nimcache/abc",
      helperImage = "/bin/repro",
      workDir = "/profile",
      repoRoot = "/repo",
      weak = weakFingerprintFromText("smoke.blessed"))
    check act.nonDeterminism == ndpEntropyBlessed
    check act.nonDeterminismJustification ==
      ProviderCompilerEntropyJustification
    check act.entropyBlessedImages.len == 0
    # The claim the justification makes is true of this edge only because
    # its helper never runs what it compiled: the argv is the compile
    # helper, and no part of it names the intent-output contract.
    check act.argv[1 .. 2] == @["internal", "compile-profile"]
    check ReproIntentOutFlag notin act.argv

  test "the compile and platform-probe edges check inputs by content when metadata moved":
    # `ffpHybrid`, stated on both edges rather than left to the `timestamp`
    # default: a profile source saved again with the same bytes must not
    # cost a compile or six `nim check`s (reprobuild-pm
    # `spec/Profile-Compilation-Model.md` §2.2). The behaviour is held by
    # `t_e2e_profile_resave_without_edit_does_not_recompile`; this is the
    # declaration it depends on.
    let compile = profileCompileBuildAction(
      profileRoot = "/profile/home.nim",
      binaryPath = "/cache/abc.profile-build",
      nimcacheDir = "/cache/nimcache/abc",
      helperImage = "/bin/repro",
      workDir = "/profile",
      repoRoot = "/repo",
      weak = weakFingerprintFromText("smoke.policy"))
    check compile.actionCachePolicy == ffpHybrid
    let probe = profilePlatformProbeBuildAction(
      absProfile = "/profile/home.nim",
      outPath = "/cache/abc.platforms.json",
      scratch = "/cache/platform-probe/abc",
      helperImage = "/bin/repro",
      workDir = "/profile",
      repoRoot = "/repo",
      weak = weakFingerprintFromText("smoke.policy.probe"))
    check probe.actionCachePolicy == ffpHybrid

  test "weak fingerprint names compiler and output identity, not sources":
    # Reduced to what monitoring cannot supply. Each of the four identities
    # moves it; nothing about a profile's sources is an argument at all, so
    # no source edit can (or needs to) reach it.
    let base = profileCompileWeakFingerprint("/nix/a/bin/nim", "/bin/repro",
      "/s/profile-cache/k.profile-build")
    check base == profileCompileWeakFingerprint("/nix/a/bin/nim",
      "/bin/repro", "/s/profile-cache/k.profile-build")
    check base != profileCompileWeakFingerprint("/nix/b/bin/nim",
      "/bin/repro", "/s/profile-cache/k.profile-build")
    check base != profileCompileWeakFingerprint("/nix/a/bin/nim",
      "/opt/repro", "/s/profile-cache/k.profile-build")
    check base != profileCompileWeakFingerprint("/nix/a/bin/nim",
      "/bin/repro", "/s/profile-cache/other.profile-build")
    # The C compiler is part of the compiler identity (GM1l).
    check base != profileCompileWeakFingerprint("/nix/a/bin/nim",
      "/bin/repro", "/s/profile-cache/k.profile-build", "/nix/cc/bin/cc")

  test "verbose=true adds --verbose argv element":
    let weak = weakFingerprintFromText("smoke.weak.v")
    let act = profileCompileBuildAction(
      profileRoot = "/p/home.nim",
      binaryPath = "/c/a.profile-build",
      nimcacheDir = "/c/nc",
      helperImage = "/bin/repro",
      workDir = "",
      repoRoot = "/repo",
      weak = weak,
      verbose = true)
    check "--verbose" in act.argv

suite "M83 Phase C: profileRunBuildAction":

  test "the run edge launches the binary directly, with no helper or shell":
    let weak = profileRunWeakFingerprint("/cache/abc.intent.json")
    let act = profileRunBuildAction(
      profileRoot = "/profile/home.nim",
      binaryPath = "/cache/abc.profile-build",
      intentPath = "/cache/abc.intent.json",
      workDir = "",
      weak = weak)
    check act.id == ProfileRunActionId
    check act.id == "__repro_profile_run"
    check act.kind == bakProcess
    check act.cacheable
    # argv[0] IS the profile binary: no `repro` helper (a stranger in this
    # edge's process tree) and no shell.
    check act.argv == @["/cache/abc.profile-build", ReproIntentOutFlag,
      "/cache/abc.intent.json"]
    # The profile's directory is the cwd, as it was inside the single edge.
    check act.cwd == "/profile/home.nim".parentDir
    # Keyed on the binary's bytes through a declared input (which also
    # orders it after the compile edge that produces it); its own reads are
    # the monitor's.
    check act.inputs == @["/cache/abc.profile-build"]
    check act.outputs == @["/cache/abc.intent.json"]
    check act.actionCachePolicy == ffpHybrid
    check act.dependencyPolicy.kind == dgAutomaticMonitor
    check act.dependencyPolicy.ignoredInputPrefixes.len == 0
    check act.depfile.len == 0
    # A binary that exits 0 without emitting must not leave the previous
    # run's document to be encoded as this run's intent.
    check act.removeBeforeRun == @["/cache/abc.intent.json"]
    check act.envPassthrough == @["TMPDIR", "TMP", "TEMP", "TEMPDIR"]
    # `action()` keys the argv and cwd under the constructor's `weak`
    # (reprobuild-pm Caching-Architecture.md §"BuildXL-Inspired
    # Fingerprinting", rider of 2026-11-16): this edge was one of the
    # engine-defined edges that rider names, and it supplies none itself.
    check act.weakFingerprint ==
      keyedOnGoverningLock(
        keyedOnActionEnvironment(keyedOnArgv(weak, act.argv, act.cwd), [],
          @ProfileCompileScratchEnvNames),
        lockIdentityOutsideSolvedGraph())

  test "the run edge carries no entropy blessing of any kind":
    # The run's process tree is chosen by the profile (user code), so it must
    # stay at the fail-closed default: no action-scoped blessing, no
    # per-image blessing. The compile edge's blessing does not reach it --
    # they are separate actions.
    let act = profileRunBuildAction("/p/home.nim", "/c/a.profile-build",
      "/c/a.intent.json", "/work", profileRunWeakFingerprint("/c/a.intent.json"))
    check act.nonDeterminism == ndpUnblessed
    check act.nonDeterminismJustification.len == 0
    check act.entropyBlessedImages.len == 0
    check act.cwd == "/work"

  test "the run edge's weak fingerprint names its output, not the binary":
    let base = profileRunWeakFingerprint("/s/profile-cache/k.intent.json")
    check base == profileRunWeakFingerprint("/s/profile-cache/k.intent.json")
    check base != profileRunWeakFingerprint("/s/profile-cache/o.intent.json")
    # Distinct from the compile edge's key space.
    check base != profileCompileWeakFingerprint("", "",
      "/s/profile-cache/k.intent.json")

# ---------------------------------------------------------------------------
# The retired structural fast path. A valid `.rbpi` already sitting at the
# edge's output path used to be returned without the build engine ever being
# consulted; that is how a profile kept planning a stale intent. Here the
# helper binary does not exist, so the ONLY way to get the hand-rolled bytes
# back is a short-circuit in front of the edge. The e2e gates
# (`t_e2e_profile_compile_staticread_payload_change`) cover the same property
# against a real edge; this is the cheap tripwire.
# ---------------------------------------------------------------------------

suite "M83 Phase C: compileProfileToRbpi has no structural fast path":

  test "a valid envelope at the output path is not served without the edge":
    let stateDir = createTempDir("repro-profile-state-", "")
    defer: removeDir(stateDir)
    let profileSrcDir = createTempDir("repro-profile-src-", "")
    defer: removeDir(profileSrcDir)
    discard writeProfileFile(profileSrcDir, "home.nim", RootProfileBody)
    discard writeProfileFile(profileSrcDir, "sibling_helpers.nim",
      SiblingBody)
    let root = profileSrcDir / "home.nim"

    # Hand-roll an RBPI envelope exactly where the edge publishes.
    var p: ProfileIntent
    p.name = "smokeFastPath"
    let bytes = encodeRbpi(p)
    createDir(extendedPath(profileCacheDir(stateDir)))
    let rbpiPath = cachedRbpiPath(stateDir, profileCompileKey(root))
    writeBytesAtomic(rbpiPath, bytes)
    check rbpiEnvelopeIsValid(rbpiPath)
    # And a valid intent document where the run edge publishes: the envelope
    # is encoded from that document after the edges ran, never served from
    # it in their place.
    writeFile(extendedPath(cachedIntentDocumentPath(stateDir,
      profileCompileKey(root))), emitProfileIntentJson(p) & "\n")

    let opts = ProfileCompileOptions(
      stateDir: stateDir,
      publicCliPath: "/nonexistent/repro",  # The edge cannot succeed.
      repoRoot: reprobuildRepoRoot())
    # Precondition: `nim` resolves, so the raise below comes from the edge
    # (whose helper does not exist), not from the missing-compiler check that
    # runs before any edge is scheduled.
    require findExe("nim").len > 0
    var served = false
    var raisedMsg = ""
    try:
      let artifact = compileProfileToRbpi(root, opts)
      served = artifact.rbpiBytes == bytes
    except ProfileCompileError as err:
      raisedMsg = err.msg
    checkpoint("raised: " & raisedMsg)
    check not served
    check raisedMsg.len > 0
    check "__repro_profile_compile" in raisedMsg

  test "compileProfileToRbpi rejects missing profile root":
    let stateDir = createTempDir("repro-profile-state-missing-", "")
    defer: removeDir(stateDir)
    let opts = ProfileCompileOptions(
      stateDir: stateDir,
      publicCliPath: "/nonexistent/repro")
    expect ProfileCompileError:
      discard compileProfileToRbpi(stateDir / "does_not_exist.nim", opts)

  test "compileProfileToRbpi requires stateDir + publicCliPath":
    var opts = ProfileCompileOptions(publicCliPath: "/x/repro")
    expect ProfileCompileError:
      discard compileProfileToRbpi("/p/home.nim", opts)
    opts = ProfileCompileOptions(stateDir: "/state")
    expect ProfileCompileError:
      discard compileProfileToRbpi("/p/home.nim", opts)

# ---------------------------------------------------------------------------
# The cache keeps the profile's text in its envelope, intent document, binary
# and nimcache, and a system profile can carry the bytes of files the host
# keeps from ordinary accounts: the state directory and the cache are the
# owner's alone, set explicitly rather than left to the umask.
# ---------------------------------------------------------------------------

suite "the profile cache is private to the account that owns it":

  test "a state directory and cache an earlier repro left 0755 are narrowed to 0700":
    when defined(windows):
      skip("a Windows file has no mode bits; who may read the cache is " &
        "the state directory's DACL")
    else:
      let stateDir = createTempDir("repro-profile-state-private-", "")
      defer: removeDir(stateDir)
      let profileSrcDir = createTempDir("repro-profile-src-", "")
      defer: removeDir(profileSrcDir)
      discard writeProfileFile(profileSrcDir, "home.nim", RootProfileBody)
      discard writeProfileFile(profileSrcDir, "sibling_helpers.nim",
        SiblingBody)
      const Wide = {fpUserRead, fpUserWrite, fpUserExec, fpGroupRead,
        fpGroupExec, fpOthersRead, fpOthersExec}
      createDir(profileCacheDir(stateDir))
      setFilePermissions(stateDir, Wide)
      setFilePermissions(profileCacheDir(stateDir), Wide)
      let opts = ProfileCompileOptions(
        stateDir: stateDir,
        publicCliPath: "/nonexistent/repro",  # The edge cannot succeed.
        repoRoot: reprobuildRepoRoot())
      require findExe("nim").len > 0
      expect ProfileCompileError:
        discard compileProfileToRbpi(profileSrcDir / "home.nim", opts)
      for dir in [stateDir, profileCacheDir(stateDir)]:
        check getFilePermissions(dir) == {fpUserRead, fpUserWrite,
          fpUserExec}

# ---------------------------------------------------------------------------
# Source-root and compiler resolution for an installed `repro`.
#
# These pin the precedence `reprobuildRepoRoot()` shares with the provider
# compile (`repro_core/source_root`) and the `$REPRO_NIM_COMPILER` contract,
# without a process launch. The end-to-end proof against a real installed
# package is `tests/e2e/m83/t_e2e_nix_package_compiles_profile.nim`.
# ---------------------------------------------------------------------------

proc fakeReprobuildTree(root: string) =
  ## The two markers the resolver and the compile check for.
  createDir(extendedPath(root / "libs" / "repro_project_dsl" / "src"))
  createDir(extendedPath(root / "libs" / "repro_profile" / "src"))

template withEnv(name, value: string; body: untyped) =
  let hadOld = existsEnv(name)
  let old = getEnv(name)
  if value.len > 0: putEnv(name, value) else: delEnv(name)
  try:
    body
  finally:
    if hadOld: putEnv(name, old) else: delEnv(name)

suite "installed repro: profile compile source root and compiler":

  test "REPROBUILD_SOURCE_ROOT is honoured when no override is set":
    let tree = createTempDir("repro-src-root-", "")
    defer: removeDir(tree)
    fakeReprobuildTree(tree)
    withEnv("REPROBUILD_LIBS_DIR", ""):
      withEnv("REPROBUILD_REPO_ROOT", ""):
        withEnv("REPROBUILD_SOURCE_ROOT", tree):
          check reprobuildRepoRoot() == tree

  test "REPROBUILD_REPO_ROOT outranks REPROBUILD_SOURCE_ROOT, and a stale " &
      "one falls through":
    let a = createTempDir("repro-src-root-a-", "")
    let b = createTempDir("repro-src-root-b-", "")
    defer:
      removeDir(a)
      removeDir(b)
    fakeReprobuildTree(a)
    fakeReprobuildTree(b)
    withEnv("REPROBUILD_LIBS_DIR", ""):
      withEnv("REPROBUILD_SOURCE_ROOT", b):
        withEnv("REPROBUILD_REPO_ROOT", a):
          check reprobuildRepoRoot() == a
        # An override naming a directory without reprobuild's libs is
        # skipped, not obeyed.
        withEnv("REPROBUILD_REPO_ROOT", a / "missing"):
          check reprobuildRepoRoot() == b

  test "a source root without reprobuild's libs is refused by name":
    let empty = createTempDir("repro-src-root-empty-", "")
    defer: removeDir(empty)
    try:
      requireReprobuildSources(empty)
      check false
    except CompileFailure as err:
      check empty in err.msg
      check "REPROBUILD_SOURCE_ROOT" in err.msg

  test "REPRO_NIM_COMPILER is used when set and refused when it names no file":
    let dir = createTempDir("repro-nim-compiler-", "")
    defer: removeDir(dir)
    let fakeNim = dir / addFileExt("my nim", ExeExt)
    writeFile(extendedPath(fakeNim), "")
    withEnv(ProfileNimCompilerEnvVar, fakeNim):
      check resolveProfileNimCompiler() == fakeNim
    withEnv(ProfileNimCompilerEnvVar, dir / "no-such-nim"):
      expect CompileFailure:
        discard resolveProfileNimCompiler()

  # The C compiler: the recipe compile's selection
  # (`repro_core/c_compiler.resolveConfiguredCCompiler`), handed to nim as an
  # explicit compiler and linker (Gradual-Nix-To-Reprobuild-Migration GM1l).
  # The end-to-end proof against the installed Nix package in a clean
  # environment is `tests/e2e/m83/t_e2e_nix_package_compiles_profile_clean_env.nim`.

  test "REPRO_BOOTSTRAP_CC names the profile compile's C compiler":
    let dir = createTempDir("repro-profile-cc-", " dir")
    defer: removeDir(dir)
    let fakeCC = dir / addFileExt("my cc", ExeExt)
    writeFile(extendedPath(fakeCC), "")
    withEnv("REPRO_BOOTSTRAP_CC", fakeCC):
      check resolveProfileCCompiler() == fakeCC
      let argv = profileCompileArgv("/n/bin/nim", "/p/home.nim", "/c/nc",
        "/c/out", "/r", resolveProfileCCompiler())
      for flag in ["--gcc.exe:", "--gcc.linkerexe:", "--clang.exe:",
                   "--clang.linkerexe:"]:
        check (flag & fakeCC) in argv
      var families = 0
      for arg in argv:
        if arg.startsWith("--cc:"):
          inc families
      check families == 1
      # Flags come before the profile, which stays the last argument.
      check argv[^1] == "/p/home.nim"

  test "a REPRO_BOOTSTRAP_CC naming no file is refused by name":
    let dir = createTempDir("repro-profile-cc-missing-", "")
    defer: removeDir(dir)
    withEnv("REPRO_BOOTSTRAP_CC", dir / "no-such-cc"):
      try:
        discard resolveProfileCCompiler()
        check false
      except CompileFailure as err:
        check ("REPRO_BOOTSTRAP_CC=" & dir / "no-such-cc") in err.msg

  test "no C compiler in the environment falls back to the build compiler":
    # What an installed package meets in a clean environment: no variable
    # and no `cc` on PATH. The compiler `repro` was built with is the answer
    # wherever it still exists (always, for a Nix package: the binary's
    # reference keeps it in the closure).
    when defined(windows):
      check BuiltCCompilerPath.len == 0
    else:
      let emptyBin = createTempDir("repro-profile-cc-path-", "")
      defer: removeDir(emptyBin)
      check BuiltCCompilerPath.len > 0
      withEnv("REPRO_BOOTSTRAP_CC", ""):
        withEnv("CC", ""):
          withEnv("PATH", emptyBin):
            check resolveProfileCCompiler() == BuiltCCompilerPath

  test "nim's default C compiler on PATH is left to nim":
    # The recipe compile would take `cc` from PATH; the profile compile keeps
    # Nim's default where it is available (see `resolveProfileCCompiler` for
    # the measured reason: a `cc` that is clang left the edge's first run
    # unpublished).
    let bin = createTempDir("repro-profile-cc-default-", "")
    defer: removeDir(bin)
    for name in [NimDefaultCCompilerExe, "cc"]:
      let exe = bin / addFileExt(name, ExeExt)
      writeFile(extendedPath(exe), "")
      setFilePermissions(extendedPath(exe), {fpUserRead, fpUserWrite,
        fpUserExec})
    withEnv("REPRO_BOOTSTRAP_CC", ""):
      withEnv("CC", ""):
        withEnv("PATH", bin):
          check resolveProfileCCompiler() == ""

  test "an empty C compiler leaves nim's default in place":
    let argv = profileCompileArgv("/n/bin/nim", "/p/home.nim", "/c/nc",
      "/c/out", "/r")
    for arg in argv:
      check not arg.startsWith("--cc:")
      check not arg.startsWith("--gcc.exe:")
      check not arg.startsWith("--passC:")

  # clang's `-fno-temp-file` (reprobuild-pm issue
  # 2026-10-14-clang-profile-compile-is-not-published-on-its-first-run). The
  # end-to-end proof that it makes a clang-driven compile publish on its
  # first run is `tests/e2e/m83/t_e2e_profile_compile_clang_first_run_published.nim`.

  test "executed profiles force C compilation rather than reuse opaque Nim objects":
    let argv = profileCompileArgv("/n/bin/nim", "/p/home.nim", "/c/nc",
      "/c/out", "/r")
    check "--forceBuild:on" in argv

  test "C flags reach nim as --passC, before the profile":
    let argv = profileCompileArgv("/n/bin/nim", "/p/home.nim", "/c/nc",
      "/c/out", "/r", "/cc/bin/clang", [clangNoTempFileFlag])
    check ("--passC:" & clangNoTempFileFlag) in argv
    check argv[^1] == "/p/home.nim"

  test "-fno-temp-file is probed by a real compile and is clang-only":
    # Real compilers, no fakes: the probe's job is to ask THIS binary, so a
    # stand-in would only test the stand-in. gcc rejects the flag, which is
    # the fail-safe arm measured on a real compiler; an invented flag is the
    # same arm on clang. Linux's dev shell has both compilers (`cc` is clang,
    # `gcc` is gcc); elsewhere each family present is checked.
    let scratch = createTempDir("repro-cc-flag-probe-", " dir")
    defer: removeDir(scratch)
    var clangExe, gccExe = ""
    for name in ["clang", "cc", "gcc"]:
      let exe = findExe(name)
      if exe.len == 0:
        continue
      if cCompilerFamily(exe) == "clang":
        if clangExe.len == 0: clangExe = exe
      elif gccExe.len == 0:
        gccExe = exe
    when defined(linux):
      doAssert clangExe.len > 0 and gccExe.len > 0,
        "needs clang and gcc on PATH (enter reprobuild's dev shell)"
    doAssert clangExe.len > 0 or gccExe.len > 0,
      "needs a C compiler on PATH (enter reprobuild's dev shell)"
    if clangExe.len > 0:
      checkpoint("clang: " & clangExe)
      check cCompilerAcceptsFlag(clangExe, clangNoTempFileFlag, scratch)
      check clangNoTempFileCFlags(clangExe, scratch) == @[clangNoTempFileFlag]
      check profileCompileCFlags(clangExe, scratch) ==
        @[clangNoTempFileFlag, "-MD -MT " & ProfileDepfileTarget &
          " -Xclang -dependency-file -Xclang " & nullDevice]
      check not cCompilerAcceptsFlag(clangExe, "-fno-repro-no-such-flag",
        scratch)
    if gccExe.len > 0:
      checkpoint("gcc: " & gccExe)
      check not cCompilerAcceptsFlag(gccExe, clangNoTempFileFlag, scratch)
      check clangNoTempFileCFlags(gccExe, scratch).len == 0
      check profileCompileCFlags(gccExe, scratch).len == 0
      # Positive control: the probe can say yes to gcc, so the no above is
      # gcc rejecting the flag and not a probe that never succeeds.
      check cCompilerAcceptsFlag(gccExe, "-O1", scratch)
    # A compiler that does not exist is a no, never an exception.
    check not cCompilerAcceptsFlag(scratch / "no-such-cc",
      clangNoTempFileFlag, scratch)
    check clangNoTempFileCFlags("", scratch).len == 0
    # The probe cleans up after itself.
    check not dirExists(scratch / "cc-flag-probe")

  test "the clang profile flags compile whatever dependency flags Nim adds":
    # Nim hands `--passC` to the C compiler split on spaces, beside its own
    # options. reprobuild's Nim fork (dev shell, Nix package) adds
    # `-MD -MF <file>.d`; the official 2.2.10 archive the recipe bootstrap
    # provisions adds neither, and cc1 refuses `-dependency-file` without a
    # target, so the profile compile failed outright under that Nim
    # (measured on m1, 2026-10-15, with Apple and Nix clang alike). Each
    # shape must compile and must write no `.d`: the report goes to the null
    # device. Real compilers, as in the probe test above.
    var clangExe = ""
    for name in ["clang", "cc"]:
      let exe = findExe(name)
      if exe.len > 0 and cCompilerFamily(exe) == "clang":
        clangExe = exe
        break
    if clangExe.len == 0:
      skip("no clang on PATH; the dependency-report flags are clang-only")
    else:
      checkpoint("clang: " & clangExe)
      let scratch = createTempDir("repro-profile-cflags-", " dir")
      defer: removeDir(scratch)
      let flags = profileCompileCFlags(clangExe, scratch)
      var passC: seq[string] = @[]
      for flag in flags:
        passC.add flag.splitWhitespace()
      check "-dependency-file" in passC
      let source = scratch / "unit.c"
      let objectFile = scratch / "unit.o"
      writeFile(source, "int repro_unit(void) { return 0; }\n")
      let forkDeps = @["-MD", "-MF", scratch / "unit.d"]
      for (shape, options) in [("official Nim", passC),
                               ("fork, its -MD first", forkDeps & passC),
                               ("fork, its -MD last", passC & forkDeps)]:
        checkpoint(shape)
        if fileExists(objectFile): removeFile(objectFile)
        let p = startProcess(clangExe, args = @["-c"] & options &
          @[source, "-o", objectFile], options = {poStdErrToStdOut})
        let output = drainStream(p.outputStream)
        let code = p.waitForExit()
        p.close()
        checkpoint(output)
        check code == 0
        check fileExists(objectFile)
        for path in walkDir(scratch):
          check not path.path.endsWith(".d")

when defined(windows):
  const CompilerProbeProfileBody = """
import repro_profile
profile "compilerCapability":
  resources:
    fsUserFile(hostFile = "~/compiler-capability.txt", content = "planned only")
"""
  suite "Windows profile compiler capability inside the compile edge":
    test "presence-only default selection cannot admit an unusable GCC":
      # The non-executable file is the same justified process-creation negative
      # as the recipe compiler suite. Nim remains real; no compiler result is
      # mocked. The predecessor selected this existing file by PATH presence
      # and failed later in Nim instead of the named capability diagnostic.
      let dir = createTempDir("repro-profile-bad-gcc-", "")
      defer: removeDir(dir)
      let fake = dir / "gcc.exe"
      writeFile(fake, "not an executable compiler\n")
      let realNim = resolveProfileNimCompiler()
      let profile = writeProfileFile(dir, "home.nim", CompilerProbeProfileBody)
      withEnv("REPRO_NIM_COMPILER", realNim):
        withEnv("REPRO_BOOTSTRAP_CC", ""):
          withEnv("CC", ""):
            withEnv("PATH", dir):
              # Explicit predecessor control: pure selection still observes
              # presence and keeps its API. The actual compile must add proof.
              check resolveProfileCCompiler() == ""
              var refused = false
              try:
                discard compileProfileBinary(profile, dir / "cache",
                  dir / "profile.exe", CompiledRepoRoot)
              except CompileFailure as err:
                refused = true
                check fake in err.msg
                check "selected from: first gcc.exe on PATH" in err.msg
                check "REPRO_BOOTSTRAP_CC" in err.msg
                check ("remedy: " & profileCCompilerRemedy()) in err.msg
                check "nim compile failed" notin err.msg
              check refused
              check not fileExists(dir / "profile.exe")

    test "a real selected GCC still compiles and runs the original profile":
      let gcc = findExe("gcc")
      doAssert gcc.len > 0, "enter the declared Windows GCC environment"
      let dir = createTempDir("repro-profile-real-gcc-", "")
      defer: removeDir(dir)
      let profile = writeProfileFile(dir, "home.nim", CompilerProbeProfileBody)
      withEnv("REPRO_BOOTSTRAP_CC", absolutePath(gcc)):
        let compiled = compileProfileBinary(profile, dir / "cache",
          dir / "profile.exe", CompiledRepoRoot)
        check fileExists(dir / "profile.exe")
        check compiled.jsonOutput.len > 0
        discard parseProfileIntentJson(compiled.jsonOutput)

when defined(linux):
  # The same capability check, run where CI capacity is plentiful. Only the
  # Windows compile calls `requireProfileCCompiler` (the spec keeps POSIX
  # selection unchanged), so these cases call it directly, with the real
  # monitored-helper executor and the real gcc.
  #
  # Why a wrapper script rather than an old compiler: no host here has a
  # gcc that cannot find its own standard headers, which is what FPC's
  # bundled gcc 2.95 does on eli-pc (`capi.c:1: stddef.h: No such file or
  # directory`). The wrapper execs the REAL gcc with `-nostdinc`, so the
  # refusal comes from a genuine compile that genuinely cannot see
  # <stddef.h>; nothing about the probe's result is stubbed. The recipe
  # suite (`t_recipe_c_compiler_selection_is_loud.nim`) covers the
  # wrong-pointer-width arm of the shared translation unit.
  proc headerlessGcc(dir, realGcc: string): string =
    ## A `gcc` in `dir` that is the real compiler without header search.
    createDir(dir)
    result = dir / "gcc"
    writeFile(result, "#!/bin/sh\nexec " & quoteShell(realGcc) &
      " -nostdinc \"$@\"\n")
    setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

  proc realGccOrFail(): string =
    result = findExe(NimDefaultCCompilerExe)
    doAssert result.len > 0, "needs gcc on PATH (enter reprobuild's dev shell)"
    result = absolutePath(result)

  suite "profile C compiler capability check (requireProfileCCompiler)":
    test "a first gcc on PATH that cannot compile <stddef.h> is refused " &
        "by name":
      let realGcc = realGccOrFail()
      let dir = createTempDir("repro-profile-headerless-gcc-", "")
      defer: removeDir(dir)
      let bad = headerlessGcc(dir / "bad", realGcc)
      let cache = dir / "cache"
      createDir(cache)
      withEnv("PATH", parentDir(bad)):
        var refused = false
        try:
          discard requireProfileCCompiler("", cache, CompiledRepoRoot)
        except CompileFailure as err:
          refused = true
          checkpoint(err.msg)
          check ("compiler: " & bad) in err.msg
          check "selected from: first gcc on PATH" in err.msg
          check "stddef.h" in err.msg
          check "REPRO_BOOTSTRAP_CC" in err.msg
          # The remedy is the profile compile's own. The recipe compile's
          # text offers "unset it to use the pinned bootstrap compiler",
          # which the profile compile does not provision.
          check err.msg.endsWith("\n  remedy: " & profileCCompilerRemedy())
          check "pinned bootstrap compiler" notin err.msg
          check "ahead of the refused one on PATH" in err.msg
          check err.stderrText == err.msg
        check refused
      # The probe's scratch lives in the nimcache and is removed again.
      check not dirExists(cache / "cc-capability-probe")

    test "a working gcc later on PATH does not stand in for the refused one":
      # Profile-Compilation-Model.md §2 step 7: the selected image is refused,
      # never silently replaced by a later PATH entry, so the compiler
      # identity cannot depend on which entries happen to fail.
      let realGcc = realGccOrFail()
      let dir = createTempDir("repro-profile-shadowed-gcc-", "")
      defer: removeDir(dir)
      let bad = headerlessGcc(dir / "bad", realGcc)
      withEnv("PATH", parentDir(bad) & PathSep & parentDir(realGcc)):
        var refused = false
        try:
          discard requireProfileCCompiler("", dir, CompiledRepoRoot)
        except CompileFailure as err:
          refused = true
          check ("compiler: " & bad) in err.msg
          check ("compiler: " & realGcc) notin err.msg
        check refused

    test "a configured compiler is probed too, and named as configured":
      let realGcc = realGccOrFail()
      let dir = createTempDir("repro-profile-configured-gcc-", "")
      defer: removeDir(dir)
      let bad = headerlessGcc(dir / "bad", realGcc)
      try:
        discard requireProfileCCompiler(bad, dir, CompiledRepoRoot)
        check false
      except CompileFailure as err:
        check ("compiler: " & bad) in err.msg
        check "selected from: configured profile C compiler" in err.msg
      try:
        discard requireProfileCCompiler(dir / "no-such-gcc", dir,
          CompiledRepoRoot)
        check false
      except CompileFailure as err:
        check "no such file" in err.msg

    test "a working gcc is accepted and returned as an absolute image":
      # Positive control for the refusals above: the same wrapper directory
      # layout, the same executor, a compiler that can see its headers.
      let realGcc = realGccOrFail()
      let dir = createTempDir("repro-profile-working-gcc-", "")
      defer: removeDir(dir)
      withEnv("PATH", parentDir(realGcc)):
        check requireProfileCCompiler("", dir, CompiledRepoRoot) == realGcc
      check requireProfileCCompiler(realGcc, dir, CompiledRepoRoot) == realGcc
      check not dirExists(dir / "cc-capability-probe")
# ---------------------------------------------------------------------------
# An installed layout's source-only inputs (Gradual-Nix-To-Reprobuild-Migration
# GM1w).
#
# A release archive ships reprobuild's libs under `<prefix>/share/repro/source`
# and the inputs config.nims resolves through `*_SRC` under
# `<prefix>/share/repro/src/<rel>`. The compile derives them from the source
# root it was handed. The end-to-end proof against a real extracted Windows
# bundle is `tests/e2e/m83/t_e2e_windows_bundle_compiles_profile.nim`.
# ---------------------------------------------------------------------------

proc fakeInstalledPrefix(prefix: string; trees: openArray[string]) =
  let root = prefix / InstalledSourceRootSubdir
  fakeReprobuildTree(root)
  writeFile(extendedPath(root / "libs" / "repro_project_dsl" / "src" /
    "repro_project_dsl.nim"), "")
  writeFile(extendedPath(root / "config.nims"), "")
  for rel in trees:
    createDir(extendedPath(prefix / InstalledSourceTreesSubdir / rel))

suite "installed repro: the profile compile's source-only inputs":

  test "an installed source root brings the input trees shipped beside it":
    let prefix = createTempDir("repro installed prefix ", "")
    defer: removeDir(prefix)
    fakeInstalledPrefix(prefix, ["io-mon/src", "bearssl",
      "reprobuild-test-adapters/src"])
    let root = prefix / InstalledSourceRootSubdir
    withEnv("IO_MON_SRC", ""):
      withEnv("BEARSSL_SRC", ""):
        withEnv("REPRO_TEST_ADAPTERS_SRC", ""):
          withEnv("SHM_GSET_SRC", ""):
            let env = profileCompileEnvAdditions(root)
            check env["IO_MON_SRC"] ==
              prefix / InstalledSourceTreesSubdir / "io-mon/src"
            check env["BEARSSL_SRC"] ==
              prefix / InstalledSourceTreesSubdir / "bearssl"
            check env["REPRO_TEST_ADAPTERS_SRC"] ==
              prefix / InstalledSourceTreesSubdir /
                "reprobuild-test-adapters/src"
            # Not shipped in this prefix, so not invented.
            check not env.hasKey("SHM_GSET_SRC") or
              env["SHM_GSET_SRC"].len == 0

  test "an explicit caller value outranks the installed tree":
    let prefix = createTempDir("repro-installed-explicit-", "")
    defer: removeDir(prefix)
    fakeInstalledPrefix(prefix, ["io-mon/src"])
    withEnv("IO_MON_SRC", "/caller/io-mon/src"):
      let env = profileCompileEnvAdditions(prefix / InstalledSourceRootSubdir)
      # Nothing is added for it: `nim` inherits the caller's value.
      check not env.hasKey("IO_MON_SRC")
      check getEnv("IO_MON_SRC") == "/caller/io-mon/src"

  test "the additions are only the source roots, never a copy of the " &
      "environment":
    # Copying the environment enumerates it, and on Windows io-mon records an
    # enumeration as a read of every variable -- which keyed the profile
    # compile edge on the whole caller environment.
    let prefix = createTempDir("repro-installed-additions-", "")
    defer: removeDir(prefix)
    fakeInstalledPrefix(prefix, ["io-mon/src"])
    withEnv("REPRO_PROFILE_ENV_MARKER", "present"):
      let env = profileCompileEnvAdditions(prefix / InstalledSourceRootSubdir)
      check not env.hasKey("REPRO_PROFILE_ENV_MARKER")
      check not env.hasKey("PATH")
      for name, _ in env:
        check name.endsWith("_SRC")

  test "a source root that is not an installed layout takes nothing from " &
      "the table":
    # A checkout-shaped tree whose PARENT happens to hold a share/repro/src
    # must not be mistaken for an installed layout.
    let base = createTempDir("repro-not-installed-", "")
    defer: removeDir(base)
    let checkout = base / "reprobuild"
    fakeReprobuildTree(checkout)
    createDir(extendedPath(base / InstalledSourceTreesSubdir / "io-mon/src"))
    withEnv("IO_MON_SRC", ""):
      let env = profileCompileEnvAdditions(checkout)
      check not env.hasKey("IO_MON_SRC") or
        InstalledSourceTreesSubdir notin env["IO_MON_SRC"].replace("\\", "/")

  test "a source root without config.nims is refused by name":
    let prefix = createTempDir("repro-installed-no-config-", "")
    defer: removeDir(prefix)
    fakeInstalledPrefix(prefix, [])
    let root = prefix / InstalledSourceRootSubdir
    removeFile(extendedPath(root / "config.nims"))
    try:
      requireReprobuildSources(root)
      check false
    except CompileFailure as err:
      check "config.nims" in err.msg
      check root in err.msg

  test "the missing-sources diagnostic names the installed layout and the " &
      "variables":
    let msg = missingReprobuildSourcesMessage()
    check InstalledSourceRootSubdir in msg
    check "$REPROBUILD_SOURCE_ROOT" in msg
    check "$REPROBUILD_REPO_ROOT" in msg
