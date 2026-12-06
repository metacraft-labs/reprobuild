## The engine RECORDS on a develop override what it already knows: the solved
## identity the override replaced, and the sibling's variant declarations.
##
## Named-Lock-Files, closing the last gap of NLF-M2. The override document had
## two consumers and no producer. `develop_sources.nim` reads three things off
## each override entry — `path`, `version`, `variants` — and
## `writeDevelopOverrides` emitted only the first. Both of that module's
## "KNOWN GAP" notes name the same durable fix and point at the same writer:
##
##   > The durable fix is for the engine to record `version` on the override
##   > entry when it writes it (source 1), since it already knows the identity
##   > the override replaced.
##
##   > the engine does not write `variants` yet either
##   > (`writeDevelopOverrides` in `repro_cli_support.nim` emits `node` and
##   > `path`) … The durable fix is for the engine to record the sibling's
##   > declarations when it registers the override, since introspecting the
##   > sibling's recipe is work it is already positioned to do.
##
## ## What "it already knows" means, precisely, for each field
##
## `version` — the CONSUMER's committed `repro.lock`. A develop override
## replaces a solved node; the lock is the document that says which version
## that node was. Nothing else in `repro develop <dep> --into=PATH`'s reach
## answers the question, and the checkout itself is deliberately not consulted
## (that is the consumer's second source, and consulting it here would collapse
## the two into one).
##
## `variants` — the SIBLING's recipe, through the same compiled-provider probe
## `repro lock refresh` and `repro lock list` already use. The sibling's
## declarations exist in the sibling's process; the CLI runs in another one.
##
## ## What is NOT recorded, and why that is the point
##
## A version the engine cannot read is OMITTED. It is not `"0.0.0"`, not a
## timestamp, not the declared range's lower bound — the whole of NLF-M2 was
## removing a synthesized version from the solve, and re-introducing one in the
## writer would put it back one layer up with a more authoritative-looking
## provenance. `a version the engine does not know is not invented` is the case
## that holds that line, and the fallback chain the consumer already documents
## (`VERSION` file, then a loud refusal) is what runs instead.
##
## ## Test-double policy: NO mocks, doubles, or fakes
##
## Every boundary here is the real one:
##
##   * the WRITER is the real `repro develop <dependency> --into=PATH` verb,
##     through the same parser and dispatch the `repro` binary's `main()`
##     uses (`runReproCommandLineInProcess`);
##   * the FILE is the real document at the path the verb reports, in the real
##     `reprobuild.develop-overrides.v1` shape;
##   * the consumer's committed lock is written by the real
##     `serializeLockedDependencies`, not by hand-assembled TOML;
##   * the sibling is a real recipe on disk whose real provider is compiled and
##     run to obtain its real declarations;
##   * the PARSER is the real `develop_sources` reader, reached the only way
##     production reaches it — `REPRO_DEVELOP_OVERRIDES_FILE` pointing at the
##     document the verb just wrote;
##   * the SOLVE is the real `finalizeVariants()` over real clingo.
##
## The round-trip cases therefore prove one claim end to end rather than two
## halves that happen to agree: no fixture stands between the writer and the
## parser, so a writer that emitted a different spelling than the parser reads
## would fail here even though both sides were internally consistent.
##
## **What is NOT covered, stated rather than implied:** the verb is called in
## THIS process rather than by executing `build/bin/repro`, so "end to end"
## here means "through the verb dispatcher". The built engine
## (`build/bin/reprobuild`) is still required — see
## `nameTheRealCliForTheEngine` — because the engine spawns it
## for the monitored helper edges the verb reaches; it is a collaborator here,
## not the entry point.

import std/[json, os, posix, strutils, tables, unittest]

import repro_cli_support
import repro_core/cli_images
import repro_dsl_stdlib/configurables/variants
import repro_lock
import repro_test_support
import repro_test_support/process_fixtures

const
  DevelopedPackage = "libfoo"
  LockedVersion = "2.3.1"
  CheckoutFileVersion = "9.8.7"
  TlsVariant = "libfoo.enableTls"
  ProfileVariant = "libfoo.profile"

  ConsumerRecipe = """
import repro_project_dsl

package appAlpha:
  discard
"""

  SiblingCheckouts = "tests/fixtures/develop-override-records"
    ## The develop siblings are CHECKED-IN checkouts at stable paths, one per
    ## recipe shape (see that directory's README):
    ##
    ##   * ``plain``              — buildable, declares no variants, no
    ##     ``VERSION``; a case asserting that nothing was recorded is asserting
    ##     that the sibling HAS nothing, not that it could not be asked;
    ##   * ``plain-with-version`` — the same recipe plus a ``VERSION`` file,
    ##     the CONSUMER's second source;
    ##   * ``variants``           — declares ``enableTls`` and ``profile``. Its
    ##     ``build:`` block is not decoration: ``buildCode`` emits the
    ##     provider's ``runPackageProvider`` entry point only for a recipe that
    ##     has one;
    ##   * ``variants-no-build``  — declares a variant and cannot answer the
    ##     provider protocol; since 0e7146a92 the probe runs such a recipe's
    ##     initialiser directly.
    ##
    ## Stable, because the probe reaches the sibling's declarations through
    ## the engine's interface-extraction and provider-compile edges, whose
    ## action-cache entries are keyed by the recipe's location. A fresh copy
    ## per process made every case compile the sibling from scratch; one
    ## checkout per shape lets the engine's own cache serve every case after
    ## the first. Nothing here writes into them — ``repro develop`` writes only
    ## into the consumer — and the consumer stays per process.

let NoPackages: seq[LockedPackage] = @[]
  ## A consumer with no committed lock at all — the case the engine must not
  ## answer by inventing something.

proc repoRoot(): string =
  currentSourcePath().parentDir().parentDir().parentDir().parentDir()

proc scratchRoot(label: string): string =
  ## Under the repo's `build/` scratch, not the system temp dir: Nim finds
  ## `config.nims` by walking UP from the compiled file, and this repo's is
  ## what puts every `libs/*/src` on the module path. A recipe in /tmp compiles
  ## against a different world and would fail for reasons that have nothing to
  ## do with develop overrides — the same reason
  ## `t_lock_list_without_a_build_block` gives for the same choice.
  result = repoRoot() / "build" /
    ("nlf-devrec-" & label & "-" & $getCurrentProcessId())
  # Removed when THIS process exits, and registered before it is created. An
  # ``addExitProc`` closure used to walk ``builtScenarios`` at exit, but under
  # ORC that table is destroyed before exit procs run, so the walk read freed
  # memory. See ``repro_test_support/process_fixtures``.
  releaseDirAtProcessExit(result)
  removeDir(result)
  createDir(result)

proc writeConsumer(root: string; lockedPackages: openArray[LockedPackage]) =
  ## A real consumer project: a recipe so it is a project root at all, and —
  ## when the caller supplies one — a real committed lock written by the real
  ## `repro_lock` serializer. Hand-written TOML would let a lock this reader
  ## cannot actually parse pass for one it can.
  createDir(root)
  writeFile(root / "repro.nim", ConsumerRecipe)
  if lockedPackages.len > 0:
    var ld = LockedDependencies(
      schema: "reprobuild.solved-graph-lock.v2",
      platform: "amd64-linux",
      optimal: true,
      inputsDigest: "fnv1a64:0000000000000000")
    for p in lockedPackages:
      ld.packages.add(p)
    writeFile(root / "repro.lock", serializeLockedDependencies(ld))

proc siblingCheckout(shape: string): string =
  ## The checked-in develop checkout for ``shape`` (see ``SiblingCheckouts``).
  ## Absolute, because it is what the override document records and what the
  ## cases compare ``path`` against.
  result = repoRoot() / SiblingCheckouts / shape / DevelopedPackage
  doAssert fileExists(result / "repro.nim"),
    "develop sibling fixture missing: " & result

proc developInto(consumerRoot, checkout: string;
                 dependency = DevelopedPackage): string =
  ## Run the real `repro develop <dependency> --into=PATH` verb and return the
  ## metadata path it reports. The verb resolves its project root from the
  ## CURRENT DIRECTORY, which is how a user invokes it, so the cwd is moved
  ## rather than a root threaded in by a back door that production has no
  ## equivalent of.
  ##
  ## The verb's STDERR is kept too, in ``develop-stderr.txt`` next to the
  ## consumer (see ``developStderr``), and echoed to this process's stderr
  ## afterwards. The variant probe reports why it could not ask the sibling
  ## only there ("could not read the variant declarations of …"), and the
  ## runner keeps a failing case's checkpoints, not its stderr: without the
  ## copy, a missing ``variants`` field is all a failing run leaves behind.
  let captured = consumerRoot / "develop-stdout.txt"
  let capturedErr = consumerRoot / "develop-stderr.txt"
  let previousDir = getCurrentDir()
  var rc = 0
  block:
    let original = dup(stdout.getFileHandle())
    let originalErr = dup(stderr.getFileHandle())
    defer:
      discard dup2(original, stdout.getFileHandle())
      discard close(original)
      discard dup2(originalErr, stderr.getFileHandle())
      discard close(originalErr)
      setCurrentDir(previousDir)
    let sink = open(captured, fmWrite)
    let errSink = open(capturedErr, fmAppend)
    discard dup2(sink.getFileHandle(), stdout.getFileHandle())
    discard dup2(errSink.getFileHandle(), stderr.getFileHandle())
    setCurrentDir(consumerRoot)
    try:
      rc = runReproCommandLineInProcess(@["develop", dependency,
        "--into=" & checkout])
    finally:
      flushFile(stdout)
      flushFile(stderr)
      sink.close()
      errSink.close()
  if fileExists(capturedErr):
    stderr.write(readFile(capturedErr))
  doAssert rc == 0, "repro develop exited " & $rc & "; its stderr:\n" &
    (if fileExists(capturedErr): readFile(capturedErr) else: "")
  for line in readFile(captured).splitLines():
    if line.startsWith("metadata\t"):
      return line["metadata\t".len .. ^1]
  raise newException(ValueError,
    "repro develop reported no metadata path; it printed: " &
      readFile(captured))

proc developStderr(consumerRoot: string): string =
  ## Everything the ``repro develop`` runs against ``consumerRoot`` wrote to
  ## stderr (see ``developInto``), for a case's checkpoint.
  let path = consumerRoot / "develop-stderr.txt"
  if fileExists(path): readFile(path) else: "(no stderr captured)"

proc entryFor(metadataPath, node: string): JsonNode =
  ## The override entry for ``node`` in the document the verb wrote.
  let doc = parseJson(readFile(metadataPath))
  doAssert doc["schemaId"].getStr() == "reprobuild.develop-overrides.v1"
  for item in doc["overrides"]:
    if item["node"].getStr() == node:
      return item
  raise newException(ValueError,
    "no override for '" & node & "' in " & readFile(metadataPath))

proc overrideEntry(metadataPath: string): JsonNode =
  ## The single override entry of the document the verb just wrote.
  let doc = parseJson(readFile(metadataPath))
  doAssert doc["schemaId"].getStr() == "reprobuild.develop-overrides.v1"
  doAssert doc["overrides"].len == 1,
    "expected exactly one override, got " & $doc["overrides"].len
  doc["overrides"][0]

template withConsumerReading(metadataPath: string; body: untyped) =
  ## Point the real consumer at the document the real writer produced, the one
  ## way production connects them, and tear the registry down afterwards so no
  ## case can observe another's answer.
  putEnv("REPRO_DEVELOP_OVERRIDES_FILE", metadataPath)
  resetVariantState()
  try:
    body
  finally:
    resetVariantState()
    delEnv("REPRO_DEVELOP_OVERRIDES_FILE")

proc solvedVersionOf(package: string): seq[string] =
  ## The candidate versions the develop-mode package carries into the solve,
  ## read from the real registration path.
  registerSolverDependency("appAlpha", package, package & " >=0")
  for decl in currentSolverPackageDecls():
    if decl.name == package:
      return decl.versions
  raise newException(ValueError, "no PackageDecl named " & package)


# ---------------------------------------------------------------------------
# The scenarios, built ONCE — but on FIRST USE, never at module scope.
#
# Each `developInto` runs the real verb, and the real verb now compiles the
# sibling's provider to obtain its declarations — minutes, not milliseconds.
# `setup:` runs per test, so building these per case would pay that price four
# times over for four assertions about the same document. They are therefore
# built once and memoised, and every suite below reads the documents they
# produced.
#
# BUILDING THEM AT MODULE SCOPE — which is how this file used to do it — IS
# THE ONE PLACEMENT THAT CANNOT WORK HERE, and the failure mode is a fork
# bomb rather than a slow test. A protocol-aware test binary is executed a
# second time as `--list-json` so the runner can enumerate its cases, and
# enumeration runs every module-level statement and every `suite` body,
# because registration is how the catalog is built; only `test` bodies are
# skipped. So a module-level `let` here ran the real `repro develop` verb
# inside the discovery probe.
#
# That verb compiles the sibling's recipe, and the interface-extraction
# compile is parameterised on `getAppFilename()` — see
# `repro_interface_artifacts.nim`'s `--define:reproBin=`, which
# `repro_project_dsl/macros_b.nim` then invokes as
# `<reproBin> internal resolve-package …`, and the monitored extraction run
# spawned as `<reproBin> internal io monitor … -- <reproBin>
# __repro-extract-interface …`. In the `repro` CLI `getAppFilename()` is the
# CLI and those verbs dispatch. In a TEST binary it is the test binary, which
# has no such dispatcher: the re-executed process falls through to module
# init, rebuilds these scenarios, and spawns the next generation. Unbounded,
# and measured at 154 live generations inside 20 s.
#
# Memoising behind a proc keeps the build-once property the cost argument
# above asks for while leaving enumeration free of engine work. The same
# reasoning, for the same reason, is written out at length in
# `tests/integration/t_runner_cpu_progress_liveness.nim`.
#
# `nameTheRealCliForTheEngine` below closes the OTHER half — it points the
# engine at the built `reprobuild`, so the image it spawns dispatches the verb
# instead of being this binary. Both are wanted and neither replaces the
# other: naming the CLI removes the recursion at its source, and memoising
# keeps enumeration from doing minutes of engine work even when the spawn
# would have been harmless. A `--list-json` probe that compiles two provider
# binaries blows the probe budget and gets this file quarantined out of the
# catalog whether or not it also forks.
#
# A scenario that cannot be built now raises inside the first case that asks
# for it rather than before any test runs. That is still the loud failure it
# should be — none of the assertions mean anything against a document the
# verb refused to write — and it is attributed to a named case instead of to
# module init.
# ---------------------------------------------------------------------------

type
  Scenario = object
    root: string          ## the per-process scratch tree holding the consumer
    checkout: string      ## the develop checkout the override points at
    metadataPath: string  ## the document the verb reported writing

var builtScenarios: Table[string, Scenario]
  ## Label -> the scenario built for it, populated lazily by `scenario`, so a
  ## scenario no case asked for creates no scratch tree.

proc nameTheRealCliForTheEngine() =
  ## Tell the engine which `repro` image to spawn for its monitored helper
  ## edges, through the hook that exists for exactly this — an embedded host.
  ##
  ## `repro develop` reaches interface extraction and the provider probe, and
  ## both are ordinary build-graph edges the engine runs by spawning a `repro`
  ## that dispatches `__repro-extract-interface` / `__repro-compile-provider`
  ## (`Compiles-Are-Normal-Edges.md`). The engine picks that image in
  ## `internalReproHelperCliPath`: the running executable when it is named
  ## `repro`, otherwise the caller-supplied public CLI path, which for this
  ## probe is `stablePublicCliPath()` — i.e. `REPRO_PUBLIC_CLI_PATH` when set.
  ##
  ## WITHOUT this the variable is unset, `stablePublicCliPath()` answers
  ## `getAppFilename()`, and the engine spawns THIS TEST BINARY with
  ## `__repro-extract-interface` on its argv. A test binary has no such
  ## dispatcher, so the child falls through to `main()` and runs the suite
  ## again — the self-recursion that made this file a fork bomb while the
  ## scenarios were built at module scope, and, once that was fixed, the
  ## reason the `variants` cases saw an empty probe result and failed. The
  ## probe swallows the failure (`except CatchableError: result = @[]`), so
  ## the symptom was a missing field rather than an error.
  ##
  ## NOT a test double. It names the REAL CLI, and it is the same image
  ## production spawns; all it supplies is the answer `getAppFilename()`
  ## already gives inside the real `repro` process and cannot give here.
  ##
  ## IT NAMES THE ENGINE, `build/bin/reprobuild` — NOT `build/bin/repro`.
  ## Since the thin-client rename `build/bin/repro` is the thin daemon client,
  ## which implements none of the internal verbs and resolves the engine it
  ## hands over to FROM THIS SAME VARIABLE. Pointing the variable at the thin
  ## client therefore made every monitored helper spawn a thin client that
  ## `execv`ed itself forever: one pid, no children, a core busy in `execve`,
  ## no output. That is what hung this file for 90+ minutes per case. The
  ## contract is `apps/repro-trampoline`'s: the variable names the ENGINE,
  ## never the entry point.
  ##
  ## The engine is a build-graph artifact (`reprobuild.apps.reprobuild` ->
  ## `build/bin/reprobuild`, built before tests run and declared on this
  ## file's execute edge), so it is asserted present rather than compiled,
  ## per `Test-Fixtures-In-Build-Graph.md`.
  if getEnv("REPRO_PUBLIC_CLI_PATH").len > 0:
    return
  putEnv("REPRO_PUBLIC_CLI_PATH",
    requireBinary(repoRoot() / "build" / "bin" / reprobuildEngineExeName(),
      "reprobuild.apps.reprobuild"))

proc testActionCacheRoot(): string =
  ## The action-cache root this file's engine runs use when nobody chose one:
  ## under the checkout's own ``build/``, never the per-user default
  ## (``~/.cache/repro/action-cache`` on Linux) that every session on the host
  ## shares.
  ##
  ## STABLE across processes, unlike ``scratchRoot``: the runner executes each
  ## case as its own process, and the sibling checkouts sit at fixed paths (see
  ## ``SiblingCheckouts``) so that the engine's cache serves every case after
  ## the first. A per-process root would make every case compile the sibling's
  ## provider from scratch again. Sharing the root between this file's own
  ## concurrent cases is what an action-cache root is built for; sharing it
  ## with unrelated sessions, and leaving records in the user's cache, is what
  ## this avoids.
  repoRoot() / "build" / "nlf-devrec-action-cache"

proc scopeTheEngineToThisFilesActionCache() =
  ## Point the engine at ``testActionCacheRoot`` through
  ## ``REPROBUILD_ACTION_CACHE_ROOT`` — the variable ``resolveActionCacheRoot``
  ## reads first, and the one the helper processes the engine spawns inherit —
  ## the same way this file names its own overrides file and its own CLI.
  ##
  ## A root the caller already chose is kept, as ``nameTheRealCliForTheEngine``
  ## keeps a chosen CLI. ``scripts/run_tests.sh`` exports one per run and
  ## empties it first, so under the suite this file's cases still share their
  ## provider compiles through it and start from the clean cache that script
  ## promises every test. Overriding it would only swap that for a root that
  ## persists between runs. What must not happen is the engine's FALLBACK, and
  ## setting the variable here is what rules it out.
  if getEnv("REPROBUILD_ACTION_CACHE_ROOT").len > 0:
    return
  createDir(testActionCacheRoot())
  putEnv("REPROBUILD_ACTION_CACHE_ROOT", testActionCacheRoot())

proc fallbackActionCacheRoot(): string =
  ## The root the engine falls back to when no variable names one: the
  ## per-user cache (or the user's store, when ``REPROBUILD_STORE_ROOT`` or
  ## ``REPRO_STORE_ROOT`` is set). Asked of the real resolver with the three
  ## variables it reads cleared, then restored, rather than re-deriving the
  ## platform paths here.
  const Vars = ["REPROBUILD_ACTION_CACHE_ROOT", "REPROBUILD_STORE_ROOT",
                "REPRO_STORE_ROOT"]
  var saved: seq[(string, bool, string)]
  for v in Vars:
    saved.add((v, existsEnv(v), getEnv(v)))
    delEnv(v)
  try:
    result = resolveActionCacheRoot()
  finally:
    for (v, wasSet, value) in saved:
      if wasSet: putEnv(v, value)

proc scenario(label: string; lockedPackages: openArray[LockedPackage];
              shape: string): Scenario =
  ## Build `label`'s scenario, or return the one already built for it. Every
  ## accessor below funnels through here, so each label's real verb run
  ## happens exactly once per process no matter how many cases read it.
  if not builtScenarios.hasKey(label):
    nameTheRealCliForTheEngine()
    scopeTheEngineToThisFilesActionCache()
    var built: Scenario
    built.root = scratchRoot(label)
    writeConsumer(built.root / "app", lockedPackages)
    built.checkout = siblingCheckout(shape)
    built.metadataPath = developInto(built.root / "app", built.checkout)
    builtScenarios[label] = built
  builtScenarios[label]

proc lockedSibling(): Scenario =
  ## The ordinary case: the consumer's lock names the dependency, so the
  ## engine knows the identity the override replaces. NO `VERSION` file, so
  ## a version reaching the solve can only have come off the entry.
  scenario("locked", @[
      LockedPackage(name: DevelopedPackage, version: LockedVersion,
                    source: DevelopedPackage),
      LockedPackage(name: "zlib", version: "1.2.13", source: "zlib")],
    "plain")

proc unlockedSibling(): Scenario =
  ## No committed lock and no `VERSION` file: the engine knows nothing and
  ## the consumer's chain runs to its end, which is a refusal.
  scenario("unlocked", NoPackages, "plain")

proc strangerLockSibling(): Scenario =
  ## A lock that names somebody else. The engine still knows nothing about
  ## THIS dependency, and the checkout's `VERSION` file is what answers.
  scenario("stranger", @[
      LockedPackage(name: "zlib", version: "1.2.13", source: "zlib")],
    "plain-with-version")

proc variantSibling(): Scenario =
  ## A sibling whose recipe really declares variants.
  scenario("variants", @[
      LockedPackage(name: DevelopedPackage, version: LockedVersion,
                    source: DevelopedPackage)],
    "variants")

proc unaskableSibling(): Scenario =
  ## A sibling that declares a variant and has no protocol dispatcher.
  scenario("unaskable", NoPackages, "variants-no-build")

suite "the engine's work stays out of the user's action cache":
  ## The verb compiles the sibling's provider, and the probe keeps that
  ## compile's artifacts, depfiles and compile locks under
  ## ``<action-cache-root>/lock-provider-metadata``. A test that leaves the
  ## root to the engine's fallback puts them in the per-user cache, where they
  ## contend with every other session on the host and outlive the run.

  test "the provider probe writes under a root this file scoped":
    let built = lockedSibling()
    check fileExists(built.metadataPath)
    # The engine resolves the root the way production does, so this is the
    # root every edge the verb ran was handed, and the one the helper
    # processes it spawned inherited. It is named by the variable, and it is
    # not the per-user fallback.
    let root = resolveActionCacheRoot()
    check getEnv("REPROBUILD_ACTION_CACHE_ROOT").len > 0
    check root == getEnv("REPROBUILD_ACTION_CACHE_ROOT")
    check root != fallbackActionCacheRoot()
    # And the probe wrote there. This is corroboration, not the proof: the
    # standalone root persists between runs, so an earlier run may have left
    # the directory behind. The checks above are what fail when the
    # scoping is missing.
    check dirExists(root / "lock-provider-metadata" / "providers")

suite "the engine records the version the override replaced":
  ## `develop_sources.nim` source 1, and the first of its two KNOWN GAPs.

  test "the written document carries the version the lock solved":
    let entry = overrideEntry(lockedSibling().metadataPath)
    check entry["node"].getStr() == DevelopedPackage
    check entry["path"].getStr() == lockedSibling().checkout
    check entry.hasKey("version")
    check entry["version"].getStr() == LockedVersion

  test "the consumer reads back exactly what the engine wrote":
    # The round-trip, and the reason it is one case rather than two. The
    # checkout carries NO `VERSION` file, so the only way this version can
    # reach the solve is off the entry the writer produced — a writer and a
    # parser that each agreed with a fixture but not with each other would
    # fail here.
    check not fileExists(lockedSibling().checkout / "VERSION")
    withConsumerReading(lockedSibling().metadataPath):
      check solvedVersionOf(DevelopedPackage) == @[LockedVersion]

  test "and it is not a version the solver may choose":
    withConsumerReading(lockedSibling().metadataPath):
      discard solvedVersionOf(DevelopedPackage)
      # NLF-M2's own distinction: a recorded version is asserted, not searched.
      # Recording the right number and still handing it over as a one-element
      # universe would render identically and be a different answer.
      check "pinned: true" in currentSolverInputsFixture()

  test "only the replaced node's version is recorded":
    # The lock names two packages; the override replaces one. Recording the
    # other one's version against this entry would be a fabrication that
    # happens to be a real number, which is harder to notice than a synthetic
    # one.
    check overrideEntry(lockedSibling().metadataPath)["version"].getStr() !=
      "1.2.13"

suite "a version the engine does not know is not invented":
  ## NLF-M2 deliverable 4, one layer up. The defect the milestone removed was a
  ## synthesized version reaching the solve; a synthesized version reaching the
  ## OVERRIDE DOCUMENT is the same defect with better provenance, because the
  ## consumer trusts source 1 unconditionally.

  test "no committed lock means no recorded version":
    # Absent, not empty, not zero. `develop_sources` treats a present-but-empty
    # `version` as absent too, but writing one would say "we looked and the
    # answer is nothing", which is not what happened.
    check not overrideEntry(unlockedSibling().metadataPath).hasKey("version")

  test "a lock that does not name the dependency records nothing":
    check not overrideEntry(
      strangerLockSibling().metadataPath).hasKey("version")

  test "and the consumer's fallback chain still runs":
    withConsumerReading(strangerLockSibling().metadataPath):
      # Source 2 of `develop_sources`'s documented order. It can only be
      # reached because source 1 is absent, so this is also the negative
      # control for the case above.
      check solvedVersionOf(DevelopedPackage) == @[CheckoutFileVersion]

  test "and with neither source the refusal is still raised":
    withConsumerReading(unlockedSibling().metadataPath):
      expect EDevelopVersionUnknown:
        discard solvedVersionOf(DevelopedPackage)

suite "the engine records the sibling's variant declarations":
  ## `develop_sources.nim`'s second KNOWN GAP, and the premise
  ## `t_develop_sibling_variants_reach_the_solve` had to supply for itself.
  ## Here the declarations come out of a real sibling recipe.

  test "the premise: the sibling really declares two variants":
    # If the fixture stopped declaring them, every case below would be
    # asserting that a path nobody takes works. Read straight from the
    # checked-in checkout: the premise is about the fixture, not about what
    # the verb wrote, so it does not need the verb run (minutes when cold).
    let recipe = readFile(siblingCheckout("variants") / "repro.nim")
    check "enableTls: variant bool = true" in recipe
    check "profile: variant string = \"release\"" in recipe

  test "the written document carries them, unqualified":
    let entry = overrideEntry(variantSibling().metadataPath)
    # Failed only inside full suite runs (runs 52 and 56), with nothing but
    # the missing key: the probe that reads the declarations is best-effort
    # and reports why it could not ask the sibling only on stderr. Keep it.
    checkpoint("repro develop stderr:\n" &
      developStderr(variantSibling().root / "app"))
    check entry.hasKey("variants")
    if not entry.hasKey("variants"):
      # Nothing below can be read; ending here keeps the checkpoint above as
      # this case's failure instead of a `KeyError` that buries it.
      return
    var byName = initTable[string, JsonNode]()
    for item in entry["variants"]:
      byName[item["name"].getStr()] = item
    # The names are the SIBLING's own. Qualification is the reader's job
    # (`qualifiedVariantName`); doing it here as well would produce
    # `libfoo.libfoo.enableTls` and reach nothing.
    check "enableTls" in byName
    check byName["enableTls"]["kind"].getStr() == "bool"
    check byName["enableTls"]["default"].getStr() == "true"
    check "profile" in byName
    check byName["profile"]["kind"].getStr() == "enum"
    check byName["profile"]["default"].getStr() == "release"
    check "release" in byName["profile"]["values"].to(seq[string])

  test "and they reach the solve through the real path":
    withConsumerReading(variantSibling().metadataPath):
      discard solvedVersionOf(DevelopedPackage)
      let fixture = currentSolverInputsFixture()
      # Writer -> file -> parser -> solver input, with nothing hand-written in
      # between. This is the premise
      # `t_develop_sibling_variants_reach_the_solve` supplies from a fixture,
      # made real.
      check ("variant " & TlsVariant) in fixture
      check ("variant " & ProfileVariant) in fixture

  test "and the solver assigns them":
    withConsumerReading(variantSibling().metadataPath):
      discard solvedVersionOf(DevelopedPackage)
      finalizeVariants()
      check hasSolverSolution()
      let solved = lastSolverSolution()
      check solved.variants[TlsVariant] == "true"
      check solved.variants[ProfileVariant] == "release"

  test "a sibling declaring none renders exactly as it always has":
    # The compatibility guard, and the reason landing this moves no
    # fingerprint: an override the engine can say nothing extra about is
    # byte-identical to what the writer produced before, which is the shape of
    # every override on disk today.
    #
    # "Declares none" and "could not be asked" are deliberately NOT
    # distinguished, and the honest reason is that the probe cannot
    # distinguish them either — a recipe with no variants emits no solver
    # inputs at all, which is the same `none` a failed provider compile
    # returns. Writing `"variants": []` for one of them would be a claim the
    # engine is not in a position to make.
    let entry = overrideEntry(unlockedSibling().metadataPath)
    check not entry.hasKey("variants")
    check not entry.hasKey("version")
    check entry.len == 2

  test "a recipe with no build: block is asked through its initialiser":
    # THIS CASE USED TO PIN THE OPPOSITE, as a known limitation: `buildCode`
    # emits the provider's protocol dispatcher only for a recipe with a
    # `build:` (or `devEnv:`) body, and the probe used to send such a binary a
    # manifest request it could not answer, discarding the solver inputs its
    # module init had already written. 0e7146a92 ("Include resource-provider
    # constraints in refreshed locks") closed that: for a declaration-only
    # module `solverInputsFromCompiledProvider` now runs the binary's
    # initialiser alone and reads the emission — the fix the writer's own
    # doc-comment named ("teaching that probe to keep inputs the provider
    # demonstrably wrote"). The limitation is gone, so the case asserts the
    # declaration ARRIVES rather than that it is missing.
    #
    # The premise first, so this cannot silently become a test of something
    # else: the recipe really does declare a variant, and has no `build:`.
    let recipe = readFile(unaskableSibling().checkout / "repro.nim")
    check "enableTls: variant bool = true" in recipe
    check "build:" notin recipe
    let entry = overrideEntry(unaskableSibling().metadataPath)
    check entry.hasKey("variants")
    var byName = initTable[string, JsonNode]()
    if entry.hasKey("variants"):
      for item in entry["variants"]:
        byName[item["name"].getStr()] = item
    # Exactly the one declaration, with its declared default — not the
    # two-variant sibling's set leaking in, and not a synthesized value.
    check byName.len == 1
    check "enableTls" in byName
    if "enableTls" in byName:
      check byName["enableTls"]["kind"].getStr() == "bool"
      check byName["enableTls"]["default"].getStr() == "true"

suite "an override document written before this change still loads":
  ## Every override on disk today carries `node` and `path` and nothing else.
  ## The consumer already handles that; this says the change did not quietly
  ## make the old shape unreadable, and that a re-registration does not eat
  ## what a newer document already carried.

  test "a node-and-path-only document still reaches the solve":
    let metadataPath = strangerLockSibling().root / "legacy-overrides.json"
    writeFile(metadataPath, $(%*{
      "schemaId": "reprobuild.develop-overrides.v1",
      "projectRoot": strangerLockSibling().root / "app",
      "overrides": [{"node": DevelopedPackage,
                     "path": strangerLockSibling().checkout}]}))
    withConsumerReading(metadataPath):
      check solvedVersionOf(DevelopedPackage) == @[CheckoutFileVersion]
      check "variant " notin currentSolverInputsFixture()

  test "re-registering a dependency does not drop what was recorded":
    # `upsertDevelopOverride` READS the document, edits it and writes the whole
    # thing back. A reader that forgot the two new fields would silently strip
    # them from every entry it did not touch — a regression with no diagnostic,
    # visible only as the version fallback mysteriously firing again.
    let before = overrideEntry(variantSibling().metadataPath)
    check before.hasKey("version")
    check before.hasKey("variants")
    # Second registration of the SAME dependency at the same path: the entry is
    # rewritten, so this is also the case that proves the refresh is
    # idempotent rather than merely non-destructive.
    let scenarioUnderTest = variantSibling()
    check developInto(scenarioUnderTest.root / "app",
                      scenarioUnderTest.checkout) ==
      scenarioUnderTest.metadataPath
    let after = overrideEntry(variantSibling().metadataPath)
    check after["version"] == before["version"]
    check after["variants"] == before["variants"]

  test "registering a second dependency leaves the first entry alone":
    # The case that actually exercises the READER, and it has to be a
    # different dependency: an upsert of the SAME one recomputes both fields
    # from scratch, so it would still look right with a reader that dropped
    # them. Registering a second entry rewrites the whole document without
    # recomputing the first, so anything the reader forgot is gone from disk.
    #
    # Runs last because it adds an entry the single-entry helper above would
    # refuse.
    let before = entryFor(variantSibling().metadataPath, DevelopedPackage)
    check before.hasKey("version")
    check before.hasKey("variants")
    check developInto(variantSibling().root / "app", variantSibling().checkout,
                      dependency = "libbar") == variantSibling().metadataPath
    let after = entryFor(variantSibling().metadataPath, DevelopedPackage)
    check after["version"] == before["version"]
    check after["variants"] == before["variants"]
    # And the premise: the second registration really did rewrite the file.
    check parseJson(
      readFile(variantSibling().metadataPath))["overrides"].len == 2
